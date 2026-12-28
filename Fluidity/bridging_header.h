#import <Foundation/Foundation.h>

// UI phases reported to SwiftUI. Keep in sync with ContentView.swift.
typedef NS_ENUM(NSInteger, FluidityPhase) {
    FluidityPhaseIdle = 0,
    FluidityPhaseKASLR = 1,
    FluidityPhaseExploit = 2,
    FluidityPhaseFind = 3,
    FluidityPhaseRemoteCall = 4,   // applying settings... (1/3)
    FluidityPhaseDone = 5,
    FluidityPhaseFailed = 6,
    FluidityPhaseRemoteCall2 = 7,  // applying settings... (2/3)
    FluidityPhaseRemoteCall3 = 8,  // applying settings... (3/3)
};

/// Runs KASLR, the kernel exploit (via the KRW engine), resolves the live
/// RemoteCall layout, and then applies SpringBoard animation speed settings
/// through RemoteCall. Executes on a background queue; the block is called on
/// that queue and must hop to the main queue itself.
void FluidityApplyAnimationSpeed(BOOL enabled, double openSpeed,
                                 double closeSpeed, BOOL syncHome,
                                 void (^phase)(FluidityPhase phase));
