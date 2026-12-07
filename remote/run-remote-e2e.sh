#!/usr/bin/env bash
# End-to-end remote verification (`nix run .#remote-e2e`):
# Launches a live desktop `logosd` remote node (TLS-TCP listener + exported
# `openmetrics_module`) and connects to it using `remote-client-smoke`
# (compiled with `-d:lcnDirectStaticOnly` / `InProcessRemote`), establishing and
# materializing a real `logos.remote.tls-tcp` route and verifying `get_info`.
#
# Expects nix/remote.nix to inject:
#   DESKTOP_REMOTE_NODE, REMOTE_TOOLS, LOGOSCTL_BIN, OPENMETRICS_PKG
set -euo pipefail

SANDBOX=0
KEY_HOLDER=0
PORT=0
KEEP_DIR=0

usage() {
  cat <<'EOF'
Usage: remote-e2e [OPTIONS]
  --sandbox       Run desktop openmetrics_module with placement: "sandbox" + permission-profile.v2
  --key-holder    Use logos_keyholder signing process on desktop logosd
  --port PORT     Desktop TLS-TCP port (default: 0 = ephemeral free port)
  --keep-dir      Keep temporary pairing/session directory on exit
  -h, --help      Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --sandbox) SANDBOX=1; shift ;;
    --key-holder) KEY_HOLDER=1; shift ;;
    --port) PORT=$2; shift 2 ;;
    --keep-dir) KEEP_DIR=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "remote-e2e: unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

# Use /tmp so session_dir always stays well below macOS 75-byte sun_path limit.
WORK=$(mktemp -d "/tmp/lcn-re2e-XXXXXX")
PAIR_DIR="$WORK/pair"
SESSION_DIR="$WORK/s"
READY_FILE="$WORK/ready"
DESKTOP_LOG="$WORK/desktop.log"
DESKTOP_PID=""

# shellcheck disable=SC2329
cleanup() {
  if [ -n "$DESKTOP_PID" ]; then
    kill -TERM "$DESKTOP_PID" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "$DESKTOP_PID" 2>/dev/null || break
      sleep 0.25
    done
    kill -KILL "$DESKTOP_PID" 2>/dev/null || true
    wait "$DESKTOP_PID" 2>/dev/null || true
  fi
  if [ "$KEEP_DIR" = 0 ]; then
    rm -rf "$WORK"
  else
    echo "remote-e2e: kept working directory: $WORK"
  fi
}
trap cleanup EXIT

node_args=(
  --dir "$PAIR_DIR"
  --host 127.0.0.1
  --port "$PORT"
  --session-dir "$SESSION_DIR"
  --ready-file "$READY_FILE"
)
if [ "$SANDBOX" = 1 ]; then
  node_args+=(--sandbox)
fi
if [ "$KEY_HOLDER" = 1 ]; then
  node_args+=(--key-holder)
fi

echo "== remote-e2e: starting desktop logosd (sandbox=$SANDBOX, key-holder=$KEY_HOLDER)"
"$DESKTOP_REMOTE_NODE" "${node_args[@]}" >"$DESKTOP_LOG" 2>&1 &
DESKTOP_PID=$!

# Wait for READY file (up to 60 s).
deadline=$((SECONDS + 60))
while [ ! -f "$READY_FILE" ]; do
  if ! kill -0 "$DESKTOP_PID" 2>/dev/null; then
    echo "remote-e2e: ERROR: desktop-remote-node exited before READY:" >&2
    cat "$DESKTOP_LOG" >&2
    if [ -d "$SESSION_DIR/logs" ]; then
      echo "--- logosd.log ---" >&2
      cat "$SESSION_DIR/logs/logosd.log" >&2 || true
    fi
    exit 1
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "remote-e2e: ERROR: timed out waiting for desktop-remote-node READY:" >&2
    cat "$DESKTOP_LOG" >&2
    exit 1
  fi
  sleep 0.25
done

cat "$DESKTOP_LOG"

DESKTOP_ID=$(jq -r '.desktop_id' "$PAIR_DIR/pair.json")
ACTUAL_PORT=$(jq -r '.port' "$PAIR_DIR/pair.json")
MOBILE_CFG=$(jq -r '.mobile_app_config' "$PAIR_DIR/pair.json")

if [ "$SANDBOX" = 1 ]; then
  # Confirm desktop logosd actually realized openmetrics in sandbox placement.
  summary=$("$LOGOSCTL_BIN" --session-dir "$SESSION_DIR" --json module ls)
  echo "desktop module ls (sandbox check): $(printf '%s' "$summary" | jq -c '.result.modules[] | select(.instance == "openmetrics") | {instance, state, provider: .provider.provider}')"
  EXPECT_RUNNING="false"
else
  EXPECT_RUNNING="true"
fi

echo ""
echo "== remote-e2e: running in-process mobile smoke client (lcnDirectStaticOnly -> logos.remote.tls-tcp)"
"$REMOTE_TOOLS/bin/remote-client-smoke" \
  --config "$MOBILE_CFG" \
  --desktop-id "$DESKTOP_ID" \
  --host 127.0.0.1 \
  --port "$ACTUAL_PORT" \
  --openmetrics-cddl "$OPENMETRICS_PKG/openmetrics_module.cddl" \
  --expect-running "$EXPECT_RUNNING"

echo ""
echo "== remote-e2e: stopping desktop logosd cleanly"
kill -TERM "$DESKTOP_PID"
wait "$DESKTOP_PID" || true
DESKTOP_PID=""

echo "REMOTE_E2E_OK"
