# Sandboxed MCP Configuration for GitHub Copilot

This directory contains a hardened Docker sandbox for running `codebase-memory-mcp`.

## Quick Start

```bash
# 1. Build the image from the project root (one-time)
./build.sh

# 2. Use with your MCP client (see config examples below)
```

## What makes this sandbox different

The hardening is built in two layers — **image** and **runtime** — so a breach in either layer does not become an
exploit.

### Image-layer hardening (`Dockerfile`)

| Layer                                                                                                                 | Mechanism                                                                                                                          |
|-----------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------|
| **Distroless `cc-debian13:nonroot`** runtime base — no `/bin/sh`, `/bin/bash`, busybox, coreutils, or package manager | `popen(3)` and `system(3)` invoke `/bin/sh`; without it they return `NULL`, so the unvalidated shell-injection sinks become no-ops |
| **No `git` in the runtime image**                                                                                     | The shell-injection sinks all spawn `git`; absent binary + absent shell = two independent prerequisites missing                    |
| **`USER 65532:65532`** (distroless `nonroot`) baked in; no setuid binaries shipped                                    | Container processes never have UID 0, even briefly                                                                                 |
| **Pre-staged cache directory** with correct ownership                                                                 | Avoids needing a runtime `mkdir`/`chown` (impossible without a shell)                                                              |

### Runtime-layer hardening (`run.sh`)

Every `docker run` flag below is mapped to a Phase 11 finding:

| Flag                                                           | Mitigates                                                                                 |
|----------------------------------------------------------------|-------------------------------------------------------------------------------------------|
| `--network=none`                                               | no HTTP server can be reached, no DNS rebinding, no MITM update path                      |
| `--read-only` rootfs                                           | Defense-in-depth — container filesystem is immutable                                      |
| `--tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m`                 | Bounded scratch; `noexec` blocks `load_extension` of any `.so` planted in `/tmp`          |
| `--memory=2g --memory-swap=2g`                                 | Decompression bomb capped; container OOM-killed, host unaffected                          |
| `--cpus=1.0`                                                   | ReDoS limited to 1 core                                                                   |
| `--pids-limit=512`                                             | Fork-bomb protection                                                                      |
| `--cap-drop=ALL`                                               | Strip every Linux capability — no `CAP_SYS_PTRACE`, `CAP_NET_*`, `CAP_DAC_OVERRIDE`, etc. |
| `--security-opt=no-new-privileges`                             | Blocks setuid/file-cap escalation inside the container                                    |
| `--user 65532:65532`                                           | Re-asserts non-root UID at runtime (cannot be overridden by image)                        |
| `--ipc=none`                                                   | No shared SysV IPC namespace                                                              |
| `/project` mount with `readonly` + `bind-propagation=rprivate` | Agent cannot write the project; mount changes don't propagate                             |

## Two ways to run

### Option 1 — MCP client launches the container per session

The MCP client invokes `docker run …` itself for each session.  
Requires that your normal user can talk to the Docker daemon (i.e. you are in the `docker` group, or you use rootless Docker / Podman).

### Option 2 — You start the container manually

`./docker/run-server.sh` keeps a hardened container running and exposes its stdio over a **loopback-only** TCP port via 
`socat`.  
Your MCP client then connects to that port with no privileges required.

```bash
# In a dedicated terminal:
sudo PROJECT=/abs/path/to/your/repo ./docker/run-server.sh
```

> **Is `sudo` safe here?** Yes. Root is used *only* to reach the Docker
> daemon socket (`/var/run/docker.sock`). The actual MCP workload runs
> inside the container as UID 65532 with `--cap-drop=ALL` and
> `--network=none` — root never enters the container. On the host side,
> `socat` runs as root but performs no file I/O or command interpretation;
> it is a pure byte-forwarder between the loopback TCP socket and the
> container's stdio. The loopback-only bind (`127.0.0.1`, hard-enforced
> in the script) ensures no LAN exposure.

The script will:

1. Build the image if needed.
2. Refuse to bind to anything other than a loopback address.
3. Print the exact MCP client config you need (also shown below).
4. For every client connection, spawn a **fresh** hardened container
   (per-connection isolation; the persistent `cbm-data` volume keeps the
   SQLite cache warm).

Then point your MCP client at the bridge — **no `sudo` in `mcp.json`**:

```json
{
  "servers": {
    "codebase-memory": {
      "type": "stdio",
      "command": "socat",
      "args": [
        "-",
        "TCP:127.0.0.1:8765"
      ]
    }
  }
}
```

> Requires `socat` on the host (`sudo apt install socat`). The bridge is
> bound to `127.0.0.1` only and `run-server.sh` refuses any non-loopback
> bind address. Other local users on the same machine cannot reach a
> loopback port that another user opened only when kernel namespacing is in
> place; on a single-user developer workstation this is the standard model.
> If you share the machine, consider using a Unix socket with `0600`
> permissions instead — see "Unix-socket variant" below.

#### Customising the bridge

| Variable           | Default      | Meaning                                                      |
|--------------------|--------------|--------------------------------------------------------------|
| `PROJECT`          | *(required)* | Absolute path to the repository to index                     |
| `CBM_BIND_HOST`    | `127.0.0.1`  | Must be a loopback address; non-loopback values are rejected |
| `CBM_BIND_PORT`    | `8765`       | Loopback TCP port for `socat`                                |
| `CBM_IMAGE`        | `cbm-mcp`    | Docker image name                                            |
| `CBM_VOLUME`       | `cbm-data`   | Named volume for SQLite databases                            |
| `CBM_MEMORY_LIMIT` | `2g`         | Container memory + swap cap                                  |
| `CBM_CPU_LIMIT`    | `1.0`        | CPU core limit                                               |
| `CBM_PIDS_LIMIT`   | `512`        | Maximum PIDs inside the container                            |
| `CBM_TMPFS_SIZE`   | `64m`        | Size of the `noexec` `/tmp`                                  |

#### Unix-socket variant (multi-user host)

If your workstation has untrusted local users, replace the `socat` line in`run-server.sh` with a Unix-domain socket
protected by file permissions:

```bash
exec socat \
    "UNIX-LISTEN:/run/cbm-mcp.sock,fork,user=$BIND_USER,group=$BIND_USER,mode=0600,unlink-early" \
    "EXEC:${DOCKER_CMD[*]},nofork,stderr"
```

…and change the client config to:

```json
{
  "command": "socat",
  "args": [
    "-",
    "UNIX:/run/cbm-mcp.sock"
  ]
}
```

## MCP Client Configuration

### Option 1 examples — direct `docker run` from the client

Use these only if your user can talk to Docker without `sudo`.

#### VS Code — GitHub Copilot — `.vscode/mcp.json`

```json
{
  "servers": {
    "codebase-memory": {
      "type": "stdio",
      "command": "docker",
      "args": [
        "run",
        "--rm",
        "-i",
        "--network=none",
        "--ipc=none",
        "--memory=2g",
        "--memory-swap=2g",
        "--cpus=1.0",
        "--pids-limit=512",
        "--read-only",
        "--tmpfs",
        "/tmp:rw,noexec,nosuid,nodev,size=64m",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges",
        "--user",
        "65532:65532",
        "--mount",
        "type=bind,source=${workspaceFolder},target=/project,readonly,bind-propagation=rprivate",
        "--mount",
        "type=volume,source=cbm-data,target=/home/nonroot/.cache/codebase-memory-mcp",
        "cbm-mcp"
      ]
    }
  }
}
```

#### JetBrains IDEs — GitHub Copilot

* JetBrains IDEs don't support `${projectFolder}` in mcp.json, consider running the bridge variant or using absolute paths in the config.

#### GitHub Copilot CLI — `~/.config/github-copilot/mcp.json`

* Support for dynamic variables in the CLI client's `mcp.json` is currently unknown to me; if unsupported, use the bridge variant or absolute paths.

### Option 2 example — connect to a manually-started bridge

Works for **all** clients, with no Docker permissions required:

```json
{
  "servers": {
    "codebase-memory": {
      "type": "stdio",
      "command": "socat",
      "args": [
        "-",
        "TCP:127.0.0.1:8765"
      ]
    }
  }
}
```

## Named volume

The `cbm-data` volume persists SQLite databases between container runs:

```bash
docker volume create cbm-data       # explicit (auto-created on first run)
docker volume inspect cbm-data
docker volume rm cbm-data           # deletes all indexed data
```

### Per-project / untrusted-repo isolation

The volume is writable, so a malicious artifact loaded into one project *could* poison the cached graph and affect later sessions on that volume.
For untrusted code, use a dedicated volume so it cannot contaminate your trusted-project caches:

```bash
CBM_VOLUME=cbm-data-untrusted ./docker/run.sh /path/to/untrusted/repo
```

## Threat model coverage

This sandbox is designed against thread model findings from this repository.
Coverage summary:

| Severity                                  | Findings                                                                                       | Status under this sandbox                   |
|-------------------------------------------|------------------------------------------------------------------------------------------------|---------------------------------------------|
| Critical (C2 DNS rebinding)               | UI never starts (`--network=none`, no `--ui`)                                                  | **Eliminated**                              |
| Critical (C3 decompression bomb)          | `--memory=2g --memory-swap=2g` → OOM-kill the container                                        | **Bounded**                                 |
| Critical (C4 `load_extension`)            | Distroless `noexec /tmp`, read-only rootfs, no writable executable path; no shell to chain via | **Effectively unreachable**                 |
| High (C1, H3, H4 shell injection)         | No `/bin/sh`, no `git`, no shell utilities → `popen()` returns `NULL`                          | **Neutralized**                             |
| High (H1, H2 agent path-scope abuse)      | Project mounted read-only; only container-internal paths reachable; container has no secrets   | **Reduced to near-zero exfiltration value** |
| High (H5, H6 HTTP path traversal / index) | HTTP server never starts                                                                       | **Eliminated**                              |
| High (H7, H8 update / supply-chain)       | `--network=none` makes the update path unreachable from inside the container                   | **Eliminated**                              |
| Medium (M2 ReDoS)                         | `--cpus=1.0` + `--pids-limit=512`                                                              | **Bounded**                                 |
| Medium (M3, M4, M5 resource DoS)          | Memory + PIDs caps; OOM-kill restarts container                                                | **Bounded**                                 |
| Medium (M6 CSRF)                          | HTTP server never starts                                                                       | **Eliminated**                              |
| Medium (M10–M12 SQLite gaps)              | Same caveat as C4: no executable scratch storage                                               | **Effectively unreachable**                 |

### Residual risks (intentionally accepted)

1. **Indexer ergonomics**: git-history pipeline features that depend on
   `popen("git …")` are disabled (no `git` in image, no shell). The
   filesystem-walking indexer still works.
   * For trusted repos, git can be added to the image and the `Dockerfile` tweaked to restore these features.
2. **Persistent volume poisoning**: a malicious repo could write a tainted
   SQLite cache that persists in `cbm-data`. Mitigation: use a per-untrusted-
   project volume (see above) or `docker volume rm cbm-data` to reset.
3. **Crash-as-DoS**: the OOM-kill triggered by C3 ends the session; the
   client must reconnect. This is by design — the container dies, the host
   does not.
