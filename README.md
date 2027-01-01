<p align="center">
  <img src="Resources/BrandMark.svg" width="96" height="96" alt="RAW HDR Viewer" />
</p>

<h1 align="center">RAW HDR Viewer</h1>

<p align="center">
  <strong>一款专为 Apple Silicon MacBook Pro（Liquid Retina XDR）打造的原生 Swift + Metal 1600-nit 真 HDR RAW 看图器，附带跨平台 Rust 局域网极速图床桥接服务。</strong><br/>
  Native Swift + Metal 1600-nit XDR RAW/HDR photo viewer for macOS, paired with a zero-dependency cross-platform Rust LAN bridge server.
</p>

<p align="center">
  <sub>Co-crafted by Hendrix, Gemini Neon &amp; Grok</sub>
</p>

---

## 为什么做这个工具？ / Why?

macOS 自带的「预览（Preview）」在看相机 RAW（如 Sony `.ARW`、Nikon `.NEF`、Fujifilm `.RAF`）时加载慢、内存占用高、鼠标滚轮缩放不顺手；Finder 浏览 SD 卡时又会频繁自动切换视图。

**RAW HDR Viewer** 专注于做好摄影师看片与选片最核心的几件事：

- **真 1600-nit Liquid Retina XDR 硬件背光激发**
  - 使用独立无子视图的 16-bit 浮点 `CAMetalLayer`（`.rgba16Float` + `extendedLinearDisplayP3` + `toneMapMode = .never` + `preferredDynamicRange = .high`），直接调度 MacBook Pro XDR Mini-LED 硬件背光，而非普通色彩提亮。
  - 实时读取系统底层 `CoreDisplay` / `DisplayServices` 亮度信息，顶栏直观展示照片高光余量（`HDR +2.3 EV`）与屏幕实时激发亮度（`激发 1600 nit` / `SDR 400 nit`）。
  - 按 `H` 键随时一键平滑对比 HDR / SDR。
- **120Hz ProMotion 丝滑缩放手感（触控板 + 鼠标双友好）**
  - **触控板**：iOS 照片同款双指捏合直操 + 临界阻尼弹簧回弹 + 双指橡皮筋惯性平移。
  - **鼠标**：Windows 照片同款滚轮上滚放大 / 下滚缩小（支持光标锚定、边界橡皮筋阻尼回弹、左键拖拽惯性平移），同时完整兼容 LinearMouse 的 `⌘ + 滚轮` 缩放拦截。
  - 默认低内存加载显示分辨率，仅在放大接近 `1:1` 像素时按需拉起传感器全像素，翻看上千张 RAW 内存依然平稳。
- **通用任意层级 RAW 目录发现 & 永不乱跳的液态玻璃侧边栏**
  - 自动识别**相机 SD 卡**（索尼 / 尼康 / 富士 / 佳能 / 徕卡等）、**外接移动硬盘**与**局域网共享盘**。
  - 任意深度递归反推 RAW 文件所在的上一层目录，自动解析索尼 8 位 DCF 日期目录（如 `11661226 → 2026-12-26`）、智能合并同名 `RAW` 子目录防止撞名，并过滤无关系统/垃圾目录。
  - 列表 / 缩略图网格视图持久化锁定，再也不像 Finder 那样自己乱切；推出 SD 卡时自动检测占用进程（告别 `OSStatus -47`）并支持一键重试或强制推出。
- **一键跳转 Photoshop Camera Raw（`E` / `⌘E`）**
  - 看中哪张片子直接一键唤起 Adobe Photoshop Camera Raw 进入精修。
- **跨平台 Rust 局域网极速桥（`BridgeServer`）**
  - 如果你的 RAW 照片存放在局域网里的旧 Windows 笔记本或 Linux NAS 上，SMB 在弱 Wi-Fi 下看 50 MB RAW 动辄 10 秒/张。
  - 在远端运行仅 **1.5 MB** 的单文件 Rust 服务 `raw-hdr-bridge`（`tokio + axum`，常驻内存约 **13 MB**，256-bit Bearer Token 鉴权 + 只读沙箱）：
    - 8,000+ 张 RAW 目录索引：**~10 ms**
    - 纯 Rust 零 FFI 抽取 EXIF 缩略图与内嵌预览图：切图首帧 **~100 ms**
    - 停顿 `0.28s` 自动流式拉取原片进 Mac 本地 **2 GB NVMe LRU 缓存**，无缝升级 1600-nit 真 HDR（回看 **0 ms**）。

---

## 快捷键 / Shortcuts

| 按键 | 功能 |
| :--- | :--- |
| `←` / `→` | 上一张 / 下一张照片 |
| `[` / `]` 或 `⌘↑` / `⌘↓` | 上一个 / 下一个拍摄目录 |
| `Tab` / `⌘B` | 显示 / 隐藏左侧液态玻璃目录侧边栏 |
| `I` / `⌘I` | 显示 / 隐藏右侧液态玻璃 EXIF 拍摄信息面板 |
| `H` | 切换 HDR / SDR 高光对比 |
| `E` / `⌘E` | 在 Adobe Photoshop (Camera Raw) 中打开 |
| `0` / `1` / 双击画面 | 适应窗口 / 100% 原始像素 (1:1) |
| 鼠标滚轮 / `⌘=` `⌘-` / 触控板捏合 | 120Hz 光标锚定缩放 |
| `⌘D` | 一键读取已挂载的 SD 卡 / 移动硬盘 / 局域网极速桥 |
| `⌘⇧O` / `⌘O` | 打开文件夹 / 打开照片 |
| `⌘⇧L` | 连接局域网 Rust 极速桥服务 |
| `⌘⇧H` | 返回首页 |

---

## 快速构建与测试 / Build & Test

### 环境要求
- macOS 14+（推荐 macOS 26/27 + Apple Silicon Liquid Retina XDR 机型体验完整液态玻璃与 1600-nit XDR 背光）
- Xcode Command Line Tools（Swift 6+）

### 编译并安装 macOS 应用
```bash
git clone https://github.com/Hendrix0801/RawHDRViewer.git
cd RawHDRViewer

# 1. 编译 Release 版 RawHDRViewer.app
./build.sh

# 2. 运行全部自动化测试（Swift GPU/HDR/目录解析测试 + Rust 服务端单元测试）
./test.sh

# 3. 安装到「应用程序」
rm -rf /Applications/RawHDRViewer.app
ditto RawHDRViewer.app /Applications/RawHDRViewer.app
open /Applications/RawHDRViewer.app
```

---

## 部署跨平台 Rust 局域网极速桥（可选）/ Rust LAN Bridge Server

源码位于 [`BridgeServer/`](BridgeServer/)，纯 Rust 实现，同时支持 **Windows** 与 **Linux / macOS**。

### 方式 1：从 Mac 一键交叉编译并部署到 Windows（含开机自启）
```bash
# 安装 Windows 交叉编译工具链（仅首次）
brew install mingw-w64
rustup target add x86_64-pc-windows-gnu

# 编译、通过 SSH 上传、配置私网防火墙 + S4U 静默开机自启并自动配对 Mac
./BridgeServer/deploy-win.sh <ssh-host> <windows-lan-ip> 'C:\Users\YourName\Pictures' 19470
```

### 方式 2：在 Linux / 任意主机上直接编译运行
```bash
cd BridgeServer
cargo build --release
./target/release/raw-hdr-bridge --bind 0.0.0.0:19470 --root /path/to/your/photos
```
首次启动会在同目录生成 `bridge-config.json`（内含自动生成的 256-bit `token`），在 Mac 端按 `⌘⇧L` 填入地址与 Token 即可连接。

---

## 项目结构 / Project Structure

```text
RawHDRViewer/
├── Sources/
│   ├── MainApp.swift                   # 主窗口、两行无边框顶栏、Home/侧边栏/Camera Raw 调度
│   ├── InteractiveMetalCanvasView.swift# 16-bit XDR Metal 画布、120Hz 物理引擎、实时硬件尼特读数
│   ├── RAWImageLoader.swift            # CIRAWFilter + ImageIO HDR 解码、显示/全像素两级缓存
│   ├── Shaders.swift                   # Metal 片元着色器、25 采样防重影顶部渐进玻璃模糊
│   ├── SDCardManager.swift             # 外接介质自动检测、通用任意层级 RAW 目录反推算法
│   ├── BrowserDrawerPanel.swift        # 左侧独立液态玻璃侧边栏、固定列表/网格视图
│   ├── EXIFInspectorPanel.swift        # 右侧独立液态玻璃 EXIF 拍摄信息面板（兼容自动/手动镜头）
│   └── RemoteBridgeClient.swift        # Rust 局域网桥客户端 + 2 GB 本地 NVMe LRU 缓存
├── BridgeServer/                       # 跨平台 Rust 高速 LAN 服务端 (tokio + axum)
│   ├── src/main.rs                     # HTTP API、Bearer Token 鉴权、Range 原片流式传输
│   ├── src/raw_extract.rs              # 纯 Rust 零 FFI 毫秒级 EXIF 缩略图/预览图提取
│   ├── src/scanner.rs                  # 多品牌任意层级 RAW 目录扫描与自然排序
│   └── deploy-win.sh                   # 一键交叉编译 + Windows 静默开机自启部署脚本
├── Resources/                          # AppIcon、BrandMark.svg、GoogleSans-Medium.ttf
├── Tests/RawHDRViewerTests.swift       # Swift 自动化测试（含真实 M4 Metal GPU HDR 测试）
├── build.sh                            # macOS .app 打包与签名脚本
└── test.sh                             # 一键全量测试脚本
```

## License

[MIT](LICENSE)
