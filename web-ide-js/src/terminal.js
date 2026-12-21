import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import "@xterm/xterm/css/xterm.css";

const ANSI = {
  reset: "\x1b[0m",
  bold: "\x1b[1m",
  dim: "\x1b[2m",
  red: "\x1b[31m",
  green: "\x1b[32m",
  yellow: "\x1b[33m",
  blue: "\x1b[34m",
  cyan: "\x1b[36m",
  gray: "\x1b[90m",
};

export function createTerminal(container) {
  const term = new Terminal({
    convertEol: true,
    fontFamily: "'JetBrains Mono', 'Fira Code', ui-monospace, SFMono-Regular, Menlo, monospace",
    fontSize: 12.5,
    lineHeight: 1.35,
    cursorBlink: false,
    disableStdin: true,
    theme: {
      background: "#18181b",
      foreground: "#e4e4e7",
      cursor: "#38bdf8",
      selectionBackground: "#3f3f46",
      red: "#f87171",
      green: "#4ade80",
      yellow: "#facc15",
      blue: "#60a5fa",
      cyan: "#22d3ee",
    },
  });

  const fitAddon = new FitAddon();
  term.loadAddon(fitAddon);
  term.open(container);
  fitAddon.fit();

  const onResize = () => {
    try {
      fitAddon.fit();
    } catch {
      // Ignore layout race during rapid resize
    }
  };
  window.addEventListener("resize", onResize);

  const resizeObserver = new ResizeObserver(onResize);
  resizeObserver.observe(container);

  return {
    term,
    fit: onResize,
    clear() {
      term.clear();
      term.reset();
    },
    writeInfo(msg) {
      term.writeln(`${ANSI.cyan}${msg}${ANSI.reset}`);
    },
    writeSuccess(msg) {
      term.writeln(`${ANSI.green}${msg}${ANSI.reset}`);
    },
    writeWarn(msg) {
      term.writeln(`${ANSI.yellow}${msg}${ANSI.reset}`);
    },
    writeError(msg) {
      term.writeln(`${ANSI.red}${msg}${ANSI.reset}`);
    },
    writeDim(msg) {
      term.writeln(`${ANSI.gray}${msg}${ANSI.reset}`);
    },
    writeRawStream(text, isError = false) {
      if (!text) return;
      const lines = text.split(/\r?\n/);
      // Trim single trailing empty element produced by ending newline
      if (lines.length > 1 && lines[lines.length - 1] === "") {
        lines.pop();
      }
      for (const line of lines) {
        if (line.includes("[SANDBOX][WARN]")) {
          term.writeln(`${ANSI.yellow}${line}${ANSI.reset}`);
        } else if (isError) {
          term.writeln(`${ANSI.red}${line}${ANSI.reset}`);
        } else {
          term.writeln(line);
        }
      }
    },
    dispose() {
      resizeObserver.disconnect();
      window.removeEventListener("resize", onResize);
      term.dispose();
    },
  };
}
