# nn-music（妞妞音乐）

100% 纯 iPhone 本地运行的离线音乐播放器 + 内嵌 **DeepSeek Harness (`dsh`)** 音乐助手（零后端服务器依赖）。

## 核心特性

- **内嵌真 DSH（DeepSeek Harness）内核**：基于 `@deepseek-ai/cordis`、`dsh-agent-loop`、`dsh-session`、`dsh-system-prompt`、`dsh-tools` 打包为 560 KB 离线单文件 Bundle，运行于 iOS `WKWebView` 内；API Key 仅存 iOS Keychain，实时拉取 DeepSeek `/models` 最新模型列表。
- **4 大免费直连音乐源（并行搜歌 + 自动容错）**：
  - **B站 (`bilibili`)**：国内直连免代理，192kbps 原生 AAC (`.m4a`) 秒下。
  - **YouTube (`youtube`)**：`VISIONOS` + `visitorData` HLS 6 并发分片下载（`.aac`）。
  - **SoundCloud (`soundcloud`)**：公开 `client_id` 搜歌与完整音频提取。
  - **Audius (`audius`)**：开放音乐协议，官方 MP3 直链。
- **全离线原生播放 & 滚动歌词**：
  - `AVPlayer` 后台连播、锁屏封面/进度条、耳机线控、列表循环/单曲循环/随机播放、睡眠定时。
  - 本地 `.lrc` + LRCLIB 自动匹配同步滚动歌词（轻点歌词可跳转进度）。
- **微信同款语音/文字点歌交互**：按住说话（iOS 原生实时中文语音识别 + 上滑取消 + 松开发送），轻点立即切键盘输入。
- **Mac 本地曲库一键增量同步**：通过 `scripts/sync_mac_music.py` 将 Mac 本地音乐、封面与 `.lrc` 歌词直接推送进 iPhone 沙盒。

## 目录结构

```text
├── dsh-runtime/          # DSH Cordis 移动端内核打包工程 & 端到端测试
├── scripts/              # Mac -> iPhone 本地曲库与歌词同步脚本
└── ios/
    ├── Package.swift     # FreeMusicCore 跨平台核心库 (含 FreeMusicCLI 验证器)
    ├── project.yml       # XcodeGen iOS App 工程配置
    └── FreeMusicApp/     # SwiftUI iPhone 应用源码 & 内嵌 DSH 资源
```

## 快速构建与验证

```bash
# 1. 构建并测试移动端 DSH 内核
cd dsh-runtime && pnpm install && pnpm run build && pnpm test

# 2. 验证 Swift 核心库与多源拉流
cd ../ios && swift run FreeMusicCLI --test

# 3. 生成 Xcode 工程并运行到 iPhone
xcodegen generate && open FreeMusic.xcodeproj
```
