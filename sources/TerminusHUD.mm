#import "TerminusHUD.h"

#if TARGET_OS_SIMULATOR

BOOL TerminusSpeedIsOn(void) { return NO; }
BOOL TerminusSpeedStart(void) { return NO; }
void TerminusSpeedStop(void) {}

#else

#import "krw_bridge.h"
#import "libkrw.h"
#import "offsets.h"
#import "utils.h"
#import "CHRemote.h"

#import <UIKit/UIKit.h>
#import <pthread.h>

#ifdef __cplusplus
extern "C" {
#endif
uint64_t CARenderServerGetDebugFlags(uint64_t port);
uint64_t CARenderServerGetDebugValue(uint64_t port, uint64_t key);
uint64_t CARenderServerSetDebugFlags(uint64_t port, uint64_t key, uint64_t flags);
uint64_t CARenderServerSetDebugValue(uint64_t port, uint64_t key, uint64_t value);
#ifdef __cplusplus
}
#endif

static NSString *const kHUDDefaultsKey = @"TerminusPerformanceHUD";
// QuartzCore private flag. Same value lara-f2 uses for Remote Call Customizer.
static const uint64_t kPerformanceHUD = 0x10000000ull;

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gWanted = NO;
static BOOL gReady = NO;
static RemoteCall *gProc = nil;

static BOOL VersionIsSupported(void) {
    NSString *v = UIDevice.currentDevice.systemVersion;
    if ([v compare:@"27.0" options:NSNumericSearch] == NSOrderedAscending) return NO;
    if ([v compare:@"27.2.1" options:NSNumericSearch] == NSOrderedDescending) return NO;
    return YES;
}

static void Remember(BOOL on) {
    gWanted = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:kHUDDefaultsKey];
}

// lara-f2 pe/rc.m set_performance_hud. The flag lives in the render server,
// so the overlay stays up after this process leaves the foreground.
static BOOL ApplyPerformanceHUD(RemoteCall *proc, int selection) {
    uint64_t flags = RemoteArbCall(proc, CARenderServerGetDebugFlags, 0);
    if (proc.isBroken) {
        NSLog(@"[TerminusHUD] GetDebugFlags failed: %@", proc.lastError);
        return NO;
    }
    if (selection >= 0) {
        flags |= kPerformanceHUD;
        RemoteArbCall(proc, CARenderServerSetDebugValue, 0, 1, (uint64_t)selection);
        if (proc.isBroken) {
            NSLog(@"[TerminusHUD] SetDebugValue failed: %@", proc.lastError);
            return NO;
        }
    } else {
        flags &= ~kPerformanceHUD;
    }
    RemoteArbCall(proc, CARenderServerSetDebugFlags, 0, kPerformanceHUD, flags);
    if (proc.isBroken) {
        NSLog(@"[TerminusHUD] SetDebugFlags failed: %@", proc.lastError);
        return NO;
    }
    return YES;
}

static void CloseSessionLocked(void) {
    if (gProc) {
        ch_remote_set_session(nil);
        [gProc destroyRemoteCall];
        gProc = nil;
    }
    if (gReady || ds_is_ready()) {
        ds_fini();
    }
    gReady = NO;
}

static RemoteCall *OpenSessionLocked(void) {
    if (!VersionIsSupported()) {
        NSLog(@"[TerminusHUD] iOS %@ is outside 27.0-27.2.1; not starting", UIDevice.currentDevice.systemVersion);
        return nil;
    }
    offsets_init();
    int rc = ds_run();
    if (rc != 0) {
        NSLog(@"[TerminusHUD] Run Exploit failed %d; kernel left closed", rc);
        ds_fini();
        return nil;
    }
    if (krw_selftest() != 0) {
        NSLog(@"[TerminusHUD] self-test failed; closing kernel session");
        ds_fini();
        return nil;
    }
    if (proc_find_by_name("SpringBoard") == 0) {
        NSLog(@"[TerminusHUD] SpringBoard not found; closing kernel session");
        ds_fini();
        return nil;
    }
    RemoteCall *proc = [[RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:NO];
    if (!proc || proc.isBroken) {
        NSLog(@"[TerminusHUD] Initialize RemoteCall failed: %@", proc.lastError ?: @"nil");
        if (proc) [proc destroyRemoteCall];
        ds_fini();
        return nil;
    }
    ch_remote_set_session(proc);
    gProc = proc;
    gReady = YES;
    NSLog(@"[TerminusHUD] RemoteCall ready on SpringBoard");
    return proc;
}

static BOOL StartLocked(void) {
    if (gReady) CloseSessionLocked();
    RemoteCall *proc = OpenSessionLocked();
    if (!proc) return NO;
    BOOL ok = ApplyPerformanceHUD(proc, 0);
    CloseSessionLocked();
    if (!ok) {
        NSLog(@"[TerminusHUD] performance HUD was not set");
        return NO;
    }
    Remember(YES);
    NSLog(@"[TerminusHUD] performance HUD on; kernel session closed");
    return YES;
}

static void StopLocked(void) {
    if (gReady) CloseSessionLocked();
    RemoteCall *proc = OpenSessionLocked();
    if (!proc) {
        NSLog(@"[TerminusHUD] could not reach SpringBoard to turn the HUD off");
        return;
    }
    BOOL ok = ApplyPerformanceHUD(proc, -1);
    CloseSessionLocked();
    if (!ok) {
        NSLog(@"[TerminusHUD] performance HUD was not cleared");
        return;
    }
    Remember(NO);
    NSLog(@"[TerminusHUD] performance HUD off; kernel session closed");
}

BOOL TerminusSpeedIsOn(void) {
    pthread_mutex_lock(&gLock);
    BOOL on = gWanted;
    pthread_mutex_unlock(&gLock);
    return on;
}

BOOL TerminusSpeedStart(void) {
    pthread_mutex_lock(&gLock);
    BOOL ok = StartLocked();
    if (!ok) gWanted = [[NSUserDefaults standardUserDefaults] boolForKey:kHUDDefaultsKey];
    pthread_mutex_unlock(&gLock);
    return ok;
}

void TerminusSpeedStop(void) {
    pthread_mutex_lock(&gLock);
    StopLocked();
    pthread_mutex_unlock(&gLock);
}

@interface TerminusHUDLifecycle : NSObject
@end

@implementation TerminusHUDLifecycle
+ (void)load {
    gWanted = [[NSUserDefaults standardUserDefaults] boolForKey:kHUDDefaultsKey];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
        pthread_mutex_lock(&gLock);
        if (gReady) CloseSessionLocked();
        pthread_mutex_unlock(&gLock);
    }];
}
@end

#endif
