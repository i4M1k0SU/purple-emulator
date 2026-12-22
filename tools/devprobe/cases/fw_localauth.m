// LocalAuthentication (behaviour): what LAContext answers an app of iOS 8
// and 9 -- whether the biometric policy and the owner policy can be
// evaluated and with which error, what a context of iOS 9 holds -- and, in
// launches of their own, what an evaluation replies and on which thread. An
// iPhone 5 has no Touch ID: what it says of the biometric policy is what
// Purple Emulator says under IOS32_BIOMETRY=0
// (core/include/ios32/system_prompt_hold.h), and by default Purple Emulator
// says the host's, which on a phone with Face ID puts up the system's Face ID
// prompt the first time it evaluates.
//
// fw.localauth.canevaluate runs in every run of cases and puts nothing up.
// fw.localauth.evaluate, a launch of its own (`?only=fw.localauth.evaluate`),
// asks the same, raises an evaluation with no reason, evaluates the
// biometric policy -- on a phone with biometry a person answers it -- and
// then evaluates it on a context already invalidated. fw.localauth.owner
// (`?only=fw.localauth.owner`) evaluates the owner policy (iOS 9), which on
// a phone with a passcode asks for it. A build that says it was linked
// against an SDK before iOS 8's (build.py --sdk 4.3) had no
// LocalAuthentication to call, and says so in place of each case. Lines
// fw.localauth.<case>.<what>.

#import <LocalAuthentication/LAContext.h>
#include <stdatomic.h>

#import "fw_common.h"

// Whether the build says it was linked against an SDK before iOS 8's, the
// first with LocalAuthentication: asked of dyld, as the meta line asks it.
static BOOL programSDKBefore8(void) {
    uint32_t (*sdk)(void) = (uint32_t(*)(void))DPSym("dyld_get_program_sdk_version");
    return sdk && sdk() < 0x00080000u;
}

static BOOL saidNoneBefore8(DPCase *c, const char *name) {
    if (!programSDKBefore8()) return NO;
    DPSkip(c, name, "LocalAuthentication is iOS 8's: an app linked against an SDK before it had none to call");
    return YES;
}

// An error by its domain, code and description, and the keys of its userInfo.
static NSString *errorJSON(NSError *e) {
    if (!e) return @"null";
    return DPJObject(@"domain", DPJStr(e.domain), @"code", DPJInt(e.code), @"description",
                     FWJMasked(e.localizedDescription), @"userInfoKeys",
                     FWJStrs([e.userInfo.allKeys sortedArrayUsingSelector:@selector(compare:)]), nil);
}

static NSString *named(NSString *base, NSString *what) { return [base stringByAppendingString:what]; }

// What a fresh context answers, putting nothing up: which of the era's and
// later selectors it has, -canEvaluatePolicy:error: of both policies, what it
// holds, and the biometric policy once it has been invalidated.
static void askCanEvaluate(DPCase *c, NSString *base) {
    NSString *cls = named(base, @".class");
    FWTry(c, cls.UTF8String, ^{
        static const char *const kSelectors[] = {
            "canEvaluatePolicy:error:", "evaluatePolicy:localizedReason:reply:",
            "evaluateAccessControl:operation:localizedReason:reply:", "invalidate",
            "touchIDAuthenticationAllowableReuseDuration", "localizedFallbackTitle", "localizedCancelTitle",
            "evaluatedPolicyDomainState", "biometryType", "domainState",
        };
        LAContext *ctx = [[LAContext alloc] init];
        NSMutableArray *has = [NSMutableArray array];
        for (size_t i = 0; i < sizeof kSelectors / sizeof *kSelectors; i++)
            if ([ctx respondsToSelector:NSSelectorFromString(@(kSelectors[i]))]) [has addObject:@(kSelectors[i])];
        DPReport(c, cls.UTF8String, ctx != nil, nil,
                 DPJObject(@"made", DPJBool(ctx != nil), @"class", DPJStr(NSStringFromClass([ctx class])),
                           @"responds", FWJStrs(has), nil));
    });
    const struct {
        const char *what;
        LAPolicy policy;
    } kPolicies[] = {
        {".canEvaluatePolicy.biometrics", LAPolicyDeviceOwnerAuthenticationWithBiometrics},
        {".canEvaluatePolicy.deviceOwner", LAPolicyDeviceOwnerAuthentication},
    };
    for (size_t i = 0; i < sizeof kPolicies / sizeof *kPolicies; i++) {
        NSString *name = named(base, @(kPolicies[i].what));
        const LAPolicy policy = kPolicies[i].policy;
        FWTry(c, name.UTF8String, ^{
            LAContext *ctx = [[LAContext alloc] init];
            NSError *e = nil;
            const BOOL can = [ctx canEvaluatePolicy:policy error:&e];
            DPReport(c, name.UTF8String, can, nil,
                     DPJObject(@"returned", DPJBool(can), @"error", errorJSON(e), nil));
        });
    }
    NSString *held = named(base, @".properties");
    FWTry(c, held.UTF8String, ^{
        LAContext *ctx = [[LAContext alloc] init];
        DPReport(c, held.UTF8String, YES, nil,
                 DPJObject(@"touchIDAuthenticationAllowableReuseDuration",
                           DPJDouble(ctx.touchIDAuthenticationAllowableReuseDuration), @"localizedFallbackTitle",
                           DPJStr(ctx.localizedFallbackTitle), nil));
    });
    NSString *gone = named(base, @".invalidated.canEvaluatePolicy.biometrics");
    FWTry(c, gone.UTF8String, ^{
        LAContext *ctx = [[LAContext alloc] init];
        [ctx invalidate];
        NSError *e = nil;
        const BOOL can = [ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&e];
        DPReport(c, gone.UTF8String, can, nil, DPJObject(@"returned", DPJBool(can), @"error", errorJSON(e), nil));
    });
}

DP_CASE(fw_localauth_canevaluate, behaviour) {
    if (saidNoneBefore8(c, "fw.localauth.canevaluate")) return;
    askCanEvaluate(c, @"fw.localauth.canevaluate");
}

// An evaluation of `policy` on `ctx`, said as `name` on the main thread with
// whether the reply came on the main thread and before the call returned;
// then `then`, on the main thread. The context is kept until the reply, as
// LAContext.h asks.
static void evaluate(DPCase *c, LAContext *ctx, LAPolicy policy, NSString *name, NSString *reason,
                     dispatch_block_t then) {
    // Whether the call has returned, which the reply reads on its own
    // thread: a cell of its own, never freed, since the reply may come
    // before the call returns or after.
    atomic_bool *returned = calloc(1, sizeof *returned);
    [ctx evaluatePolicy:policy
        localizedReason:reason
                  reply:^(BOOL ok, NSError *e) {
                      const BOOL main = [NSThread isMainThread];
                      const BOOL before = !atomic_load(returned);
                      LAContext *kept = ctx;
                      dispatch_async(dispatch_get_main_queue(), ^{
                          DPReport(c, name.UTF8String, ok, nil,
                                   DPJObject(@"success", DPJBool(ok), @"error", errorJSON(e), @"mainThread",
                                             DPJBool(main), @"beforeReturn", DPJBool(before), @"context",
                                             DPJBool(kept != nil), nil));
                          then();
                      });
                  }];
    atomic_store(returned, true);
}

DP_ALONE_CASE(fw_localauth_evaluate, behaviour) {
    if (saidNoneBefore8(c, "fw.localauth.evaluate")) return;
    askCanEvaluate(c, @"fw.localauth.evaluate");
    // LAContext.h: an empty reason raises NSInvalidArgumentException, before
    // anything is put up.
    FWTry(c, "fw.localauth.evaluate.emptyReason", ^{
        LAContext *ctx = [[LAContext alloc] init];
        NSString *raised = nil;
        @try {
            [ctx evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
                localizedReason:@""
                          reply:^(BOOL ok, NSError *e) {
                              dispatch_async(dispatch_get_main_queue(), ^{
                                  DPReport(c, "fw.localauth.evaluate.emptyReason.reply", ok, nil,
                                           DPJObject(@"success", DPJBool(ok), @"error", errorJSON(e), nil));
                              });
                          }];
        } @catch (NSException *x) {
            raised = x.name;
        }
        DPReport(c, "fw.localauth.evaluate.emptyReason", raised != nil, nil,
                 DPJObject(@"raised", DPJStr(raised), nil));
    });
    DPHold(c);
    evaluate(c, [[LAContext alloc] init], LAPolicyDeviceOwnerAuthenticationWithBiometrics,
             @"fw.localauth.evaluate.biometrics", @"devprobe: fw.localauth.evaluate", ^{
                 LAContext *gone = [[LAContext alloc] init];
                 [gone invalidate];
                 evaluate(c, gone, LAPolicyDeviceOwnerAuthenticationWithBiometrics,
                          @"fw.localauth.evaluate.invalidated", @"devprobe: fw.localauth.evaluate", ^{
                              DPLetGo(c);
                          });
             });
}

DP_ALONE_CASE(fw_localauth_owner, behaviour) {
    if (saidNoneBefore8(c, "fw.localauth.owner")) return;
    DPHold(c);
    evaluate(c, [[LAContext alloc] init], LAPolicyDeviceOwnerAuthentication, @"fw.localauth.owner.deviceOwner",
             @"devprobe: fw.localauth.owner", ^{
                 DPLetGo(c);
             });
}
