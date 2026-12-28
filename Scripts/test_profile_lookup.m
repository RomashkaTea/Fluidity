// Host-side check for the profile table's two states.
//
// The device/build lookup is pure C, so it runs on macOS without a device:
// this asserts that a supported tuple is armed, that the registered-but-unarmed
// entries really carry no carrier geometry or capability, and that an unknown
// tuple resolves to NULL.
//
// Build and run: Scripts/test_profile_lookup.sh
#import <Foundation/Foundation.h>

#import "krw.h"
#import "target_profile.h"

static int failures;

static void Expect(const char *label, BOOL condition, NSString *detail) {
    if (condition) {
        printf("  ok  %s %s\n", label, detail.length ? detail.UTF8String : "");
        return;
    }
    printf("  FAIL %s %s\n", label, detail.UTF8String);
    failures += 1;
}

static const KRWTargetProfile *Lookup(NSString *machine, NSString *build) {
    return KRWTargetProfileFind(machine, build);
}

static NSString *Hex(uint64_t value) {
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

int main(void) {
    @autoreleasepool {
        printf("profile lookup\n");

        // A tuple the app can actually drive: armed, and every carrier field
        // that the engine needs is populated.
        const KRWTargetProfile *supported = Lookup(@"iPhone18,4", @"24B156");
        Expect("iPhone18,4/24B156 is armed",
               supported != NULL && KRWTargetProfileIsArmed(supported),
               supported ? KRWTargetProfileName(supported) : @"");
        Expect("iPhone18,4/24B156 has carrier templates",
               supported && supported->readTemplate && supported->zeroTemplate,
               @"");

        // iPhone 14 Pro Max on 24B119: its kernelcache is not the iPhone15,4
        // image, so the entry is registered with the two measured values only.
        const KRWTargetProfile *phone = Lookup(@"iPhone15,3", @"24B119");
        Expect("iPhone15,3/24B119 is registered", phone != NULL, @"");
        Expect("iPhone15,3/24B119 is not armed",
               phone && !KRWTargetProfileIsArmed(phone),
               phone ? KRWTargetProfileName(phone) : @"");
        Expect("iPhone15,3/24B119 keeps the measured base",
               phone && phone->staticKernelBase == 0xfffffff00700c000ULL,
               phone ? Hex(phone->staticKernelBase) : @"");
        Expect("iPhone15,3/24B119 keeps the measured image size",
               phone && phone->imageSize == 0x3fa4000ULL,
               phone ? Hex(phone->imageSize) : @"");
        Expect("iPhone15,3/24B119 carries no carrier geometry",
               phone && phone->traceRingBase == 0 && phone->scratchBase == 0 &&
                   phone->textExecBase == 0 && phone->bulkReadControlBase == 0 &&
                   phone->readTemplate == NULL && phone->zeroTemplate == NULL,
               @"");

        // iPad Pro 12.9-inch 5th gen on 24A446: 64-bit KVA, unlike the
        // 39-bit-iPad16,1 geometry this table used to hold.
        for (NSString *machine in @[@"iPad13,8", @"iPad13,9"]) {
            NSString *label = [NSString stringWithFormat:@"%@/24A446", machine];
            const KRWTargetProfile *ipad = Lookup(machine, @"24A446");
            Expect([label stringByAppendingString:@" is registered"].UTF8String,
                   ipad != NULL, @"");
            Expect([label stringByAppendingString:@" is not armed"].UTF8String,
                   ipad && !KRWTargetProfileIsArmed(ipad),
                   ipad ? KRWTargetProfileName(ipad) : @"");
            Expect([label stringByAppendingString:@" keeps the measured 64-bit base"].UTF8String,
                   ipad && ipad->staticKernelBase == 0xfffffe000700c000ULL,
                   ipad ? Hex(ipad->staticKernelBase) : @"");
            Expect([label stringByAppendingString:@" keeps the measured image size"].UTF8String,
                   ipad && ipad->imageSize == 0x48f8000ULL,
                   ipad ? Hex(ipad->imageSize) : @"");
            Expect([label stringByAppendingString:@" carries no carrier geometry"].UTF8String,
                   ipad && ipad->traceRingBase == 0 && ipad->scratchBase == 0 &&
                       ipad->hwxCPUSubtype == 0 && ipad->readTemplate == NULL,
                   @"");
        }

        Expect("unknown device resolves to NULL",
               Lookup(@"iPad13,8", @"24A999") == NULL, @"");
        Expect("unarmed profile is still nameable",
               [KRWTargetProfileName(phone) isEqualToString:@"iphone15,3-24B119"], @"");

        printf(failures ? "FAILED %d\n" : "PASSED\n", failures);
        return failures ? 1 : 0;
    }
}
