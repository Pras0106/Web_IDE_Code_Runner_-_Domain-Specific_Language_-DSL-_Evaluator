#!/usr/bin/env bash
# =============================================================================
# Web IDE — Build Minimal Hardened Docker Runner Images
# =============================================================================
# Builds isolated, non-root (UID 65534) runner images for:
#   python | javascript | bash | go | racket | all
# =============================================================================
set -euo pipefail

DOCKER_BIN="${DOCKER_BIN:-docker}"
NO_CACHE=0
DRY_RUN=0
TARGETS=()

RUNNER_IMAGE_PYTHON="${RUNNER_IMAGE_PYTHON:-web-ide-runner/python:latest}"
RUNNER_IMAGE_NODE="${RUNNER_IMAGE_NODE:-web-ide-runner/node:latest}"
RUNNER_IMAGE_BASH="${RUNNER_IMAGE_BASH:-web-ide-runner/bash:latest}"
RUNNER_IMAGE_GO="${RUNNER_IMAGE_GO:-web-ide-runner/go:latest}"
RUNNER_IMAGE_RACKET="${RUNNER_IMAGE_RACKET:-web-ide-runner/racket:latest}"

usage() {
  cat <<'EOF'
Usage: build-runner-images.sh [options] [python|javascript|bash|go|racket|all ...]

Options:
  --no-cache    Pass --no-cache to docker build
  --dry-run     Print Dockerfiles and build commands without executing
  -h, --help    Show this help message
EOF
}

log_info() {
  printf '[BUILD] %s\n' "$*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-cache)
      NO_CACHE=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    python|javascript|js|node|bash|sh|go|racket|dsl|all)
      TARGETS+=("${1,,}")
      shift
      ;;
    *)
      printf '[BUILD][ERROR] Unknown argument or language: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "${#TARGETS[@]}" -eq 0 ]]; then
  TARGETS=("all")
fi

# Expand 'all'
BUILD_LIST=()
for t in "${TARGETS[@]}"; do
  case "${t}" in
    all) BUILD_LIST+=(python javascript bash go racket) ;;
    js|node) BUILD_LIST+=(javascript) ;;
    sh) BUILD_LIST+=(bash) ;;
    dsl) BUILD_LIST+=(racket) ;;
    *) BUILD_LIST+=("${t}") ;;
  esac
done

if [[ "${DRY_RUN}" -eq 0 ]]; then
  if ! command -v "${DOCKER_BIN}" >/dev/null 2>&1 || ! "${DOCKER_BIN}" info >/dev/null 2>&1; then
    printf '[BUILD][ERROR] Docker daemon is not reachable.\n' >&2
    exit 1
  fi
fi

build_image() {
  local lang="$1"
  local tag=""
  local dockerfile=""

  case "${lang}" in
    python)
      tag="${RUNNER_IMAGE_PYTHON}"
      dockerfile='FROM python:3.12-alpine
RUN mkdir -p /workspace && chown 65534:65534 /workspace
USER 65534:65534
WORKDIR /workspace
CMD ["python3", "-I"]'
      ;;
    javascript)
      tag="${RUNNER_IMAGE_NODE}"
      dockerfile='FROM node:20-alpine
RUN mkdir -p /workspace && chown 65534:65534 /workspace
USER 65534:65534
WORKDIR /workspace
CMD ["node", "--no-warnings"]'
      ;;
    bash)
      tag="${RUNNER_IMAGE_BASH}"
      dockerfile='FROM alpine:3.20
RUN apk add --no-cache bash coreutils && mkdir -p /workspace && chown 65534:65534 /workspace
USER 65534:65534
WORKDIR /workspace
CMD ["bash", "--noprofile", "--norc"]'
      ;;
    go)
      tag="${RUNNER_IMAGE_GO}"
      dockerfile='FROM golang:1.22-alpine
ENV CGO_ENABLED=0 GOCACHE=/tmp/go-cache GOPATH=/tmp/gopath
RUN mkdir -p /workspace && chown 65534:65534 /workspace
USER 65534:65534
WORKDIR /workspace
CMD ["go", "version"]'
      ;;
    racket)
      tag="${RUNNER_IMAGE_RACKET}"
      dockerfile='FROM racket/racket:8.13
ENV PLTUSERHOME=/tmp
RUN mkdir -p /workspace && chown 65534:65534 /workspace
USER 65534:65534
WORKDIR /workspace
CMD ["racket", "--version"]'
      ;;
  esac

  local -a build_cmd=("${DOCKER_BIN}" build -t "${tag}")
  if [[ "${NO_CACHE}" -eq 1 ]]; then
    build_cmd+=(--no-cache)
  fi
  build_cmd+=(-)

  log_info "Building ${lang} runner -> ${tag}"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    printf -- '--- Dockerfile (%s) ---\n%s\n---\n' "${tag}" "${dockerfile}"
    printf '[dry-run] %s\n' "${build_cmd[*]}"
  else
    printf '%s\n' "${dockerfile}" | "${build_cmd[@]}"
  fi
}

for lang in "${BUILD_LIST[@]}"; do
  build_image "${lang}"
done

log_info "All requested runner images processed."
