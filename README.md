# PlayerXReader (Flutter + media_kit + SMB / WebDAV)

轻量级安卓多媒体与漫画播放器，支持 **SMB 2.0 / 3.0 / 3.1.1**、**WebDAV (HTTP/HTTPS)** 与本地存储浏览，内置流式 HTTP Range 代理、视频/漫画缩略图缓存、进度条拖动预览抽帧引擎、流式 CBZ/ZIP/文件夹漫画阅读器以及基于 **libmpv (`media_kit`)** 的高清音视频播放器，并提供完整 **简体中文 / English** 双语支持。

## 核心功能

### 1. 网络存储与文件浏览器
- **多协议支持**：
  - **SMB 3.0 (`dart_smb2`)**：支持 SMB 2.0 / 3.0 / 3.1.1、AES-GCM 传输加密（Seal）、多 Worker 连接池，共享名留空时自动列出共享目录。
  - **WebDAV (`WebDavService`)**：支持 HTTP / HTTPS（可选允许自签名证书）、Basic 认证、基础路径与完整 URL 自动解析。
  - **本地存储**：支持浏览 Android 设备本地音视频、图片文件夹与漫画压缩包。
- **缩略图引擎与调试**：
  - 支持 **FFmpeg** 与 **Android 原生硬解 (`MediaMetadataRetriever`)** 两种缩略图生成模式；开启原生硬解后，若单文件提取失败会自动无缝回退至 FFmpeg 兜底。
  - 支持自定义缩略图并发数、长路径哈希磁盘缓存与队列尾部重试，并在浏览器设置中提供可开关的**缩略图调试悬浮层**。
- **视图、排序与历史管理**：
  - 支持列表、双列网格、三列书架视图切换，以及按**名称 / 大小 / 修改日期**的目录独立记忆排序（支持升序/降序与文件夹始终置顶）。
  - 列表显示文件大小与修改日期，漫画条目同步显示阅读进度（`【P X/Y】`）。
  - 支持当前目录及祖先文件夹最近播放高亮、首页**最近播放 / 最近访问**入口、长按上下文菜单清除单文件或当前目录历史记录、设置页一键清空全部历史记录，以及系统隐藏目录（如 `$RECYCLE.BIN`、`@eaDir`、`#recycle` 等）自动过滤。

### 2. 音视频播放器 (`media_kit` / libmpv)
- **解码与倍速**：
  - 支持 Android `MediaCodec` 硬解与软解一键无缝切换并自动记忆。
  - 提供 `0.5x ~ 8.0x` 11 档倍速与高倍速分级跳帧优化（`nonref` / `bidir` / `nonkey`），切换回 `1x` 时自动恢复全帧解码并校验速率同步。
- **拖动预览与手势控制**：
  - **4 种拖动预览抽帧引擎**：FFmpeg 兼容模式、Android 原生硬解 (`MediaMetadataRetriever`)、FFmpeg 两阶段混合抽帧、原生硬解两阶段混合抽帧；支持 3 档采样质量、固定缩放开关、240p 长边自适应宽高比的无边框柔和阴影预览浮层、可配 LRU 磁盘缓存（默认 `1024 MB`，最高 `2048 MB`）及**拖动预览调试悬浮层**。
  - **手势操作**：支持自定义左右滑动（单次滑动跳转上限为视频总时长的 2%，线性速度增益兼顾精细微调与快速跳转，实时复用图像预览）、上下滑动调节亮度与系统音量、长按倍速及下滑锁定倍速。
- **音轨、字幕与后台播放**：
  - 双栏独立音轨/字幕选择面板，支持单视频轨道记忆、外部字幕加载以及全局首选音轨/字幕语言自动匹配。
  - 支持音频封面提取与后台通知栏媒体控制（可在设置中开启后台继续播放）。

### 3. 流式漫画阅读器 (`.cbz` / `.zip` / 图片文件夹)
- **流式按需解析**：无需下载整包，通过本地代理与 HTTP/SMB Range 流式读取 ZIP 中央目录并利用 `Isolate.run` 按页按需解压，支持单页、双页与条漫阅读模式。
- **双条漫引擎**：默认使用基于 Chromium `WebView` + 本地 HTTP 代理的高性能条漫引擎（3 并发视口优先加载、单页错误提示与重试），可在设置中切换为原生 `ListView` 条漫引擎。
- **自动降采样 (Auto-Downscale)**：支持自定义短边阈值（默认 `1080p`）、4 种重采样算法（Nearest / Bilinear / Bicubic / Lanczos-3）、输出格式（JPEG / PNG / Auto）与画质、并发数及 `2:1` 双向优先后台调度队列（翻页自动重置优先级），附带**降采样调试悬浮层**。
- **进度与设置**：支持漫画阅读位置记忆开关（默认关闭）与完整阅读器设置项。

### 4. 本地缓存代理、多语言与持久化
- **Loopback 流式代理 (`SmbStreamProxy`)**：支持可调内存缓冲块大小（默认 `64 MB`），统一加速视频、拖动预览、缩略图与漫画条漫加载。
- **多语言支持 (`gen-l10n`)**：内置简体中文与 English 界面语言切换（`LocaleService`），覆盖全部设置子页面、弹窗与调试面板。
- **三层本地持久化**：`flutter_secure_storage`（加密存储服务器凭据）、`sqflite`（播放进度、音轨字幕、漫画页数与进度、访问历史与配置键值）及独立文件缓存/运行日志导出。

## 核心技术栈
- **播放器**: `media_kit` + `media_kit_video` + `media_kit_libs_video` (`libmpv`)
- **网络协议**: `dart_smb2` (SMB2/3/3.1.1) + 内置 `WebDavService` + `SmbStreamProxy` (Loopback HTTP Range 代理)
- **缩略图与抽帧**: `ffmpeg_kit_flutter_new` + `fc_native_video_thumbnail` + Android 原生 `MediaMetadataRetriever` (`SeekPreviewRetrieverHandler.kt`)
- **条漫渲染与图像处理**: `webview_flutter` + `archive` + `image`
- **持久化与多语言**: `sqflite` + `flutter_secure_storage` + `flutter_localizations` / `intl`

## 项目结构 (`lib/`)
- `models/`: 数据模型与设置项（`smb_server.dart`、`browser_item.dart`、`playback_settings.dart`、`gesture_settings.dart`、`comic_settings.dart`、`browser_settings.dart`、`smb_settings.dart`）
- `services/`: 核心服务层（`remote_server_repository.dart`、`smb_service.dart`、`webdav_service.dart`、`smb_stream_proxy.dart`、`thumbnail_service.dart`、`seek_preview_service.dart`、`streaming_zip_reader.dart`、`image_folder_reader.dart`、`comic_downscale_service.dart`、`comic_downscale_scheduler.dart`、`background_playback_service.dart`、`media_history_service.dart`、`playlist_controller.dart`、`locale_service.dart`、`app_database.dart`、`secure_storage_service.dart`、`app_logger.dart`）
- `screens/`: 主页、文件浏览器、播放器、漫画阅读器、最近历史页及 `settings/` 各设置子页面（播放、手势、漫画、浏览器、SMB、日志、关于与界面语言）
- `widgets/`: 独立复用组件（`server_edit_dialog.dart`、`browser_item_cards.dart`、`player_sheets.dart`、`seek_preview_overlay.dart`、`seek_preview_debug_overlay.dart`、`thumbnail_debug_overlay.dart`、`comic_downscale_debug_overlay.dart`、`streaming_comic_page.dart`、`web_comic_strip_view.dart`、`audio_player_view.dart`）
- `l10n/`: 多语言资源文件（`app_zh.arb`、`app_en.arb`、`l10n_ext.dart`）
- `utils/`: 通用工具（`cache_key_utils.dart`）

## 如何构建 APK

### 方式一：本地构建
确保已安装 Flutter SDK（建议 >= 3.38）与 Android SDK：
```bash
flutter pub get
flutter build apk --release --split-per-abi --android-skip-build-dependency-validation
```
生成的 APK 位于 `build/app/outputs/flutter-apk/`（真机通常安装 `app-arm64-v8a-release.apk`）。

### 方式二：GitHub Actions 自动构建（无需本地环境）
项目已包含 `.github/workflows/build_apk.yml`：
1. 将代码推送到 GitHub 仓库的 `main` 分支。
2. 在 GitHub 仓库 **Actions** 页面等待构建完成，即可直接下载产物中的 APK 安装。
