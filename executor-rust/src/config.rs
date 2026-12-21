use std::env;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct Config {
    pub host: String,
    pub port: u16,
    pub sandbox_script_path: PathBuf,
    pub racket_engine_path: PathBuf,
    pub racket_bin: String,
    pub sandbox_mode: String,
    pub max_code_bytes: usize,
    pub max_stdin_bytes: usize,
    pub max_output_bytes: usize,
    pub default_timeout_sec: u64,
    pub max_timeout_sec: u64,
    pub default_memory_mb: u64,
    pub max_concurrent_jobs: usize,
}

impl Config {
    pub fn from_env() -> Self {
        let host = env::var("EXECUTOR_HOST").unwrap_or_else(|_| "0.0.0.0".to_string());
        let port = parse_env_u16("EXECUTOR_PORT", 8081);

        let sandbox_script_path = env::var("SANDBOX_SCRIPT_PATH")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("../sandbox-scripts/sandbox-run.sh"));

        let racket_engine_path = env::var("RACKET_ENGINE_PATH")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("../dsl-engine-racket/rule_engine.rkt"));

        let racket_bin = env::var("RACKET_BIN").unwrap_or_else(|_| "racket".to_string());
        let sandbox_mode = env::var("SANDBOX_MODE").unwrap_or_else(|_| "auto".to_string());

        let max_code_bytes = parse_env_usize("MAX_CODE_BYTES", 64 * 1024);
        let max_stdin_bytes = parse_env_usize("MAX_STDIN_BYTES", 32 * 1024);
        let max_output_bytes = parse_env_usize("MAX_OUTPUT_BYTES", 64 * 1024);

        let max_timeout_sec = parse_env_u64("MAX_TIMEOUT_SEC", 5).clamp(1, 30);
        let default_timeout_sec =
            parse_env_u64("DEFAULT_TIMEOUT_SEC", max_timeout_sec).clamp(1, max_timeout_sec);
        let default_memory_mb = parse_env_u64("DEFAULT_MEMORY_MB", 64).clamp(16, 128);
        let max_concurrent_jobs = parse_env_usize("MAX_CONCURRENT_JOBS", 8).clamp(1, 64);

        Self {
            host,
            port,
            sandbox_script_path,
            racket_engine_path,
            racket_bin,
            sandbox_mode,
            max_code_bytes,
            max_stdin_bytes,
            max_output_bytes,
            default_timeout_sec,
            max_timeout_sec,
            default_memory_mb,
            max_concurrent_jobs,
        }
    }

    pub fn effective_timeout(&self, requested: Option<u64>) -> u64 {
        requested
            .unwrap_or(self.default_timeout_sec)
            .clamp(1, self.max_timeout_sec)
    }

    pub fn effective_memory_mb(&self, requested: Option<u64>) -> u64 {
        requested.unwrap_or(self.default_memory_mb).clamp(16, 128)
    }
}

fn parse_env_u16(key: &str, default: u16) -> u16 {
    env::var(key)
        .ok()
        .and_then(|v| v.trim().parse::<u16>().ok())
        .unwrap_or(default)
}

fn parse_env_u64(key: &str, default: u64) -> u64 {
    env::var(key)
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .unwrap_or(default)
}

fn parse_env_usize(key: &str, default: usize) -> usize {
    env::var(key)
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
        .unwrap_or(default)
}
