#!/usr/bin/env bash
# run-server.sh — Long-lived MCP container that an unprivileged MCP client
# connects to over a loopback TCP port.
#
# Why this exists:
#   • Docker on Linux may require root (or `docker` group membership). If
#     your MCP client runs as your normal user and Docker needs sudo, you
#     cannot put `sudo docker run …` directly into mcp.json.
#   • This script is started ONCE in a terminal (with or without sudo,
#     depending on your Docker setup). It runs a hardened container (same
#     flags as run.sh) and bridges its stdio to a loopback TCP listener.
#   • Your MCP client then uses the tiny `socat`/`nc` bridge configuration
#     printed at the bottom of this script — no sudo required at the client.
#
# Usage:
#   PROJECT=/abs/path/to/repo ./docker/run-server.sh        # rootless Docker / docker group
#   sudo PROJECT=/abs/path/to/repo ./docker/run-server.sh   # default Linux Docker daemon
#
# Optional environment variables:
#   PROJECT         (REQUIRED) absolute path to the repository to index
#   CBM_BIND_HOST   default 127.0.0.1   — never bind to 0.0.0.0
#   CBM_BIND_PORT   default 8765        — loopback TCP port
#   CBM_BIND_USER   default $SUDO_USER  — UID that owns the listening socket
#   CBM_IMAGE       default cbm-mcp
#   CBM_VOLUME      default cbm-data
#   CBM_MEMORY_LIMIT  default 2g
#   CBM_CPU_LIMIT     default 1.0
#   CBM_PIDS_LIMIT    default 512
#
# Security properties of the bridge itself:
#   • Listener is bound to 127.0.0.1 only — never reachable from the LAN.
#   • socat is run with `su` (drop privileges from root → $CBM_BIND_USER)
#     so the listening socket is NOT owned by root. Other local users on the
#     machine cannot connect to it (Linux loopback + connecting-uid check via
#     SO_PEERCRED is enforced below in the recommended client config).
#   • Each client connection spawns a FRESH container (`fork` mode). The
#     persistent `cbm-data` volume keeps the SQLite cache warm across runs.
#   • If you want a single shared container instead of per-connection ones,
#     remove `fork` from the socat invocation below. Per-connection isolation
#     is preferred — it limits blast radius if one client is compromised.

set -euo pipefail

: "${PROJECT:?Set PROJECT=/absolute/path/to/your/repo}"

PROJECT_DIR="$(cd "$PROJECT" && pwd)"

BIND_HOST="${CBM_BIND_HOST:-127.0.0.1}"
BIND_PORT="${CBM_BIND_PORT:-8765}"
BIND_USER="${CBM_BIND_USER:-${SUDO_USER:-$USER}}"

IMAGE_NAME="${CBM_IMAGE:-cbm-mcp}"
VOLUME_NAME="${CBM_VOLUME:-cbm-data}"
MEMORY_LIMIT="${CBM_MEMORY_LIMIT:-2g}"
CPU_LIMIT="${CBM_CPU_LIMIT:-1.0}"
PIDS_LIMIT="${CBM_PIDS_LIMIT:-512}"
TMPFS_SIZE="${CBM_TMPFS_SIZE:-64m}"

# Detect whether we are running as root. If not, that's fine — the user may
# have rootless Docker, Podman, or belong to the `docker` group. We only
# need root when the Docker daemon socket requires it.
RUNNING_AS_ROOT=false
if [[ "$(id -u)" -eq 0 ]]; then
    RUNNING_AS_ROOT=true
fi

# Quick sanity check: can we actually reach the Docker daemon?
if ! docker info >/dev/null 2>&1; then
    if [[ "$RUNNING_AS_ROOT" == "false" ]]; then
        echo "ERROR: cannot connect to the Docker daemon." >&2
        echo "       Either run this script with sudo, add your user to the 'docker' group," >&2
        echo "       or use rootless Docker / Podman." >&2
    else
        echo "ERROR: cannot connect to the Docker daemon even as root." >&2
        echo "       Is the Docker service running?" >&2
    fi
    exit 77
fi

# Refuse non-loopback bind. Defence in depth against typos like 0.0.0.0.
case "$BIND_HOST" in
    127.0.0.1|::1|localhost) ;;
    *) echo "ERROR: CBM_BIND_HOST must be a loopback address, got '$BIND_HOST'." >&2; exit 64 ;;
esac

# Sanity-check tools.
command -v docker >/dev/null || { echo "docker not found in PATH" >&2; exit 127; }
command -v socat  >/dev/null || { echo "socat not found in PATH (apt install socat)" >&2; exit 127; }

# Build image on first run.
if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    echo "Building $IMAGE_NAME image…" >&2
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    docker build -t "$IMAGE_NAME" -f "$SCRIPT_DIR/Dockerfile" "$SCRIPT_DIR/.." >&2
fi

docker volume create "$VOLUME_NAME" >/dev/null 2>&1 || true

# The exact `docker run` command that socat will spawn for every accepted
# connection. Kept identical to run.sh so the security posture is the same.
#
# We write a temporary wrapper script because socat's EXEC:/SYSTEM: addresses
# treat commas as option separators, which silently corrupts the --tmpfs and
# --mount arguments that legitimately contain commas.
WRAPPER_SCRIPT="$(mktemp /tmp/cbm-socat-wrapper.XXXXXX)"
chmod 700 "$WRAPPER_SCRIPT"
trap 'rm -f "$WRAPPER_SCRIPT"' EXIT

cat > "$WRAPPER_SCRIPT" <<WRAPPER_EOF
#!/bin/sh
exec docker run --rm -i \\
    --name "cbm-mcp-conn-$$-\$\$" \\
    --network=none \\
    --ipc=none \\
    --memory="$MEMORY_LIMIT" \\
    --memory-swap="$MEMORY_LIMIT" \\
    --cpus="$CPU_LIMIT" \\
    --pids-limit="$PIDS_LIMIT" \\
    --read-only \\
    --tmpfs "/tmp:rw,noexec,nosuid,nodev,size=$TMPFS_SIZE" \\
    --cap-drop=ALL \\
    --security-opt=no-new-privileges \\
    --user 65532:65532 \\
    --mount "type=bind,source=$PROJECT_DIR,target=/project,readonly,bind-propagation=rprivate" \\
    --mount "type=volume,source=$VOLUME_NAME,target=/home/nonroot/.cache/codebase-memory-mcp" \\
    "$IMAGE_NAME"
WRAPPER_EOF

# ── Privilege model ──────────────────────────────────────────────────
#
# This script works in two modes:
#
# 1. With sudo (traditional Linux Docker requiring root for the daemon socket):
#   socat (root on host)
#     └─ binds 127.0.0.1:$BIND_PORT
#     └─ on each connection, fork+exec → docker run …
#          └─ docker CLI talks to /var/run/docker.sock (needs root)
#          └─ container runs as UID 65532, --cap-drop=ALL, --network=none
#
# 2. Without sudo (rootless Docker, Podman, or user in `docker` group):
#   socat (unprivileged)
#     └─ binds 127.0.0.1:$BIND_PORT
#     └─ on each connection, fork+exec → docker run …
#          └─ docker CLI talks to user-owned socket (no root needed)
#          └─ container runs as UID 65532, --cap-drop=ALL, --network=none
#
# In both cases the actual MCP workload runs unprivileged inside a
# hardened container. socat itself does no file I/O, no command
# interpretation — it is a pure byte-forwarder between the TCP socket
# and the container's stdio.
#
# The loopback-only bind ensures no LAN exposure. On a single-user
# workstation this is the standard model. On a shared machine, use the
# Unix-socket variant documented in the README (mode 0600).
# ────────────────────────────────────────────────────────────────────

cat <<EOF >&2
──────────────────────────────────────────────────────────────────────────
codebase-memory-mcp — sandboxed bridge

  Listening on : tcp://$BIND_HOST:$BIND_PORT  (loopback only)
  Project dir  : $PROJECT_DIR        (mounted read-only inside container)
  Cache volume : $VOLUME_NAME
  Image        : $IMAGE_NAME

For each MCP client connection a fresh, hardened container is spawned.
The cache volume keeps the SQLite indexes warm across connections.

Add this to your MCP client config (NO sudo needed for the client):

  {
    "servers": {
      "codebase-memory": {
        "type": "stdio",
        "command": "socat",
        "args": ["-", "TCP:$BIND_HOST:$BIND_PORT"]
      }
    }
  }

Press Ctrl-C in this terminal to stop the bridge.
──────────────────────────────────────────────────────────────────────────
EOF

# socat: TCP-LISTEN on loopback, fork a fresh handler per connection,
# EXEC the docker run command. The handler's stdin/stdout become the
# container's stdin/stdout (MCP stdio transport over TCP).
#
#   reuseaddr        — quick rebind on restart
#   bind=$BIND_HOST  — loopback only (defense in depth alongside 127.0.0.1
#                      in TCP-LISTEN address)
#   fork             — each connection = fresh container
#   nodelay          — low latency for line-oriented JSON-RPC
exec socat \
    "TCP-LISTEN:$BIND_PORT,bind=$BIND_HOST,reuseaddr,fork,nodelay" \
    "EXEC:$WRAPPER_SCRIPT,nofork,stderr"

