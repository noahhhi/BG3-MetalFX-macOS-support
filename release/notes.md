## English

**MetalFX Temporal now lives in Options → Video → Upscaling.** Drag the numeric slider in 1% steps, use the four presets or choose 100% for MetalFX Native AA. TAA follows the upscaler and your previous AA selection returns when you turn MetalFX off. The update also improves hair history, suppresses added sharpening and fits borderless output to the selected display’s usable area.

**Requirements** — Apple Silicon, macOS 26 or later, Metal 4 temporal scaling, HDR, original Steam Mac build **4.1.1.7854485**. Ad-hoc signed and not notarized. If you used v1.0.x, use the old uninstaller first. Run the game once, set sharpening and upscaling sharpness to zero, disable CAS and choose borderless mode. Quit the game and Steam before installation or removal.

Install with the following command, then use Play in Steam.

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/install.sh | /bin/sh
```

The download script pins the ZIP’s SHA-256. For manual installation, verify the ZIP against SHA256SUMS.txt, extract it and run `/bin/sh ./install.sh` inside the extracted directory. The installer backs up Steam configuration and updates only this game’s launch option. It leaves the game bundle and saves untouched. No additional .pak is needed.

Uninstall with the following command or run the extracted uninstall.sh.

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/uninstall.sh | /bin/sh
```

On an M4 Pro’s built-in display at 3456 × 2160, Quality averaged 42.76 FPS with 2.03 ms frame-interval SD. A separate unobstructed trace showed 303/303 game surfaces direct to display and 306/306 swaps aligned with VSync. The two Performance windows measured 56.04 and 57.37 FPS. Results vary by scene. There was no high-speed optical test. Physical MacBook Air and external-display testing is still pending.

[Setup, limitations and troubleshooting](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/README.md) · [Validation](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/docs/validation.md)

## 简体中文

**在「选项 → 视频 → 上采样」选择 MetalFX**，使用四个预设或 34%–100% 数字滑块。100% 使用等尺寸 MetalFX 原生抗锯齿。启用时锁定 TAA，关闭时恢复原有抗锯齿设置。此版同时改进毛发时域处理、关闭额外锐化，并按显示器安全区适配无边框画面。

**要求**为 Apple 芯片、macOS 26 或更新系统、Metal 4 时域超分和 HDR，仅支持原版 Steam Mac **4.1.1.7854485**。使用本机临时签名，未公证。请用旧版自带的工具先卸载 v1.0.x。运行一次原版，锐化和上采样锐化调至零，关闭 CAS，选择无边框窗口。安装或卸载前完全退出游戏与 Steam。

一行安装，完成后直接在 Steam 启动。

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/install.sh | /bin/sh
```

脚本内置 ZIP 的 SHA-256。也可以手动下载 ZIP 和 SHA256SUMS.txt，核对后解压，在包内执行 `/bin/sh ./install.sh`。工具会备份 Steam 配置，只修改本游戏启动项，保留游戏本体和存档，无需另装 .pak。

一行卸载，或运行解压目录内的 uninstall.sh。

```sh
curl -qfsSL https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0/uninstall.sh | /bin/sh
```

M4 Pro 内屏自动适配至刘海下方 3456 × 2160，品质档平均 42.76 FPS，帧间隔标准差 2.03 ms。独立跟踪的 303 个游戏显示面全部直通，306 次换帧全部命中 VSync。性能档两轮为 56.04 和 57.37 FPS。数据来自单一场景，未使用高速相机，MacBook Air 和外接屏仍待实机验证。

[中文安装与故障排查](https://github.com/noahhhi/BG3-MetalFX-macOS-support/blob/v1.1.0/README.zh-CN.md)
