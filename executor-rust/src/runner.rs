use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::Command;
use tokio::sync::Semaphore;

use crate::config::Config;
use crate::models::{DslEvalRequest, DslEvalResponse, ExecuteRequest, ExecuteResponse};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Zero-dependency RAII temp file guard with restrictive permissions on Unix.
struct TempFileGuard {
    path: PathBuf,
}

impl TempFileGuard {
    fn create(prefix: &str, contents: &[u8]) -> std::io::Result<Self> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let file_name = format!("{prefix}-{pid}-{nanos}-{seq}.tmp");
        let path = std::env::temp_dir().join(file_name);

        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&path)?;
        file.write_all(contents)?;
        file.flush()?;
        Ok(Self { path })
    }

    fn path(&self) -> &PathBuf {
        &self.path
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

pub fn normalize_language(raw: &str) -> Option<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "python" | "py" => Some("python"),
        "javascript" | "js" | "node" => Some("javascript"),
        "bash" | "sh" | "shell" => Some("bash"),
        "go" | "golang" => Some("go"),
        "racket" | "dsl" => Some("racket"),
        _ => None,
    }
}

/// Reads from an async stream up to `limit` bytes to prevent OOM from output floods.
/// Continues draining briefly after limit is reached so the child does not block on SIGPIPE.
async fn read_bounded<R: AsyncRead + Unpin>(
    mut reader: R,
    limit: usize,
) -> std::io::Result<(String, bool)> {
    let mut captured = Vec::with_capacity(limit.min(8192));
    let mut truncated = false;
    let mut buf = [0u8; 4096];

    loop {
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        if captured.len() < limit {
            let remaining = limit - captured.len();
            if n <= remaining {
                captured.extend_from_slice(&buf[..n]);
            } else {
                captured.extend_from_slice(&buf[..remaining]);
                truncated = true;
            }
        } else {
            truncated = true;
        }
    }

    Ok((String::from_utf8_lossy(&captured).into_owned(), truncated))
}

fn detect_sandbox_mode(configured: &str, stderr: &str) -> String {
    if stderr.contains("Falling back to local restricted execution") {
        "local-fallback".to_string()
    } else if configured == "local" {
        "local-fallback".to_string()
    } else {
        "docker".to_string()
    }
}

pub async fn run_code_sandboxed(
    cfg: &Config,
    semaphore: &Semaphore,
    req: ExecuteRequest,
) -> Result<ExecuteResponse, (axum::http::StatusCode, String)> {
    let lang = normalize_language(&req.language).ok_or_else(|| {
        (
            axum::http::StatusCode::BAD_REQUEST,
            format!(
                "Unsupported language '{}'. Allowed: python, javascript, bash, go, racket/dsl",
                req.language
            ),
        )
    })?;

    if req.code.trim().is_empty() {
        return Err((
            axum::http::StatusCode::BAD_REQUEST,
            "Code payload cannot be empty".to_string(),
        ));
    }
    if req.code.len() > cfg.max_code_bytes {
        return Err((
            axum::http::StatusCode::PAYLOAD_TOO_LARGE,
            format!(
                "Code size ({} bytes) exceeds limit ({} bytes)",
                req.code.len(),
                cfg.max_code_bytes
            ),
        ));
    }

    let stdin_data = req.stdin.unwrap_or_default();
    if stdin_data.len() > cfg.max_stdin_bytes {
        return Err((
            axum::http::StatusCode::PAYLOAD_TOO_LARGE,
            format!(
                "Stdin size ({} bytes) exceeds limit ({} bytes)",
                stdin_data.len(),
                cfg.max_stdin_bytes
            ),
        ));
    }

    if !cfg.sandbox_script_path.exists() {
        return Err((
            axum::http::StatusCode::INTERNAL_SERVER_ERROR,
            format!(
                "Sandbox script not found at '{}'",
                cfg.sandbox_script_path.display()
            ),
        ));
    }

    let requested_timeout = cfg.effective_timeout(req.timeout_sec);
    let timeout_sec = if lang == "go" {
        requested_timeout.max(10)
    } else {
        requested_timeout
    };
    let _permit = semaphore.acquire().await.map_err(|_| {
        (
            axum::http::StatusCode::SERVICE_UNAVAILABLE,
            "Execution queue closed".to_string(),
        )
    })?;

    let code_file = TempFileGuard::create("exec-code", req.code.as_bytes()).map_err(|e| {
        (
            axum::http::StatusCode::INTERNAL_SERVER_ERROR,
            format!("Failed to create temporary code file: {e}"),
        )
    })?;

    let stdin_file = if !stdin_data.is_empty() {
        Some(
            TempFileGuard::create("exec-stdin", stdin_data.as_bytes()).map_err(|e| {
                (
                    axum::http::StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Failed to create temporary stdin file: {e}"),
                )
            })?,
        )
    } else {
        None
    };

    let mut cmd = Command::new("bash");
    cmd.arg(&cfg.sandbox_script_path)
        .arg("--lang")
        .arg(lang)
        .arg("--file")
        .arg(code_file.path())
        .arg("--timeout")
        .arg(timeout_sec.to_string())
        .arg("--mode")
        .arg(&cfg.sandbox_mode)
        .env("RACKET_ENGINE_PATH", &cfg.racket_engine_path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    if let Some(ref sf) = stdin_file {
        cmd.arg("--stdin").arg(sf.path());
    }

    let started = Instant::now();
    let mut child = cmd.spawn().map_err(|e| {
        (
            axum::http::StatusCode::INTERNAL_SERVER_ERROR,
            format!("Failed to spawn sandbox runner: {e}"),
        )
    })?;

    let stdout_pipe = child.stdout.take().expect("stdout piped");
    let stderr_pipe = child.stderr.take().expect("stderr piped");
    let out_limit = cfg.max_output_bytes;

    let stdout_task = tokio::spawn(read_bounded(stdout_pipe, out_limit));
    let stderr_task = tokio::spawn(read_bounded(stderr_pipe, out_limit));

    // Give the script +3s grace period so its own `timeout` and Docker cleanup finish cleanly.
    let hard_wait = Duration::from_secs(timeout_sec + 3);
    let (status_opt, hard_timed_out) = match tokio::time::timeout(hard_wait, child.wait()).await {
        Ok(res) => (res.ok(), false),
        Err(_) => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            (None, true)
        }
    };

    // Guard pipe draining with a short timeout so orphaned grandchildren holding
    // stdout/stderr open cannot hang the HTTP response until the gateway times out.
    let drain_wait = Duration::from_secs(2);
    let (stdout, out_trunc) = match tokio::time::timeout(drain_wait, stdout_task).await {
        Ok(Ok(Ok(val))) => val,
        _ => (String::new(), false),
    };
    let (stderr, err_trunc) = match tokio::time::timeout(drain_wait, stderr_task).await {
        Ok(Ok(Ok(val))) => val,
        _ => (String::new(), false),
    };

    let duration_ms = started.elapsed().as_millis() as u64;
    let exit_code = status_opt.and_then(|s| s.code()).unwrap_or(if hard_timed_out { 124 } else { -1 });
    let timed_out = hard_timed_out || exit_code == 124;
    let mode = detect_sandbox_mode(&cfg.sandbox_mode, &stderr);
    let ok = !timed_out && exit_code == 0;
    let error = if timed_out {
        Some(format!("Execution timed out after {timeout_sec}s"))
    } else if exit_code != 0 {
        Some(format!("Process exited with status {exit_code}"))
    } else {
        None
    };

    Ok(ExecuteResponse {
        ok,
        language: lang.to_string(),
        stdout,
        stderr,
        exit_code,
        timed_out,
        truncated: out_trunc || err_trunc,
        duration_ms,
        mode,
        error,
    })
}

pub async fn run_dsl_eval(
    cfg: &Config,
    semaphore: &Semaphore,
    req: DslEvalRequest,
) -> Result<DslEvalResponse, (axum::http::StatusCode, String)> {
    if req.rule.trim().is_empty() {
        return Err((
            axum::http::StatusCode::BAD_REQUEST,
            "DSL rule cannot be empty".to_string(),
        ));
    }
    if req.rule.len() > cfg.max_code_bytes {
        return Err((
            axum::http::StatusCode::PAYLOAD_TOO_LARGE,
            format!(
                "DSL rule size ({} bytes) exceeds limit ({} bytes)",
                req.rule.len(),
                cfg.max_code_bytes
            ),
        ));
    }
    if !req.context.is_object() {
        return Err((
            axum::http::StatusCode::BAD_REQUEST,
            "DSL context must be a JSON object".to_string(),
        ));
    }
    if !cfg.racket_engine_path.exists() {
        return Err((
            axum::http::StatusCode::INTERNAL_SERVER_ERROR,
            format!(
                "Racket DSL engine not found at '{}'",
                cfg.racket_engine_path.display()
            ),
        ));
    }

    let timeout_sec = cfg.effective_timeout(req.timeout_sec);
    let memory_mb = cfg.effective_memory_mb(req.memory_mb);
    let payload_bytes = serde_json::to_vec(&json!({
        "rule": req.rule,
        "context": req.context,
        "timeout_sec": timeout_sec,
        "memory_mb": memory_mb
    }))
    .map_err(|e| {
        (
            axum::http::StatusCode::BAD_REQUEST,
            format!("Failed to serialize DSL payload: {e}"),
        )
    })?;

    if payload_bytes.len() > cfg.max_code_bytes + cfg.max_stdin_bytes {
        return Err((
            axum::http::StatusCode::PAYLOAD_TOO_LARGE,
            "Combined DSL rule and context payload exceeds size limit".to_string(),
        ));
    }

    let _permit = semaphore.acquire().await.map_err(|_| {
        (
            axum::http::StatusCode::SERVICE_UNAVAILABLE,
            "Execution queue closed".to_string(),
        )
    })?;

    let started = Instant::now();
    let mut child = match Command::new(&cfg.racket_bin)
        .arg(&cfg.racket_engine_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            let duration_ms = started.elapsed().as_millis() as u64;
            return Ok(DslEvalResponse {
                ok: false,
                result: None,
                result_type: None,
                error: Some(format!(
                    "Racket runtime '{}' is unavailable: {e}",
                    cfg.racket_bin
                )),
                error_kind: Some("runtime".to_string()),
                stdout: String::new(),
                stderr: e.to_string(),
                exit_code: 127,
                timed_out: false,
                duration_ms,
                engine: "racket-sandbox-dsl/1.0".to_string(),
            });
        }
    };

    if let Some(mut stdin_pipe) = child.stdin.take() {
        let _ = stdin_pipe.write_all(&payload_bytes).await;
        let _ = stdin_pipe.shutdown().await;
    }

    let stdout_pipe = child.stdout.take().expect("stdout piped");
    let stderr_pipe = child.stderr.take().expect("stderr piped");
    let out_limit = cfg.max_output_bytes;

    let stdout_task = tokio::spawn(read_bounded(stdout_pipe, out_limit));
    let stderr_task = tokio::spawn(read_bounded(stderr_pipe, out_limit));

    let hard_wait = Duration::from_secs(timeout_sec + 2);
    let (status_opt, timed_out) = match tokio::time::timeout(hard_wait, child.wait()).await {
        Ok(res) => (res.ok(), false),
        Err(_) => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            (None, true)
        }
    };

    let (stdout, _) = stdout_task
        .await
        .ok()
        .and_then(|r| r.ok())
        .unwrap_or_default();
    let (stderr, _) = stderr_task
        .await
        .ok()
        .and_then(|r| r.ok())
        .unwrap_or_default();
    let duration_ms = started.elapsed().as_millis() as u64;
    let exit_code = status_opt.and_then(|s| s.code()).unwrap_or(if timed_out { 124 } else { -1 });

    if timed_out {
        return Ok(DslEvalResponse {
            ok: false,
            result: None,
            result_type: None,
            error: Some(format!("DSL evaluation timed out after {timeout_sec}s")),
            error_kind: Some("timeout".to_string()),
            stdout,
            stderr,
            exit_code: 124,
            timed_out: true,
            duration_ms,
            engine: "racket-sandbox-dsl/1.0".to_string(),
        });
    }

    // Parse structured JSON envelope emitted by `rule_engine.rkt`
    if let Ok(parsed) = serde_json::from_str::<Value>(stdout.trim()) {
        let ok = parsed.get("ok").and_then(Value::as_bool).unwrap_or(false);
        let result = parsed.get("result").cloned();
        let result_type = parsed.get("type").and_then(Value::as_str).map(String::from);
        let error = parsed.get("error").and_then(Value::as_str).map(String::from);
        let error_kind = parsed
            .get("error_kind")
            .and_then(Value::as_str)
            .map(String::from);
        let engine = parsed
            .get("engine")
            .and_then(Value::as_str)
            .unwrap_or("racket-sandbox-dsl/1.0")
            .to_string();
        return Ok(DslEvalResponse {
            ok,
            result,
            result_type,
            error,
            error_kind,
            stdout,
            stderr,
            exit_code,
            timed_out: false,
            duration_ms,
            engine,
        });
    }

    Ok(DslEvalResponse {
        ok: false,
        result: None,
        result_type: None,
        error: Some("Failed to parse JSON output from Racket DSL engine".to_string()),
        error_kind: Some("runtime".to_string()),
        stdout,
        stderr,
        exit_code,
        timed_out: false,
        duration_ms,
        engine: "racket-sandbox-dsl/1.0".to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_normalize_language() {
        assert_eq!(normalize_language("python"), Some("python"));
        assert_eq!(normalize_language("PY"), Some("python"));
        assert_eq!(normalize_language("js"), Some("javascript"));
        assert_eq!(normalize_language("JavaScript"), Some("javascript"));
        assert_eq!(normalize_language("sh"), Some("bash"));
        assert_eq!(normalize_language("golang"), Some("go"));
        assert_eq!(normalize_language("DSL"), Some("racket"));
        assert_eq!(normalize_language("ruby"), None);
    }

    #[test]
    fn test_detect_sandbox_mode() {
        assert_eq!(detect_sandbox_mode("auto", "hello"), "docker");
        assert_eq!(
            detect_sandbox_mode("auto", "[SANDBOX][WARN] Falling back to local restricted execution"),
            "local-fallback"
        );
        assert_eq!(detect_sandbox_mode("local", ""), "local-fallback");
    }

    #[tokio::test]
    async fn test_read_bounded_truncates() {
        let data = b"0123456789abcdef";
        let (out, truncated) = read_bounded(&data[..], 10).await.unwrap();
        assert_eq!(out, "0123456789");
        assert!(truncated);
    }
}
