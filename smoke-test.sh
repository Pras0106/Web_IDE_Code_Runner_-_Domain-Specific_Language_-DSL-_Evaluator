#!/usr/bin/env bash
# =============================================================================
# Web IDE, Code Runner & Racket DSL Evaluator — Smoke Test Suite
# =============================================================================
# Runs quick safety, syntax, and unit checks across all 5 monorepo components.
# Pass `--live` to also probe running services on :8081 (Rust) & :8080 (Go).
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
RUN_LIVE=0
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

for arg in "$@"; do
  case "${arg}" in
    --live) RUN_LIVE=1 ;;
    -h|--help)
      echo "Usage: ./smoke-test.sh [--live]"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

pass() {
  printf '  [PASS] %s\n' "$1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  printf '  [FAIL] %s\n' "$1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

skip() {
  printf '  [SKIP] %s\n' "$1"
  SKIP_COUNT=$((SKIP_COUNT + 1))
}

echo "=== 1. Bash Sandbox Scripts ==="
if bash -n "${ROOT_DIR}/sandbox-scripts/sandbox-run.sh" \
           "${ROOT_DIR}/sandbox-scripts/cleanup-sandboxes.sh" \
           "${ROOT_DIR}/sandbox-scripts/build-runner-images.sh"; then
  pass "Bash script syntax checks passed"
else
  fail "Bash script syntax check failed"
fi

sbx_out=""
if sbx_out="$(printf 'echo SANDBOX_OK\n' | "${ROOT_DIR}/sandbox-scripts/sandbox-run.sh" --lang bash --file - --mode local 2>/dev/null)"; then
  if [[ "${sbx_out}" == *"SANDBOX_OK"* ]]; then
    pass "sandbox-run.sh executed Bash snippet cleanly"
  else
    fail "sandbox-run.sh unexpected output: ${sbx_out}"
  fi
else
  fail "sandbox-run.sh failed to execute Bash snippet"
fi

rc=0
printf 'sleep 10\n' | "${ROOT_DIR}/sandbox-scripts/sandbox-run.sh" --lang bash --file - --mode local --timeout 1 >/dev/null 2>&1 || rc=$?
if [[ "${rc}" -eq 124 ]]; then
  pass "sandbox-run.sh enforced timeout (exit_code=124)"
else
  fail "sandbox-run.sh timeout expected exit 124, got ${rc}"
fi

if "${ROOT_DIR}/sandbox-scripts/cleanup-sandboxes.sh" --dry-run >/dev/null 2>&1; then
  pass "cleanup-sandboxes.sh --dry-run succeeded"
else
  fail "cleanup-sandboxes.sh --dry-run failed"
fi

echo "=== 2. Racket DSL Engine & Security ==="
if command -v racket >/dev/null 2>&1; then
  if racket "${ROOT_DIR}/dsl-engine-racket/tests.rkt" >/dev/null 2>&1; then
    pass "dsl-engine-racket/tests.rkt passed"
  else
    fail "dsl-engine-racket/tests.rkt failed"
  fi

  # Verify dangerous expressions are rejected with error_kind=security
  bad_rules=(
    '(system "id")'
    '(file->string "/etc/passwd")'
    '(tcp-connect "example.com" 80)'
    $'#lang racket\n(+ 1 2)'
  )
  for bad_rule in "${bad_rules[@]}"; do
    sec_rc=0
    sec_out=""
    sec_out="$(racket "${ROOT_DIR}/dsl-engine-racket/rule_engine.rkt" --rule "${bad_rule}" 2>/dev/null)" || sec_rc=$?
    label="${bad_rule//$'\n'/\\n}"
    if [[ "${sec_rc}" -ne 0 && "${sec_out}" == *'"security"'* ]]; then
      pass "Blocked dangerous DSL rule: ${label}"
    else
      fail "Did not block DSL rule as security error: ${label} (rc=${sec_rc}, out=${sec_out})"
    fi
  done
else
  skip "racket not installed — skipping DSL unit & security runtime tests"
fi

echo "=== 3. Rust Execution Worker (executor-rust) ==="
if command -v cargo >/dev/null 2>&1; then
  if cargo test --offline --manifest-path "${ROOT_DIR}/executor-rust/Cargo.toml" >/dev/null 2>&1; then
    pass "executor-rust unit tests passed"
  else
    fail "executor-rust unit tests failed"
  fi
else
  skip "cargo not installed — skipping executor-rust tests"
fi

echo "=== 4. Golang API Gateway (gateway-go) ==="
if command -v go >/dev/null 2>&1; then
  if go test -C "${ROOT_DIR}/gateway-go" ./... >/dev/null 2>&1; then
    pass "gateway-go unit tests passed"
  else
    fail "gateway-go unit tests failed"
  fi
else
  skip "go not installed — skipping gateway-go tests"
fi

echo "=== 5. Frontend Syntax (web-ide-js) ==="
if command -v node >/dev/null 2>&1; then
  if node --check "${ROOT_DIR}/web-ide-js/vite.config.js" \
     && node --check "${ROOT_DIR}/web-ide-js/src/api.js" \
     && node --check "${ROOT_DIR}/web-ide-js/src/dsl-language.js" \
     && node --check "${ROOT_DIR}/web-ide-js/src/fallback-templates.js" \
     && node --check "${ROOT_DIR}/web-ide-js/src/terminal.js" \
     && node --check "${ROOT_DIR}/web-ide-js/src/main.js"; then
    pass "web-ide-js syntax checks passed"
  else
    fail "web-ide-js syntax check failed"
  fi
else
  skip "node not installed — skipping web-ide-js syntax checks"
fi

if [[ "${RUN_LIVE}" -eq 1 ]]; then
  echo "=== 6. Live Endpoint Checks (--live) ==="
  if command -v curl >/dev/null 2>&1; then
    if curl -sf "http://localhost:8081/health" >/dev/null; then
      pass "executor-rust :8081 /health reachable"
    else
      fail "executor-rust :8081 /health unreachable"
    fi

    if curl -sf "http://localhost:8080/health" >/dev/null; then
      pass "gateway-go :8080 /health reachable"
    else
      fail "gateway-go :8080 /health unreachable"
    fi

    tpl_out="$(curl -sf "http://localhost:8080/api/v1/templates" || true)"
    if [[ "${tpl_out}" == *'"templates"'* ]]; then
      pass "gateway-go :8080 /api/v1/templates returned templates"
    else
      fail "gateway-go :8080 /api/v1/templates failed"
    fi
  else
    skip "curl not installed — skipping --live HTTP checks"
  fi
fi

echo ""
printf 'Summary: %d passed, %d failed, %d skipped\n' "${PASS_COUNT}" "${FAIL_COUNT}" "${SKIP_COUNT}"
exit "$([[ "${FAIL_COUNT}" -eq 0 ]] && echo 0 || echo 1)"
