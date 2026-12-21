package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"web-ide/gateway-go/internal/config"
	"web-ide/gateway-go/internal/ws"
)

func newTestServer(executorURL string) *Server {
	cfg := config.Config{
		Host:            "127.0.0.1",
		Port:            "8080",
		ExecutorURL:     executorURL,
		AllowedOrigins:  []string{"http://localhost:5173"},
		ExecutorTimeout: 5 * time.Second,
		MaxBodyBytes:    256 * 1024,
	}
	return New(cfg, ws.NewHub())
}

func TestTemplatesEndpoint(t *testing.T) {
	srv := newTestServer("http://127.0.0.1:1")
	req := httptest.NewRequest(http.MethodGet, "/api/v1/templates?language=dsl", nil)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	var body map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("invalid json: %v", err)
	}
	if count, ok := body["count"].(float64); !ok || count < 1 {
		t.Fatalf("expected at least 1 dsl template, got %v", body["count"])
	}
}

func TestCORSPreflight(t *testing.T) {
	srv := newTestServer("http://127.0.0.1:1")
	req := httptest.NewRequest(http.MethodOptions, "/api/v1/execute", nil)
	req.Header.Set("Origin", "http://localhost:5173")
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusNoContent {
		t.Fatalf("expected 204, got %d", rec.Code)
	}
	if got := rec.Header().Get("Access-Control-Allow-Origin"); got != "http://localhost:5173" {
		t.Fatalf("unexpected allow-origin header: %q", got)
	}
}

func TestExecuteForwardsToExecutor(t *testing.T) {
	mockExecutor := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/execute" {
			t.Errorf("unexpected path: %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true,"language":"python","stdout":"42\n","stderr":"","exit_code":0,"timed_out":false,"truncated":false,"duration_ms":15,"mode":"docker"}`))
	}))
	defer mockExecutor.Close()

	srv := newTestServer(mockExecutor.URL)
	payload := []byte(`{"language":"python","code":"print(42)"}`)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/execute", bytes.NewReader(payload))
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	var resp ExecuteResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("invalid json: %v", err)
	}
	if !resp.Ok || resp.Stdout != "42\n" || resp.DurationMs != 15 {
		t.Fatalf("unexpected response: %+v", resp)
	}
}

func TestDSLEvalForwardsToExecutor(t *testing.T) {
	mockExecutor := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/execute/dsl" {
			t.Errorf("unexpected path: %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true,"result":1200,"type":"number","stdout":"","stderr":"","exit_code":0,"timed_out":false,"duration_ms":4,"engine":"racket-sandbox-dsl/1.0"}`))
	}))
	defer mockExecutor.Close()

	srv := newTestServer(mockExecutor.URL)
	payload := []byte(`{"rule":"(discount amount 20)","context":{"amount":1500}}`)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/dsl/eval", bytes.NewReader(payload))
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	var resp DslEvalResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("invalid json: %v", err)
	}
	if !resp.Ok || string(resp.Result) != "1200" {
		t.Fatalf("unexpected dsl response: %+v", resp)
	}
}
