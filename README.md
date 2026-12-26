# Antigravity Pulse

<p align="center">
  <img src="assets/logo.svg" width="84" height="84" alt="Antigravity Pulse Logo" />
</p>

<p align="center">
  <strong>极简悬浮胶囊条 — 直接吸附在 Google Antigravity 顶部栏，实时显示上下文占用与 5h/周 剩余额度，无需点击切换</strong><br />
  <em>Minimalist always-on-top floating top-bar HUD for Google Antigravity on Windows — live context window usage, prompt cache hit rate, and 5h/weekly quota right inside the top bar with zero clicks.</em>
</p>

---

## 为什么做这个工具？ / Why?

在 Google Antigravity App 对话时，默认需要层层点开菜单才能看剩余额度，也看不到当前对话的上下文占用与缓存命中率。

**Antigravity Pulse** 将一个极简半透明玻璃胶囊条**直接吸附在 Antigravity 窗口顶部栏空白处**：

```text
● Neon · Medium  |  上下文 ████░ 11.4% (114K) · 缓存 98%  |  5h ████░ 88% (4h35m) · 周 █░░░░ 11% (14h)  ↻
```

- **零点击常驻可见**：打开即显示在当前对话界面顶部，不遮挡内容，也不抢占输入框键盘焦点（`WS_EX_NOACTIVATE`）。
- **随窗口自动显隐**：Antigravity 在前台时自动吸附顶部栏居中；切换到其他软件或最小化时自动隐藏。
- **零额外依赖（Windows 原生）**：基于 Windows 原生 WPF + Win32 DWM 实现，无需安装 Electron 或额外运行时，内存占用极低。
- **零 Token 消耗 & 100% 官方合规数据源**：
  - **上下文 & 缓存命中率**：每 2.5 秒本地读取 `~/.gemini/antigravity/brain/*/transcript.jsonl`。
  - **5h / 周额度 & 重置倒计时**：调用官方 `agy usage --json` CLI，自动按当前对话模型匹配对应模型组（Gemini / Claude & GPT），悬停可查看全部模型组明细；默认 5 分钟缓存 + 点击 `↻` 随时手动刷新。

---

## 快速启动 / Quick Start (Windows)

### 1. 安装官方 `agy` CLI（用于读取额度）
在 PowerShell 中运行一次即可（无需管理员权限，自动复用 Antigravity 登录态）：
```powershell
irm https://antigravity.google/cli/install.ps1 | iex
```

### 2. 一键安装（推荐：跟随 Antigravity 自动启动与退出）
```powershell
git clone https://github.com/1Whatiscode1/antigravity-pulse.git
cd antigravity-pulse
.\scripts\install.ps1
```

安装完成后，**以后每次打开 Antigravity App，插件都会自动在顶部栏拉起圆环悬浮条，关闭软件时自动退出**，无需手动启动；也可通过 `.\scripts\start-hud.ps1` 或双击 `hud/Launch-PulseHUD.vbs` 独立运行。

### 3. 常用操作
- **悬停胶囊**：查看完整上下文明细与全部模型组（Gemini + Claude/GPT）的 5h / 周额度与重置倒计时。
- **右键胶囊（或系统托盘绿点图标）**：
  - `↻ 立即刷新额度`
  - `仅在 Antigravity 前台显示`（可切换为桌面常驻）
  - `允许拖动微调位置`（或随时按住 `Alt` + 左键拖动到对话框上方等任意位置，自动记住相对偏移）
  - `↺ 重置到顶部栏居中`
  - `🚀 开机自动启动`
  - `✕ 退出 Antigravity Pulse`
- **命令行停止**：`.\scripts\stop-hud.ps1`

---

## 附带：Antigravity App MCP 插件版 / Optional MCP App Side-Pane Plugin

本仓库同时保留了官方 MCP App 侧栏插件源码（`src/` + `plugin.json`），如需在右侧辅助栏查看近期会话切换列表，可运行：

```powershell
.\scripts\install.ps1
```

## 隐私与安全 / Privacy & Safety

- **100% 本地运行**：不修改任何 Antigravity 安装文件、不注入进程内存、不向第三方服务器发送任何数据。
- **合规调用**：上下文来自本地会话日志，额度来自官方 `agy usage --json`，不进行高频轮询。

## License

[MIT](LICENSE)
