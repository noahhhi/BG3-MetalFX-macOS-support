#pragma once
#import <Foundation/Foundation.h>


namespace liveScale {
// Install with the validated main executable's image slide.
// A NO result disables switching only. It never changes startup preferences.
bool initialize(intptr_t slide);

// From the serialized control lane, outside the capture lock and between
// clips. Mode 0 is native TAA, mode 3 is MetalFX over BG3's FSR1 sizing.
// cap=0 preserves the current limit, -1 disables only its enable bit. A
// positive cap must be one of the supported cadence trials. The player
// accepts only 0 and never edits the cap. Publishing is asynchronous in
// BG3. Wait for readback AND a stable GPU path and dimensions before capture.
NSDictionary *request(int mode, int quality, int cap = 0);
// Disable MetalFX and restore Off/SMAA/TAA. The temporary resize barrier
// uses request(0,4), which deliberately keeps the game's TAA pass alive.
NSDictionary *disable(int originalAA);
NSDictionary *readback();
bool canCustomize();

// Independent of the panel. Clear CASEnabled/UpscaleSharpness and enforce
// TAA only while MetalFX is linked. Capture the previous AA for Off.
// No preset setter, change to the frame limit, or preference write.
bool clearSharpening();
// Full-size native TAA progress, driven by Metal command-buffer completion.
void observeNative(unsigned width, unsigned height, double encoded, double finished);
// From the idle control lane, only after switching to a settled native TAA
// view. This never changes BG3's current resolution, frame limit or settings.
// readback() reports scaleProfile, renderPercent, profileSwitchable and
// profileReady. percent-34 ... percent-100 reserve FSR slot zero. A zero
// renderPercent means the original preset table is active.
NSDictionary *changeProfile(NSString *name);
} // namespace liveScale
