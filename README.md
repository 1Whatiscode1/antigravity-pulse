# Antigravity Pulse

<p align="center">
  <img src="assets/logo.svg" width="84" height="84" alt="Antigravity Pulse Logo" />
</p>

<p align="center">
  <strong>极简悬浮感实时监控插件 — 在 Google Antigravity App 对话旁直接显示上下文占用与模型额度</strong><br />
  <em>Minimalist live HUD plugin for Google Antigravity App — real-time context window usage, prompt cache hit rate, and model quota right beside your conversation.</em>
</p>

---

## 为什么做这个插件？ / Why?

在 Google Antigravity App 对话时，默认无法直观看到：
1. **剩余额度**：每次都要点开设置或模型菜单里的 `View Usage` 才能查看。
2. **当前上下文占用**：不知道对话已经用了多少 Token、缓存命中率如何、什么时候该 `/compact`。

**Antigravity Pulse** 基于官方 **MCP App** 规范开发，直接常驻在 Antigravity App 的**右侧辅助栏（`aux_pane`）**或**左侧导航栏（`global`）**，打开一次即可一直停留在对话旁边实时刷新，紧凑美观、零额外 Token 消耗。

## 核心特性 / Features

- **极简悬浮感 HUD**：紧凑卡片设计，自动适配 Antigravity 明暗主题（Dark / Light）与系统字体，放在窄侧栏里完全不占空间。
- **实时上下文监控（零 Token 消耗）**：每 3 秒自动读取本地 `~/.gemini/antigravity/brain/*/transcript.jsonl`，精确展示：
  - 当前模型与思考等级（如 `Neon · Medium`）
  - 实时上下文占比与动态渐变进度条（绿 / 琥珀 / 红三色预警）
  - 精确 Token 数（如 `46.0K / 1.0M`）、Prompt 缓存命中率（`缓存 79%`）、当前轮数
  - 支持「自动跟随最新对话」或手动切换查看近期会话
- **官方额度监控与倒计时**：调用官方 `agy usage --json` CLI，显示各额度窗口剩余百分比与重置倒计时；默认 5 分钟缓存 + 一键手动刷新，避免高频轮询。
- **单文件极速打包**：服务端与前端分别打包为独立单文件（`dist/server.mjs` + `dist/index.html`），插件目录无需携带 `node_modules`，毫秒级启动。

## 快速安装 / Installation

### 前置要求 / Prerequisites
- **Node.js 18+**
- **Google Antigravity App**
- *(可选，用于显示模型额度)* **Antigravity CLI (`agy`)**：
  - Windows PowerShell: `irm https://antigravity.google/cli/install.ps1 | iex`
  - macOS / Linux: `curl -fsSL https://antigravity.google/cli/install.sh | sh`
  - 安装后在终端运行一次 `agy` 完成登录即可。

### 一键安装到 Antigravity App

```bash
git clone https://github.com/<your-username>/antigravity-pulse.git
cd antigravity-pulse
```

**Windows (PowerShell):**
```powershell
.\scripts\install.ps1
```

**macOS / Linux:**
```bash
chmod +x scripts/install.sh
./scripts/install.sh
```

脚本会自动安装构建（如尚未构建），并将最小化运行文件复制到 `~/.gemini/config/plugins/antigravity-pulse/`。

## 使用方法 / Usage

安装后无需繁琐配置，通过以下任一方式打开 **Pulse** 面板：
1. **右侧常驻面板（推荐）**：点击对话右侧辅助栏的 **`+`** 按钮 → 选择 **Pulse**，即可在对话旁常驻显示。
2. **左侧导航栏全屏视图**：点击左侧栏中的 **Pulse** 入口。
3. **对话内唤起**：直接在对话里说「打开 Pulse」或「看看当前额度和上下文」，Agent 会自动为你打开侧栏面板。

## 本地开发 / Development

```bash
npm install
npm run typecheck
npm run build
```

如需热迭代 UI，可在启动 MCP Server 时设置环境变量 `PULSE_APP_HTML=/path/to/dist/index.html`，重新打开面板即可加载最新页面。

## 隐私与合规 / Privacy & Safety

- **100% 本地运行**：不向任何第三方服务器发送数据。
- **仅使用官方合规路径**：上下文读取自 Antigravity 本地会话日志（`transcript.jsonl`），额度读取自官方 `agy usage --json` CLI，且不做激进后台轮询。

## License

[MIT](LICENSE)
