mod config;
mod models;
mod runner;

use std::net::SocketAddr;
use std::sync::Arc;

use axum::{
    extract::{DefaultBodyLimit, State},
    http::StatusCode,
    response::IntoResponse,
    routing::{get, post},
    Json, Router,
};
use serde_json::json;
use tokio::sync::Semaphore;
use tracing::info;

use crate::config::Config;
use crate::models::{DslEvalRequest, ExecuteRequest, HealthResponse};
use crate::runner::{run_code_sandboxed, run_dsl_eval};

struct AppState {
    config: Config,
    semaphore: Semaphore,
}

async fn health(State(state): State<Arc<AppState>>) -> Json<HealthResponse> {
    Json(HealthResponse {
        status: "ok",
        service: "executor-rust",
        version: env!("CARGO_PKG_VERSION"),
        sandbox_mode: state.config.sandbox_mode.clone(),
        sandbox_script_exists: state.config.sandbox_script_path.exists(),
        racket_engine_exists: state.config.racket_engine_path.exists(),
        max_timeout_sec: state.config.max_timeout_sec,
        max_concurrent_jobs: state.config.max_concurrent_jobs,
    })
}

async fn execute_handler(
    State(state): State<Arc<AppState>>,
    Json(payload): Json<ExecuteRequest>,
) -> impl IntoResponse {
    match run_code_sandboxed(&state.config, &state.semaphore, payload).await {
        Ok(resp) => (StatusCode::OK, Json(json!(resp))),
        Err((status, msg)) => (
            status,
            Json(json!({
                "ok": false,
                "error": msg
            })),
        ),
    }
}

async fn dsl_eval_handler(
    State(state): State<Arc<AppState>>,
    Json(payload): Json<DslEvalRequest>,
) -> impl IntoResponse {
    match run_dsl_eval(&state.config, &state.semaphore, payload).await {
        Ok(resp) => (StatusCode::OK, Json(json!(resp))),
        Err((status, msg)) => (
            status,
            Json(json!({
                "ok": false,
                "error": msg
            })),
        ),
    }
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "executor_rust=info".into()),
        )
        .init();

    let cfg = Config::from_env();
    let addr: SocketAddr = format!("{}:{}", cfg.host, cfg.port)
        .parse()
        .expect("Invalid EXECUTOR_HOST / EXECUTOR_PORT");

    info!(
        "Starting executor-rust on {} (mode={}, script={}, racket_engine={}, max_jobs={})",
        addr,
        cfg.sandbox_mode,
        cfg.sandbox_script_path.display(),
        cfg.racket_engine_path.display(),
        cfg.max_concurrent_jobs
    );

    let state = Arc::new(AppState {
        semaphore: Semaphore::new(cfg.max_concurrent_jobs),
        config: cfg,
    });

    let app = Router::new()
        .route("/health", get(health))
        .route("/execute", post(execute_handler))
        .route("/execute/dsl", post(dsl_eval_handler))
        .route("/dsl/eval", post(dsl_eval_handler))
        .layer(DefaultBodyLimit::max(256 * 1024))
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("Failed to bind executor-rust TCP listener");

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await
        .expect("Server error");
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };

    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
    info!("Shutdown signal received, stopping executor-rust gracefully...");
}
