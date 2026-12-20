#pragma once
#import <Metal/Metal.h>

// The native video menu and the optional AppKit panel use one controller.
// A fixed player build receives no settings interface or keyboard listener.
namespace playerScale {
// The native menu adapter calls these on the main queue; no panel is opened.
// A true return indicates accepted intent. Use pending/linkedAA/inputConfirmed
// to distinguish requested settings from completed render geometry.
bool setPercent(unsigned percent);
bool setPreset(unsigned quality);
bool setMetalFX(bool value, int oldAA = -1);
// Nonblocking immutable snapshot, callable off-main. Empty until ready.
NSDictionary *menuState();
bool prepare(intptr_t slide);
void activate();
void firstBuffer();
bool setRenderer(int mode);
void completed(unsigned iw, unsigned ih, unsigned ow, unsigned oh);
void nativeSubmitted(id<MTLCommandBuffer> buffer, unsigned width, unsigned height);
} // namespace playerScale
