# syntax=docker/dockerfile:1.7
# Dockerfile — Sandboxed codebase-memory-mcp server (hardened)
#
# Security design (defense in depth, layered against the threat model):
#   • Distroless runtime base (gcr.io/distroless/cc-debian12:nonroot)
#       → No /bin/sh, no /bin/bash, no busybox, no coreutils, no package manager.
#       → popen(3) and system(3) call /bin/sh — without it they return NULL,
#         which neutralizes shell-injection findings C1, H3, H4 even if a
#         malicious repo or jailbroken agent reaches the unvalidated popen sites.
#   • No git in the runtime image
#       → The shell-injection sinks in artifact.c / watcher.c invoke `git`
#         via popen. With git absent AND no shell, both prerequisites for the
#         RCE chain are gone. (Trade-off: git-history pipeline features are
#         disabled inside the container — acceptable for a sandboxed indexer.)
#   • Static, predictable cache directory pre-staged with the runtime UID
#       → Distroless has no shell, so we cannot mkdir/chown at runtime; we
#         prepare the directory tree in the builder and COPY --chown it.
#   • Runs as the distroless `nonroot` user (UID/GID 65532) — never root.
#   • No setuid binaries in the final image (distroless ships none).
#
# Build (from project root):
#   docker build -t cbm-mcp -f docker/Dockerfile .
#
# Run (recommended): use ./docker/run.sh — it adds the runtime hardening flags
# (cap-drop, pids-limit, read-only rootfs, network=none, memory/cpu limits…).

# ─────────────────────────────────────────────────────────────────────
# Builder stage — full toolchain on debian:trixie-slim (Debian 13).
# ABI-compatible with the distroless/cc-debian13 runtime base, so the
# resulting binary resolves glibc / libstdc++ / libz without surprises.
# ─────────────────────────────────────────────────────────────────────
FROM debian:trixie-slim AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
        gcc g++ make \
        zlib1g-dev \
        pkg-config \
        python3 \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY . /build/

# Build the MCP binary. Note: we deliberately do NOT install `git` in the
# builder either — the source tree is COPY'd in, not cloned, so git is not
# needed for the build itself.
RUN make -f Makefile.cbm cbm \
 && mkdir -p /out \
 && cp build/c/codebase-memory-mcp /out/codebase-memory-mcp

# Pre-stage the runtime filesystem layout that distroless cannot create at
# runtime (no shell → no mkdir/chown). We use `install -d` (coreutils) instead
# of mkdir because it sets owner (-o), group (-g), and mode (-m) atomically,
# and each directory needs different permissions. UID/GID 65532 is the
# `nonroot` user baked into the distroless `:nonroot` tag.
RUN install -d -m 0755 -o 65532 -g 65532 /rootfs/home/nonroot \
 && install -d -m 0700 -o 65532 -g 65532 /rootfs/home/nonroot/.cache \
 && install -d -m 0700 -o 65532 -g 65532 /rootfs/home/nonroot/.cache/codebase-memory-mcp \
 && install -d -m 0555 -o 65532 -g 65532 /rootfs/project

# ─────────────────────────────────────────────────────────────────────
# Runtime stage — distroless Debian 13, non-root, no shell, no
# package manager.
# ─────────────────────────────────────────────────────────────────────
FROM gcr.io/distroless/cc-debian13:nonroot

# Pre-staged writable home + cache, and the read-only project mount point.
COPY --from=builder --chown=65532:65532 /rootfs/home/nonroot /home/nonroot
COPY --from=builder --chown=65532:65532 /rootfs/project /project

# The MCP binary itself is owned by root and world-executable (default).
# This is fine: the process runs as UID 65532 and cannot modify the binary.
COPY --from=builder /out/codebase-memory-mcp /usr/local/bin/codebase-memory-mcp

# Distroless `:nonroot` already sets USER nonroot (65532:65532). Re-asserting
# for clarity and so a derived image cannot accidentally inherit root.
USER 65532:65532

ENV HOME=/home/nonroot \
    XDG_CACHE_HOME=/home/nonroot/.cache \
    CBM_CACHE_DIR=/home/nonroot/.cache/codebase-memory-mcp

WORKDIR /home/nonroot

# stdio MCP transport only. The --ui flag must NEVER be added here:
# HTTP server never starts.
ENTRYPOINT ["/usr/local/bin/codebase-memory-mcp"]
