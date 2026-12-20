#!/bin/bash
# Compile the native Steam player. The output directory must not exist.
# No Steam files, preferences or game data are read or changed by this build.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
umask 022
cd "$(dirname "$0")"
source_dir="$(pwd -P)"
if [[ $# -ne 1 || "$1" != /* || -e "$1" || -L "$1" ]]; then
    echo "Usage: runtime-src/build.sh /absolute/path/to/new-directory" >&2
    exit 64
fi
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Build in a native Apple Silicon macOS shell with Xcode." >&2
    exit 1
fi
out="$1"
mkdir -p "$(dirname "$out")"
mkdir "$out"
lib="$out/libBG3Temporal.dylib"
launcher="$out/bg3-metalfx"
flags=(
    -arch arm64 -std=c++17 -fobjc-arc -O2 -g0 -DNDEBUG -fvisibility=hidden
    -Wall -Wextra -mmacosx-version-min=26.0 -Iupstream -Isrc -Wl,-dead_strip
    "-ffile-prefix-map=$source_dir=."
    -framework Foundation -framework Metal -framework MetalFX
)
# Keep the feature registry last. The renderer references both spatial and
# temporal families. Only the temporal mode is selected by this player.
units=(
    upstream/common/gpu/GPUResources.mm
    upstream/common/gpu/MetalFXPipeline.mm
    upstream/common/native/CodePatch.mm
    upstream/features/metalfx/temporal-upscaling/TemporalJitter.mm
    upstream/features/metalfx/ultra-performance/RenderScale.mm
    upstream/features/metalfx/temporal-upscaling/TemporalJitter.S
    upstream/features/metalfx/temporal-upscaling/TemporalUpscaler.mm
    upstream/features/metalfx/spatial-upscaling/SpatialUpscaler.mm
    upstream/features/metalfx/frame-generation/FrameInterpolation.mm
    upstream/features/metalfx/renderer/MetalFXRenderer.mm
    upstream/features/metal-hooks/MetalHooks.mm
    upstream/features/custom-render-stages/CustomRenderStages.mm
    upstream/features/improved-shadows/DuplicateShadowFix.mm
    src/LiveAO.mm
    src/Material.mm
    src/Photometry.mm
    src/LiveScale.mm
    src/PlayerScale.mm
    src/VideoMenu.mm
    player/Temporal.mm
    upstream/features/root/Root.mm
)
sign() {
    xcrun strip -S -x "$1"
    codesign -f -s - --timestamp=none --identifier "$2" "$1"
    codesign --verify --strict "$1"
    [[ "$(xcrun lipo -archs "$1")" == arm64 ]]
}
xcrun clang++ "${flags[@]}" -dynamiclib -Wl,-install_name,@rpath/libBG3Temporal.dylib \
    "${units[@]}" -framework AppKit -framework QuartzCore -o "$lib"
# Keep the identifiers of the verified builds for reproducible signatures.
sign "$lib" local.bg3-metalfx.preview.runtime
digest="$(shasum -a 256 <"$lib" | cut -d' ' -f1)"
[[ "$digest" =~ ^[0-9a-f]{64}$ ]]
xcrun clang++ "${flags[@]}" "-DPLAYER_LIBRARY_SHA256=\"$digest\"" \
    player/Launcher.mm -framework AppKit -framework CoreGraphics -o "$launcher"
sign "$launcher" local.bg3-metalfx.preview
cp upstream/LICENSE "$out/LICENSE-bg3mfx.txt"
