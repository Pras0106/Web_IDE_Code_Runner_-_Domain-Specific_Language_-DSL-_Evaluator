package server

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"web-ide/gateway-go/internal/config"
	"web-ide/gateway-go/internal/templates"
	"web-ide/gateway-go/internal/ws"
)

type Server struct {
	cfg    config.Config
	hub    *ws.Hub
	client *http.Client
	mux    *http.ServeMux
}

type ExecuteRequest struct {
	Language   string `json:"language"`
	Code       string `json:"code"`
	Stdin      string `json:"stdin,omitempty"`
	TimeoutSec *int   `json:"timeout_sec,omitempty"`
}

type ExecuteResponse struct {
	Ok         bool   `json:"ok"`
	Language   string `json:"language"`
	Stdout     string `json:"stdout"`
	Stderr     string `json:"stderr"`
	ExitCode   int    `json:"exit_code"`
	TimedOut   bool   `json:"timed_out"`
	Truncated  bool   `json:"truncated"`
	DurationMs int64  `json:"duration_ms"`
	Mode       string `json:"mode"`
	Error      string `json:"error,omitempty"`
}

type DslEvalRequest struct {
	Rule       string          `json:"rule"`
	Context    json.RawMessage `json:"context,omitempty"`
	TimeoutSec *int            `json:"timeout_sec,omitempty"`
	MemoryMB   *int            `json:"memory_mb,omitempty"`
}

type DslEvalResponse struct {
	Ok         bool            `json:"ok"`
	Result     json.RawMessage `json:"result,omitempty"`
	Type       string          `json:"type,omitempty"`
	Error      string          `json:"error,omitempty"`
	ErrorKind  string          `json:"error_kind,omitempty"`
	Stdout     string          `json:"stdout"`
	Stderr     string          `json:"stderr"`
	ExitCode   int             `json:"exit_code"`
	TimedOut   bool            `json:"timed_out"`
	DurationMs int64           `json:"duration_ms"`
	Engine     string          `json:"engine"`
}

func New(cfg config.Config, hub *ws.Hub) *Server {
	s := &Server{
		cfg: cfg,
		hub: hub,
		client: &http.Client{
			Timeout: cfg.ExecutorTimeout,
		},
		mux: http.NewServeMux(),
	}
	s.routes()
	return s
}

func (s *Server) routes() {
	s.mux.HandleFunc("GET /health", s.handleHealth)
	s.mux.HandleFunc("GET /api/v1/templates", s.handleTemplates)
	s.mux.HandleFunc("POST /api/v1/execute", s.handleExecute)
	s.mux.HandleFunc("POST /api/v1/dsl/eval", s.handleDSLEval)
	s.mux.HandleFunc("GET /ws/terminal", s.handleWS)
}

func (s *Server) Handler() http.Handler {
	return s.corsMiddleware(s.mux)
}

func (s *Server) corsMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := r.Header.Get("Origin")
		if origin != "" && s.cfg.IsOriginAllowed(origin) {
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Set("Vary", "Origin")
		} else if len(s.cfg.AllowedOrigins) > 0 && origin == "" {
			w.Header().Set("Access-Control-Allow-Origin", s.cfg.AllowedOrigins[0])
		}
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization")
		w.Header().Set("Access-Control-Max-Age", "3600")

		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 1500*time.Millisecond)
	defer cancel()

	executorStatus := "unreachable"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.cfg.ExecutorURL+"/health", nil)
	if err == nil {
		resp, err := s.client.Do(req)
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				executorStatus = "ok"
			} else {
				executorStatus = fmt.Sprintf("http-%d", resp.StatusCode)
			}
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"status":          "ok",
		"service":         "gateway-go",
		"executor_url":    s.cfg.ExecutorURL,
		"executor_status": executorStatus,
		"ws_clients":      s.hub.ClientCount(),
	})
}

func (s *Server) handleTemplates(w http.ResponseWriter, r *http.Request) {
	lang := r.URL.Query().Get("language")
	items := templates.List(lang)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"count":     len(items),
		"templates": items,
	})
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	origin := r.Header.Get("Origin")
	if !s.cfg.IsOriginAllowed(origin) {
		http.Error(w, "Origin not allowed", http.StatusForbidden)
		return
	}
	s.hub.ServeWS(w, r)
}

func (s *Server) handleExecute(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, s.cfg.MaxBodyBytes)
	var req ExecuteRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"ok":    false,
			"error": fmt.Sprintf("Invalid JSON request: %v", err),
		})
		return
	}

	req.Language = strings.TrimSpace(req.Language)
	if req.Language == "" || strings.TrimSpace(req.Code) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"ok":    false,
			"error": "Fields 'language' and 'code' are required",
		})
		return
	}

	s.hub.Broadcast(ws.Event{
		Type:     "status",
		Language: req.Language,
		Stream:   "system",
		Data:     fmt.Sprintf("Running %s code in sandbox...", req.Language),
	})

	status, body, err := s.forwardJSON(r.Context(), "/execute", req)
	if err != nil {
		msg := fmt.Sprintf("Executor worker unavailable: %v", err)
		s.hub.Broadcast(ws.Event{
			Type:     "error",
			Language: req.Language,
			Stream:   "stderr",
			Data:     msg,
		})
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"ok":    false,
			"error": msg,
		})
		return
	}

	if status != http.StatusOK {
		s.hub.Broadcast(ws.Event{
			Type:     "error",
			Language: req.Language,
			Stream:   "stderr",
			Data:     string(body),
		})
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(body)
		return
	}

	var execResp ExecuteResponse
	if err := json.Unmarshal(body, &execResp); err == nil {
		if execResp.Stdout != "" {
			s.hub.Broadcast(ws.Event{
				Type:     "stdout",
				Language: execResp.Language,
				Stream:   "stdout",
				Data:     execResp.Stdout,
				Mode:     execResp.Mode,
			})
		}
		if execResp.Stderr != "" {
			s.hub.Broadcast(ws.Event{
				Type:     "stderr",
				Language: execResp.Language,
				Stream:   "stderr",
				Data:     execResp.Stderr,
				Mode:     execResp.Mode,
			})
		}
		exitCode := execResp.ExitCode
		dur := execResp.DurationMs
		s.hub.Broadcast(ws.Event{
			Type:       "done",
			Language:   execResp.Language,
			Stream:     "system",
			Data:       fmt.Sprintf("Finished with exit_code=%d in %dms (mode=%s)", execResp.ExitCode, execResp.DurationMs, execResp.Mode),
			ExitCode:   &exitCode,
			DurationMs: &dur,
			TimedOut:   execResp.TimedOut,
			Mode:       execResp.Mode,
		})
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

func (s *Server) handleDSLEval(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, s.cfg.MaxBodyBytes)
	var req DslEvalRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"ok":    false,
			"error": fmt.Sprintf("Invalid JSON request: %v", err),
		})
		return
	}

	if strings.TrimSpace(req.Rule) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"ok":    false,
			"error": "Field 'rule' is required",
		})
		return
	}
	if len(bytes.TrimSpace(req.Context)) == 0 {
		req.Context = json.RawMessage(`{}`)
	}

	s.hub.Broadcast(ws.Event{
		Type:     "status",
		Language: "dsl",
		Stream:   "system",
		Data:     "Evaluating Racket DSL rule...",
	})

	status, body, err := s.forwardJSON(r.Context(), "/execute/dsl", req)
	if err != nil {
		msg := fmt.Sprintf("Executor worker unavailable: %v", err)
		s.hub.Broadcast(ws.Event{
			Type:     "error",
			Language: "dsl",
			Stream:   "stderr",
			Data:     msg,
		})
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"ok":    false,
			"error": msg,
		})
		return
	}

	if status != http.StatusOK {
		s.hub.Broadcast(ws.Event{
			Type:     "error",
			Language: "dsl",
			Stream:   "stderr",
			Data:     string(body),
		})
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(body)
		return
	}

	var dslResp DslEvalResponse
	if err := json.Unmarshal(body, &dslResp); err == nil {
		if dslResp.Ok {
			s.hub.Broadcast(ws.Event{
				Type:     "result",
				Language: "dsl",
				Stream:   "stdout",
				Data:     string(dslResp.Result),
				Mode:     dslResp.Engine,
			})
		} else {
			errMsg := dslResp.Error
			if dslResp.ErrorKind != "" {
				errMsg = fmt.Sprintf("[%s] %s", dslResp.ErrorKind, dslResp.Error)
			}
			s.hub.Broadcast(ws.Event{
				Type:     "error",
				Language: "dsl",
				Stream:   "stderr",
				Data:     errMsg,
				Mode:     dslResp.Engine,
			})
		}
		exitCode := dslResp.ExitCode
		dur := dslResp.DurationMs
		s.hub.Broadcast(ws.Event{
			Type:       "done",
			Language:   "dsl",
			Stream:     "system",
			Data:       fmt.Sprintf("DSL eval finished in %dms (exit_code=%d)", dslResp.DurationMs, dslResp.ExitCode),
			ExitCode:   &exitCode,
			DurationMs: &dur,
			TimedOut:   dslResp.TimedOut,
			Mode:       dslResp.Engine,
		})
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

func (s *Server) forwardJSON(ctx context.Context, path string, payload any) (int, []byte, error) {
	encoded, err := json.Marshal(payload)
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.cfg.ExecutorURL+path, bytes.NewReader(encoded))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := s.client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	if err != nil {
		return 0, nil, err
	}
	return resp.StatusCode, body, nil
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
