#import "TerminusHUD.h"

#if TARGET_OS_SIMULATOR

NSNotificationName const TerminusLogDidChangeNotification = @"TerminusLogDidChange";
NSString *TerminusLogText(void) { return @"Simulator"; }
BOOL TerminusExploitReady(void) { return NO; }
BOOL TerminusRemoteReady(void) { return NO; }
BOOL TerminusRunExploit(void) { return NO; }
BOOL TerminusInitRemoteCall(void) { return NO; }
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
#import <notify.h>
#import <pthread.h>
#import <unistd.h>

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

NSNotificationName const TerminusLogDidChangeNotification = @"TerminusLogDidChange";

static NSString *const kHUDDefaultsKey = @"TerminusPerformanceHUD";
static const uint64_t kPerformanceHUD = 0x10000000ull;

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gLogLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *gLines = nil;
static BOOL gWanted = NO;
static BOOL gExploit = NO;
static RemoteCall *gProc = nil;

static void Note(NSString *message) {
    NSLog(@"[TerminusHUD] %@", message);
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"%@ %@", [fmt stringFromDate:[NSDate date]], message];
    pthread_mutex_lock(&gLogLock);
    if (!gLines) gLines = [NSMutableArray array];
    [gLines addObject:line];
    while (gLines.count > 30) [gLines removeObjectAtIndex:0];
    pthread_mutex_unlock(&gLogLock);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:TerminusLogDidChangeNotification object:nil];
    });
}

static void OnExploitLog(const char *message) {
    if (!message || !message[0]) return;
    if (strstr(message, "kread") || strstr(message, "kwrite")) return;
    Note([NSString stringWithFormat:@"(ds) %s", message]);
}

static void OnExploitStatus(const char *status) {
    if (!status || !status[0]) return;
    Note([NSString stringWithFormat:@"%s", status]);
}

NSString *TerminusLogText(void) {
    pthread_mutex_lock(&gLogLock);
    NSString *text = gLines.count ? [gLines componentsJoinedByString:@"\n"] : @"Nhật ký\n1. Run Exploit\n2. Initialize RemoteCall\n3. Bấm nút HUD";
    pthread_mutex_unlock(&gLogLock);
    return text;
}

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

static void WakeButton(void) {
    notify_post("ch.xxtou.notification.hud.launched");
}

static BOOL ApplyPerformanceHUD(RemoteCall *proc, int selection) {
    uint64_t before = RemoteArbCall(proc, CARenderServerGetDebugFlags, 0);
    if (proc.isBroken) {
        Note([NSString stringWithFormat:@"GetDebugFlags lỗi: %@", proc.lastError ?: @"?"]);
        return NO;
    }
    uint64_t flags = before;
    if (selection >= 0) {
        flags |= kPerformanceHUD;
        RemoteArbCall(proc, CARenderServerSetDebugValue, 0, 1, (uint64_t)selection);
        if (proc.isBroken) {
            Note([NSString stringWithFormat:@"SetDebugValue lỗi: %@", proc.lastError ?: @"?"]);
            return NO;
        }
    } else {
        flags &= ~kPerformanceHUD;
    }
    RemoteArbCall(proc, CARenderServerSetDebugFlags, 0, kPerformanceHUD, flags);
    if (proc.isBroken) {
        Note([NSString stringWithFormat:@"SetDebugFlags lỗi: %@", proc.lastError ?: @"?"]);
        return NO;
    }
    uint64_t after = RemoteArbCall(proc, CARenderServerGetDebugFlags, 0);
    Note([NSString stringWithFormat:@"HUD cờ 0x%llx → 0x%llx %@", before, after,
          (after & kPerformanceHUD) ? @"(đang bật, thoát app vẫn còn)" : @"(đã tắt)"]);
    return selection < 0 || (after & kPerformanceHUD) != 0;
}

static void CloseSessionLocked(NSString *why) {
    if (gProc) {
        ch_remote_set_session(nil);
        [gProc destroyRemoteCall];
        gProc = nil;
    }
    if (gExploit || ds_is_ready()) ds_fini();
    gExploit = NO;
    if (why.length) Note(why);
}

BOOL TerminusExploitReady(void) {
    pthread_mutex_lock(&gLock);
    BOOL on = gExploit && ds_is_ready();
    pthread_mutex_unlock(&gLock);
    return on;
}

BOOL TerminusRemoteReady(void) {
    pthread_mutex_lock(&gLock);
    BOOL on = gProc != nil && !gProc.isBroken;
    pthread_mutex_unlock(&gLock);
    return on;
}

BOOL TerminusRunExploit(void) {
    pthread_mutex_lock(&gLock);
    if (gExploit && ds_is_ready()) {
        Note(@"Exploit đã sẵn sàng");
        pthread_mutex_unlock(&gLock);
        return YES;
    }
    if (!VersionIsSupported()) {
        Note([NSString stringWithFormat:@"iOS %@ ngoài 27.0–27.2.1, không chạy", UIDevice.currentDevice.systemVersion]);
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    Note(@"Run Exploit…");
    offsets_init();
    ds_set_log_callback(OnExploitLog);
    ds_set_status_callback(OnExploitStatus);
    int rc = ds_run();
    if (rc != 0) {
        ds_fini();
        gExploit = NO;
        Note([NSString stringWithFormat:@"Run Exploit lỗi %d, kernel đã đóng", rc]);
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    if (krw_selftest() != 0) {
        ds_fini();
        gExploit = NO;
        Note(@"Self-test lỗi, kernel đã đóng");
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    gExploit = YES;
    Note([NSString stringWithFormat:@"Exploit sẵn sàng. base=0x%llx slide=0x%llx", kernel_base, kernel_slide]);
    pthread_mutex_unlock(&gLock);
    return YES;
}

BOOL TerminusInitRemoteCall(void) {
    pthread_mutex_lock(&gLock);
    if (!gExploit || !ds_is_ready()) {
        Note(@"Chưa Run Exploit");
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    if (gProc && !gProc.isBroken) {
        Note(@"RemoteCall đã sẵn sàng");
        pthread_mutex_unlock(&gLock);
        return YES;
    }
    if (gProc) {
        ch_remote_set_session(nil);
        [gProc destroyRemoteCall];
        gProc = nil;
    }
    if (proc_find_by_name("SpringBoard") == 0) {
        Note(@"Không thấy SpringBoard");
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    Note(@"Initialize RemoteCall…");
    RemoteCall *proc = [[RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:NO];
    if (!proc || proc.isBroken) {
        Note([NSString stringWithFormat:@"RemoteCall lỗi: %@", proc.lastError ?: @"nil"]);
        if (proc) [proc destroyRemoteCall];
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    ch_remote_set_session(proc);
    gProc = proc;
    uint64_t pid = RemoteArbCall(proc, getpid);
    Note([NSString stringWithFormat:@"RemoteCall SpringBoard pid=%llu%@", pid, proc.isBroken ? @" (broken)" : @""]);
    BOOL ok = pid != 0 && !proc.isBroken;
    pthread_mutex_unlock(&gLock);
    return ok;
}

BOOL TerminusSpeedIsOn(void) {
    pthread_mutex_lock(&gLock);
    BOOL on = gWanted;
    pthread_mutex_unlock(&gLock);
    return on;
}

BOOL TerminusSpeedStart(void) {
    pthread_mutex_lock(&gLock);
    if (!gProc || gProc.isBroken) {
        Note(@"Bấm Run Exploit, rồi Initialize RemoteCall, rồi mới bật HUD");
        WakeButton();
        pthread_mutex_unlock(&gLock);
        return NO;
    }
    BOOL ok = ApplyPerformanceHUD(gProc, 0);
    if (ok) Remember(YES);
    WakeButton();
    pthread_mutex_unlock(&gLock);
    return ok;
}

void TerminusSpeedStop(void) {
    pthread_mutex_lock(&gLock);
    if (!gProc || gProc.isBroken) {
        Note(@"RemoteCall đã đóng. Run Exploit và Initialize RemoteCall lại rồi tắt HUD");
        pthread_mutex_unlock(&gLock);
        return;
    }
    if (ApplyPerformanceHUD(gProc, -1)) Remember(NO);
    WakeButton();
    pthread_mutex_unlock(&gLock);
}

@interface TerminusHUDLifecycle : NSObject
@end

@implementation TerminusHUDLifecycle
+ (void)load {
    gWanted = [[NSUserDefaults standardUserDefaults] boolForKey:kHUDDefaultsKey];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
        pthread_mutex_lock(&gLock);
        if (gExploit || gProc) {
            CloseSessionLocked(@"Ra app, đã đóng kernel. Cờ HUD vẫn giữ.");
        }
        pthread_mutex_unlock(&gLock);
    }];
}
@end

#endif
