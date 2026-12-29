# PlayerXReader (Flutter + media_kit + Media3 + SMB / WebDAV)

[简体中文](#简体中文) | [English](#english)

---

## 简体中文

轻量级 Android 多媒体与漫画播放器（当前版本：`1.0.4+5`），支持 **SMB 2.0 / 3.0 / 3.1.1**、**WebDAV (HTTP/HTTPS)** 与本地存储浏览。采用双播放引擎架构：**视频播放基于 `libmpv` (`media_kit`)**，**音乐播放基于 `AndroidX Media3 (ExoPlayer 1.11.2)`**，内置流式 HTTP Range 代理、视频/漫画缩略图缓存、进度条拖动预览抽帧引擎、流式 CBZ/ZIP/文件夹漫画阅读器，并提供 **简体中文 / English** 双语界面切换。

### 核心功能

#### 1. 网络存储与文件浏览器
- **多协议支持**：
  - **SMB 2.0 / 3.0 / 3.1.1（Android NDK `libsmb2`）**：通过 JNI 原生完成共享列表、目录浏览、下载、随机 Range 读取与视频流传输；不再依赖 Dart SMB 客户端。
  - **WebDAV (`WebDavService`)**：支持 HTTP / HTTPS（可选允许自签名证书）、Basic 认证、基础路径与完整 URL 自动解析。
  - **本地存储**：支持浏览 Android 设备本地音视频、图片文件夹与漫画压缩包。
- **缩略图引擎与调试**：
  - SMB 视频列表缩略图统一使用 **`libsmb2` + FFmpeg 自定义 AVIO** 抽帧；本地与 WebDAV 使用 FFmpegKit。
  - 支持自定义缩略图并发数、长路径哈希磁盘缓存与队列尾部重试，并在浏览器设置中提供可开关的**缩略图调试悬浮层**。
- **视图、专辑识别、滚动与历史管理**：
  - 支持**列表、双列网格、三列书架、专辑视图**切换，按**名称 / 大小 / 修改日期**的目录独立记忆排序（升序/降序、文件夹置顶）。
  - 支持**专辑文件夹自动识别**（模式 1 文件夹名关键词/通配符/正则规则，模式 2 按音频内容识别，可选子文件夹拦截开关与白名单）。
  - 处于专辑视图的文件夹退出时**单向一次性生成降采样封面图标**（支持在文件夹内手动下拉刷新更新；切回非专辑视图自动恢复普通文件夹图标）；在列表/网格/书架等长方形容器中自动使用低分辨率模糊底图进行**毛玻璃两侧/上下填充**。
  - 返回上一级精确恢复目录滚动位置，右侧配有交互式自动隐藏滚动条。
  - 支持最近播放高亮、首页**最近播放 / 最近访问**入口、长按清除单文件或目录历史记录，以及系统隐藏目录自动过滤。

#### 2. 视频播放器 (`media_kit` / libmpv)
- **解码与倍速**：
  - 支持 Android `MediaCodec` 硬解与软解一键无缝切换并自动记忆。
  - 提供 `0.5x ~ 8.0x` 11 档倍速与高倍速分级跳帧优化（`nonref` / `bidir` / `nonkey`），切换回 `1x` 时自动恢复全帧解码。
- **拖动预览与三区双击手势**：
  - SMB 视频拖动预览使用复用的 **FFmpeg AVIO 会话**；本地与 WebDAV 使用 FFmpegKit。支持 3 档采样质量、240p 长边自适应预览浮层、LRU 磁盘缓存与**拖动预览调试悬浮层**。
  - **双击手势**：支持**左侧 / 中间 / 右侧三区**（默认左侧快退 30 秒、中间播放/暂停、右侧快进 30 秒），左右区域宽度（默认屏幕宽度 25%，`10%~45%` 可调）与跳转时间（`5~120` 秒可调）均可在设置中自定义。
  - **滑动与长按**：支持左右滑动 Seek（可按时长百分比或固定秒数限制上限）、左侧亮度/右侧音量上下滑动调节、长按倍速及下滑锁定倍速。
- **音轨与字幕**：
  - 双栏独立音轨/字幕选择面板，支持单视频轨道记忆、外部字幕加载以及全局首选音轨/字幕语言自动匹配。

#### 3. 音乐播放器 (`AndroidX Media3` / ExoPlayer 1.11.2)
- **无缝播放与交叉淡化**：
  - 原生 Gapless 滑动 2 项队列、双 ExoPlayer 等功率交叉淡化，以及播放/暂停微淡入淡出。
- **响度归一化与信号路径**：
  - 支持基于 EBU R128 的单曲/专辑响度扫描（`AudioLoudnessService`），播放时在 Media3 内通过线性衰减（`ExoPlayer.volume`）或正向增益（`LoudnessEnhancer`）实时生效，并在设置改动时即时热同步。
  - 内置**音频信号路径面板（`AudioSignalPathSheet`）**，实时展示封装格式、采样率、位深、声道、目标/实测响度、应用增益、队列模式与 AudioSession 信息。
- **歌词、控制栏与后台播放**：
  - 竖屏封面/歌词与横屏分栏布局平滑切换；支持带时间戳 LRC 与无时间戳纯文本歌词，并支持网易云歌词搜索回退（`lrc` / `klyric` / `tlyric` / `romalrc`）与手动匹配。
  - 底部迷你控制栏 (`MiniAudioPlayerBar`) 与系统通知栏媒体控件同步显示专辑封面、支持切歌/进度记忆，并在连续返回退出应用时自动停止前台服务并清理通知。

#### 4. 流式漫画阅读器 (`.cbz` / `.zip` / 图片文件夹)
- **流式按需解析**：无需下载整包，通过本地代理与 HTTP/SMB Range 流式读取 ZIP 中央目录并利用 `Isolate.run` 按页解压，支持单页、双页与条漫阅读模式。
- **双条漫引擎**：默认使用基于 Chromium `WebView` + 本地 HTTP 代理的高性能条漫引擎（3 并发视口优先加载、单页错误重试），可切换为原生 `ListView` 引擎。
- **自动降采样 (Auto-Downscale)**：支持自定义短边阈值（默认 `1080p`）、4 种重采样算法（Nearest / Bilinear / Bicubic / Lanczos-3）、输出格式（JPEG / PNG / Auto）与画质、并发数及 `2:1` 双向优先后台调度队列。

#### 5. SMB 原生层解耦与持久化
- `SmbConfigRegistry` / `Smb2NativeConfigService` / `Smb2NativeFsService` / `Smb2AvioService` / `SmbService` 职责解耦，文件系统传输与视频抽帧互不耦合。
- `SmbStreamProxy` 提供 Kotlin Loopback 流式 Range 代理与环形缓存预读。
- 三层持久化：`flutter_secure_storage`（加密存储凭据）、`sqflite`（播放进度、音轨字幕、响度缓存、封面索引、历史与配置键值）及独立磁盘缓存/运行日志导出。

### 如何构建 APK

#### 方式一：本地构建
确保已安装 Flutter SDK（建议 >= 3.38）与 Android SDK：
```bash
flutter pub get
flutter build apk --release --split-per-abi --android-skip-build-dependency-validation
```
生成的 APK 位于 `build/app/outputs/flutter-apk/`（真机通常安装 `app-arm64-v8a-release.apk`）。

#### 方式二：GitHub Actions 自动构建
项目已包含 `.github/workflows/build_apk.yml`，推送代码至 `main` 分支后可在仓库 **Actions** 页面直接下载构建产物中的 APK。

---

## English

A lightweight Android multimedia & comic reader (`1.0.4+5`) supporting **SMB 2.0 / 3.0 / 3.1.1** (Android NDK `libsmb2`), **WebDAV (HTTP/HTTPS)**, and local storage. It runs a dual playback engine: **`libmpv` (`media_kit`) for video** and **`AndroidX Media3 (ExoPlayer 1.11.2)` for music**, paired with a native HTTP Range proxy, FFmpeg AVIO thumbnails & seek previews, a streaming CBZ/ZIP/folder comic reader, and full **Simplified Chinese / English** localization.

### Key Features

#### 1. Network Storage & File Browser
- **Multi-Protocol Support**: Native JNI `libsmb2` for SMB 2.0/3.0/3.1.1, HTTP/HTTPS `WebDavService` with Basic auth, and local Android storage browsing.
- **Thumbnail Engine & Diagnostics**: `libsmb2` + FFmpeg custom AVIO for SMB video thumbnails; FFmpegKit for local/WebDAV; hash-based disk cache with tail retry queue and an optional **Thumbnail Debug Overlay**.
- **Views, Album Detection & Navigation**: List, 2-column grid, 3-column bookshelf, and **album view** with per-directory sorting. Supports **Mode 1** (folder keyword/wildcard/regex) and **Mode 2** (audio file detection with optional subfolder check & whitelist) album detection. Exiting an album folder in album view performs a **one-time downsampled cover capture** (updatable via manual pull-to-refresh; switching out of album view restores the standard folder icon). Rectangular containers use ultra-lightweight **frosted-glass side/vertical fill** around the intact cover. Includes accurate per-directory scroll restoration and an interactive auto-hiding scrollbar.

#### 2. Video Player (`media_kit` / libmpv)
- **Decoding & Speed**: One-tap Android `MediaCodec` hardware/software switching and `0.5x ~ 8.0x` playback speeds with tiered frame-skipping.
- **Seek Preview & 3-Zone Double-Tap Gestures**: Reusable FFmpeg AVIO seek previews for SMB (FFmpegKit for local/WebDAV) with 3 quality presets and LRU cache. **Double-tap zones** split the screen into **Left / Center / Right** (defaults: rewind 30s / play-pause / forward 30s) with adjustable side zone width (default `25%`, range `10%~45%`) and seek step (`5~120s`).
- **Audio & Subtitles**: Dual-column track selector with per-video memory, external subtitle loading, and preferred language matching.

#### 3. Music Player (`AndroidX Media3` / ExoPlayer 1.11.2)
- **Gapless & Crossfade**: Native 2-item sliding Gapless queue, equal-power dual-ExoPlayer crossfade, and play/pause micro-fades.
- **EBU R128 Loudness & Signal Path**: Integrated loudness scanning (`AudioLoudnessService`) applied directly in Media3 (linear attenuation via `ExoPlayer.volume`, positive gain via `LoudnessEnhancer`) with live hot-reload from settings and a real-time **Audio Signal Path sheet**.
- **Lyrics & System Controls**: Smoothly animated portrait/landscape lyrics view supporting both timestamped LRC and plain-text untimed lyrics (with Netease fallback across `lrc` / `klyric` / `tlyric` / `romalrc`). Synchronized mini player bar and notification controls with automatic foreground service cleanup on app exit.

#### 4. Streaming Comic Reader (`.cbz` / `.zip` / Image Folders)
- On-demand ZIP central-directory streaming over HTTP/SMB Range with `Isolate.run` page decompression, single/double-page and dual webtoon engines (default Chromium `WebView` + native `ListView` fallback), and background Auto-Downscale (`1080p` default, 4 resampling filters, `2:1` bidirectional scheduler).

#### 5. Tech Stack
- **Video Player**: `media_kit` + `media_kit_video` + `media_kit_libs_video` (`libmpv`)
- **Music Player**: `AndroidX Media3 (ExoPlayer 1.11.2)`
- **Protocols & Proxy**: Android NDK `libsmb2` + `WebDavService` + `SmbStreamProxy`
- **Thumbnails & Frame Extraction**: FFmpeg custom AVIO (`libsmb2`) + `ffmpeg_kit_flutter_new`
- **Reader & Imaging**: `webview_flutter` + `archive` + `image`
- **Storage & Localization**: `sqflite` + `flutter_secure_storage` + `flutter_localizations` / `intl`

### Build APK

#### Local Build
Requires Flutter SDK (>= 3.38) and Android SDK:
```bash
flutter pub get
flutter build apk --release --split-per-abi --android-skip-build-dependency-validation
```
Output APKs are generated in `build/app/outputs/flutter-apk/` (`app-arm64-v8a-release.apk` for most modern devices).

#### GitHub Actions
Push changes to `main` to trigger `.github/workflows/build_apk.yml` and download the built APKs directly from the **Actions** tab.
