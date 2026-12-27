# HeyDive

**简体中文** | [English](./README.md)

**HeyDive** 是一个面向 **macOS** 与 **Windows**（架构支持扩展至 Linux / 移动与远程设备）的**开源原生实时桌面协作 Agent 客户端**。

不同于传统「截一张图 → 等待数秒 HTTP 请求 → 执行一次点击」的慢速回合制桌面 Agent，HeyDive 基于低延迟实时音视频与指令通道（WebRTC 全双工流），支持**实时看屏 + 双向语音对话**、在**全屏鼠标穿透透明画板**上同屏圈画批注，并通过**物理键鼠礼让引擎**与用户自然协同操作电脑。

---

## 核心特性

- **全屏鼠标穿透透明画板（`HeyDiveOverlayKit`）** — 覆盖主显示器的无边框全透明图层（macOS `ignoresMouseEvents = true`，Windows `WS_EX_TRANSPARENT | WS_EX_LAYERED`），100% 不阻挡用户正常鼠标点击；原生支持自由平滑画笔、半透明荧光笔、橡皮擦、几何图形（矩形 `box`、填充 `fill`、指示线 `line`、圆弧 `arc`、折线 `polyline`）、毛玻璃悬浮说明卡片与点击波纹，并默认开启录屏防递归隐身。
- **毛玻璃悬浮胶囊（`HeyDiveCapsuleUI`）** — 轻量化顶置毛玻璃悬浮条，支持实时语音状态指示、快捷指令输入、系统权限一键跳转引导，以及全局紧急刹停快捷键（`⌘⇧.` / `Ctrl+Shift+.` 或双击 `Esc`）。
- **人机礼让与高危安全护栏（`HeyDiveInputEngine`）** — 实时监测用户物理鼠标与键盘动作；用户一旦移动鼠标或敲击键盘，AI 立即自动退让指定静默期（`Quiet Period`），绝不抢夺光标；支持中英文/Unicode 稳定文本输入；当焦点位于终端、密码管理器或系统安全弹窗时，默认拦截自动点击与按键并在胶囊上提示。
- **原生实时媒体传输层（`HeyDiveMediaTransport`）** — 采用系统级屏幕采集（macOS `ScreenCaptureKit`、Windows `DXGI Desktop Duplication`），对接 WebRTC（`H.264` + `48 kHz Opus` + 有序 `DataChannel`）。
- **Provider 架构** — 当前接入 **HeyRoute 实时网关**（自带 API Key 即插即用，国内免梯直连）。Gemini Multimodal Live、OpenAI Realtime / CUA、Anthropic Computer Use 及本地开源视觉操作模型（UI-TARS / Qwen-VL）的适配器在规划中，见 [`protocol/providers.md`](./protocol/providers.md)。
- **零回显密钥安全存储** — API Key 独立存储于 `0600` 仅当前用户可读的本地凭据文件（`~/.config/heydive/credential.key`），绝不在终端命令行或日志中明文回显。

---

## 快速体验（macOS）

环境要求：macOS 14.0+（Apple Silicon 或 Intel），已安装 Xcode Command Line Tools（`xcode-select --install`）。

```bash
# 1. 原生编译生成 HeyDive.app
./apps/macos/scripts/build-app.sh --out /Applications/HeyDive.app

# 2. 运行零扣费环境与权限自检（输出结构化 JSON）
/Applications/HeyDive.app/Contents/MacOS/HeyDive --doctor

# 3. 启动 HeyDive
open /Applications/HeyDive.app
```

## 快速体验（Windows）

环境要求：Windows 10（1903+）或 Windows 11（`x86_64`），免繁琐隐私授权弹窗，单文件原生运行。

- **直接下载最新版**：[`HeyDive-windows-x86_64.zip`](https://github.com/heyroute-ai/heydive/releases/latest/download/HeyDive-windows-x86_64.zip) — 解压后双击 `HeyDive.exe` 即可启动。
- **源码构建与自检**：

```powershell
cargo test --manifest-path apps/windows/Cargo.toml
.\apps\windows\scripts\package-windows.ps1 -OutDir dist
.\dist\HeyDive.exe --doctor | Out-String
Start-Process .\dist\HeyDive.exe
```

---

## 北极星产品与技术规范

完整的跨平台产品架构、UI 光学与交互细节、实时协议规范及安全工程标准见 [`docs/north-star/`](./docs/north-star/README.md)：

1. [产品愿景与跨平台分层架构](./docs/north-star/01-product-vision-and-architecture.md)
2. [UI/UX 与毛玻璃视觉交互设计系统](./docs/north-star/02-ui-ux-and-glass-design-system.md)
3. [实时媒体管线与控制信令协议规范](./docs/north-star/03-realtime-protocol-and-media-pipeline.md)
4. [人机礼让、安全护栏与多平台一致性规范](./docs/north-star/04-input-courtesy-safety-and-cross-platform.md)
5. [研发路线图与里程碑规划](./docs/north-star/05-roadmap-and-milestones.md)

---

## 开源协议与商标声明

- **开源与商业双协议（`AGPL-3.0` + Commercial）**：源代码采用 [GNU Affero General Public License v3.0 (AGPL-3.0)](./LICENSE) 开源；如需闭源商业内嵌或企业 OEM 白标授权，请参阅 [`COMMERCIAL-LICENSE.md`](./COMMERCIAL-LICENSE.md)。
- **品牌与商标**：**HeyDive** 与 **HeyRoute** 名称、图标及官方应用标识符受 [`TRADEMARK.md`](./TRADEMARK.md) 保护。
