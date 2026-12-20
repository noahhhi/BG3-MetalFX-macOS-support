# 博德之门 3 · macOS MetalFX v1.1.0

[English](README.md) · [下载 v1.1.0](https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/tag/v1.1.0) · [验证与构建说明](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/docs/validation.md)

在 macOS 原生 Steam 版《博德之门 3》的**选项 → 视频 → 上采样**中选择 **MetalFX**。支持的设备可用数字滑块在 **34%–100%** 之间逐点调整。100% 时输入输出等大，使用 MetalFX 原生分辨率抗锯齿。

### 安装前

- 使用 Apple 芯片、macOS 26 或更新系统、支持 Metal 4 时域超分的 GPU 和 HDR 显示器。启动器请求 HDR，本次仅测试 HDR。
- 仅支持原版 Steam Mac **4.1.1.7854485**，应用 ID 为 1086940。自动查找默认与附加 Steam 库，要求只找到一份该游戏和一个有此游戏配置的账户。会校验版本和主程序 SHA-256。暂不支持其他游戏版本、Windows、CrossOver 或 GOG。
- 先运行一次原版。将锐化、上采样锐化调到 0，关闭 CAS，选择**无边框窗口**。测试自适应呈现时使用同步三缓冲。完全退出游戏和 Steam。
- 使用老版 .pkg 或 .pak 的玩家请先用旧版卸载工具还原。请保留自定义启动项。安装器接受缺省、空值、`-NoLauncher YES` 或 `-NoLauncher YES -continueGame`，遇到其他启动器、旧 BG3MetalFX.pak 或非本工具管理的同名目录会停止。
- 本项目为非官方工具，采用本机临时签名，未经 Apple 公证。请先阅读脚本，以普通账户运行。安装不需要 sudo、Python 或 Xcode。

### 一行安装

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/install.sh | /bin/sh
```

脚本在解压前核对固定版本 ZIP 的 SHA-256，再检查包内清单和签名。装好后打开 Steam，在原游戏库点「开始游戏」。启动器会跳过 Larian 启动页，已有的继续游戏选项会保留。仅下载、验证时，可把命令末尾的 `/bin/sh` 换成 `/bin/sh -s -- --verify`。

### 手动安装

从 [Release](https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/tag/v1.1.0) 下载 `BG3-MetalFX-v1.1.0-arm64.zip` 和 `SHA256SUMS.txt` 到同一目录，在该目录打开终端运行以下命令。校验失败时停止。

```sh
grep '  BG3-MetalFX-v1.1.0-arm64.zip$' SHA256SUMS.txt | shasum -a 256 -c - &&
ditto -x -k BG3-MetalFX-v1.1.0-arm64.zip . &&
cd BG3-MetalFX-v1.1.0-arm64 &&
/bin/sh ./install.sh
```

### 游戏设置

| 预设 | 单轴输入比例 | 放大倍率 |
| --- | ---: | ---: |
| 超高品质 | 76.9% | 1.30× |
| 品质 | 66.7% | 1.50× |
| 平衡 | 58.8% | 1.70× |
| 性能 | 50% | 2.00× |
| 自定义 | 34%–100% | 滑块每次调整 1 个百分点，最低值取决于设备和尺寸 |

滑块对预设取整显示，品质档显示 67，实际仍按 1.50× 渲染。低比例会损失细节。按 **⌥⌘M** 查看或隐藏比例和实际输入尺寸，**⌥⌘[ / ⌥⌘]** 每次调低或调高一个百分点。游戏内新增文字提供简体中文及英文，辅助面板使用中文。

开启时自动接管并锁定引擎所需的 TAA 通道，关闭后恢复原有抗锯齿选择。自定义比例和抗锯齿记忆仅在本次会话中保留，游戏仍可能保存常规设置。渲染库根据实际输入比例补偿纹理采样偏置，处理毛发的时域历史，并抑制额外锐化。保留玩家的帧率上限设置。

**屏幕适配**会在启动时读取所选显示器的安全区和显示模式。刘海内屏优先选择摄像头下方的同宽区域，游戏视图和鼠标坐标一起对齐。无刘海内屏和外接屏按当前屏幕尺寸铺满，保留超宽或竖屏比例。不会更改系统显示模式或刷新率。更换屏幕后请重启游戏。检查直通显示时请关闭浮层。

### 实测与边界

M4 Pro MacBook Pro 内屏为 3456 × 2234，游戏自动使用刘海下方的 **3456 × 2160**。Steam 原入口品质档平均 **42.76 FPS**，帧间隔标准差 **2.03 ms**。另一次 Instruments 跟踪的 **303** 个可归属显示面全部直通，**306** 次换帧全部命中 VSync。性能档两轮平均 **56.04 和 57.37 FPS**。结果来自单一场景，不能保证所有场景帧率、画质持平原生或完全无撕裂。未用高速相机进行光学测量。MacBook Air 和外接屏仍待实机验证。[详细测量方法与例外](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/docs/validation.md)

### 卸载与修复

完全退出游戏和 Steam，运行下方命令，或在解压目录运行 `/bin/sh ./uninstall.sh`。

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/uninstall.sh | /bin/sh
```

工具在 `~/Library/Application Support/BG3MetalFX/SteamBackups` 保存经 SHA-256 校验的 Steam 本地配置备份。备份包含账户本地信息，请妥善保管。工具只改本游戏启动选项，在同级 `SteamPlayer` 下安装运行库。卸载时还原受管启动选项，移除受管运行库，保留备份、其他 Steam 设置、游戏本体及存档。游戏中自行调整的设置会保留。

- **游戏更新或点开始后没反应**。在解压目录运行 `./bg3-installer status` 检查安装，再运行 `./runtime/bg3-metalfx --dry-run` 查看启动检查结果。已支持版本可以重跑安装修复缺失文件或被重置的启动项。新主程序哈希不匹配时先卸载，等待兼容发行版。
- **锐化检查失败**。运行原版将锐化及上采样锐化设为零，再关闭 CAS。graphicSettings.lsx 中 CASEnabled、CASSharpness 应为 0，UpscaleSharpness 可以省略或为 0。
- **Steam 启动参数冲突**。先备份当前启动项，处理冲突后重试。避免整份覆盖 Steam 配置。
- **macOS 阻止运行**。先核对哈希和下载来源，按 [Apple 安全打开应用说明](https://support.apple.com/zh-cn/102445) 操作。请勿关闭系统保护。

### 为什么使用原生发行包

.pak 适合分发游戏数据和本地化资源。MetalFX 要读取游戏的颜色、深度、运动矢量与抖动采样，还需要接入 Metal 的呈现环节。纯数据包无法完成这些工作。此版本将原生启动器、动态库、菜单改动和翻译一起分发，无需在模组管理器中启用，也不修改磁盘上的游戏主程序。没有验证与 Steam 浮层或其他注入工具同时使用的兼容性。

项目遵循 [MITNC-1.0 许可](LICENSE)。部分原生代码来自 [AndrewTriesToCode/bg3mfx](https://github.com/AndrewTriesToCode/bg3mfx)，保留[原 MIT 许可](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/runtime-src/upstream/LICENSE)。本项目不分发游戏资产。《博德之门 3》归 Larian Studios 所有，MetalFX 为 Apple 技术。
