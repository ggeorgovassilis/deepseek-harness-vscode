#!/bin/bash
# Build the DSH VS Code extension inside Docker and (optionally) install it
# into the host's VS Code.
#
# Why Docker: a reproducible build environment (pinned Node + pnpm via Corepack,
# frozen lockfile) that is independent of host toolchain drift. The build is
# pure JS (esbuild bundling + `vsce package --no-dependencies`), so a Linux
# image produces a VSIX that installs on any platform.
#
# Layout:
#   - The repository source is mounted read-only at /src and copied into an
#     ephemeral writable working copy at /work. The build runs against that
#     copy, so a compromised dependency or build script can write only to the
#     throw-away copy — never to the host source tree, .git/hooks or this
#     script. The copy is discarded with the container; the only host path the
#     build writes to is artifacts/ (the VSIX output).
#   - The container runs as the invoking (non-root) user, so every file it
#     writes is already owned by the host user and no privileged `chown` pass is
#     needed afterwards.
#   - node_modules, the pnpm content-addressable store and the Corepack cache
#     live in named Docker volumes. They are persistent and container-local, so
#     Linux-native modules never clobber a host-side install, yet they remain
#     inspectable by re-entering the image (see --shell). A one-time root
#     container chowns those volumes (it mounts no source and no host paths).
#   - The VSIX is written into the host's artifacts/ directory (a bind mount).
#   - Each build stamps the extension manifest version in the ephemeral /work
#     copy with a UTC timestamp as SemVer build metadata (for example
#     0.5.1+20261219T153301Z), so the installed build is identifiable in VS
#     Code and by the extension itself. The host manifest is not modified.
#
# Modes:
#   build-with-docker.sh                build + package + install into VS Code
#   build-with-docker.sh --no-install   build + package only
#   build-with-docker.sh --shell        drop into a shell with source + deps mounted
#   build-with-docker.sh --shell "cmd"  run one command in the build env (no TTY)
#
# The image defaults to a digest-pinned `node:22-bookworm-slim`; override with
# a different (still digest-pinned) image via DSH_BUILD_IMAGE.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

IMAGE="${DSH_BUILD_IMAGE:-node:22-bookworm-slim@sha256:e9f565d32859f0cbfb52125eafe8be39390f24dac302dc3cdf566e8ba3ab21ee}"
CONTAINER_NAME="${DSH_BUILD_CONTAINER:-dsh-extension-build}"
VOLUME_NODE_MODULES="dsh-build-node-modules"
VOLUME_PNPM_STORE="dsh-build-pnpm-store"
VOLUME_COREPACK="dsh-build-corepack"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

if ! command -v docker >/dev/null 2>&1; then
  echo "error: 'docker' is not on PATH" >&2
  exit 1
fi

MODE="${1:-build}"

# Persistent, container-local dependency stores. They survive `--rm` and keep
# node_modules, the pnpm store and the Corepack cache inspectable between runs.
docker volume create "$VOLUME_NODE_MODULES" >/dev/null
docker volume create "$VOLUME_PNPM_STORE" >/dev/null
docker volume create "$VOLUME_COREPACK" >/dev/null

# One-time setup: named volumes are created root-owned, so the non-root build
# user cannot write to them. Chown them once (the build then reuses them).
# This container is root but mounts only the three volumes — no source, no
# host paths — so its blast radius is nil.
docker run --rm \
  -v "$VOLUME_NODE_MODULES:/node_modules" \
  -v "$VOLUME_PNPM_STORE:/pnpm-store" \
  -v "$VOLUME_COREPACK:/corepack" \
  "$IMAGE" sh -c "chown -R $HOST_UID:$HOST_GID /node_modules /pnpm-store /corepack"

# The VSIX output dir must exist on the host before the read-write bind mount,
# otherwise Docker would create it root-owned.
mkdir -p "$REPO_ROOT/artifacts"

run_args=(
  --rm
  --name "$CONTAINER_NAME"
  --user "$HOST_UID:$HOST_GID"
  -e "COREPACK_HOME=/corepack"
  -e "HOME=/tmp"
  # Non-interactive build: let pnpm reconcile the (possibly stale) named
  # node_modules volume without prompting, as it would in CI.
  -e "CI=true"
  -e "HOST_UID=$HOST_UID"
  -e "HOST_GID=$HOST_GID"
  # Ephemeral writable working copy (memory-backed, discarded with --rm),
  # owned by the invoking user. The artifacts bind mount and node_modules
  # volume are layered on top of it.
  --tmpfs "/work:rw,size=2g,uid=$HOST_UID,gid=$HOST_GID,mode=0777"
  -v "$REPO_ROOT:/src:ro"
  -v "$REPO_ROOT/artifacts:/work/artifacts"
  -v "$VOLUME_NODE_MODULES:/work/node_modules"
  -v "$VOLUME_PNPM_STORE:/pnpm-store"
  -v "$VOLUME_COREPACK:/corepack"
  -w /work
)

# Copy the read-only source into the ephemeral writable working copy, skipping
# the node_modules volume mount point, VCS metadata and the build outputs that
# are regenerated anyway. The build then has free rein over /work without ever
# touching /src.
populate_work() {
  (cd /src && tar \
    --exclude='node_modules' \
    --exclude='.git' \
    --exclude='artifacts' \
    --exclude='dist' \
    --exclude='media' \
    -cf - .) | (cd /work && tar -xf -)
}

build_steps() {
  populate_work
  # `corepack enable` symlinks into the image's root-owned /usr/local/bin, which
  # the non-root user cannot do. Create a Corepack-delegating `pnpm` shim in a
  # writable location instead, so the `pnpm --filter …` calls inside
  # package.json scripts resolve (the extension uses the same shim trick on the
  # host via node_modules/.bin/pnpm).
  mkdir -p /tmp/bin
  printf '#!/bin/sh\nexec corepack pnpm "$@"\n' > /tmp/bin/pnpm
  chmod +x /tmp/bin/pnpm
  export PATH="/tmp/bin:$PATH"
  # pnpm 11 defaults the content-addressable store to <project>/.pnpm-store;
  # pin it to the named volume so it stays container-local and inspectable
  # instead of polluting the bind-mounted source tree.
  pnpm install --frozen-lockfile --store-dir /pnpm-store
  # Stamp the packaged version after the frozen-lockfile install so the
  # lockfile is not affected. Only the ephemeral /work copy changes.
  local stamp
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  DSH_BUILD_STAMP="$stamp" node -e '
const fs = require("node:fs");
const manifestPath = "/work/apps/extension/package.json";
const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
const match = /^(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:\+[0-9A-Za-z.-]+)?$/.exec(manifest.version);
if (!match) throw new Error("unexpected extension version: " + manifest.version);
const stamp = process.env.DSH_BUILD_STAMP;
if (!stamp) throw new Error("missing DSH_BUILD_STAMP");
manifest.version = match[1] + "+" + stamp;
fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + "\n");
console.log("Extension version: " + manifest.version);
'
  pnpm package:vsix
}

case "$MODE" in
  build|--no-install|-n)
    docker run "${run_args[@]}" "$IMAGE" bash -lc '
      set -euo pipefail
      '"$(declare -f populate_work build_steps)"'
      build_steps
    '
    ;;
  --shell|-s)
    if [ $# -gt 1 ]; then
      # Non-interactive inspection: `--shell "ls node_modules/.pnpm"` runs the
      # given command inside the build environment and exits.
      shift
      docker run "${run_args[@]}" "$IMAGE" bash -lc '
        set -euo pipefail
        '"$(declare -f populate_work)"'
        populate_work
        '"$*"'
      '
    else
      docker run "${run_args[@]}" -it "$IMAGE" bash -lc '
        set -euo pipefail
        '"$(declare -f populate_work)"'
        populate_work
        exec bash
      '
    fi
    ;;
  *)
    echo "usage: $0 [build|--no-install|--shell]" >&2
    exit 2
    ;;
esac

# Locate the VS Code `code` CLI. Prefer the portable install's CLI at
# `~/apps/vscode/current/bin/code` when present, then PATH, then well-known
# install locations, then other portable/tarball layouts. Override with
# DSH_CODE_CLI to point at any other location.
resolve_code_cli() {
  local c="$1"
  # A portable/tarball install can put the app root on PATH, so `code`
  # resolves to the Electron binary (<root>/code) instead of the CLI wrapper
  # (<root>/bin/code). The binary ignores --install-extension and opens a
  # window. Prefer the sibling CLI when it exists.
  if [ -x "$(dirname "$c")/bin/code" ] && [ "$(dirname "$c")/bin/code" != "$c" ]; then
    printf '%s\n' "$(dirname "$c")/bin/code"
  else
    printf '%s\n' "$c"
  fi
}

find_code_cli() {
  local c
  if [ -n "${DSH_CODE_CLI:-}" ]; then
    if [ -x "$DSH_CODE_CLI" ]; then
      resolve_code_cli "$DSH_CODE_CLI"
      return 0
    fi
    echo "error: DSH_CODE_CLI='$DSH_CODE_CLI' is not an executable file" >&2
    return 1
  fi
  if [ -x "$HOME/apps/vscode/current/bin/code" ]; then
    printf '%s\n' "$HOME/apps/vscode/current/bin/code"
    return 0
  fi
  if c="$(command -v code 2>/dev/null)"; then
    resolve_code_cli "$c"
    return 0
  fi
  # .deb, snap and user-local installs.
  for c in \
    /usr/bin/code \
    /usr/share/code/bin/code \
    /snap/bin/code \
    "$HOME/.local/bin/code"; do
    if [ -x "$c" ]; then
      resolve_code_cli "$c"
      return 0
    fi
  done
  # Portable/tarball installs: <root>/<version>/bin/code.
  local root
  for root in "$HOME/apps/vscode" "$HOME/.vscode" "$HOME/.local/share/vscode"; do
    for c in "$root"/*/bin/code; do
      if [ -x "$c" ]; then
        printf '%s\n' "$c"
        return 0
      fi
    done
  done
  return 1
}

if [ "$MODE" = "build" ]; then
  VSIX="$REPO_ROOT/artifacts/jabodsh.vsix"
  if [ ! -f "$VSIX" ]; then
    echo "error: build produced no VSIX at $VSIX" >&2
    exit 1
  fi
  CODE_CLI="$(find_code_cli)" || {
    echo "error: could not locate the 'code' CLI; set DSH_CODE_CLI to its path." >&2
    echo "VSIX is at $VSIX" >&2
    exit 1
  }
  echo "Using VS Code CLI: $CODE_CLI"
  "$CODE_CLI" --install-extension "$VSIX" --force
  installed_version="$("$CODE_CLI" --list-extensions --show-versions 2>/dev/null | grep -i '^jabofish\.jabodsh@' || true)"
  if [ -z "$installed_version" ]; then
    echo "error: the VSIX installed, but that VS Code does not list jabofish.jabodsh." >&2
    echo "error: it may belong to a different VS Code than the window you are testing." >&2
    echo "error: re-run with DSH_CODE_CLI=<the CLI of the tested window> (…/bin/code)." >&2
    exit 1
  fi
  echo "Installed: $installed_version"
  echo "Run 'Developer: Reload Window' in that same VS Code window to load the new build."
fi
