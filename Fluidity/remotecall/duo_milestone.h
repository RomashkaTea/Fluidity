#import <Foundation/Foundation.h>

#import "krw.h"
#import "duo_worker_io.h"

NS_ASSUME_NONNULL_BEGIN

/// True only after RCDemoResolveTarget() resolves the live boot to the 42-bit
/// ("Duo") RemoteCall layout.
FOUNDATION_EXPORT BOOL krw_duo_remotecall_milestone_is_supported(void);

/// Routes this module's mapped I/O through the authenticated foreground
/// worker. A failed RPC never falls back to controller-local kernel I/O.
FOUNDATION_EXPORT BOOL krw_duo_attach_worker_io(
    RCDuoWorkerIO *io, NSError **error);
FOUNDATION_EXPORT void krw_duo_detach_worker_io(void);
FOUNDATION_EXPORT BOOL krw_duo_worker_io_quarantined(void);

/// Applies SpringBoard's live SBFluidSwitcherAnimationSettings response values
/// through RemoteCall without hooking or respring. `previous*Speed` describe
/// the multipliers Fluidity applied earlier in this boot (1.0 when untouched),
/// so re-applies compute an absolute delta instead of compounding. Requires a
/// resolved Duo layout from RCDemoResolveTarget() and the verified socket
/// carrier.
FOUNDATION_EXPORT BOOL krw_duo_apply_animation_speed(
    BOOL enabled, double openSpeed, double closeSpeed,
    double previousOpenSpeed, double previousCloseSpeed,
    double previousHomeSpeed, BOOL syncHome,
    void (^ _Nullable progress)(NSInteger stage),
    krw_log_block_t _Nullable logger,
    NSError **error);

NS_ASSUME_NONNULL_END
