# Web IDE, Code Runner & Racket DSL Evaluator

## Demonstrasi

https://github.com/user-attachments/assets/d0a68738-6795-4f9d-8a02-995c7d47024a

Monorepo terintegrasi yang menggabungkan **5 teknologi** untuk menjalankan kode multi-bahasa secara terisolasi dan mengevaluasi aturan bisnis (*business rules* / *formulas*) melalui DSL Racket berbasis S-expression yang aman.

## Arsitektur Sistem

```mermaid
flowchart LR
    UI["web-ide-js\nVite + Monaco + xterm.js\n(:5173)"] -->|REST / WebSocket| GW["gateway-go\nGo 1.22 API Gateway & WS Broker\n(:8080)"]
    GW -->|POST /execute, /execute/dsl| RS["executor-rust\nTokio + Axum + Serde\n(:8081)"]
    RS -->|Subprocess + Timeout| SBX["sandbox-scripts/\nsandbox-run.sh"]
    RS -->|Stdin JSON| RKT["dsl-engine-racket/\nrule_engine.rkt"]
    SBX -->|Docker isolated / local fallback| RUN["Runner Containers\n(Python, JS, Bash, Go, Racket)"]
```

## Struktur Monorepo

| Direktori / File | Teknologi | Port | Peran |
| --- | --- | --- | --- |
| `dsl-engine-racket/` | Racket 8.x (`racket/sandbox`) | — | Evaluator DSL bisnis & finansial berbasis whitelist ketat (`rule_engine.rkt`, `tests.rkt`). |
| `sandbox-scripts/` | Bash + Docker | — | Runner terisolasi (`sandbox-run.sh`), pembersih container/temp (`cleanup-sandboxes.sh`), builder image (`build-runner-images.sh`). |
| `executor-rust/` | Rust (Tokio, Axum, Serde) | `:8081` | Worker eksekusi *memory-safe* dengan *semaphore*, RAII temp files, batas output, dan *timeout enforcement*. |
| `gateway-go/` | Go 1.22+ (stdlib) | `:8080` | API Gateway REST (`/api/v1/execute`, `/api/v1/dsl/eval`, `/api/v1/templates`), CORS, dan WebSocket broker `/ws/terminal`. |
| `web-ide-js/` | Vite + Monaco + xterm.js + Tailwind | `:5173` | Web IDE dark-theme dengan *template explorer*, custom syntax highlighting `racket-dsl`, panel JSON context, dan terminal berwarna. |
| `smoke-test.sh` | Bash | — | Suite pengujian cepat keamanan sandbox, syntax, unit test, dan opsi `--live`. |

## Prasyarat

- **Linux / macOS** (direkomendasikan Linux dengan Docker aktif untuk isolasi container penuh)
- **Bash** 5+, **Docker** (opsional jika menggunakan fallback lokal)
- **Racket** 8.x (untuk mengevaluasi DSL & menjalankan `tests.rkt`)
- **Rust & Cargo** 1.75+ (untuk `executor-rust/`)
- **Go** 1.22+ (untuk `gateway-go/`)
- **Node.js** 18+ & **npm** (untuk `web-ide-js/`)

## Cara Menjalankan Ekosistem

### 1. (Opsional tapi Direkomendasikan) Bangun Docker Runner Images

```bash
chmod +x sandbox-scripts/*.sh smoke-test.sh
./sandbox-scripts/build-runner-images.sh all
```

> Jika Docker belum aktif atau image belum dibangun, `sandbox-run.sh` (pada `SANDBOX_MODE=auto`) akan otomatis beralih ke mode fallback lokal dengan peringatan `[SANDBOX][WARN]` ke `stderr`.

### 2. Jalankan Rust Sandboxed Execution Worker (`:8081`)

```bash
cd executor-rust
EXECUTOR_PORT=8081 \
SANDBOX_SCRIPT_PATH=../sandbox-scripts/sandbox-run.sh \
RACKET_ENGINE_PATH=../dsl-engine-racket/rule_engine.rkt \
cargo run
```

### 3. Jalankan Golang API Gateway & WebSocket Broker (`:8080`)

Buka terminal baru:

```bash
cd gateway-go
GATEWAY_PORT=8080 \
EXECUTOR_URL=http://localhost:8081 \
ALLOWED_ORIGIN=http://localhost:5173 \
go run .
```

### 4. Jalankan JavaScript Web IDE (`:5173`)

Buka terminal baru:

```bash
cd web-ide-js
npm install
npm run dev
```

Akses Web IDE di browser: **http://localhost:5173**

## Ringkasan API Endpoint

### Gateway (`:8080`)
- `GET /health` — Status gateway, konektivitas ke `:8081`, dan jumlah client WebSocket.
- `GET /api/v1/templates[?language=dsl|python|javascript|bash|go]` — Daftar preset kode & aturan bisnis.
- `POST /api/v1/execute` — Body: `{ "language": "python", "code": "print(1)", "stdin": "", "timeout_sec": 3 }`.
- `POST /api/v1/dsl/eval` — Body: `{ "rule": "(discount amount 20)", "context": { "amount": 1000 }, "timeout_sec": 3 }`.
- `GET /ws/terminal` — Stream JSON real-time (`connected`, `status`, `stdout`, `stderr`, `result`, `done`, `error`).

### Rust Worker (`:8081`)
- `GET /health`
- `POST /execute`
- `POST /execute/dsl` (alias: `POST /dsl/eval`)

## Keamanan & Isolasi

1. **Racket DSL Sandbox (`rule_engine.rkt`):**
   - Tidak pernah memanggil `eval` Racket; hanya mengeksekusi AST melalui tabel whitelist murni.
   - Reader extensions (`#lang`, `#reader`, compiled bytecode, quasiquote) dinonaktifkan.
   - Identifier berbahaya (`system`, `file->string`, `tcp-connect`, `require`, `eval`, `getenv`, `ffi-*`, `unsafe-*`, dll.) ditolak dengan `error_kind: "security"`.
   - Dibungkus `racket/sandbox` (`call-with-limits`) plus batas `max-eval-depth` (128), `max-eval-steps` (50.000), dan `max-exponent` (10.000).
2. **Docker Isolation (`sandbox-run.sh`):**
   - `--rm --init --network none --cpus=0.5 --memory=128m --memory-swap=128m --pids-limit=64 --read-only --cap-drop ALL --security-opt no-new-privileges:true --user 65534:65534 --tmpfs /tmp:rw,nosuid,size=32m`.
   - Hard timeout maksimal `5` detik dan pembersihan otomatis container/temp dir saat keluar.
3. **Pembersihan Manual:**
   ```bash
   ./sandbox-scripts/cleanup-sandboxes.sh --dry-run
   ./sandbox-scripts/cleanup-sandboxes.sh --all
   ```

## Environment Variables

| Variabel | Default | Layanan |
| --- | --- | --- |
| `SANDBOX_MODE` | `auto` (`auto`/`docker`/`local`) | Bash / Rust |
| `SANDBOX_SCRIPT_PATH` | `../sandbox-scripts/sandbox-run.sh` | Rust |
| `RACKET_ENGINE_PATH` | `../dsl-engine-racket/rule_engine.rkt` | Bash / Rust |
| `RACKET_BIN` | `racket` | Rust |
| `EXECUTOR_PORT` | `8081` | Rust |
| `MAX_CONCURRENT_JOBS` | `8` | Rust |
| `GATEWAY_PORT` | `8080` | Go |
| `EXECUTOR_URL` | `http://localhost:8081` | Go |
| `ALLOWED_ORIGIN` | `http://localhost:5173` | Go |
| `VITE_API_URL` | `http://localhost:8080` | Web IDE |

## Pengujian (`smoke-test.sh`)

```bash
# Pengujian offline (syntax, sandbox timeout, unit test Rust & Go, keamanan Racket jika terpasang)
./smoke-test.sh

# Sertakan pengecekan service live pada :8080 dan :8081
./smoke-test.sh --live
```
