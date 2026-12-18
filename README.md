# EmbyFlow (iPhone & iPad Native Emby Client)

吸收 [stqfdyr/embymini](https://github.com/stqfdyr/embymini) 工程精华与 SenPlayer 极简交互设计的 **Swift 6 + SwiftUI** 原生 iPhone / iPad 客户端，深度适配 `https://v1.uhdnow.com` 等 4K UHD / Cloudflare 代理 / 302 直链 Emby 线路。

## 核心特性

- **双端原生自适应**：iPhone 底部 `TabView` 单手操作；iPad `NavigationSplitView` 侧边栏 + 分屏 / Stage Manager + 妙控键盘快捷键（`Space`、`←/→`、`D`）。
- **多线路高可用**：预设 `https://v1.uhdnow.com` 主线路（绝不硬编码账号密码），支持同一账号配置多条备用线路、一键测速与无感切换；AccessToken 加密存储于 iOS Keychain。
- **弱网与 Cloudflare 容错**：统一 HTTP 状态分级与智能退避重试（专门处理 Cloudflare `520–524`、`429`、`502–503`），友好中文提示。
- **移动端本地分块缓存代理 (`127.0.0.1`)**：2 MiB 分块落盘（排除 iCloud 备份）、3 秒对冲重连、手动跟随 302 重定向且严格实行 **Origin Token 隔离**（绝不把 `X-Emby-Token` 泄露给云盘/CDN 直链）。
- **SWR 秒开体验**：首页数据本地持久化快照，冷启动先展示上次内容再静默刷新。
- **120Hz ProMotion 弹幕引擎**：兼容 `/api/v2`（弹弹play 生态）接口，轨道防重叠、重复弹幕合并、屏蔽词与时间轴偏移。
- **内置 Windows 局域网 Web 调试台**：无需 MacBook / Xcode，开启后用 Windows 浏览器访问手机 IP 即可实时看脱敏日志、HTTP 耗时、`CF-RAY`、代理命中率与播放器遥测。

---

## 没有 MacBook（仅 Windows）如何开发、编译与真机调试？

### 1. Windows 本地调试核心逻辑与线路（秒级反馈）
- **验证 Emby 线路与 302/Range 行为**（无需 Mac，直接用本机 Node.js）：
  ```powershell
  # 仅测公开节点（无需账号密码）
  node tools/probe-emby.mjs https://v1.uhdnow.com

  # 完整测试登录、片库与 302 直链（凭据只走临时环境变量，不会落盘）
  $env:EMBY_USER="你的用户名"; $env:EMBY_PASS="你的密码"; node tools/probe-emby.mjs https://v1.uhdnow.com
  ```
- **在 Windows 直接跑 Swift 核心包单元测试**（可选安装官方 Swift for Windows）：
  ```powershell
  winget install Swift.Toolchain
  cd Packages/EmbyCore
  swift test
  ```

### 2. GitHub Actions 云端编译 + 双端模拟器截图 + 自动出 `.ipa`
1. 将 `emby-ios/` 推送到你的 GitHub 仓库（确保 `.github/workflows/ios.yml` 位于仓库根目录的 `.github/workflows/` 下，或将 `emby-ios/` 作为独立仓库根目录并将 workflow 移至根目录 `.github/workflows/ios.yml`）。
2. 在 GitHub 仓库的 **Actions** 页点击运行 **`Build iOS & iPadOS IPA (Windows-Friendly CI)`**：
   - 可勾选 **`enable_ksplayer`** 一键编译带 `KSPlayer/libmpv`（完整 MKV / 杜比视界 / ASS 特效字幕）的增强版；
   - 运行完成后下载 Artifact **`EmbyFlow-unsigned-ipa`** 中的 `EmbyFlow-unsigned.ipa`；
   - 可同时下载 **`EmbyFlow-simulator-results`** 查看云端 iPhone & iPad 模拟器渲染效果。

### 3. Windows 安装到 iPhone / iPad 真机
- **推荐方案 A（免越狱无线续签）**：在 Windows 上安装 [SideStore](https://sidestore.io) 或 [Sideloadly](https://sideloadly.io)，用数据线将 `EmbyFlow-unsigned.ipa` 签装到 iPhone 与 iPad。
- **方案 B（巨魔设备）**：若设备支持 TrollStore，直接 AirDrop/文件导入 `EmbyFlow-unsigned.ipa` 永久免签安装。

### 4. Windows 浏览器实时远程调试真机（替代 Xcode Console）
1. 在 iPhone / iPad 打开 EmbyFlow → **设置** → 开启 **「开启局域网 Web 调试台」**；
2. 确保手机与 Windows 电脑在同一 Wi-Fi 下，用 Windows 浏览器打开页面显示的 `http://<设备IP>:19888`；
3. 即可实时观察每次 Emby API 请求、`CF-RAY`、本地代理 302 落地节点、分块缓存命中、播放器缓冲进度与脱敏运行日志，并支持一键导出诊断 JSON。
4. 如需抓取 iOS 系统级底层崩溃日志，可用 Windows 本机 Python 安装：`pip install pymobiledevice3`，然后执行 `pymobiledevice3 syslog live`。
