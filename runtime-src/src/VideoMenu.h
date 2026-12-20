#pragma once
#import <Foundation/Foundation.h>
#include <cstdint>

namespace videoMenu {
// Install once on this specific Steam ARM64 build, before the game creates
// its first VideoOptionsManager. No other installation or game files touched.
bool install(intptr_t slide, NSError **error);
}
