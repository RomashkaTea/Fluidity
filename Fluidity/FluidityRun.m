#import "bridging_header.h"
#import "demo_target.h"
#import "krw.h"
#import "krw_private.h"
#import "remotecall/duo_milestone.h"
#import "remotecall/duo_worker_io.h"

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
                              double closeSpeed, BOOL syncHome,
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
        enabled, openSpeed, closeSpeed, syncHome, ^(NSInteger stage) {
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
                @"animation speed requires a resolved 42-bit Duo RemoteCall layout: %@",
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

        BOOL passed = RunAnimationSpeed(enabled, openSpeed, closeSpeed,
                                        syncHome, report);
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
