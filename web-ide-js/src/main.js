import "./style.css";
import * as monaco from "monaco-editor";
import editorWorker from "monaco-editor/esm/vs/editor/editor.worker?worker";
import jsonWorker from "monaco-editor/esm/vs/language/json/json.worker?worker";

import { registerRacketDSL, DSL_LANGUAGE_ID } from "./dsl-language.js";
import { FALLBACK_TEMPLATES } from "./fallback-templates.js";
import { createTerminal } from "./terminal.js";
import {
  connectTerminalWS,
  evaluateDSL,
  executeCode,
  fetchHealth,
  fetchTemplates,
} from "./api.js";

// Configure Monaco web workers for Vite bundling
self.MonacoEnvironment = {
  getWorker(_, label) {
    if (label === "json") {
      return new jsonWorker();
    }
    return new editorWorker();
  },
};

registerRacketDSL(monaco);

const MONACO_LANG_MAP = {
  dsl: DSL_LANGUAGE_ID,
  python: "python",
  javascript: "javascript",
  bash: "shell",
  go: "go",
};

const LANG_LABEL_MAP = {
  dsl: "DSL",
  python: "PY",
  javascript: "JS",
  bash: "SH",
  go: "GO",
};

// DOM References
const langSelect = document.getElementById("lang-select");
const timeoutSelect = document.getElementById("timeout-select");
const runBtn = document.getElementById("run-btn");
const runLabel = document.getElementById("run-label");
const templateListEl = document.getElementById("template-list");
const templateCountEl = document.getElementById("template-count");
const activeFilenameEl = document.getElementById("active-filename");
const activeLangPillEl = document.getElementById("active-lang-pill");
const contextPanelTitleEl = document.getElementById("context-panel-title");
const formatContextBtn = document.getElementById("format-context-btn");
const contextErrorEl = document.getElementById("context-error");
const clearTermBtn = document.getElementById("clear-term-btn");
const execMetaEl = document.getElementById("exec-meta");
const modeBadgeEl = document.getElementById("mode-badge");
const gatewayBadgeEl = document.getElementById("gateway-badge");
const wsBadgeEl = document.getElementById("ws-badge");

// State
let templates = [...FALLBACK_TEMPLATES];
let activeTemplateId = templates[0]?.id || null;
let currentLanguage = "dsl";
let wsOnline = false;
let isRunning = false;

// Initialize xterm.js terminal
const terminal = createTerminal(document.getElementById("terminal-container"));
terminal.writeInfo("Web IDE & DSL Studio initialized.");
terminal.writeDim("Select a template or write code, then press Run (Ctrl+Enter).");

// Initialize primary Monaco Editor
const codeEditor = monaco.editor.create(document.getElementById("code-editor"), {
  value: templates[0]?.code || "",
  language: MONACO_LANG_MAP.dsl,
  theme: "vs-dark",
  automaticLayout: true,
  fontSize: 13.5,
  fontFamily: "'JetBrains Mono', 'Fira Code', ui-monospace, SFMono-Regular, Menlo, monospace",
  minimap: { enabled: false },
  scrollBeyondLastLine: false,
  tabSize: 2,
  wordWrap: "on",
  padding: { top: 10 },
});

// Initialize secondary Monaco Editor (JSON Context for DSL, plain text Stdin for others)
const contextEditor = monaco.editor.create(document.getElementById("context-editor"), {
  value: templates[0]?.context_json || "{}",
  language: "json",
  theme: "vs-dark",
  automaticLayout: true,
  fontSize: 12.5,
  fontFamily: "'JetBrains Mono', 'Fira Code', ui-monospace, SFMono-Regular, Menlo, monospace",
  minimap: { enabled: false },
  lineNumbers: "off",
  scrollBeyondLastLine: false,
  tabSize: 2,
  wordWrap: "on",
  padding: { top: 10 },
});

// Bind Ctrl+Enter / Cmd+Enter to Run inside both editors
codeEditor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.Enter, handleRun);
contextEditor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.Enter, handleRun);

// Live JSON validation for DSL context
contextEditor.onDidChangeModelContent(() => {
  if (currentLanguage !== "dsl") {
    contextErrorEl.classList.add("hidden");
    return;
  }
  validateContextJSON();
});

function validateContextJSON() {
  const raw = contextEditor.getValue().trim();
  if (!raw) {
    contextErrorEl.classList.add("hidden");
    return { valid: true, parsed: {} };
  }
  try {
    const parsed = JSON.parse(raw);
    if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
      contextErrorEl.textContent = "Context must be a JSON object ({ ... }).";
      contextErrorEl.classList.remove("hidden");
      return { valid: false, parsed: null };
    }
    contextErrorEl.classList.add("hidden");
    return { valid: true, parsed };
  } catch (err) {
    contextErrorEl.textContent = `Invalid JSON: ${err.message}`;
    contextErrorEl.classList.remove("hidden");
    return { valid: false, parsed: null };
  }
}

function setBadge(el, label, status) {
  const dotColor =
    status === "online"
      ? "bg-emerald-400"
      : status === "connecting"
        ? "bg-amber-400 animate-pulse"
        : "bg-red-400";
  const textColor =
    status === "online"
      ? "text-emerald-300 border-emerald-800/70 bg-emerald-950/50"
      : status === "connecting"
        ? "text-amber-300 border-amber-800/70 bg-amber-950/50"
        : "text-red-300 border-red-800/70 bg-red-950/50";
  el.className = `inline-flex items-center gap-1.5 px-2 py-0.5 rounded-full border ${textColor}`;
  el.innerHTML = `<span class="w-1.5 h-1.5 rounded-full ${dotColor}"></span>${label}`;
}

function updateEditorLanguageUI(lang, filename) {
  currentLanguage = lang;
  langSelect.value = lang;

  const model = codeEditor.getModel();
  if (model) {
    monaco.editor.setModelLanguage(model, MONACO_LANG_MAP[lang] || "plaintext");
  }

  activeLangPillEl.textContent = LANG_LABEL_MAP[lang] || lang.toUpperCase();
  if (filename) {
    activeFilenameEl.textContent = filename;
  } else {
    const extMap = { dsl: "rule.rkt", python: "main.py", javascript: "main.js", bash: "main.sh", go: "main.go" };
    activeFilenameEl.textContent = extMap[lang] || "snippet.txt";
  }

  const ctxModel = contextEditor.getModel();
  if (lang === "dsl") {
    contextPanelTitleEl.textContent = "JSON Context";
    formatContextBtn.classList.remove("hidden");
    if (ctxModel) monaco.editor.setModelLanguage(ctxModel, "json");
    validateContextJSON();
  } else {
    contextPanelTitleEl.textContent = "Program Stdin";
    formatContextBtn.classList.add("hidden");
    contextErrorEl.classList.add("hidden");
    if (ctxModel) monaco.editor.setModelLanguage(ctxModel, "plaintext");
  }
}

function renderTemplates() {
  templateCountEl.textContent = String(templates.length);
  templateListEl.innerHTML = "";

  for (const tpl of templates) {
    const isActive = tpl.id === activeTemplateId;
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = [
      "w-full text-left px-2.5 py-2 rounded transition-colors border",
      isActive
        ? "bg-ide-accent/20 border-ide-accent/60 text-white"
        : "bg-transparent border-transparent hover:bg-zinc-800/80 text-zinc-300",
    ].join(" ");

    btn.innerHTML = `
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-medium truncate">${escapeHTML(tpl.name)}</span>
        <span class="text-[9px] px-1 py-0.5 rounded bg-zinc-800 border border-zinc-700 text-zinc-400 font-mono uppercase shrink-0">${escapeHTML(LANG_LABEL_MAP[tpl.language] || tpl.language)}</span>
      </div>
      <div class="text-[10px] text-zinc-500 mt-0.5 truncate">${escapeHTML(tpl.filename)}</div>
    `;

    btn.addEventListener("click", () => {
      activeTemplateId = tpl.id;
      codeEditor.setValue(tpl.code || "");
      if (tpl.language === "dsl") {
        contextEditor.setValue(tpl.context_json || "{}");
      } else {
        contextEditor.setValue("");
      }
      updateEditorLanguageUI(tpl.language, tpl.filename);
      renderTemplates();
    });

    templateListEl.appendChild(btn);
  }
}

function escapeHTML(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function showExecutionMeta({ ok, duration_ms, exit_code, timed_out, mode }) {
  const parts = [];
  if (typeof duration_ms === "number") parts.push(`${duration_ms}ms`);
  if (typeof exit_code === "number") parts.push(`exit=${exit_code}`);
  if (timed_out) parts.push("TIMEOUT");
  execMetaEl.textContent = parts.join(" · ") || (ok ? "Success" : "Failed");
  execMetaEl.className = `text-[11px] font-mono ${ok ? "text-emerald-400" : "text-red-400"}`;

  if (mode) {
    modeBadgeEl.textContent = mode;
    modeBadgeEl.classList.remove("hidden");
  }
}

function renderWSEvent(ev) {
  switch (ev.type) {
    case "connected":
      terminal.writeDim(`[ws] ${ev.data}`);
      break;
    case "status":
      terminal.writeInfo(`▶ ${ev.data}`);
      break;
    case "stdout":
      terminal.writeRawStream(ev.data, false);
      break;
    case "stderr":
      terminal.writeRawStream(ev.data, true);
      break;
    case "result": {
      let pretty = ev.data;
      try {
        pretty = JSON.stringify(JSON.parse(ev.data), null, 2);
      } catch {
        // Keep raw string
      }
      terminal.writeSuccess("✔ DSL Result:");
      terminal.writeRawStream(pretty, false);
      break;
    }
    case "error":
      terminal.writeError(`✖ ${ev.data}`);
      break;
    case "done": {
      const ok = !ev.timed_out && (ev.exit_code === 0 || ev.exit_code === undefined);
      if (ok) {
        terminal.writeSuccess(`✔ ${ev.data}`);
      } else {
        terminal.writeError(`✖ ${ev.data}`);
      }
      showExecutionMeta({
        ok,
        duration_ms: ev.duration_ms,
        exit_code: ev.exit_code,
        timed_out: ev.timed_out,
        mode: ev.mode,
      });
      break;
    }
    default:
      if (ev.data) terminal.writeRawStream(ev.data, false);
  }
}

async function handleRun() {
  if (isRunning) return;
  const code = codeEditor.getValue();
  const timeout_sec = Number(timeoutSelect.value) || 3;

  if (!code.trim()) {
    terminal.writeError("Editor is empty. Write some code or select a template.");
    return;
  }

  let parsedContext = {};
  if (currentLanguage === "dsl") {
    const check = validateContextJSON();
    if (!check.valid) {
      terminal.writeError("Cannot evaluate DSL: fix JSON Context syntax first.");
      return;
    }
    parsedContext = check.parsed;
  }

  isRunning = true;
  runBtn.disabled = true;
  runLabel.textContent = "Running...";
  terminal.writeDim("────────────────────────────────────────");

  if (!wsOnline) {
    terminal.writeInfo(`▶ Executing ${currentLanguage} (HTTP mode)...`);
  }

  try {
    if (currentLanguage === "dsl") {
      const { data } = await evaluateDSL({
        rule: code,
        context: parsedContext,
        timeout_sec,
      });
      if (!wsOnline) {
        if (data.ok) {
          terminal.writeSuccess("✔ DSL Result:");
          terminal.writeRawStream(JSON.stringify(data.result, null, 2), false);
        } else {
          const prefix = data.error_kind ? `[${data.error_kind}] ` : "";
          terminal.writeError(`✖ ${prefix}${data.error || "DSL evaluation failed"}`);
        }
        showExecutionMeta({
          ok: Boolean(data.ok),
          duration_ms: data.duration_ms,
          exit_code: data.exit_code,
          timed_out: data.timed_out,
          mode: data.engine,
        });
      }
    } else {
      const { data } = await executeCode({
        language: currentLanguage,
        code,
        stdin: contextEditor.getValue(),
        timeout_sec,
      });
      if (!wsOnline) {
        if (data.stdout) terminal.writeRawStream(data.stdout, false);
        if (data.stderr) terminal.writeRawStream(data.stderr, true);
        if (data.error && !data.stderr) terminal.writeError(`✖ ${data.error}`);
        const msg = `Finished with exit_code=${data.exit_code ?? -1} in ${data.duration_ms ?? 0}ms`;
        if (data.ok) {
          terminal.writeSuccess(`✔ ${msg}`);
        } else {
          terminal.writeError(`✖ ${msg}`);
        }
        showExecutionMeta({
          ok: Boolean(data.ok),
          duration_ms: data.duration_ms,
          exit_code: data.exit_code,
          timed_out: data.timed_out,
          mode: data.mode,
        });
      }
    }
  } catch (err) {
    terminal.writeError(`✖ Network error: ${err.message} (is gateway-go running on :8080?)`);
    showExecutionMeta({ ok: false });
  } finally {
    isRunning = false;
    runBtn.disabled = false;
    runLabel.textContent = "Run";
  }
}

// UI Event Listeners
runBtn.addEventListener("click", handleRun);
clearTermBtn.addEventListener("click", () => {
  terminal.clear();
  execMetaEl.textContent = "Ready";
  execMetaEl.className = "text-[11px] text-zinc-400 font-mono";
});

formatContextBtn.addEventListener("click", () => {
  const check = validateContextJSON();
  if (check.valid) {
    contextEditor.setValue(JSON.stringify(check.parsed, null, 2));
  }
});

langSelect.addEventListener("change", () => {
  const lang = langSelect.value;
  const matching = templates.find((t) => t.language === lang);
  if (matching) {
    activeTemplateId = matching.id;
    codeEditor.setValue(matching.code || "");
    contextEditor.setValue(lang === "dsl" ? matching.context_json || "{}" : "");
    updateEditorLanguageUI(lang, matching.filename);
    renderTemplates();
  } else {
    updateEditorLanguageUI(lang);
  }
});

// Boot: load templates, check gateway health, connect WS terminal
renderTemplates();
updateEditorLanguageUI("dsl", templates[0]?.filename);

async function bootstrap() {
  try {
    const health = await fetchHealth();
    setBadge(gatewayBadgeEl, health.executor_status === "ok" ? "Gateway + Rust" : "Gateway (Rust off)", "online");
  } catch {
    setBadge(gatewayBadgeEl, "Gateway off", "offline");
  }

  try {
    const remote = await fetchTemplates();
    if (remote.length > 0) {
      templates = remote;
      renderTemplates();
    }
  } catch {
    terminal.writeWarn("[info] Gateway :8080 unreachable — loaded built-in preset templates.");
  }

  connectTerminalWS({
    onEvent: renderWSEvent,
    onStatus(status) {
      wsOnline = status === "online";
      setBadge(wsBadgeEl, status === "online" ? "WS live" : status === "connecting" ? "WS..." : "WS off", status);
    },
  });
}

bootstrap();
