#!/bin/bash
# scripts/build.sh — build + push aladac/comfyui-base from junkpile.
#
# Uses `docker buildx` (BuildKit) against the `builder` buildx instance.
# The legacy `docker build` is deprecated upstream; do not use it.
#
# Usage:
#   ./scripts/build.sh                  # tag :latest + :<git-sha> + :<ts>, push
#   ./scripts/build.sh --no-push        # build + load into local docker, no push
#   ./scripts/build.sh --tag v0.2       # add a custom tag (also pushed)
#   ./scripts/build.sh --no-pull        # skip git pull
#   ./scripts/build.sh --builder NAME   # override buildx builder (default: builder)
#
# Auth: reads $DOCKER_HUB_TOKEN from env (loaded via infisical at shell start).
# Falls back to interactive docker login if missing.

set -euo pipefail

REPO="aladac/comfyui-base"
DOCKER_USER="${DOCKER_HUB_USER:-aladac}"
BUILDER="${BUILDX_BUILDER:-builder}"

# Resolve repo root regardless of where the script is invoked from.
# readlink -f follows symlinks so ~/build.sh -> repo/scripts/build.sh works.
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── args ────────────────────────────────────────────────────────────────────
DO_PUSH=1
DO_PULL=1
CUSTOM_TAG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --no-push)  DO_PUSH=0 ;;
        --no-pull)  DO_PULL=0 ;;
        --tag)      CUSTOM_TAG="$2"; shift ;;
        --builder)  BUILDER="$2"; shift ;;
        -h|--help)
            sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) echo "[build] unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

# ── colors ──────────────────────────────────────────────────────────────────
if [ -t 1 ]; then
    C_DIM='\033[2m'; C_BLU='\033[1;34m'; C_GRN='\033[1;32m'; C_YLW='\033[1;33m'; C_RED='\033[1;31m'; C_RST='\033[0m'
else
    C_DIM=''; C_BLU=''; C_GRN=''; C_YLW=''; C_RED=''; C_RST=''
fi
log() { printf "${C_BLU}[build]${C_RST} %s\n" "$*"; }
ok()  { printf "${C_GRN}[build]${C_RST} %s\n" "$*"; }
warn(){ printf "${C_YLW}[build]${C_RST} %s\n" "$*"; }
err() { printf "${C_RED}[build]${C_RST} %s\n" "$*" >&2; }

# ── buildx sanity ───────────────────────────────────────────────────────────
if ! docker buildx version >/dev/null 2>&1; then
    err "docker buildx not installed — install the buildx plugin first"
    err "https://docs.docker.com/build/architecture/#install-buildx"
    exit 1
fi
if ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
    err "buildx builder '$BUILDER' not found"
    err "create one with:"
    err "  docker buildx create --name $BUILDER --driver docker-container \\"
    err "    --buildkitd-flags '--allow-insecure-entitlement=network.host' --bootstrap"
    exit 1
fi

# ── git pull ────────────────────────────────────────────────────────────────
if [ "$DO_PULL" -eq 1 ] && [ -d "$REPO_ROOT/.git" ]; then
    log "pulling latest from $(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || echo '?')"
    git -C "$REPO_ROOT" pull --ff-only
fi

# ── tags ────────────────────────────────────────────────────────────────────
GIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo 'nogit')"
BUILD_TS="$(date -u +%Y%m%d-%H%M%S)"

TAGS=( "latest" "$GIT_SHA" "$BUILD_TS" )
[ -n "$CUSTOM_TAG" ] && TAGS=( "$CUSTOM_TAG" "${TAGS[@]}" )

log "repo:    $REPO"
log "context: $REPO_ROOT"
log "builder: $BUILDER"
log "tags:    ${TAGS[*]}"

# ── docker login (if pushing) ───────────────────────────────────────────────
if [ "$DO_PUSH" -eq 1 ]; then
    if [ -n "${DOCKER_HUB_TOKEN:-}" ]; then
        log "docker login as $DOCKER_USER (token from env)"
        echo "$DOCKER_HUB_TOKEN" | docker login -u "$DOCKER_USER" --password-stdin >/dev/null
    elif ! docker info 2>/dev/null | grep -q "Username:"; then
        warn "no DOCKER_HUB_TOKEN in env, falling back to interactive login"
        docker login -u "$DOCKER_USER"
    else
        log "docker login: already authenticated"
    fi
fi

# ── build (+ push or load) ──────────────────────────────────────────────────
BUILD_ARGS=( --builder "$BUILDER" )
for t in "${TAGS[@]}"; do
    BUILD_ARGS+=( -t "$REPO:$t" )
done

if [ "$DO_PUSH" -eq 1 ]; then
    BUILD_ARGS+=( --push )
    log "starting buildx build + push…"
else
    # --load brings the result into the local docker engine for inspection.
    # Single-platform only (linux/amd64 in our case) — fine here.
    BUILD_ARGS+=( --load )
    log "starting buildx build (no push, --load into local engine)…"
fi

START=$(date +%s)
docker buildx build "${BUILD_ARGS[@]}" "$REPO_ROOT"
END=$(date +%s)
ok "build complete in $((END - START))s"

# ── report image size ──────────────────────────────────────────────────────
# With --push the image is only in the registry; query it with imagetools.
# With --load it lives in the local engine; inspect that.
if [ "$DO_PUSH" -eq 1 ]; then
    if SIZE_BYTES="$(docker buildx imagetools inspect "$REPO:latest" --format '{{range .Manifest.Manifests}}{{.Size}} {{end}}' 2>/dev/null)"; then
        # Sum the per-platform manifest sizes (this is config+layer descriptor bytes,
        # not the on-disk image size — close enough for a heads-up).
        TOTAL=$(echo "$SIZE_BYTES" | tr ' ' '\n' | awk '{s+=$1} END {print s+0}')
        [ "$TOTAL" -gt 0 ] && ok "manifest size: $(awk -v b="$TOTAL" 'BEGIN{printf "%.2f MB", b/1024/1024}')"
    fi
else
    IMG_SIZE="$(docker image inspect "$REPO:latest" --format '{{.Size}}' 2>/dev/null | awk '{printf "%.2f GB", $1/1024/1024/1024}')"
    ok "image size: $IMG_SIZE"
fi

# ── push summary ────────────────────────────────────────────────────────────
if [ "$DO_PUSH" -eq 1 ]; then
    ok "pushed: $(printf '%s ' "${TAGS[@]/#/$REPO:}")"
else
    warn "skipped push (--no-push); image is in local docker engine as ${REPO}:latest"
fi

ok "done"
