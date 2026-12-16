#!/usr/bin/env python3
"""给 chrome_call_your_claude_code 服务端补上 Orca 终端后端。

镜像构建时在 git clone 之后执行：给服务端增加 --orca-terminal <handle> 模式，
直接通过 Orca runtime 的本地 unix 套接字调用 terminal.read / terminal.send，
不再依赖 tmux；未传 --orca-terminal 时保留原来的 tmux 行为。
"""

import pathlib
import sys

SERVER_DIR = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/var/www/chrome_call_your_claude_code/server")


def replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"patch_chrome_call: {label} 匹配到 {count} 处（期望 1 处），上游代码可能已变化")
    return text.replace(old, new, 1)


def patch_index():
    path = SERVER_DIR / "index.js"
    text = path.read_text(encoding="utf-8")

    text = replace_once(
        text,
        'const { spawn } = require("child_process");\n',
        'const { spawn } = require("child_process");\nconst net = require("net");\nconst os = require("os");\n',
        "require net/os",
    )

    text = replace_once(
        text,
        'const TMUX_TARGET = parse_arg("session", "claude");\n',
        'const TMUX_TARGET = parse_arg("session", "claude");\n'
        'const ORCA_TERMINAL = parse_arg("orca-terminal", null);\n'
        'const ORCA_RUNTIME_FILE =\n'
        '  parse_arg("orca-runtime-file", null) ||\n'
        "  path.join(\n"
        '    process.env.ORCA_USER_DATA_PATH || process.env.ORCA_USER_DATA || path.join(os.homedir(), ".config/orca"),\n'
        '    "orca-runtime.json"\n'
        "  );\n"
        'const TARGET_LABEL = ORCA_TERMINAL ? `Orca 终端 ${ORCA_TERMINAL}` : `tmux ${TMUX_TARGET}`;\n',
        "解析 --orca-terminal",
    )

    old_block_start = "// ── tmux ──\n\nfunction capture_pane() {"
    old_block_end = "// ── Claude 对话状态检测（抓 tmux 底部 UI 区域） ──"
    start = text.find(old_block_start)
    end = text.find(old_block_end)
    if start == -1 or end == -1 or end <= start:
        raise SystemExit("patch_chrome_call: 找不到 terminal 读写代码块")
    old_block = text[start:end]

    new_block = '''// ── Orca 终端（通过 Orca runtime 本地 unix 套接字读写） ──

let last_orca_capture_error = "";

function orca_runtime_request(method, params) {
  return new Promise((resolve, reject) => {
    let meta;
    try {
      meta = JSON.parse(fs.readFileSync(ORCA_RUNTIME_FILE, "utf-8"));
    } catch (err) {
      reject(new Error(`无法读取 Orca 运行时信息: ${err.message}`));
      return;
    }
    const transport = Array.isArray(meta.transports)
      ? meta.transports.find((item) => item && item.kind === "unix" && item.endpoint)
      : null;
    if (!transport || !meta.authToken) {
      reject(new Error("Orca 运行时信息缺少 unix 传输或 authToken"));
      return;
    }
    const id = `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
    const frame = JSON.stringify({ id, authToken: meta.authToken, method, params });
    if (Buffer.byteLength(frame, "utf8") > 1048576) {
      reject(new Error("Orca 请求超过 1MB 上限"));
      return;
    }
    const socket = net.createConnection(transport.endpoint);
    let buffer = "";
    let settled = false;
    let timer = null;
    const finish = (fn, value) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      socket.destroy();
      fn(value);
    };
    timer = setTimeout(() => finish(reject, new Error(`Orca ${method} 超时`)), 10000);
    socket.setEncoding("utf8");
    socket.on("connect", () => socket.write(`${frame}\\n`));
    socket.on("data", (chunk) => {
      buffer += chunk;
      let idx;
      while ((idx = buffer.indexOf("\\n")) !== -1) {
        const line = buffer.slice(0, idx).trim();
        buffer = buffer.slice(idx + 1);
        if (!line) continue;
        let msg;
        try {
          msg = JSON.parse(line);
        } catch {
          continue;
        }
        if (!msg || typeof msg !== "object" || !Object.prototype.hasOwnProperty.call(msg, "id")) continue;
        if (msg.id !== id) continue;
        if (msg.ok === false) {
          const message = msg.error && msg.error.message ? msg.error.message : `Orca ${method} 失败`;
          finish(reject, new Error(message));
          return;
        }
        finish(resolve, msg.result);
        return;
      }
    });
    socket.on("error", (err) => finish(reject, new Error(`无法连接 Orca 运行时: ${err.message}`)));
    socket.on("close", () => finish(reject, new Error("Orca 运行时在响应前关闭了连接")));
  });
}

async function capture_orca_screen() {
  try {
    const result = await orca_runtime_request("terminal.read", {
      terminal: ORCA_TERMINAL,
      screen: true,
      limit: 200,
    });
    const terminal = result && result.terminal;
    if (!terminal || !Array.isArray(terminal.tail) || terminal.status === "exited") return null;
    last_orca_capture_error = "";
    return terminal.tail.join("\\n");
  } catch (err) {
    if (last_orca_capture_error !== err.message) {
      last_orca_capture_error = err.message;
      log(`[orca] 读取终端失败: ${err.message}`);
    }
    return null;
  }
}

function send_to_orca(prompt) {
  return orca_runtime_request("terminal.send", {
    terminal: ORCA_TERMINAL,
    text: prompt,
    enter: true,
    agentPrompt: true,
    client: { id: "orca-cli", type: "desktop" },
  }).then((result) => {
    if (result && result.send && result.send.accepted === false) {
      throw new Error("Orca 终端拒绝了输入");
    }
  });
}

// ── tmux ──

function capture_pane() {
  if (ORCA_TERMINAL) return capture_orca_screen();
  return new Promise((resolve) => {
    let out = "";
    let child;
    try {
      child = spawn("tmux", ["capture-pane", "-p", "-J", "-t", TMUX_TARGET]);
    } catch {
      resolve(null);
      return;
    }
    child.stdout.on("data", (data) => (out += data));
    child.on("error", () => resolve(null));
    child.on("close", (code) => resolve(code === 0 ? out : null));
  });
}

function send_to_tmux(prompt) {
  if (ORCA_TERMINAL) return send_to_orca(prompt);
  return new Promise((resolve, reject) => {
    const load = spawn("tmux", ["load-buffer", "-"]);
    load.stdin.on("error", () => {});
    load.stdin.write(prompt);
    load.stdin.end();

    load.on("close", (code) => {
      if (code !== 0) return reject(new Error(`tmux load-buffer exited with code ${code}`));

      const paste = spawn("tmux", ["paste-buffer", "-t", TMUX_TARGET]);
      paste.on("close", (code) => {
        if (code !== 0) return reject(new Error(`tmux paste-buffer exited with code ${code}`));

        const enter = spawn("tmux", ["send-keys", "-t", TMUX_TARGET, "Enter"]);
        enter.on("close", (code) => {
          if (code === 0) resolve();
          else reject(new Error(`tmux send-keys exited with code ${code}`));
        });
        enter.on("error", (err) => reject(new Error(`无法执行 tmux: ${err.message}`)));
      });
      paste.on("error", (err) => reject(new Error(`无法执行 tmux: ${err.message}`)));
    });

    load.on("error", (err) => reject(new Error(`无法执行 tmux: ${err.message}`)));
  });
}

'''
    text = text[:start] + new_block + text[end:]

    text = replace_once(
        text,
        "// ── Claude 对话状态检测（抓 tmux 底部 UI 区域） ──",
        "// ── Claude 对话状态检测（抓终端底部 UI 区域） ──",
        "detect_state 注释",
    )
    text = replace_once(text, "    tmuxTarget: TMUX_TARGET,\n", "    tmuxTarget: TARGET_LABEL,\n", "render 目标标签")
    text = replace_once(
        text,
        'log(`[server] 目标 tmux: ${TMUX_TARGET}`);',
        'log(`[server] 目标: ${TARGET_LABEL}`);',
        "启动日志目标",
    )
    path.write_text(text, encoding="utf-8")


def patch_dashboard():
    path = SERVER_DIR / "dashboard.js"
    text = path.read_text(encoding="utf-8")
    text = replace_once(
        text,
        '  unavailable: { label: "tmux 不可用", color: C.red },',
        '  unavailable: { label: "终端不可用", color: C.red },',
        "dashboard 不可用标签",
    )
    text = replace_once(
        text,
        "{ text: `  ws://${view.host}:${view.port} · tmux ${view.tmuxTarget} · Claude `, color: C.gray },",
        "{ text: `  ws://${view.host}:${view.port} · ${view.tmuxTarget} · Claude `, color: C.gray },",
        "dashboard 目标显示",
    )
    path.write_text(text, encoding="utf-8")


if __name__ == "__main__":
    patch_index()
    patch_dashboard()
    print(f"patched chrome_call server (Orca terminal backend): {SERVER_DIR}")
