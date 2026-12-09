#!/usr/bin/env bash
#
# dicom-monitor.sh -- health probe for a DICOMpress store-SCP host.
#
#   * C-ECHO to the SCP on each of its network addresses
#   * confirms the receiver process and the :PORT listener exist
#   * ICMP to the local MRI scanners and to a keep-alive gateway
#     (on a dual-homed host, that ping is what keeps an idle NIC awake)
#   * passive check on the remote scanner that blocks ICMP, via `ss`
#   * flags CLOSE-WAIT sockets piling up with undrained Recv-Q
#
# Alerts fire on state change only, with an optional reminder while a check
# stays down. Everything else goes to the log.
#
# Site addresses and the webhook URL come from the environment, so neither
# this script nor its config file holds anything site-specific. Under systemd
# (systemd/dicom-monitor.service) they are loaded from the same .env file
# DICOMpress uses; see monitor/dicom-monitor.env.example for the variables.
# The config file (optional) only tunes thresholds and features.
#
# Usage:
#   dicom-monitor.sh                 run all checks (what the timer runs)
#   dicom-monitor.sh --status        print last known state, run nothing
#   dicom-monitor.sh --test-alert    send a test message to the webhook
#   dicom-monitor.sh --no-alert      run checks, log only, never notify
#   dicom-monitor.sh --verbose       also echo the log lines to stdout
#   dicom-monitor.sh --config FILE   use an alternate config file
#
# Exit: 0 all OK, 1 at least one check failed, 2 configuration/setup error.

set -uo pipefail

CONFIG_FILE="${DICOM_MONITOR_CONF:-/usr/local/etc/dicom-monitor.conf}"
VERBOSE=0
ALERTS_ENABLED=1
MODE="run"
CONFIG_EXPLICIT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --config)     CONFIG_FILE="${2:-}"; CONFIG_EXPLICIT=1; shift 2 ;;
    --status)     MODE="status"; shift ;;
    --test-alert) MODE="test-alert"; shift ;;
    --no-alert)   ALERTS_ENABLED=0; shift ;;
    --verbose|-v) VERBOSE=1; shift ;;
    --help|-h)    sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# The config file is optional: with everything site-specific in the
# environment, the defaults below are a complete setup. An explicit --config
# that can't be read is still an error.
if [ -r "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
elif [ "$CONFIG_EXPLICIT" -eq 1 ]; then
  echo "cannot read config: $CONFIG_FILE" >&2; exit 2
else
  CONFIG_FILE="(none; $CONFIG_FILE not present)"
fi

# ------------------------------------------------------------- defaults --
: "${SCP_PORT:=11112}"
: "${SCP_AEC:=PY_STORE_SCP}"
: "${SCP_AET:=MONITOR}"
: "${SCP_PROC_PATTERN:=storescp}"
: "${SCP_SINGLE_PROCESS:=0}"   # systemd mode runs storescp --fork
: "${BUSY_MAX_MINUTES:=30}"
: "${CHECK_LOCAL_SOCKETS:=1}"
: "${FAIL_CONFIRMATIONS:=1}"
: "${HEARTBEAT_SSH:=}"
: "${HEARTBEAT_FILE:=/var/log/dicom-monitor/monitor.log}"
: "${HEARTBEAT_MAX_MINUTES:=20}"
: "${AUTO_RESTART_ENABLED:=0}"
: "${RESTART_COMMAND:=systemctl restart storescp}"
: "${RESTART_CONFIRMATIONS:=2}"
: "${RESTART_MIN_INTERVAL_MINUTES:=30}"
: "${RESTART_MAX_PER_DAY:=4}"
# GATEWAY_172 is the old name, still honoured from an existing config.
: "${GATEWAY:=${GATEWAY_172:-}}"
: "${GATEWAY_SRC:=}"
: "${GATEWAY_LABEL:=gateway}"
: "${REMOTE_SCU_IP:=}"
: "${REMOTE_SCU_LABEL:=REMOTE-SCU}"
: "${REMOTE_SCU_STALE_HOURS:=12}"
: "${REMOTE_SCU_QUIET_ENABLED:=0}"
: "${QUIET_START_HOUR:=19}"
: "${QUIET_END_HOUR:=7}"
: "${ACCEPT_QUEUE_WARN:=5}"
: "${CLOSE_WAIT_WARN:=10}"
: "${CLOSE_WAIT_BYTES_WARN:=32768}"
: "${WEBHOOK_STYLE:=teams}"
: "${WEBHOOK_URL:=}"
: "${WEBHOOK_URL_ENV:=DICOM_MONITOR_WEBHOOK_URL}"
: "${WEBHOOK_ENV_FILE:=/etc/default/dicom-monitor}"
: "${WEBHOOK_TIMEOUT:=10}"
: "${REPEAT_ALERT_MINUTES:=60}"
: "${WEBHOOK_MIN_INTERVAL_MINUTES:=10}"
: "${WEBHOOK_MAX_PER_DAY:=60}"
: "${PING_COUNT:=3}"
: "${PING_TIMEOUT:=5}"
: "${ECHOSCU_TIMEOUT:=15}"
: "${LOG_DIR:=/var/log/dicom-monitor}"
: "${STATE_DIR:=/var/lib/dicom-monitor}"
: "${LOG_MAX_BYTES:=5242880}"
# declare -p succeeds only if the config actually assigned the array; the
# `${#arr[@]}` idiom trips set -u on a declared-but-unassigned name.
declare -p SCP_ADDRS        >/dev/null 2>&1 || SCP_ADDRS=()
declare -p PING_HOSTS       >/dev/null 2>&1 || PING_HOSTS=()
declare -p PROBE_IGNORE_IPS >/dev/null 2>&1 || PROBE_IGNORE_IPS=()

# ------------------------------------------------- addresses from the env --
# Same model as the webhook URL: site addresses live in the environment or in
# WEBHOOK_ENV_FILE (DICOMpress's .env), not in the script or a world-readable
# config. Each DICOM_MONITOR_* value found overrides the config file. Lists are
# space- or comma-separated; PING_HOSTS entries are ip:label.
#
# Reads one KEY=VALUE out of a .env-style file WITHOUT sourcing it.
#
# Sourcing would be wrong twice over. Webhook URLs are full of `&`, `?` and
# `%`, and an unquoted `&` in a sourced file is a shell control operator --
# bash would background everything up to it and the variable would never
# reach us. And this file is written by another application: sourcing it as
# root would execute whatever it contains. Python's dotenv parser has neither
# problem, which is why DICOMpress reads the same file happily.
#
read_env_file_var() {            # read_env_file_var <file> <varname>
  local file="$1" name="$2" line val
  line=$(grep -m1 -E "^[[:space:]]*(export[[:space:]]+)?${name}=" "$file" 2>/dev/null) || return 1
  [ -n "$line" ] || return 1
  val=${line#*=}
  val=${val%$'\r'}                                   # CRLF-safe
  # strip one layer of matching quotes, if present
  if [ "${val#\"}" != "$val" ] && [ "${val%\"}" != "$val" ]; then
    val=${val#\"}; val=${val%\"}
  elif [ "${val#\'}" != "$val" ] && [ "${val%\'}" != "$val" ]; then
    val=${val#\'}; val=${val%\'}
  fi
  val=${val%"${val##*[![:space:]]}"}                 # trailing whitespace
  printf '%s' "$val"
}

env_value() {                    # env_value <VAR>: environment, else WEBHOOK_ENV_FILE
  local v="${!1-}"
  if [ -z "$v" ] && [ -n "$WEBHOOK_ENV_FILE" ] && [ -r "$WEBHOOK_ENV_FILE" ]; then
    v=$(read_env_file_var "$WEBHOOK_ENV_FILE" "$1") || v=""
  fi
  printf '%s' "${v//,/ }"
}
v=$(env_value DICOM_MONITOR_SCP_ADDRS);        [ -n "$v" ] && read -ra SCP_ADDRS        <<<"$v"
v=$(env_value DICOM_MONITOR_PING_HOSTS);       [ -n "$v" ] && read -ra PING_HOSTS       <<<"$v"
v=$(env_value DICOM_MONITOR_PROBE_IGNORE_IPS); [ -n "$v" ] && read -ra PROBE_IGNORE_IPS <<<"$v"
v=$(env_value DICOM_MONITOR_GATEWAY);          [ -n "$v" ] && GATEWAY="$v"
v=$(env_value DICOM_MONITOR_GATEWAY_SRC);      [ -n "$v" ] && GATEWAY_SRC="$v"
v=$(env_value DICOM_MONITOR_GATEWAY_LABEL);    [ -n "$v" ] && GATEWAY_LABEL="$v"
v=$(env_value DICOM_MONITOR_REMOTE_SCU_IP);    [ -n "$v" ] && REMOTE_SCU_IP="$v"
v=$(env_value DICOM_MONITOR_REMOTE_SCU_LABEL); [ -n "$v" ] && REMOTE_SCU_LABEL="$v"

# The .env is written by the unprivileged service account and this runs as
# root, so these values are data: they reach ping, ss and log lines and must
# not be able to become options or shell syntax.
bad_value() { echo "invalid $1: '$2'" >&2; exit 2; }
for a in "${SCP_ADDRS[@]}" "${PROBE_IGNORE_IPS[@]}" "$GATEWAY" "$GATEWAY_SRC" "$REMOTE_SCU_IP"; do
  [ -z "$a" ] || [[ $a =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || bad_value address "$a"
done
# Labels only name checks in logs and state; just keep control chars out.
for e in "${PING_HOSTS[@]}"; do
  [[ $e =~ ^[A-Za-z0-9][A-Za-z0-9.-]*:[^[:cntrl:]]+$ ]] || bad_value "PING_HOSTS entry (ip:label)" "$e"
done
for l in "$GATEWAY_LABEL" "$REMOTE_SCU_LABEL"; do
  [[ $l =~ ^[^[:cntrl:]]+$ ]] || bad_value label "$l"
done

HOSTNAME_S="$(hostname -s 2>/dev/null || hostname)"

# Fall back to user-writable paths when not running as root.
if ! mkdir -p "$LOG_DIR" 2>/dev/null || [ ! -w "$LOG_DIR" ]; then
  LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dicom-monitor"
  mkdir -p "$LOG_DIR" || { echo "no writable log dir" >&2; exit 2; }
fi
if ! mkdir -p "$STATE_DIR" 2>/dev/null || [ ! -w "$STATE_DIR" ]; then
  STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dicom-monitor"
  mkdir -p "$STATE_DIR" || { echo "no writable state dir" >&2; exit 2; }
fi
LOG_FILE="$LOG_DIR/monitor.log"

# --------------------------------------------------------------- logging --
log() {
  local level="$1"; shift
  local line
  line="$(date '+%Y-%m-%dT%H:%M:%S%z') [$level] $*"
  printf '%s\n' "$line" >>"$LOG_FILE"
  [ "$VERBOSE" -eq 1 ] && printf '%s\n' "$line"
  return 0
}

trim_log() {
  [ "$LOG_MAX_BYTES" -gt 0 ] || return 0
  local size
  size=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
  if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
    tail -c $((LOG_MAX_BYTES / 2)) "$LOG_FILE" >"$LOG_FILE.tmp" 2>/dev/null &&
      mv "$LOG_FILE.tmp" "$LOG_FILE"
  fi
}

slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# --------------------------------------------------------- single instance --
LOCK_FILE="$STATE_DIR/.lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log INFO "another run still in progress, skipping"
    exit 0
  fi
fi

# ------------------------------------------------------------ result table --
R_NAME=(); R_STATUS=(); R_DETAIL=()
record() {                       # record <name> <OK|FAIL|WARN> <detail>
  R_NAME+=("$1"); R_STATUS+=("$2"); R_DETAIL+=("$3")
  log "$2" "check=$1 detail=$3"
}

# ---------------------------------------------------------------- helpers --
have() { command -v "$1" >/dev/null 2>&1; }

# Gateway for the interface that owns a given local address.
detect_gateway() {
  local src="$1" ifc gw
  have ip || return 1
  ifc=$(ip -o -4 addr show 2>/dev/null |
        awk -v a="$src" '{split($4,p,"/"); if (p[1]==a) {print $2; exit}}')
  [ -n "$ifc" ] || return 1
  gw=$(ip -4 route show default dev "$ifc" 2>/dev/null | awk '{print $3; exit}')
  [ -n "$gw" ] || gw=$(ip -4 route show dev "$ifc" 2>/dev/null | awk '/ via /{for(i=1;i<NF;i++) if($i=="via"){print $(i+1); exit}}')
  [ -n "$gw" ] || gw=$(ip -o -4 addr show dev "$ifc" 2>/dev/null |
        awk '{split($4,p,"/"); n=split(p[1],o,"."); print o[1]"."o[2]"."o[3]".1"; exit}')
  [ -n "$gw" ] && printf '%s' "$gw"
}

# One line of `ss` output per socket on SCP_PORT, header stripped.
# -p attaches the owning process. That is the only way to tell an association
# the receiver has actually accept()ed from one still sitting in the accept
# queue -- both show as ESTAB, but a queued connection has no owning fd and so
# no process. Needs root; without it the process column is simply absent and
# the callers fall back.
ss_sockets() {
  have ss || return 1
  ss -tanp "( sport = :$SCP_PORT or dport = :$SCP_PORT )" 2>/dev/null |
    awk '$1 ~ /^(LISTEN|ESTAB|CLOSE-WAIT|TIME-WAIT|SYN-SENT|SYN-RECV|FIN-WAIT-1|FIN-WAIT-2|LAST-ACK|CLOSING|UNCONN)$/'
}

in_quiet_hours() {
  [ "$REMOTE_SCU_QUIET_ENABLED" -eq 1 ] || return 1
  local h; h=$(date +%-H)
  if [ "$QUIET_START_HOUR" -gt "$QUIET_END_HOUR" ]; then
    [ "$h" -ge "$QUIET_START_HOUR" ] || [ "$h" -lt "$QUIET_END_HOUR" ]
  else
    [ "$h" -ge "$QUIET_START_HOUR" ] && [ "$h" -lt "$QUIET_END_HOUR" ]
  fi
}

# ==============================================================  CHECKS  ==

check_process() {
  if ! have pgrep; then
    record "scp-process" WARN "pgrep unavailable, process check skipped"
    return
  fi
  local pids
  pids=$(pgrep -f -- "$SCP_PROC_PATTERN" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
  if [ -n "$pids" ]; then
    record "scp-process" OK "pattern='$SCP_PROC_PATTERN' pids=$pids"
  else
    record "scp-process" FAIL "no process matching '$SCP_PROC_PATTERN'"
  fi
}

check_listener() {
  local out
  out=$(ss_sockets) || { record "scp-listener" WARN "ss unavailable"; return; }
  if printf '%s\n' "$out" | awk '$1=="LISTEN"{f=1} END{exit !f}'; then
    local n
    n=$(printf '%s\n' "$out" | awk '$1=="ESTAB"' | wc -l | tr -d ' ')
    record "scp-listener" OK "listening on :$SCP_PORT, established=$n"
  else
    record "scp-listener" FAIL "nothing LISTENing on :$SCP_PORT"
  fi
}

# On a LISTEN row, ss reports Recv-Q as the number of connections that have
# completed the handshake and are waiting to be accept()ed, and Send-Q as the
# backlog limit. A non-trivial Recv-Q means the process is not calling
# accept() -- it is up, holding the port, and serving nobody. This is the
# clearest single signal of a wedged single-process SCP, and it cannot be
# faked by our own probes: they only ever add to the queue the SCP ignores.
check_accept_queue() {
  local out q bl
  out=$(ss_sockets) || return 0
  q=$(printf '%s\n' "$out" | awk '$1=="LISTEN"{print $2+0; exit}')
  bl=$(printf '%s\n' "$out" | awk '$1=="LISTEN"{print $3+0; exit}')
  [ -n "$q" ] || return 0
  if [ "$q" -ge "$ACCEPT_QUEUE_WARN" ]; then
    record "scp-accept-queue" FAIL "$q connection(s) waiting to be accepted on :$SCP_PORT (backlog $bl) -- the receiver is not calling accept(); it is listening but serving nothing"
  else
    record "scp-accept-queue" OK "$q pending accept(s), backlog $bl"
  fi
}

# Is this peer address one of our own SCP addresses? Our echoscu probes
# connect from this host to this host, so they appear as peers too -- and
# while the SCP is wedged, every probe leaves another CLOSE-WAIT behind.
# Counting those would mean the monitor grading its own litter.
is_self_addr() {
  local ip="$1" a
  for a in "${SCP_ADDRS[@]}"; do [ "$ip" = "$a" ] && return 0; done
  # An external watcher's probes arrive from a real address but are ours, not
  # a scanner's. Without this they inflate scp-close-wait on the primary.
  for a in "${PROBE_IGNORE_IPS[@]}"; do [ "$ip" = "$a" ] && return 0; done
  [ "$ip" = "127.0.0.1" ]
}

check_close_wait() {
  local out all_n ext_n ext_bytes peer_ip line
  out=$(ss_sockets) || return 0
  all_n=$(printf '%s\n' "$out" | awk '$1=="CLOSE-WAIT"' | wc -l | tr -d ' ')

  ext_n=0; ext_bytes=0
  while read -r line; do
    [ -n "$line" ] || continue
    peer_ip=$(printf '%s' "$line" | awk '{n=split($5,p,":"); s=""; for(i=1;i<n;i++) s=s (i>1?":":"") p[i]; print s}')
    is_self_addr "$peer_ip" && continue
    ext_n=$((ext_n + 1))
    ext_bytes=$((ext_bytes + $(printf '%s' "$line" | awk '{print $2+0}')))
  done <<EOF
$(printf '%s\n' "$out" | awk '$1=="CLOSE-WAIT"')
EOF

  local mine=$((all_n - ext_n)) bad=0
  [ "$ext_n" -ge "$CLOSE_WAIT_WARN" ] && bad=1
  [ "$CLOSE_WAIT_BYTES_WARN" -gt 0 ] && [ "$ext_bytes" -ge "$CLOSE_WAIT_BYTES_WARN" ] && bad=1
  if [ "$bad" -eq 1 ]; then
    record "scp-close-wait" FAIL "$ext_n CLOSE-WAIT sockets from real peers holding ${ext_bytes}B undrained (thresholds: $CLOSE_WAIT_WARN / ${CLOSE_WAIT_BYTES_WARN}B); $mine more are this monitor's own probes"
  else
    record "scp-close-wait" OK "$ext_n from real peers (${ext_bytes}B), $mine from our own probes"
  fi
}

# C-ECHO. Prefers dcmtk's echoscu, falls back to pynetdicom, then to a bare
# TCP connect (which proves the port answers but not that DICOM does).
dicom_echo() {
  local addr="$1" out rc
  if have echoscu; then
    # -v so a failure carries echoscu's own reason; the output is discarded on
    # success. A single-process storescp that is busy never accepts the
    # association at all, so the interesting case is a silent timeout.
    out=$(timeout "$ECHOSCU_TIMEOUT" echoscu -v \
            -aet "$SCP_AET" -aec "$SCP_AEC" \
            --timeout "$ECHOSCU_TIMEOUT" "$addr" "$SCP_PORT" 2>&1)
    rc=$?
    ECHO_METHOD="echoscu"
  elif have python3 && python3 -c 'import pynetdicom' >/dev/null 2>&1; then
    out=$(timeout "$ECHOSCU_TIMEOUT" python3 - "$addr" "$SCP_PORT" "$SCP_AET" "$SCP_AEC" <<'PY' 2>&1
import sys
from pynetdicom import AE
from pynetdicom.sop_class import Verification
addr, port, aet, aec = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
ae = AE(ae_title=aet)
ae.add_requested_context(Verification)
assoc = ae.associate(addr, port, ae_title=aec)
if not assoc.is_established:
    print("association rejected or aborted"); sys.exit(1)
status = assoc.send_c_echo()
assoc.release()
if not status or getattr(status, "Status", 1) != 0x0000:
    print("C-ECHO status %r" % status); sys.exit(1)
print("C-ECHO success")
PY
    )
    rc=$?
    ECHO_METHOD="pynetdicom"
  else
    if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$addr" "$SCP_PORT" 2>/dev/null; then
      out="tcp connect ok (no DICOM verification -- install dcmtk)"; rc=0
    else
      out="tcp connect refused/timed out"; rc=1
    fi
    ECHO_METHOD="tcp"
  fi
  # 124 is timeout(1)'s "I killed it". For a DICOM probe that almost always
  # means the listener accepted the TCP connection but never answered the
  # association request -- a receiver that is up but not serving.
  if [ "$rc" -eq 124 ]; then
    out="timed out after ${ECHOSCU_TIMEOUT}s -- no association response (receiver busy or wedged). ${out}"
  elif [ -z "${out// }" ]; then
    out="exit $rc, no output"
  fi
  ECHO_OUT=$(printf '%s' "$out" | tr '\n' ' ' | tr -s ' ' | cut -c1-240)
  return $rc
}

# Is a real peer (not one of our own probes) mid-association right now?
#
# An ESTAB row is not proof of an association. A connection that completed the
# TCP handshake but is still waiting in the accept queue also reads ESTAB --
# and while a single-process receiver is busy, that queue is exactly where
# other scanners pile up. Attributing the busy state to a queued peer names
# the wrong machine in the alert. So prefer rows the receiver actually owns.
busy_with_real_peer() {
  local out line peer_ip owned="" any="" conn=""
  out=$(ss_sockets) || return 1
  while read -r line; do
    [ -n "$line" ] || continue
    peer_ip=$(printf '%s' "$line" | awk '{n=split($5,p,":"); s=""; for(i=1;i<n;i++) s=s (i>1?":":"") p[i]; print s}')
    is_self_addr "$peer_ip" && continue
    [ -n "$any" ] || any="$peer_ip"
    case "$line" in
      *users:*) [ -n "$owned" ] || { owned="$peer_ip"; conn=$(printf '%s' "$line" | awk '{print $4, $5}'); } ;;
    esac
  done <<EOF
$(printf '%s\n' "$out" | awk '$1=="ESTAB"')
EOF

  if [ -n "$owned" ]; then BUSY_PEER="$owned"; BUSY_CONN="$conn"; return 0; fi
  # No process column (not root) -- fall back to any established peer.
  if [ -n "$any" ] && ! printf '%s' "$out" | grep -q 'users:'; then
    BUSY_PEER="$any"; BUSY_CONN="$any"; return 0
  fi
  # Process column present but no row is owned: nothing is being served, even
  # though peers are connected. That is a wedge, not a transfer.
  return 1
}

# Evaluated once per run, before any probing. A single-process receiver that
# is mid-association cannot answer us, so probing it would only park another
# connection in its accept queue and leave a CLOSE-WAIT behind when we time
# out -- two per run, for as long as the study lasts. That debris then trips
# scp-accept-queue, and the monitor pages about its own footprints. So when a
# real peer is associated, don't probe at all.
# busy-since holds "<epoch> <local addr:port> <peer addr:port>": a new
# connection resets it, so back-to-back per-series associations don't add up
# into one "stuck" association.
BUSY=0; BUSY_PEER=""; BUSY_CONN=""; BUSY_MINUTES=0
evaluate_busy() {
  local since_file="$STATE_DIR/busy-since" now since="" conn=""
  now=$(date +%s)
  if [ "$SCP_SINGLE_PROCESS" -eq 1 ] && busy_with_real_peer; then
    BUSY=1
    read -r since conn 2>/dev/null <"$since_file"
    case "$since" in ''|*[!0-9]*) since="" ;; esac
    if [ -z "$since" ] || [ "$conn" != "$BUSY_CONN" ]; then
      since=$now; printf '%s %s\n' "$now" "$BUSY_CONN" >"$since_file"
    fi
    BUSY_MINUTES=$(( (now - since) / 60 ))
  else
    BUSY=0; BUSY_PEER=""; BUSY_MINUTES=0
    rm -f "$since_file"
  fi
}

check_echo() {
  local addr="$1"
  ECHO_METHOD=""; ECHO_OUT=""

  if [ "$BUSY" -eq 1 ]; then
    if [ "$BUSY_MINUTES" -ge "$BUSY_MAX_MINUTES" ]; then
      # Busy is normal. Busy for an hour is a stuck association holding the
      # only slot -- which is precisely how the last outage looked.
      record "echo-$addr" FAIL "receiver has been associated with $BUSY_PEER for ${BUSY_MINUTES}m without releasing (>${BUSY_MAX_MINUTES}m) -- association appears stuck, blocking every other peer"
    else
      record "echo-$addr" WARN "not probed -- receiver is single-process and associated with $BUSY_PEER (${BUSY_MINUTES}m)"
    fi
    return
  fi

  if dicom_echo "$addr"; then
    record "echo-$addr" OK "C-ECHO via $ECHO_METHOD to $addr:$SCP_PORT"
  else
    record "echo-$addr" FAIL "C-ECHO via $ECHO_METHOD to $addr:$SCP_PORT failed -- $ECHO_OUT"
  fi
}

check_ping() {
  local ip="$1" label="$2" out rc
  out=$(ping -n -q -c "$PING_COUNT" -w "$PING_TIMEOUT" "$ip" 2>&1)
  rc=$?
  if [ $rc -eq 0 ]; then
    local loss rtt
    loss=$(printf '%s\n' "$out" | awk -F', ' '/packet loss/{for(i=1;i<=NF;i++) if($i ~ /packet loss/){print $i; exit}}')
    rtt=$(printf '%s\n' "$out" | awk -F'= ' '/rtt|round-trip/{print $2; exit}')
    record "ping-$label" OK "$ip ${loss:-0% packet loss} ${rtt:+rtt $rtt}"
  else
    record "ping-$label" FAIL "$ip unreachable ($PING_COUNT pkts / ${PING_TIMEOUT}s)"
  fi
}

# The remote scanner blocks ICMP, so infer reachability from its sockets.
check_remote_scu() {
  [ -n "$REMOTE_SCU_IP" ] || return 0
  local out now seen_file last age hrs
  now=$(date +%s)
  seen_file="$STATE_DIR/lastseen.$(slug "$REMOTE_SCU_IP")"
  out=$(ss_sockets) || { record "remote-$REMOTE_SCU_LABEL" WARN "ss unavailable"; return; }

  # Liveness counts ESTAB only. A CLOSE-WAIT socket is a corpse -- the peer
  # already sent FIN -- and a pile of them means the receiver is NOT servicing
  # this peer. Counting them as "seen" turned a total outage into an OK.
  local n_estab n_dead
  n_estab=$(printf '%s\n' "$out" | awk -v ip="$REMOTE_SCU_IP" '$1=="ESTAB" && index($5, ip":")==1' | wc -l | tr -d ' ')
  n_dead=$(printf '%s\n' "$out" | awk -v ip="$REMOTE_SCU_IP" '$1=="CLOSE-WAIT" && index($5, ip":")==1' | wc -l | tr -d ' ')

  if [ "$n_estab" -gt 0 ]; then
    printf '%s\n' "$now" >"$seen_file"
  fi
  last=$(cat "$seen_file" 2>/dev/null || echo "")
  if [ -z "$last" ]; then
    printf '%s\n' "$now" >"$seen_file"
    record "remote-$REMOTE_SCU_LABEL" OK "first run, baseline recorded (established: $n_estab, close-wait: $n_dead)"
    return
  fi
  age=$(( (now - last) / 60 ))
  hrs=$(( REMOTE_SCU_STALE_HOURS * 60 ))
  if [ "$n_estab" -gt 0 ]; then
    record "remote-$REMOTE_SCU_LABEL" OK "$REMOTE_SCU_IP has $n_estab established association(s) on :$SCP_PORT$([ "$n_dead" -gt 0 ] && printf ', %s in CLOSE-WAIT' "$n_dead")"
  elif [ "$age" -lt "$hrs" ]; then
    record "remote-$REMOTE_SCU_LABEL" OK "no established association, last seen ${age}m ago (stale after ${REMOTE_SCU_STALE_HOURS}h)$([ "$n_dead" -gt 0 ] && printf '; %s socket(s) in CLOSE-WAIT' "$n_dead")"
  elif in_quiet_hours; then
    record "remote-$REMOTE_SCU_LABEL" OK "stale ${age}m but inside quiet hours, not alerting"
  else
    record "remote-$REMOTE_SCU_LABEL" FAIL "$REMOTE_SCU_IP not seen on :$SCP_PORT for ${age}m (>${REMOTE_SCU_STALE_HOURS}h); ICMP is blocked so this is the only signal"
  fi
}

# Dead-man's switch for an external watcher: has the monitor ON the SCP host
# written anything recently? If its timer stopped, or the host is gone, the
# primary's own alerting cannot tell you -- silence looks like health.
check_heartbeat() {
  [ -n "$HEARTBEAT_SSH" ] || return 0
  local out rc now age
  out=$(timeout 25 ssh -o BatchMode=yes -o ConnectTimeout=10 \
          "$HEARTBEAT_SSH" "stat -c %Y '$HEARTBEAT_FILE'" 2>&1)
  rc=$?
  out=$(printf '%s' "$out" | tr -d '\r' | tail -n1)
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -qE '^[0-9]+$'; then
    record "peer-monitor" FAIL "cannot read the monitor heartbeat on $HEARTBEAT_SSH (rc=$rc) -- $(printf '%s' "$out" | cut -c1-140)"
    return
  fi
  now=$(date +%s)
  age=$(( (now - out) / 60 ))
  if [ "$age" -ge "$HEARTBEAT_MAX_MINUTES" ]; then
    record "peer-monitor" FAIL "the monitor on $HEARTBEAT_SSH has not logged for ${age}m (>${HEARTBEAT_MAX_MINUTES}m) -- its timer, or the host, has stopped"
  else
    record "peer-monitor" OK "peer monitor logged ${age}m ago"
  fi
}

# =============================================================  WATCHDOG  ==
#
# DCMTK's --acse-timeout, --dimse-timeout and --socket-timeout were all in
# force on 2026-09-02 and none of them released an association that had been
# idle for 23 hours. So the receiver can reach a state where it holds the one
# association slot and serves nobody, and no DCMTK setting recovers it.
#
# This restarts it, but only on the exact signature of that failure, because
# restarting a receiver mid-transfer would destroy a study:
#
#   * the process is alive and the port is bound        (not a crash)
#   * connections are queued unaccepted                 (peers are waiting)
#   * AND EITHER nothing is being served at all
#     OR the peer being served has held the slot past BUSY_MAX_MINUTES
#
# A legitimate long study fails that last test -- it has an owned association
# younger than the threshold -- so a busy receiver is never restarted.
#
wedge_signature() {
  local proc_ok=0 listen_ok=0 i
  for i in "${!R_NAME[@]}"; do
    [ "${R_NAME[$i]}" = "scp-process"  ] && [ "${R_STATUS[$i]}" = "OK" ] && proc_ok=1
    [ "${R_NAME[$i]}" = "scp-listener" ] && [ "${R_STATUS[$i]}" = "OK" ] && listen_ok=1
  done
  [ "$proc_ok" -eq 1 ] && [ "$listen_ok" -eq 1 ] || return 1

  local out q
  out=$(ss_sockets) || return 1
  q=$(printf '%s\n' "$out" | awk '$1=="LISTEN"{print $2+0; exit}')
  [ -n "$q" ] && [ "$q" -ge "$ACCEPT_QUEUE_WARN" ] || return 1

  if [ "$BUSY" -eq 1 ]; then
    [ "$BUSY_MINUTES" -ge "$BUSY_MAX_MINUTES" ] || return 1
    WEDGE_WHY="association with $BUSY_PEER held ${BUSY_MINUTES}m (>${BUSY_MAX_MINUTES}m) while $q connection(s) wait"
  else
    WEDGE_WHY="$q connection(s) queued and nothing being served"
  fi
  return 0
}

RESTART_NOTE=""
maybe_restart() {
  [ "$AUTO_RESTART_ENABLED" -eq 1 ] || return 0
  local cfile="$STATE_DIR/wedge-count" n now last day dcount
  now=$(date +%s)

  if ! wedge_signature; then
    rm -f "$cfile"
    return 0
  fi

  n=$(cat "$cfile" 2>/dev/null || echo 0)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  printf '%s\n' "$n" >"$cfile"
  if [ "$n" -lt "$RESTART_CONFIRMATIONS" ]; then
    log INFO "wedge signature seen $n/$RESTART_CONFIRMATIONS ($WEDGE_WHY)"
    return 0
  fi

  last=$(cat "$STATE_DIR/last-restart" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $(( (now - last) / 60 )) -lt "$RESTART_MIN_INTERVAL_MINUTES" ]; then
    log WARN "wedge confirmed but last restart was $(( (now - last) / 60 ))m ago; holding off"
    return 0
  fi

  day=$(date +%Y%m%d)
  dcount=$(cat "$STATE_DIR/restarts-$day" 2>/dev/null || echo 0)
  case "$dcount" in ''|*[!0-9]*) dcount=0 ;; esac
  if [ "$dcount" -ge "$RESTART_MAX_PER_DAY" ]; then
    log WARN "wedge confirmed but already restarted $dcount time(s) today (cap $RESTART_MAX_PER_DAY); not restarting"
    RESTART_NOTE="Receiver is wedged and the daily restart cap ($RESTART_MAX_PER_DAY) is reached -- needs a human."
    return 0
  fi

  log WARN "WEDGE CONFIRMED -- $WEDGE_WHY; running: $RESTART_COMMAND"
  if $RESTART_COMMAND >/dev/null 2>&1; then
    printf '%s\n' "$now" >"$STATE_DIR/last-restart"
    printf '%s\n' "$((dcount + 1))" >"$STATE_DIR/restarts-$day"
    rm -f "$cfile" "$STATE_DIR/busy-since"
    find "$STATE_DIR" -maxdepth 1 -name 'restarts-*' ! -name "restarts-$day" -delete 2>/dev/null
    RESTART_NOTE="Receiver was wedged ($WEDGE_WHY) and has been restarted automatically. Restart $((dcount + 1)) of $RESTART_MAX_PER_DAY today."
    log INFO "restart command completed"
  else
    RESTART_NOTE="Receiver is wedged ($WEDGE_WHY) and the restart command FAILED: $RESTART_COMMAND"
    log WARN "restart command failed: $RESTART_COMMAND"
  fi
}

# ==============================================================  ALERTING  ==

# Builds the JSON body for each supported webhook flavour. Kept in python so
# the message text never has to survive shell quoting.
build_payload() {                # build_payload <style> <title> <body> <severity>
  python3 - "$@" <<'PY'
import json, sys
style, title, body, severity = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
colors = {"bad": "attention", "good": "good", "info": "default"}
theme  = {"bad": "D93025", "good": "2E7D32", "info": "0078D4"}

if style == "teams":
    # Adaptive Card -- required by Power Automate "Workflows" webhooks, and
    # also accepted by the older Office 365 connector URLs.
    payload = {
        "type": "message",
        "attachments": [{
            "contentType": "application/vnd.microsoft.card.adaptive",
            "content": {
                "type": "AdaptiveCard",
                "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
                "version": "1.4",
                "body": [
                    {"type": "TextBlock", "text": title, "weight": "Bolder",
                     "size": "Medium", "wrap": True,
                     "color": colors.get(severity, "default")},
                    {"type": "TextBlock", "text": body, "wrap": True},
                ],
            },
        }],
    }
elif style == "teams_legacy":
    # MessageCard -- only for legacy outlook.office.com connector URLs.
    payload = {
        "@type": "MessageCard",
        "@context": "http://schema.org/extensions",
        "summary": title,
        "themeColor": theme.get(severity, "0078D4"),
        "title": title,
        "text": body.replace("\n", "\n\n"),
    }
elif style == "raw":
    payload = {"title": title, "message": body, "severity": severity}
else:  # slack / mattermost / discord-slack-compat
    payload = {"text": "*%s*\n%s" % (title, body)}

print(json.dumps(payload))
PY
}

# The webhook URL is a secret, so it lives in the environment rather than in
# the config file. The systemd unit points WEBHOOK_ENV_FILE at DICOMpress's
# .env and WEBHOOK_URL_ENV at TEAMS_WEBHOOK_ERROR. Cron inherits almost nothing, so a
# cron install needs the mode-0600 WEBHOOK_ENV_FILE instead. The URL itself
# is never logged.
#
WEBHOOK_URL_SOURCE="unset"
resolve_webhook_url() {
  local name="$WEBHOOK_URL_ENV" v perms

  v="${!name-}"
  if [ -n "$v" ]; then
    WEBHOOK_URL="$v"; WEBHOOK_URL_SOURCE="environment \$$name"; return 0
  fi

  if [ -n "$WEBHOOK_ENV_FILE" ] && [ -r "$WEBHOOK_ENV_FILE" ]; then
    perms=$(stat -c %a "$WEBHOOK_ENV_FILE" 2>/dev/null || echo "")
    v=$(read_env_file_var "$WEBHOOK_ENV_FILE" "$name")
    if [ -n "$v" ]; then
      WEBHOOK_URL="$v"; WEBHOOK_URL_SOURCE="$WEBHOOK_ENV_FILE (\$$name)"
      if [ -n "$perms" ] && [ $(( 8#$perms & 077 )) -ne 0 ]; then
        log WARN "$WEBHOOK_ENV_FILE is mode $perms and holds a webhook secret; chmod 600 it"
      fi
      return 0
    fi
    log WARN "$WEBHOOK_ENV_FILE exists but does not set $name"
  fi

  if [ -n "$WEBHOOK_URL" ]; then
    WEBHOOK_URL_SOURCE="$CONFIG_FILE (WEBHOOK_URL)"; return 0
  fi

  WEBHOOK_URL=""
  WEBHOOK_URL_SOURCE="unset"
  log WARN "no webhook URL: set $name in the environment or in $WEBHOOK_ENV_FILE"
  return 1
}

webhook_send() {                 # webhook_send <title> <body> <severity>
  local title="$1" body="$2" severity="${3:-info}"
  if [ -z "$WEBHOOK_URL" ]; then
    log WARN "no webhook URL resolved (\$$WEBHOOK_URL_ENV); alert not sent: $title"
    return 1
  fi
  have curl || { log WARN "curl not installed; alert not sent"; return 1; }
  # The URL can come from radmin's .env and this runs as root: never let it
  # be read as a curl option (-K<file> would load a config of radmin's).
  case "$WEBHOOK_URL" in
    http://*|https://*) ;;
    *) log WARN "webhook URL is not http(s); alert not sent: $title"; return 1 ;;
  esac

  local rc json resp
  if [ "$WEBHOOK_STYLE" = "ntfy" ]; then
    local prio="default"
    [ "$severity" = "bad" ] && prio="high"
    resp=$(curl -sS -m "$WEBHOOK_TIMEOUT" -w '\n%{http_code}' \
             -H "Title: $title" -H "Priority: $prio" -H "Tags: hospital" \
             -d "$body" "$WEBHOOK_URL" 2>&1)
    rc=$?
  else
    if ! json=$(build_payload "$WEBHOOK_STYLE" "$title" "$body" "$severity" 2>/dev/null); then
      log WARN "could not build webhook payload (python3 missing?)"
      return 1
    fi
    resp=$(curl -sS -m "$WEBHOOK_TIMEOUT" -w '\n%{http_code}' \
             -H 'Content-Type: application/json' \
             --data-binary "$json" "$WEBHOOK_URL" 2>&1)
    rc=$?
  fi

  local code; code=$(printf '%s' "$resp" | tail -n1)
  if [ "$rc" -eq 0 ] && [ "${code:-0}" -ge 200 ] && [ "${code:-0}" -lt 300 ]; then
    log INFO "webhook sent (HTTP $code): $title"
    return 0
  fi
  log WARN "webhook POST failed (curl rc=$rc, HTTP ${code:-?}): $(printf '%s' "$resp" | tr '\n' ' ' | cut -c1-200)"
  return 1
}

# A flapping check would post once per run -- 288 times a day -- and get the
# Power Automate flow throttled, which would take the alerting down at exactly
# the wrong moment. So posts are rate limited, but nothing is discarded:
# content that arrives inside the window is held and merged into the next
# message. A day's worth of posts is also capped, with one notice when the cap
# is hit so silence afterwards is explained rather than mysterious.
# An empty body only flushes what is held, so a held alert goes out once the
# interval passes even if no new event arrives.
dispatch_alert() {               # dispatch_alert <title> <body> <severity>
  local title="$1" body="$2" sev="$3"
  local pb="$STATE_DIR/pending-body" pt="$STATE_DIR/pending-title"
  local ps="$STATE_DIR/pending-sev" pn="$STATE_DIR/pending-n"
  local lastf="$STATE_DIR/webhook-last" day cntf now last cnt n held

  now=$(date +%s); day=$(date +%Y%m%d); cntf="$STATE_DIR/webhook-count-$day"

  n=$(cat "$pn" 2>/dev/null || echo 0)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if [ -n "$body" ]; then
    printf '%s\n' "$body" >>"$pb"
    [ -s "$pt" ] || printf '%s\n' "$title" >"$pt"
    n=$((n + 1)); printf '%s\n' "$n" >"$pn"
  fi
  [ -s "$pb" ] || return 0
  held=$(cat "$ps" 2>/dev/null || echo info)
  case "$sev:$held" in
    bad:*)      held=bad ;;
    good:info)  held=good ;;
  esac
  printf '%s\n' "$held" >"$ps"

  last=$(cat "$lastf" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $(( (now - last) / 60 )) -lt "$WEBHOOK_MIN_INTERVAL_MINUTES" ]; then
    log INFO "alert held (last post $(( (now - last) / 60 ))m ago, min ${WEBHOOK_MIN_INTERVAL_MINUTES}m); $n event(s) queued"
    return 0
  fi

  cnt=$(cat "$cntf" 2>/dev/null || echo 0)
  case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
  if [ "$cnt" -ge "$WEBHOOK_MAX_PER_DAY" ]; then
    if [ ! -e "$STATE_DIR/capped-$day" ]; then
      : >"$STATE_DIR/capped-$day"
      webhook_send "ALERTS PAUSED on $HOSTNAME_S" \
        "Reached $WEBHOOK_MAX_PER_DAY messages today, so further alerts are being suppressed to avoid throttling the flow. Checks are still running and still logged — see ${LOG_FILE}. Something is flapping; it needs a look." "bad"
      printf '%s\n' "$((cnt + 1))" >"$cntf"
    else
      log WARN "daily webhook cap ($WEBHOOK_MAX_PER_DAY) reached; $n event(s) queued, not posting"
    fi
    return 0
  fi

  local out_title out_body
  out_title=$(head -1 "$pt")
  [ "$n" -gt 1 ] && out_title="$n events on $HOSTNAME_S"
  # Teams rejects posts over ~28 KB; a failed post keeps the backlog, so an
  # uncapped body would fail forever once it grew past that.
  if [ "$(wc -c <"$pb")" -gt 16000 ]; then
    out_body="_Older held alerts trimmed; full detail in ${LOG_FILE}._"$'\n\n'"$(tail -c 16000 "$pb" | tail -n +2)"
  else
    out_body=$(cat "$pb")
  fi
  [ "$n" -gt 1 ] && out_body="_Merged $n alerts held over the last ${WEBHOOK_MIN_INTERVAL_MINUTES} minutes._"$'\n\n'"$out_body"

  if webhook_send "$out_title" "$out_body" "$held"; then
    printf '%s\n' "$now" >"$lastf"
    printf '%s\n' "$((cnt + 1))" >"$cntf"
    rm -f "$pb" "$pt" "$ps" "$pn"
    find "$STATE_DIR" -maxdepth 1 \( -name 'webhook-count-*' -o -name 'capped-*' \) \
         ! -name "*-$day" -delete 2>/dev/null
  fi
}

# ==============================================================    MAIN    ==

resolve_webhook_url || true

if [ "$MODE" = "status" ]; then
  printf 'dicom-monitor state on %s\n' "$HOSTNAME_S"
  printf '  config:  %s\n  log:     %s\n  state:   %s\n  webhook: %s, url from %s\n\n' \
    "$CONFIG_FILE" "$LOG_FILE" "$STATE_DIR" "$WEBHOOK_STYLE" "$WEBHOOK_URL_SOURCE"
  shopt -s nullglob
  for f in "$STATE_DIR"/state.*; do
    read -r st ts _ <"$f"
    printf '  %-28s %-4s  since %s\n' "$(basename "$f" | sed 's/^state\.//')" "$st" \
      "$(date -d "@${ts:-0}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo unknown)"
  done
  shopt -u nullglob
  exit 0
fi

if [ "$MODE" = "test-alert" ]; then
  webhook_send "dicom-monitor test [$HOSTNAME_S]" \
    "Test alert from \`$HOSTNAME_S\`. If you can read this, alerting works.
Style: \`$WEBHOOK_STYLE\`" "info"
  exit $?
fi

log INFO "=== run start (config=$CONFIG_FILE, webhook=$WEBHOOK_STYLE via $WEBHOOK_URL_SOURCE) ==="

# --- SCP itself
if [ "$CHECK_LOCAL_SOCKETS" -eq 1 ]; then
  check_process
  check_listener
  check_accept_queue
  check_close_wait
  evaluate_busy
else
  # Remote watcher: no visibility of the receiver's process or sockets, so
  # busy and wedged are indistinguishable from a single probe. That is what
  # FAIL_CONFIRMATIONS is for -- require the failure to persist.
  BUSY=0
fi
for a in "${SCP_ADDRS[@]}"; do check_echo "$a"; done

# --- local scanners
for entry in "${PING_HOSTS[@]}"; do
  check_ping "${entry%%:*}" "${entry##*:}"
done

# --- keep-alive gateway (this ping also keeps an idle NIC awake)
# Either an explicit address, or the default gateway of the interface that
# owns GATEWAY_SRC (one of this host's addresses). Neither set: no check.
GW="$GATEWAY"
if [ -z "$GW" ] && [ -n "$GATEWAY_SRC" ]; then
  GW=$(detect_gateway "$GATEWAY_SRC")
  [ -n "$GW" ] && log INFO "auto-detected gateway for $GATEWAY_SRC: $GW"
fi
if [ -n "$GW" ]; then
  check_ping "$GW" "$GATEWAY_LABEL"
elif [ -n "$GATEWAY_SRC" ]; then
  record "ping-$GATEWAY_LABEL" WARN "could not detect the gateway for $GATEWAY_SRC; set DICOM_MONITOR_GATEWAY"
fi

# --- remote scanner behind an ICMP-blocking firewall (needs local sockets)
[ "$CHECK_LOCAL_SOCKETS" -eq 1 ] && check_remote_scu

# --- dead-man's switch on the monitor running on the SCP host
check_heartbeat

# --- act on a confirmed wedge, before deciding what to say about it
[ "$CHECK_LOCAL_SOCKETS" -eq 1 ] && maybe_restart

# ---------------------------------------------------- state-change alerting --
now=$(date +%s)
repeat_secs=$(( REPEAT_ALERT_MINUTES * 60 ))
NEW_FAILS=(); RECOVERED=(); STILL_FAIL=()
overall=0

for i in "${!R_NAME[@]}"; do
  name="${R_NAME[$i]}"; status="${R_STATUS[$i]}"; detail="${R_DETAIL[$i]}"
  [ "$status" = "FAIL" ] && overall=1
  # WARN is logged but never paged on.
  [ "$status" = "WARN" ] && continue

  sfile="$STATE_DIR/state.$(slug "$name")"
  prev=""; since=0; last_notify=0; fails=0
  if [ -f "$sfile" ]; then read -r prev since last_notify fails _ <"$sfile" || true; fi
  : "${since:=$now}"; : "${last_notify:=0}"; : "${fails:=0}"
  case "$fails" in ''|*[!0-9]*) fails=0 ;; esac

  # A failure must be seen FAIL_CONFIRMATIONS times running before it counts.
  # Until then the check holds its previous state rather than flapping. This
  # is what makes a remote prober usable: it cannot see that the receiver is
  # merely busy, so it waits to see whether the condition persists.
  if [ "$status" = "FAIL" ]; then
    fails=$(( fails + 1 ))
    if [ "$fails" -lt "$FAIL_CONFIRMATIONS" ]; then
      log INFO "check=$name unconfirmed failure $fails/$FAIL_CONFIRMATIONS, holding at ${prev:-OK}"
      status="${prev:-OK}"
    fi
  else
    fails=0
  fi

  if [ "$status" != "$prev" ]; then
    since=$now; last_notify=$now
    if [ "$status" = "FAIL" ]; then
      NEW_FAILS+=("$name -- $detail")
    elif [ -n "$prev" ]; then
      RECOVERED+=("$name -- $detail")
    fi
  elif [ "$status" = "FAIL" ] && [ "$repeat_secs" -gt 0 ] &&
       [ $(( now - last_notify )) -ge "$repeat_secs" ]; then
    last_notify=$now
    STILL_FAIL+=("$name -- down since $(date -d "@$since" '+%b %d %H:%M' 2>/dev/null || echo "$since") -- $detail")
  fi
  printf '%s %s %s %s\n' "$status" "$since" "$last_notify" "$fails" >"$sfile"
done

if [ "$ALERTS_ENABLED" -eq 1 ] &&
   { [ "${#NEW_FAILS[@]}" -gt 0 ] || [ "${#RECOVERED[@]}" -gt 0 ] || [ "${#STILL_FAIL[@]}" -gt 0 ] || [ -n "$RESTART_NOTE" ]; }; then
  title="DICOM monitor [$HOSTNAME_S]"
  severity="info"
  body=""
  if [ "${#NEW_FAILS[@]}" -gt 0 ]; then
    title="DOWN: ${#NEW_FAILS[@]} check(s) failing on $HOSTNAME_S"
    severity="bad"
    body+="**Failed**"$'\n'
    for m in "${NEW_FAILS[@]}"; do body+="- $m"$'\n'; done
  fi
  if [ "${#STILL_FAIL[@]}" -gt 0 ]; then
    if [ -z "$body" ]; then
      title="STILL DOWN: ${#STILL_FAIL[@]} check(s) on $HOSTNAME_S"; severity="bad"
    fi
    body+="**Still failing**"$'\n'
    for m in "${STILL_FAIL[@]}"; do body+="- $m"$'\n'; done
  fi
  if [ "${#RECOVERED[@]}" -gt 0 ]; then
    if [ -z "$body" ]; then
      title="RECOVERED: ${#RECOVERED[@]} check(s) on $HOSTNAME_S"; severity="good"
    fi
    body+="**Recovered**"$'\n'
    for m in "${RECOVERED[@]}"; do body+="- $m"$'\n'; done
  fi
  if [ -n "$RESTART_NOTE" ]; then
    [ -z "$body" ] && { title="WEDGE: receiver restarted on $HOSTNAME_S"; severity="bad"; }
    body+=$'\n'"**Action taken**"$'\n'"- $RESTART_NOTE"$'\n'
  fi
  body+=$'\n'"_$(date '+%Y-%m-%d %H:%M %Z') · log: ${LOG_FILE}_"
  dispatch_alert "$title" "$body" "$severity"
elif [ "$ALERTS_ENABLED" -eq 1 ]; then
  dispatch_alert "" "" info      # flush anything held by the rate limit
fi

log INFO "=== run end (overall=$([ $overall -eq 0 ] && echo OK || echo FAIL)) ==="
trim_log
exit "$overall"
