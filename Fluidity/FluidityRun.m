#import "bridging_header.h"
#import "demo_target.h"
#import "krw.h"
#import "krw_private.h"
#import "remotecall/duo_milestone.h"
#import "remotecall/duo_worker_io.h"

#import <sys/sysctl.h>
#import <sys/time.h>

static NSString *const kFluidityBootSessionKey = @"FluidityAppliedBootSession";
static NSString *const kFluiditySpringBoardPIDKey = @"FluidityAppliedSpringBoardPID";
static NSString *const kFluidityAppliedOpenKey = @"FluidityAppliedOpenSpeed";
static NSString *const kFluidityAppliedCloseKey = @"FluidityAppliedCloseSpeed";
static NSString *const kFluidityAppliedHomeKey = @"FluidityAppliedHomeSpeed";

static void FluidityLog(NSString *line)
{
    NSLog(@"[Fluidity] %@", line);
    static NSFileHandle *handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/Fluidity.log"];
        [NSFileManager.defaultManager createFileAtPath:path
                                              contents:nil
                                            attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
        [handle seekToEndOfFile];
    });

    NSData *data = [[line stringByAppendingString:@"\n"]
        dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    }
}

static NSString *FluidityBootSession(void)
{
    char value[128] = {0};
    size_t size = sizeof(value) - 1;
    if (sysctlbyname("kern.bootsessionuuid", value, &size, NULL, 0) == 0) {
        value[sizeof(value) - 1] = '\0';
        if (strlen(value) > 0) {
            NSString *session = [NSString stringWithUTF8String:value];
            if (session.length) return session;
        }
    }
    // Some sandboxes do not expose kern.bootsessionuuid; boot time is a
    // sufficient boot-scoped identity when it is unavailable.
    struct timeval bootTime = {0};
    size = sizeof(bootTime);
    if (sysctlbyname("kern.boottime", &bootTime, &size, NULL, 0) == 0 &&
        size == sizeof(bootTime) && bootTime.tv_sec > 0) {
        return [NSString stringWithFormat:@"boot-%lld-%d",
            (long long)bootTime.tv_sec, (int)bootTime.tv_usec];
    }
    return @"";
}

static double FluidityClampSpeed(double value)
{
    if (value != value || value <= 0.0) return 1.0;
    if (value < 0.15) return 0.15;
    if (value > 3.0) return 3.0;
    return value;
}

// Previous multipliers are only valid while both the boot session and the
// SpringBoard process that received them are still alive. Otherwise SpringBoard
// has reloaded stock values and the baseline is 1.0.
static void FluidityLoadPreviousSpeeds(NSString *bootSession,
                                       pid_t springBoardPID,
                                       double *openOut, double *closeOut,
                                       double *homeOut)
{
    *openOut = 1.0;
    *closeOut = 1.0;
    *homeOut = 1.0;
    if (!bootSession.length || springBoardPID <= 1) return;

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *savedSession = [defaults stringForKey:kFluidityBootSessionKey];
    NSInteger savedPID = [defaults integerForKey:kFluiditySpringBoardPIDKey];
    double savedOpen = [defaults doubleForKey:kFluidityAppliedOpenKey];
    double savedClose = [defaults doubleForKey:kFluidityAppliedCloseKey];
    double savedHome = [defaults doubleForKey:kFluidityAppliedHomeKey];
    BOOL valid = [savedSession isEqualToString:bootSession] &&
        savedPID == (NSInteger)springBoardPID &&
        savedOpen >= 0.15 && savedOpen <= 3.0 &&
        savedClose >= 0.15 && savedClose <= 3.0 &&
        savedHome >= 0.15 && savedHome <= 3.0;
    if (!valid) return;
    *openOut = savedOpen;
    *closeOut = savedClose;
    *homeOut = savedHome;
}

static void FluidityStoreAppliedSpeeds(NSString *bootSession,
                                       pid_t springBoardPID,
                                       double openSpeed, double closeSpeed,
                                       BOOL syncHome,
                                       double previousHomeSpeed)
{
    if (!bootSession.length || springBoardPID <= 1) return;
    openSpeed = FluidityClampSpeed(openSpeed);
    closeSpeed = FluidityClampSpeed(closeSpeed);
    double homeSpeed = syncHome ?
        (openSpeed + closeSpeed) * 0.5 :
        FluidityClampSpeed(previousHomeSpeed);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:bootSession forKey:kFluidityBootSessionKey];
    [defaults setInteger:(NSInteger)springBoardPID
                  forKey:kFluiditySpringBoardPIDKey];
    [defaults setDouble:openSpeed forKey:kFluidityAppliedOpenKey];
    [defaults setDouble:closeSpeed forKey:kFluidityAppliedCloseKey];
    [defaults setDouble:homeSpeed forKey:kFluidityAppliedHomeKey];
}

static void ReportRemoteCallStage(void (^report)(FluidityPhase),
                                  NSInteger stage)
{
    switch (stage) {
        case 0: report(FluidityPhaseFind); break;
        case 1: report(FluidityPhaseRemoteCall); break;
        case 2: report(FluidityPhaseRemoteCall2); break;
        case 3: report(FluidityPhaseRemoteCall3); break;
        default: break;
    }
}

static BOOL RunAnimationSpeed(BOOL enabled, double openSpeed,
                              double closeSpeed,
                              double previousOpenSpeed,
                              double previousCloseSpeed,
                              double previousHomeSpeed,
                              BOOL syncHome,
                              void (^report)(FluidityPhase))
{
    RCDuoWorkerIOPrepareLocalToken();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RCDuoWorkerIOServer();
    });

    RCDuoWorkerIO io = {.fd = -1};
    NSError *error = nil;
    BOOL connected = RCDuoWorkerIOConnect(&io, NULL, &error);
    BOOL attached = connected && krw_duo_attach_worker_io(&io, &error);
    BOOL passed = attached && krw_duo_apply_animation_speed(
        enabled, openSpeed, closeSpeed,
        previousOpenSpeed, previousCloseSpeed, previousHomeSpeed,
        syncHome, ^(NSInteger stage) {
            ReportRemoteCallStage(report, stage);
        }, ^(NSString *line) {
            FluidityLog(line);
        }, &error);

    if (attached) krw_duo_detach_worker_io();
    if (io.fd >= 0 && !krw_duo_worker_io_quarantined()) {
        RCDuoWorkerIOQuiesce(&io, NULL);
        RCDuoWorkerIOClose(&io);
    }
    if (!passed) {
        FluidityLog([NSString stringWithFormat:
            @"animation speed failed: %@",
            error.localizedDescription ?: @"unknown error"]);
    }
    return passed;
}

void FluidityApplyAnimationSpeed(BOOL enabled, double openSpeed,
                                 double closeSpeed, BOOL syncHome,
                                 void (^phase)(FluidityPhase))
{
    void (^report)(FluidityPhase) = [phase copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (krw_duo_worker_io_quarantined()) {
            FluidityLog(
                @"a previous Duo call retained unsafe kernel state; reboot required");
            report(FluidityPhaseFailed);
            return;
        }

        FluidityLog([NSString stringWithFormat:
            @"requested enabled=%d open=%.2f close=%.2f sync_home=%d",
            enabled ? 1 : 0, openSpeed, closeSpeed, syncHome ? 1 : 0]);
        report(FluidityPhaseKASLR);
        int status = krw_init(^(NSString *line) {
            FluidityLog(line);
            if ([line containsString:@"KASLR RESOLVED"] ||
                [line containsString:@"KASLR CACHE HIT"]) {
                report(FluidityPhaseExploit);
            }
        });
        if (status != KRWStatusOK) {
            FluidityLog([NSString stringWithFormat:@"krw_init failed: %@",
                krw_last_error()]);
            int cleanup = krw_deinit();
            if (cleanup != KRWStatusOK) {
                FluidityLog([NSString stringWithFormat:
                    @"KRW cleanup after initialization failure failed: %@",
                    krw_last_error()]);
            }
            report(FluidityPhaseFailed);
            return;
        }

        KRWInfo info = krw_info();
        FluidityLog([NSString stringWithFormat:
            @"krw ready slide=%#llx base=%#llx",
            info.kernelSlide, info.kernelBase]);

        NSString *layoutError = nil;
        if (!RCDemoResolveTarget(&layoutError) ||
            RCDemoCurrentTarget() != RCDemoTargetDuo) {
            FluidityLog([NSString stringWithFormat:
                @"animation speed requires a resolved 42-bit RemoteCall layout: %@",
                layoutError ?: @"non-Duo target"]);
            int cleanup = krw_deinit();
            if (cleanup != KRWStatusOK) {
                FluidityLog([NSString stringWithFormat:@"KRW cleanup failed: %@",
                    krw_last_error()]);
            }
            report(FluidityPhaseFailed);
            return;
        }

        const RCDemoLayout *layout = RCDemoCurrentLayout();
        FluidityLog([NSString stringWithFormat:
            @"RemoteCall layout=duo va=%u proc_ro=%#x task=%#x threads=%#x tro=%#x ast=%#x ctid=%#x guard=%#x",
            layout->kernel_va_bits, layout->proc_ro, layout->proc_ro_task,
            layout->task_threads, layout->thread_t_tro, layout->thread_ast,
            layout->thread_ctid, layout->task_exc_guard]);

        pid_t springBoardPID = RCDemoPIDForName("SpringBoard");
        NSString *bootSession = FluidityBootSession();
        double previousOpen = 1.0, previousClose = 1.0, previousHome = 1.0;
        if (springBoardPID > 1) {
            FluidityLoadPreviousSpeeds(bootSession, springBoardPID,
                                       &previousOpen, &previousClose,
                                       &previousHome);
        }
        FluidityLog([NSString stringWithFormat:
            @"SpringBoard pid=%d boot=%@ previous open=%.3f close=%.3f home=%.3f",
            springBoardPID, bootSession, previousOpen, previousClose,
            previousHome]);

        BOOL passed = RunAnimationSpeed(
            enabled, openSpeed, closeSpeed,
            previousOpen, previousClose, previousHome, syncHome, report);
        if (passed && enabled && springBoardPID > 1) {
            FluidityStoreAppliedSpeeds(bootSession, springBoardPID,
                                       openSpeed, closeSpeed, syncHome,
                                       previousHome);
        }
        if (krw_duo_worker_io_quarantined()) {
            FluidityLog(
                @"KRW cleanup skipped because RemoteCall retained an unsafe worker; reboot required");
            passed = NO;
        } else {
            int cleanup = krw_deinit();
            if (cleanup != KRWStatusOK) {
                FluidityLog([NSString stringWithFormat:@"KRW cleanup failed: %@",
                    krw_last_error()]);
                passed = NO;
            }
        }
        report(passed ? FluidityPhaseDone : FluidityPhaseFailed);
    });
}
