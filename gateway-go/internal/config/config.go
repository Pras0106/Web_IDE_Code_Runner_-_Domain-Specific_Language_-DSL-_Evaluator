package config

import (
	"os"
	"strconv"
	"strings"
	"time"
)

type Config struct {
	Host            string
	Port            string
	ExecutorURL     string
	AllowedOrigins  []string
	ExecutorTimeout time.Duration
	MaxBodyBytes    int64
}

func Load() Config {
	host := getEnv("GATEWAY_HOST", "0.0.0.0")
	port := getEnv("GATEWAY_PORT", "8080")
	executorURL := strings.TrimRight(getEnv("EXECUTOR_URL", "http://localhost:8081"), "/")
	originEnv := getEnv("ALLOWED_ORIGIN", "http://localhost:5173")

	var origins []string
	for _, o := range strings.Split(originEnv, ",") {
		trimmed := strings.TrimSpace(o)
		if trimmed != "" {
			origins = append(origins, trimmed)
		}
	}
	if len(origins) == 0 {
		origins = []string{"http://localhost:5173"}
	}

	timeoutSec := getEnvInt("EXECUTOR_TIMEOUT_SEC", 20)
	if timeoutSec < 1 {
		timeoutSec = 20
	}

	return Config{
		Host:            host,
		Port:            port,
		ExecutorURL:     executorURL,
		AllowedOrigins:  origins,
		ExecutorTimeout: time.Duration(timeoutSec) * time.Second,
		MaxBodyBytes:    256 * 1024,
	}
}

func (c Config) IsOriginAllowed(origin string) bool {
	if origin == "" {
		return true
	}
	for _, allowed := range c.AllowedOrigins {
		if allowed == "*" || allowed == origin {
			return true
		}
	}
	return false
}

func getEnv(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func getEnvInt(key string, fallback int) int {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return fallback
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return fallback
	}
	return n
}
