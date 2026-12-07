#!/usr/bin/env bash
# Desktop remote-node companion launcher (`nix run .#desktop-remote-node`).
# Expects nix/remote.nix (or caller env) to provide:
#   REMOTE_TOOLS, LOGOSD_PKG, LOGOSCTL_BIN, OPENMETRICS_PKG
set -euo pipefail

PAIR_DIR="build/remote-pair"
HOST="127.0.0.1"
PORT="19443"
SANDBOX=0
KEY_HOLDER=0
SESSION_DIR=""
READY_FILE=""

usage() {
  cat <<'EOF'
Usage: desktop-remote-node [OPTIONS]
  --dir DIR            Pairing directory to create or reuse (default: build/remote-pair)
  --host IP            TLS-TCP listen host (default: 127.0.0.1)
  --port PORT          TLS-TCP listen port, or 0 for ephemeral free port (default: 19443)
  --sandbox            Run openmetrics_module with placement: "sandbox" + permission-profile.v2
  --key-holder         Use separate logos_keyholder signing process (remote.signing: "key-holder")
  --session-dir DIR    Short logosd session dir (must be <= 75 bytes on macOS, <= 79 on Linux)
  --ready-file PATH    Write "READY" to PATH once logosd is serving with remote.exports active
  -h, --help           Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) PAIR_DIR=$2; shift 2 ;;
    --host) HOST=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --sandbox) SANDBOX=1; shift ;;
    --key-holder) KEY_HOLDER=1; shift ;;
    --session-dir) SESSION_DIR=$2; shift 2 ;;
    --ready-file) READY_FILE=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "desktop-remote-node: unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

mkdir -p "$PAIR_DIR"
PAIR_DIR=$(cd "$PAIR_DIR" && pwd)

if [ "$PORT" = "0" ]; then
  PORT=$(python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
')
fi

# Keep logosd session dir short enough for sun_path (<= 75 B on macOS, <= 79 B on Linux).
if [ -z "$SESSION_DIR" ]; then
  if [ -f "$PAIR_DIR/pair.json" ]; then
    SESSION_DIR=$(jq -r '.session_dir // empty' "$PAIR_DIR/pair.json")
  fi
fi
if [ -z "$SESSION_DIR" ]; then
  pair_hash=$(printf '%s' "$PAIR_DIR" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.read().encode()).hexdigest()[:10])')
  SESSION_DIR="/tmp/lcn-rn-${pair_hash}"
fi

# Ensure executables are owned by root (0) or current user (logosd G272/G560 check).
LOGOSCTL="$LOGOSCTL_BIN"
LOGOSD_EXE="$LOGOSD_PKG/bin/logosd"
MODULE_HOST="$LOGOSD_PKG/libexec/logos-core/logos-module-host"
REMOTE_PROG="$LOGOSD_PKG/libexec/logos-core/logos_remote"
KEYHOLDER_PROG="$LOGOSD_PKG/libexec/logos-core/logos_keyholder"

OWN_WORK=""
owner=$(stat -L -c %u "$LOGOSCTL" 2>/dev/null || stat -L -f %u "$LOGOSCTL")
if [ "$owner" != "0" ] && [ "$owner" != "$(id -u)" ]; then
  OWN_WORK=$(mktemp -d "/tmp/lcn-bin-XXXXXX")
  cp -R "$LOGOSD_PKG" "$OWN_WORK/logosd"
  chmod -R u+w "$OWN_WORK/logosd"
  cp "$LOGOSCTL" "$OWN_WORK/logosd/bin/logosctl"
  LOGOSCTL="$OWN_WORK/logosd/bin/logosctl"
  LOGOSD_EXE="$OWN_WORK/logosd/bin/logosd"
  MODULE_HOST="$OWN_WORK/logosd/libexec/logos-core/logos-module-host"
  REMOTE_PROG="$OWN_WORK/logosd/libexec/logos-core/logos_remote"
  KEYHOLDER_PROG="$OWN_WORK/logosd/libexec/logos-core/logos_keyholder"
fi

ctl() {
  "$LOGOSCTL" --session-dir "$SESSION_DIR" --json --timeout 60000 "$@"
}

DAEMON_PID=""
STOPPED=0
# shellcheck disable=SC2329
cleanup() {
  if [ "$STOPPED" = 0 ]; then
    STOPPED=1
    if [ -d "$SESSION_DIR" ]; then
      ctl daemon stop --wait >/dev/null 2>&1 || true
    fi
    if [ -n "$DAEMON_PID" ]; then
      for _ in $(seq 1 40); do
        kill -0 "$DAEMON_PID" 2>/dev/null || break
        sleep 0.1
      done
    fi
  fi
  if [ -n "$OWN_WORK" ] && [ -d "$OWN_WORK" ]; then
    rm -rf "$OWN_WORK"
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 0' INT TERM

# 1. Generate pairing bundle + session if not yet initialized.
if [ ! -f "$PAIR_DIR/pair.json" ] || [ ! -d "$SESSION_DIR/state/store" ]; then
  rm -rf "$SESSION_DIR"
  gen_args=(
    --out "$PAIR_DIR"
    --host "$HOST"
    --port "$PORT"
    --openmetrics-pkg "$OPENMETRICS_PKG"
    --module-host "$MODULE_HOST"
    --remote-program "$REMOTE_PROG"
    --session-dir "$SESSION_DIR"
    --logosd-exe "$LOGOSD_EXE"
  )
  if [ "$SANDBOX" = 1 ]; then
    gen_args+=(--sandbox)
  fi
  if [ "$KEY_HOLDER" = 1 ]; then
    gen_args+=(--key-holder "$KEYHOLDER_PROG")
  fi
  "$REMOTE_TOOLS/bin/gen-remote-pair" "${gen_args[@]}"
else
  HOST=$(jq -r '.host' "$PAIR_DIR/pair.json")
  PORT=$(jq -r '.port' "$PAIR_DIR/pair.json")
  echo "desktop-remote-node: reusing existing pairing bundle in $PAIR_DIR ($HOST:$PORT)"
fi

# 2. First-boot probe: discover Runtime-assigned provider ID for `openmetrics` and wire remote.exports.
PROVIDER_ID=$(jq -r '.provider_id // empty' "$PAIR_DIR/pair.json")
if [ -z "$PROVIDER_ID" ]; then
  echo "desktop-remote-node: probing Runtime-assigned provider ID for openmetrics..."
  probe_start=$(ctl daemon start --wait-ready --log-level info 2>&1) || true
  if [ "$(printf '%s' "$probe_start" | jq -r '.status // empty' 2>/dev/null)" != "ok" ]; then
    echo "desktop-remote-node: ERROR: probe logosd start failed: $probe_start" >&2
    exit 1
  fi
  probe_pid=$(printf '%s' "$probe_start" | jq -r '.result.pid // empty')
  probe_wait=$(ctl module wait openmetrics_module --state ready 2>&1) || true
  if [ "$(printf '%s' "$probe_wait" | jq -r '.status // empty' 2>/dev/null)" != "ok" ]; then
    echo "desktop-remote-node: ERROR: probe openmetrics wait failed: $probe_wait" >&2
    exit 1
  fi
  PROVIDER_ID=$(ctl module ls | jq -r '.result.modules[] | select(.instance == "openmetrics") | .provider.provider // empty')
  if [ -z "$PROVIDER_ID" ]; then
    echo "desktop-remote-node: ERROR: could not determine provider ID for openmetrics" >&2
    exit 1
  fi
  ctl daemon stop --wait >/dev/null
  if [ -n "$probe_pid" ]; then
    for _ in $(seq 1 40); do
      kill -0 "$probe_pid" 2>/dev/null || break
      sleep 0.1
    done
  fi
  "$REMOTE_TOOLS/bin/gen-remote-pair" \
    --set-export "$PROVIDER_ID" \
    --out "$PAIR_DIR" \
    --session-dir "$SESSION_DIR" \
    --logosd-exe "$LOGOSD_EXE"
fi

# 3. Start desktop logosd with remote TLS-TCP listener + exported openmetrics provider.
start_json=$(ctl daemon start --wait-ready --log-level info 2>&1) || true
if [ "$(printf '%s' "$start_json" | jq -r '.status // empty' 2>/dev/null)" != "ok" ]; then
  echo "desktop-remote-node: ERROR: logosd failed to start: $start_json" >&2
  exit 1
fi
DAEMON_PID=$(printf '%s' "$start_json" | jq -r '.result.pid // empty')

wait_json=$(ctl module wait openmetrics_module --state ready 2>&1) || true
if [ "$(printf '%s' "$wait_json" | jq -r '.status // empty' 2>/dev/null)" != "ok" ]; then
  echo "desktop-remote-node: ERROR: openmetrics did not reach ready: $wait_json" >&2
  exit 1
fi

status_json=$(ctl status 2>&1) || true
if [ "$(printf '%s' "$status_json" | jq -r '.status // empty' 2>/dev/null)" != "ok" ]; then
  echo "desktop-remote-node: ERROR: logosctl status failed: $status_json" >&2
  exit 1
fi

DESKTOP_ID=$(jq -r '.desktop_id' "$PAIR_DIR/pair.json")
MOBILE_ID=$(jq -r '.mobile_id' "$PAIR_DIR/pair.json")
SANDBOX_FLAG=$(jq -r '.sandbox' "$PAIR_DIR/pair.json")
SIGNING_MODE=$(jq -r '.signing' "$PAIR_DIR/pair.json")

cat <<EOF
================================================================
Desktop Remote Node Ready (logos.remote.tls-tcp)
================================================================
  logosd PID         : ${DAEMON_PID}
  Desktop Runtime ID : ${DESKTOP_ID}
  Mobile Runtime ID  : ${MOBILE_ID}
  TLS-TCP Endpoint   : ${HOST}:${PORT}
  Exported Provider  : openmetrics (${PROVIDER_ID})
  Module Placement   : $([ "$SANDBOX_FLAG" = "true" ] && echo "sandbox (permission-profile.v2)" || echo "process")
  TLS Signing Mode   : ${SIGNING_MODE}
  Session Directory  : ${SESSION_DIR}

Pairing Bundle (${PAIR_DIR}):
  pair.json          : ${PAIR_DIR}/pair.json
  mobile-trust.cbor  : ${PAIR_DIR}/mobile-trust.cbor
  mobile key (0600)  : ${PAIR_DIR}/mobile/key.p8
  mobile cert        : ${PAIR_DIR}/mobile/cert.der
  mobile app-config  : ${PAIR_DIR}/mobile/remote-app-config.cbor
  desktop config     : ${PAIR_DIR}/desktop/daemon-config.cbor

Connecting from Mobile:
  Android (emulator / USB):
    adb reverse tcp:${PORT} tcp:${PORT}
    # Then connect the mobile runtime to 127.0.0.1:${PORT} (desktop_id=${DESKTOP_ID})

  iOS Simulator:
    # Shares host loopback directly — connect to 127.0.0.1:${PORT} (desktop_id=${DESKTOP_ID})

Press Ctrl-C to stop the desktop remote node cleanly.
================================================================
EOF

if [ -n "$READY_FILE" ]; then
  printf 'READY\n' > "${READY_FILE}.tmp"
  mv "${READY_FILE}.tmp" "$READY_FILE"
fi

# Wait until logosd exits or SIGINT/SIGTERM arrives.
while kill -0 "$DAEMON_PID" 2>/dev/null; do
  sleep 0.5
done
echo "desktop-remote-node: logosd (pid $DAEMON_PID) exited unexpectedly" >&2
exit 1
