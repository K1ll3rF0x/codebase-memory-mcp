#!/usr/bin/env bash
# run.sh — Launch codebase-memory-mcp in a hardened Docker sandbox.
#
# Usage:
#   ./docker/run.sh /path/to/your/project [extra cbm args...]
#
# This script is intended to be invoked by an MCP client (stdio transport).
# For a manually-started, long-lived container that an MCP client connects
# to over a local socket, see ./docker/run-server.sh instead.
#
# Hardening applied (mapped to Phase 11 threat-model findings):
#
#   --network=none                → C2, H7, H8, M6 (no HTTP/DNS, no MITM)
#   --read-only                   → defense in depth (immutable rootfs)
#   --tmpfs /tmp:size=64m,...     → bounded scratch space, noexec, nosuid, nodev
#   --memory / --memory-swap      → C3 (decompression bomb capped → OOM-kill)
#   --cpus                        → M2 (ReDoS limited to 1 core)
#   --pids-limit                  → fork-bomb protection
#   --cap-drop=ALL                → strip every Linux capability
#   --security-opt=no-new-privileges → blocks setuid/file-cap escalation
#   --user 65532:65532            → run as distroless `nonroot`, never root
#   --ipc=none / --uts=…          → no shared IPC namespace, fresh UTS ns
#   /project mounted ro,nosuid,…  → H1/H2 (cannot write the project; no setuid)
#   distroless image (no shell)   → C1, H3, H4 (popen returns NULL → no RCE)
#
# Residual risks intentionally accepted:
#   • A jailbroken agent can still call index_repository on container-internal
#     paths (e.g. /usr/local/bin). The image is distroless and contains no
#     secrets, so the exfiltration value is near zero.
#   • The cbm-data named volume is writable and persists across runs. To
#     index an untrusted repo without contaminating cached state for trusted
#     repos, use a dedicated volume:  CBM_VOLUME=cbm-data-untrusted ./run.sh …

set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 /path/to/your/project [extra cbm args...]" >&2
    exit 64
fi

PROJECT_DIR="$1"; shift
PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"  # resolve to absolute path

IMAGE_NAME="${CBM_IMAGE:-cbm-mcp}"
VOLUME_NAME="${CBM_VOLUME:-cbm-data}"
MEMORY_LIMIT="${CBM_MEMORY_LIMIT:-2g}"
CPU_LIMIT="${CBM_CPU_LIMIT:-1.0}"
PIDS_LIMIT="${CBM_PIDS_LIMIT:-512}"
TMPFS_SIZE="${CBM_TMPFS_SIZE:-64m}"

# Build image on first run (idempotent).
if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    echo "Building $IMAGE_NAME image…" >&2
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    docker build -t "$IMAGE_NAME" -f "$SCRIPT_DIR/Dockerfile" "$SCRIPT_DIR/.." >&2
fi

# Named volume for SQLite databases (persists between runs).
docker volume create "$VOLUME_NAME" >/dev/null 2>&1 || true

# A unique container name keeps `docker stop / docker logs` ergonomic and
# prevents collisions when an MCP client launches multiple concurrent runs.
CONTAINER_NAME="cbm-mcp-$$-$RANDOM"

exec docker run --rm -i \
    --name "$CONTAINER_NAME" \
    --network=none \
    --ipc=none \
    --memory="$MEMORY_LIMIT" \
    --memory-swap="$MEMORY_LIMIT" \
    --cpus="$CPU_LIMIT" \
    --pids-limit="$PIDS_LIMIT" \
    --read-only \
    --tmpfs /tmp:rw,noexec,nosuid,nodev,size="$TMPFS_SIZE" \
    --cap-drop=ALL \
    --security-opt=no-new-privileges \
    --user 65532:65532 \
    --mount type=bind,source="$PROJECT_DIR",target=/project,readonly,bind-propagation=rprivate \
    --mount type=volume,source="$VOLUME_NAME",target=/home/nonroot/.cache/codebase-memory-mcp \
    "$IMAGE_NAME" \
    "$@"
