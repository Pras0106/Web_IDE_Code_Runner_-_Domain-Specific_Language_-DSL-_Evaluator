const API_BASE = (import.meta.env.VITE_API_URL || "http://localhost:8080").replace(/\/$/, "");
const WS_URL =
  import.meta.env.VITE_WS_URL ||
  API_BASE.replace(/^http/i, "ws") + "/ws/terminal";

export async function fetchHealth() {
  const res = await fetch(`${API_BASE}/health`);
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return res.json();
}

export async function fetchTemplates() {
  const res = await fetch(`${API_BASE}/api/v1/templates`);
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  const data = await res.json();
  return Array.isArray(data.templates) ? data.templates : [];
}

export async function executeCode({ language, code, stdin, timeout_sec }) {
  const res = await fetch(`${API_BASE}/api/v1/execute`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      language,
      code,
      stdin: stdin || "",
      timeout_sec: Number(timeout_sec) || 3,
    }),
  });
  const data = await res.json().catch(() => ({ ok: false, error: `HTTP ${res.status}` }));
  return { status: res.status, data };
}

export async function evaluateDSL({ rule, context, timeout_sec }) {
  const res = await fetch(`${API_BASE}/api/v1/dsl/eval`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      rule,
      context,
      timeout_sec: Number(timeout_sec) || 3,
    }),
  });
  const data = await res.json().catch(() => ({ ok: false, error: `HTTP ${res.status}` }));
  return { status: res.status, data };
}

export function connectTerminalWS({ onEvent, onStatus }) {
  let ws = null;
  let closedByUser = false;
  let reconnectTimer = null;

  function connect() {
    if (closedByUser) return;
    onStatus("connecting");
    try {
      ws = new WebSocket(WS_URL);
    } catch {
      onStatus("offline");
      scheduleReconnect();
      return;
    }

    ws.addEventListener("open", () => {
      onStatus("online");
    });

    ws.addEventListener("message", (event) => {
      try {
        const parsed = JSON.parse(event.data);
        onEvent(parsed);
      } catch {
        onEvent({ type: "stdout", data: String(event.data) });
      }
    });

    ws.addEventListener("close", () => {
      if (!closedByUser) {
        onStatus("offline");
        scheduleReconnect();
      }
    });

    ws.addEventListener("error", () => {
      onStatus("offline");
    });
  }

  function scheduleReconnect() {
    if (reconnectTimer) clearTimeout(reconnectTimer);
    reconnectTimer = setTimeout(connect, 3000);
  }

  connect();

  return () => {
    closedByUser = true;
    if (reconnectTimer) clearTimeout(reconnectTimer);
    if (ws) ws.close();
  };
}
