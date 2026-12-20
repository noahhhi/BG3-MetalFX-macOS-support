# v1.1.0 validation and build notes

## What was tested

Steam launched the native arm64 game 4.1.1.7854485 on an M4 Pro MacBook Pro running macOS 27.3. A one-shot test launcher supplied a private home, a copy of a single-player save and a process-only observer. The installed Steam option was left intact. The production renderer used by the test had SHA-256 `64804b7a172ddc5f06a036b76700a7b4082bda6d60a5a3870c90bc12ebd0dd2f`. The release builds the same renderer. The downloadable launcher adds library discovery and optional continue-game handling. It was tested separately in dry-run and synthetic library checks. The package excludes the observer, save, trial launcher, logs and traces.

The game was in borderless full screen with HDR, BT.2020 PQ, a 10-bit drawable, elevated EDR headroom, synchronized triple buffering and no test frame cap. Frame intervals were taken from the system Frame-On-Glass timeline. The nominal collection windows include only complete one-second records within the requested interval. FPS is 1000 divided by the mean interval in milliseconds. The table reports population standard deviation over the combined intervals.

| Preset | Input → output | Window | Intervals | FPS | SD | Skips |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Quality | 2304 × 1440 → 3456 × 2160 | 24.5 s | 1,026 | 42.76 | 2.03 ms | 0 |
| Performance after menu changes | 1728 × 1080 → 3456 × 2160 | 24.5 s | 1,289 | 56.04 | 3.01 ms | 0 |
| Performance repeat | 1728 × 1080 → 3456 × 2160 | 30 s | 1,664 | 57.37 | 1.63 ms | 0 |

In a separate unobstructed Metal System Trace at Quality, Instruments marked all 303 game-attributed surfaces as direct to display. All 306 swaps coincided with VSync requests. With a system dialog covering the game in an earlier run, all 292 attributed surfaces were composited. Close overlays before comparing results. Timing collection and instrumentation are separate because tracing adds overhead.

A separate development run with the same rendering policy measured a 36.03° camera turn over 120 input steps at Performance. The moving portion averaged 62.61 FPS and 1.55 ms interval SD. Differences in camera, scene, GPU load and display settings matter. These measurements do not establish native image-quality parity or universal VRR, nor do they rule out optical tearing. No high-speed camera was used.

## Geometry and controls

- The main screen reported 3456 × 2234 and a 32-point top inset before full screen. Its safe height was 2170 pixels. A compatible 3456 × 2160 mode at the same nominal refresh was available. The game view and layer used the lower 2160 lines with a 1:1 mapping. All four edges of the final 10-bit game image contained picture information. This verifies software geometry and drawable content. It cannot measure a physical panel bezel or scanout.
- The launcher captures per-display metadata before a full-screen Space can hide the camera inset. The player checks the active display and mode again. It does not force a 16:10 ratio, change the desktop mode or use a fixed model list. Alternate notebook sizes, non-notched screens, ultrawide, rotated and multi-display cases were tested in code. Only the internal display described above was physically tested.
- Actual Steam menu drags confirmed the labels 34, 64 and 100, plus preset selection. At 34%, 1175 × 734 was rendered. At 100%, MetalFX used 3456 × 2160 for input and output, 32 jitter phases and zero scale bias. Separate checks covered restoration of TAA and SMAA after disabling upscaling. A test-only image readback attempted before encoding had ended caused a Metal assertion after the first trace. The observer was corrected and all menu and edge captures were repeated in a fresh private session. The distributed renderer contains no such capture path.
- Apple references include [safeAreaInsets](https://developer.apple.com/documentation/appkit/nsscreen/safeareainsets), [display compatibility mode](https://developer.apple.com/documentation/bundleresources/information-property-list/nsprefersdisplaysafeareacompatibilitymode), [Metal game window management](https://developer.apple.com/documentation/metal/managing-your-game-window-for-metal-in-macos) and [full-screen guidance](https://developer.apple.com/design/human-interface-guidelines/going-full-screen).

## Build and check

Use Apple Silicon, Xcode with a macOS 26 or newer SDK, and Python 3.10 or later. Release builds used Xcode 27.3. Build in the repository root. No game data, administrator access or active Steam session is needed.

```sh
bash runtime-src/tests/test.sh
python3 -B installer/test_installer.py
python3 -B release/test_audit.py
python3 -B release/build.py --out build/first
python3 -B release/build.py --out build/second
for f in build/first/*; do cmp "$f" "build/second/${f##*/}" || exit 1; done
python3 -B release/test_package.py build/first
python3 -B release/audit.py --index --zip build/first/BG3-MetalFX-v1.1.0-arm64.zip \
  --file build/first/install.sh --file build/first/uninstall.sh --file build/first/SHA256SUMS.txt
```

Both output directories must be new. Use the same compiler, SDK and signing tools for byte comparisons. Release maintainers use the build command with `--refresh` to regenerate the two root download scripts with the locally built ZIP digest before tagging. Machines with a different toolchain can produce different binaries.

The public tests cover synthetic Steam libraries and account configurations, exact option restoration, reinstallation, conflicts, changed game builds, concurrent edits, failed transactions, archives and sensitive-data checks. A separate private development suite also exercised real HDR replay and timing data. Its original inputs are excluded from this repository.

## 实测说明

以上三组分别为 Steam 入口的品质档、菜单操作后的性能档和性能档复测。帧间隔来自系统记录，统计窗口只保留完整秒。品质档另做无遮挡 Instruments 录制，303 个可归属的游戏显示面全部直通，306 次换帧全部对齐 VSync。之前有系统弹窗遮挡时，292 个显示面全部走合成。

实际内屏为 3456 × 2234。游戏视图和图层用满下方的 3456 × 2160，四边均有画面信号。未拍摄物理屏幕。其他机器和外接屏只完成策略测试。测试用截图工具曾因读取过早触发一次 Metal 断言，修正时机后重新验证了游戏内菜单与画面四边。发行包不含该工具。公开启动器的额外游戏库和可选继续游戏路径使用独立预检及模拟库测试，Steam 实机测试使用相同渲染库及一次性隔离启动器。
