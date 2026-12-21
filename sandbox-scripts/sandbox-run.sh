#!/usr/bin/env bash
# =============================================================================
# Web IDE — Isolated Code Sandbox Runner
# =============================================================================
# Executes user code inside a hardened Docker container:
#   --rm --init --network none --cpus=0.5 --memory=128m --memory-swap=128m
#   --pids-limit=64 --read-only --cap-drop ALL --security-opt no-new-privileges
#   --user 65534:65534 --tmpfs /tmp:rw,noexec,nosuid,size=32m
#
# Falls back to local ulimit + timeout execution ONLY when mode is `auto`
# and Docker/runner image is unavailable, emitting a clear warning to stderr.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MONOREPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

# Configurable via environment variables (no hardcoded absolute paths)
SANDBOX_MODE="${SANDBOX_MODE:-auto}"                  # auto | docker | local
SANDBOX_TIMEOUT_SEC="${SANDBOX_TIMEOUT_SEC:-5}"
SANDBOX_MAX_TIMEOUT_SEC="${SANDBOX_MAX_TIMEOUT_SEC:-10}"
SANDBOX_MEMORY_LIMIT="${SANDBOX_MEMORY_LIMIT:-128m}"
SANDBOX_CPU_LIMIT="${SANDBOX_CPU_LIMIT:-0.5}"
SANDBOX_PIDS_LIMIT="${SANDBOX_PIDS_LIMIT:-64}"
SANDBOX_TMPFS_SIZE="${SANDBOX_TMPFS_SIZE:-32m}"
# Go compiler needs slightly more memory/PIDs/tmpfs/time than scripting runtimes
SANDBOX_GO_MEMORY_LIMIT="${SANDBOX_GO_MEMORY_LIMIT:-256m}"
SANDBOX_GO_CPU_LIMIT="${SANDBOX_GO_CPU_LIMIT:-1.0}"
SANDBOX_GO_PIDS_LIMIT="${SANDBOX_GO_PIDS_LIMIT:-256}"
SANDBOX_GO_TMPFS_SIZE="${SANDBOX_GO_TMPFS_SIZE:-128m}"
SANDBOX_GO_TIMEOUT_SEC="${SANDBOX_GO_TIMEOUT_SEC:-10}"
SANDBOX_LABEL="${SANDBOX_LABEL:-app=web-ide-sandbox}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
RACKET_ENGINE_PATH="${RACKET_ENGINE_PATH:-${MONOREPO_ROOT}/dsl-engine-racket/rule_engine.rkt}"

# Default runner image names (built by build-runner-images.sh)
RUNNER_IMAGE_PYTHON="${RUNNER_IMAGE_PYTHON:-web-ide-runner/python:latest}"
RUNNER_IMAGE_NODE="${RUNNER_IMAGE_NODE:-web-ide-runner/node:latest}"
RUNNER_IMAGE_BASH="${RUNNER_IMAGE_BASH:-web-ide-runner/bash:latest}"
RUNNER_IMAGE_GO="${RUNNER_IMAGE_GO:-web-ide-runner/go:latest}"
RUNNER_IMAGE_RACKET="${RUNNER_IMAGE_RACKET:-web-ide-runner/racket:latest}"

LANG_NAME=""
CODE_FILE=""
STDIN_FILE=""
CONTAINER_NAME=""
WORKDIR=""
TIMEOUT_EXPLICIT=0

usage() {
  cat <<'EOF'
Usage: sandbox-run.sh --lang <lang> --file <path|-> [options]

Options:
  --lang <lang>       python | javascript | js | bash | sh | go | racket | dsl
  --file <path|->     Path to code file, or '-' to read code from stdin
  --stdin <path>      Optional file to pass as stdin to the running code
  --timeout <sec>     Timeout in seconds (default: 5, Go: 10, hard max: 10)
  --mode <mode>       auto | docker | local (default: auto)
  --memory <limit>    Docker memory limit (default: 128m, Go: 256m)
  --cpus <limit>      Docker CPU limit (default: 0.5, Go: 1.0)
  --pids <limit>      Docker PIDs limit (default: 64, Go: 256)
  -h, --help          Show this help message
EOF
}

log_warn() {
  printf '[SANDBOX][WARN] %s\n' "$*" >&2
}

log_err() {
  printf '[SANDBOX][ERROR] %s\n' "$*" >&2
}

cleanup() {
  local exit_code=$?
  if [[ -n "${CONTAINER_NAME}" ]]; then
    if command -v "${DOCKER_BIN}" >/dev/null 2>&1; then
      "${DOCKER_BIN}" rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    fi
  fi
  if [[ -n "${WORKDIR}" && -d "${WORKDIR}" ]]; then
    rm -rf -- "${WORKDIR}"
  fi
  return "${exit_code}"
}
trap cleanup EXIT INT TERM

# Parse arguments
while [[ $# -gt 0 ]]; do
  case "$1" in
    --lang)
      LANG_NAME="${2:-}"
      shift 2
      ;;
    --file)
      CODE_FILE="${2:-}"
      shift 2
      ;;
    --stdin)
      STDIN_FILE="${2:-}"
      shift 2
      ;;
    --timeout)
      SANDBOX_TIMEOUT_SEC="${2:-}"
      TIMEOUT_EXPLICIT=1
      shift 2
      ;;
    --mode)
      SANDBOX_MODE="${2:-}"
      shift 2
      ;;
    --memory)
      SANDBOX_MEMORY_LIMIT="${2:-}"
      shift 2
      ;;
    --cpus)
      SANDBOX_CPU_LIMIT="${2:-}"
      shift 2
      ;;
    --pids)
      SANDBOX_PIDS_LIMIT="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      log_err "Unknown argument: $1"
      usage >&2
      exit 2
      ;;
  esac
done

# Validate required arguments
if [[ -z "${LANG_NAME}" || -z "${CODE_FILE}" ]]; then
  log_err "Both --lang and --file are required."
  usage >&2
  exit 2
fi

# Validate mode
case "${SANDBOX_MODE}" in
  auto|docker|local) ;;
  *)
    log_err "Invalid --mode '${SANDBOX_MODE}'. Expected: auto, docker, or local."
    exit 2
    ;;
esac

# Validate and clamp timeout (integer 1..SANDBOX_MAX_TIMEOUT_SEC)
if ! [[ "${SANDBOX_TIMEOUT_SEC}" =~ ^[0-9]+$ ]] || [[ "${SANDBOX_TIMEOUT_SEC}" -lt 1 ]]; then
  log_err "Invalid --timeout '${SANDBOX_TIMEOUT_SEC}'. Must be a positive integer."
  exit 2
fi
if [[ "${SANDBOX_TIMEOUT_SEC}" -gt "${SANDBOX_MAX_TIMEOUT_SEC}" ]]; then
  SANDBOX_TIMEOUT_SEC="${SANDBOX_MAX_TIMEOUT_SEC}"
fi

# Normalize language and determine filename + runner image
NORM_LANG=""
SRC_NAME=""
IMAGE=""
case "${LANG_NAME,,}" in
  python|py)
    NORM_LANG="python"
    SRC_NAME="main.py"
    IMAGE="${RUNNER_IMAGE_PYTHON}"
    ;;
  javascript|js|node)
    NORM_LANG="javascript"
    SRC_NAME="main.js"
    IMAGE="${RUNNER_IMAGE_NODE}"
    ;;
  bash|sh|shell)
    NORM_LANG="bash"
    SRC_NAME="main.sh"
    IMAGE="${RUNNER_IMAGE_BASH}"
    ;;
  go|golang)
    NORM_LANG="go"
    SRC_NAME="main.go"
    IMAGE="${RUNNER_IMAGE_GO}"
    # Apply Go-specific limits so `go run` can compile cleanly
    SANDBOX_MEMORY_LIMIT="${SANDBOX_GO_MEMORY_LIMIT}"
    SANDBOX_CPU_LIMIT="${SANDBOX_GO_CPU_LIMIT}"
    SANDBOX_PIDS_LIMIT="${SANDBOX_GO_PIDS_LIMIT}"
    SANDBOX_TMPFS_SIZE="${SANDBOX_GO_TMPFS_SIZE}"
    if [[ "${TIMEOUT_EXPLICIT}" -eq 0 || "${SANDBOX_TIMEOUT_SEC}" -lt "${SANDBOX_GO_TIMEOUT_SEC}" ]]; then
      SANDBOX_TIMEOUT_SEC="${SANDBOX_GO_TIMEOUT_SEC}"
    fi
    ;;
  racket|dsl)
    NORM_LANG="racket"
    SRC_NAME="rule.rkt"
    IMAGE="${RUNNER_IMAGE_RACKET}"
    ;;
  *)
    log_err "Unsupported language: ${LANG_NAME}"
    exit 2
    ;;
esac

if [[ -n "${STDIN_FILE}" && ! -f "${STDIN_FILE}" ]]; then
  log_err "Stdin file not found: ${STDIN_FILE}"
  exit 2
fi

# Create restricted temporary workspace
# Prefer $HOME/.cache/web-ide-sandbox over /tmp because Docker Desktop on Linux
# often restricts bind mounts from /tmp while sharing $HOME by default.
SANDBOX_TMP_ROOT="${SANDBOX_TMP_ROOT:-${HOME:-${TMPDIR:-/tmp}}/.cache/web-ide-sandbox}"
if ! mkdir -p -- "${SANDBOX_TMP_ROOT}" 2>/dev/null; then
  SANDBOX_TMP_ROOT="${TMPDIR:-/tmp}"
fi
WORKDIR="$(mktemp -d "${SANDBOX_TMP_ROOT}/ide-sandbox-XXXXXX")"
chmod 0700 "${WORKDIR}"

if [[ "${CODE_FILE}" == "-" ]]; then
  cat > "${WORKDIR}/${SRC_NAME}"
else
  if [[ ! -f "${CODE_FILE}" ]]; then
    log_err "Code file not found: ${CODE_FILE}"
    exit 2
  fi
  cp -- "${CODE_FILE}" "${WORKDIR}/${SRC_NAME}"
fi
chmod 0444 "${WORKDIR}/${SRC_NAME}"

# Copy Racket DSL engine into workspace when running DSL inside Docker
if [[ "${NORM_LANG}" == "racket" ]]; then
  if [[ ! -f "${RACKET_ENGINE_PATH}" ]]; then
    log_err "Racket engine not found at RACKET_ENGINE_PATH=${RACKET_ENGINE_PATH}"
    exit 2
  fi
  cp -- "${RACKET_ENGINE_PATH}" "${WORKDIR}/rule_engine.rkt"
  chmod 0444 "${WORKDIR}/rule_engine.rkt"
fi

docker_ready() {
  command -v "${DOCKER_BIN}" >/dev/null 2>&1 || return 1
  "${DOCKER_BIN}" info >/dev/null 2>&1 || return 1
  "${DOCKER_BIN}" image inspect "${IMAGE}" >/dev/null 2>&1 || return 1
  return 0
}

run_in_docker() {
  local run_id
  run_id="$(date +%s%N)-$$"
  CONTAINER_NAME="ide-sbx-${run_id}"

  local eff_cpus="${SANDBOX_CPU_LIMIT}"
  local eff_mem="${SANDBOX_MEMORY_LIMIT}"
  local eff_pids="${SANDBOX_PIDS_LIMIT}"
  local eff_tmpfs="${SANDBOX_TMPFS_SIZE}"
  local eff_tmpfs_exec="noexec"
  if [[ "${NORM_LANG}" == "go" ]]; then
    eff_cpus="${SANDBOX_GO_CPU_LIMIT}"
    eff_mem="${SANDBOX_GO_MEMORY_LIMIT}"
    eff_pids="${SANDBOX_GO_PIDS_LIMIT}"
    eff_tmpfs="${SANDBOX_GO_TMPFS_SIZE}"
    eff_tmpfs_exec="exec"
  fi

  local -a docker_cmd=(
    "${DOCKER_BIN}" run
    --rm
    --init
    --name "${CONTAINER_NAME}"
    --label "${SANDBOX_LABEL}"
    --network none
    --cpus="${eff_cpus}"
    --memory="${eff_mem}"
    --memory-swap="${eff_mem}"
    --pids-limit="${eff_pids}"
    --read-only
    --cap-drop ALL
    --security-opt no-new-privileges:true
    --user 65534:65534
    --tmpfs "/tmp:rw,nosuid,nodev,${eff_tmpfs_exec},size=${eff_tmpfs}"
    -e "HOME=/tmp"
    -v "${WORKDIR}:/workspace:ro"
    -w /workspace
  )

  # Language-specific runtime command
  local -a inner_cmd=()
  case "${NORM_LANG}" in
    python)
      docker_cmd+=(-e "PYTHONDONTWRITEBYTECODE=1" -e "PYTHONUNBUFFERED=1")
      inner_cmd=(python3 -I -u "/workspace/${SRC_NAME}")
      ;;
    javascript)
      inner_cmd=(node --no-warnings "/workspace/${SRC_NAME}")
      ;;
    bash)
      inner_cmd=(bash --noprofile --norc "/workspace/${SRC_NAME}")
      ;;
    go)
      local go_cache_dir="${SANDBOX_GO_CACHE_DIR:-${SANDBOX_TMP_ROOT}/go-cache}"
      mkdir -p -- "${go_cache_dir}" 2>/dev/null || true
      chmod 0777 "${go_cache_dir}" 2>/dev/null || true
      docker_cmd+=(
        -v "${go_cache_dir}:/tmp/go-cache:rw"
        -e "GOCACHE=/tmp/go-cache"
        -e "GOPATH=/tmp/gopath"
        -e "CGO_ENABLED=0"
        -e "GOMAXPROCS=2"
        -e "GOGC=50"
      )
      inner_cmd=(go run -p 2 "/workspace/${SRC_NAME}")
      ;;
    racket)
      docker_cmd+=(-e "PLTUSERHOME=/tmp")
      inner_cmd=(sh -c "racket /workspace/rule_engine.rkt --rule \"\$(cat /workspace/${SRC_NAME})\" --timeout ${SANDBOX_TIMEOUT_SEC}")
      ;;
  esac

  local rc=0
  if [[ -n "${STDIN_FILE}" ]]; then
    timeout --signal=TERM --kill-after=1s "${SANDBOX_TIMEOUT_SEC}s" \
      "${docker_cmd[@]}" -i "${IMAGE}" "${inner_cmd[@]}" < "${STDIN_FILE}" || rc=$?
  else
    timeout --signal=TERM --kill-after=1s "${SANDBOX_TIMEOUT_SEC}s" \
      "${docker_cmd[@]}" "${IMAGE}" "${inner_cmd[@]}" || rc=$?
  fi

  # On timeout (124 or 137), make sure container is terminated immediately
  if [[ "${rc}" -eq 124 || "${rc}" -eq 137 ]]; then
    "${DOCKER_BIN}" rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    log_err "Execution timed out after ${SANDBOX_TIMEOUT_SEC}s (container terminated)."
    return 124
  fi

  CONTAINER_NAME=""
  return "${rc}"
}

run_local_fallback() {
  log_warn "Docker daemon or runner image '${IMAGE}' is unavailable."
  log_warn "Falling back to local restricted execution (mode=local, timeout=${SANDBOX_TIMEOUT_SEC}s). Do NOT expose directly to untrusted public traffic without Docker."

  local -a cmd=()
  case "${NORM_LANG}" in
    python)
      command -v python3 >/dev/null 2>&1 || { log_err "python3 not installed for local fallback."; return 127; }
      cmd=(python3 -I -u "${WORKDIR}/${SRC_NAME}")
      ;;
    javascript)
      command -v node >/dev/null 2>&1 || { log_err "node not installed for local fallback."; return 127; }
      cmd=(node --no-warnings "${WORKDIR}/${SRC_NAME}")
      ;;
    bash)
      command -v bash >/dev/null 2>&1 || { log_err "bash not installed for local fallback."; return 127; }
      cmd=(bash --noprofile --norc "${WORKDIR}/${SRC_NAME}")
      ;;
    go)
      command -v go >/dev/null 2>&1 || { log_err "go not installed for local fallback."; return 127; }
      cmd=(go run -p 2 "${WORKDIR}/${SRC_NAME}")
      ;;
    racket)
      command -v racket >/dev/null 2>&1 || { log_err "racket not installed for local fallback."; return 127; }
      local rule_content
      rule_content="$(cat -- "${WORKDIR}/${SRC_NAME}")"
      cmd=(racket "${RACKET_ENGINE_PATH}" --rule "${rule_content}" --timeout "${SANDBOX_TIMEOUT_SEC}")
      ;;
  esac

  local rc=0
  (
    cd -- "${WORKDIR}"
    # Best-effort Linux resource limits for local fallback
    if [[ "${NORM_LANG}" == "go" ]]; then
      ulimit -t "${SANDBOX_TIMEOUT_SEC}" 2>/dev/null || true   # CPU seconds
      ulimit -f 65536 2>/dev/null || true                     # Max file write size (32MB for Go compiler output)
      ulimit -n 256 2>/dev/null || true                       # Max open file descriptors for Go toolchain
    else
      ulimit -t "${SANDBOX_TIMEOUT_SEC}" 2>/dev/null || true   # CPU seconds
      ulimit -f 1024 2>/dev/null || true                      # Max file write size (512KB)
      ulimit -n 64 2>/dev/null || true                        # Max open file descriptors
    fi
    if [[ "${NORM_LANG}" == "bash" || "${NORM_LANG}" == "python" ]]; then
      ulimit -v 262144 2>/dev/null || true                  # 256MB virtual memory cap
    fi
    export HOME="${WORKDIR}"
    export PYTHONDONTWRITEBYTECODE=1
    export PYTHONUNBUFFERED=1
    local go_cache_dir="${SANDBOX_GO_CACHE_DIR:-${SANDBOX_TMP_ROOT}/go-cache}"
    mkdir -p -- "${go_cache_dir}" 2>/dev/null || true
    export GOCACHE="${go_cache_dir}"
    export CGO_ENABLED=0
    export GOMAXPROCS=2
    export GOGC=50

    if [[ -n "${STDIN_FILE}" ]]; then
      exec timeout --signal=TERM --kill-after=1s "${SANDBOX_TIMEOUT_SEC}s" "${cmd[@]}" < "${STDIN_FILE}"
    else
      exec timeout --signal=TERM --kill-after=1s "${SANDBOX_TIMEOUT_SEC}s" "${cmd[@]}"
    fi
  ) || rc=$?

  if [[ "${rc}" -eq 124 ]]; then
    log_err "Execution timed out after ${SANDBOX_TIMEOUT_SEC}s (local fallback)."
  fi
  return "${rc}"
}

# Dispatch based on mode
if [[ "${SANDBOX_MODE}" == "docker" ]]; then
  if ! docker_ready; then
    log_err "SANDBOX_MODE=docker requested, but Docker daemon or image '${IMAGE}' is not ready."
    log_err "Run './sandbox-scripts/build-runner-images.sh ${NORM_LANG}' to build the runner image."
    exit 125
  fi
  run_in_docker
elif [[ "${SANDBOX_MODE}" == "local" ]]; then
  run_local_fallback
else
  if docker_ready; then
    run_in_docker
  else
    run_local_fallback
  fi
fi
