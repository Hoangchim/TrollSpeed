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
#import <ifaddrs.h>
#import <net/if.h>
#import <sys/socket.h>

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gWanted = NO;
static BOOL gReady = NO;
static RemoteCall *gProc = nil;
static uint64_t gLabel = 0;
static NSTimer *gTimer = nil;
static uint64_t gPrevUp = 0;
static uint64_t gPrevDown = 0;
static BOOL gHavePrev = NO;
static int gFails = 0;

static BOOL VersionIsSupported(void) {
    NSString *v = UIDevice.currentDevice.systemVersion;
    if ([v compare:@"27.0" options:NSNumericSearch] == NSOrderedAscending) return NO;
    if ([v compare:@"27.2.1" options:NSNumericSearch] == NSOrderedDescending) return NO;
    return YES;
}

static void SampleNet(uint64_t *up, uint64_t *down) {
    struct ifaddrs *ifs = NULL;
    *up = 0;
    *down = 0;
    if (getifaddrs(&ifs) != 0) return;
    for (struct ifaddrs *p = ifs; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_LINK) continue;
        if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
        const struct if_data *data = (const struct if_data *)p->ifa_data;
        if (!data) continue;
        *up += data->ifi_obytes;
        *down += data->ifi_ibytes;
    }
    freeifaddrs(ifs);
}

static NSString *FormatRate(uint64_t bytes) {
    if (bytes >= 1024ull * 1024ull) return [NSString stringWithFormat:@"%.1fM", bytes / (1024.0 * 1024.0)];
    if (bytes >= 1024ull) return [NSString stringWithFormat:@"%.0fK", bytes / 1024.0];
    return [NSString stringWithFormat:@"%llub", (unsigned long long)bytes];
}

static NSString *SpeedText(void) {
    uint64_t up = 0, down = 0;
    SampleNet(&up, &down);
    uint64_t dUp = 0, dDown = 0;
    if (gHavePrev) {
        dUp = up >= gPrevUp ? up - gPrevUp : 0;
        dDown = down >= gPrevDown ? down - gPrevDown : 0;
    }
    gPrevUp = up;
    gPrevDown = down;
    gHavePrev = YES;
    return [NSString stringWithFormat:@"↑%@ ↓%@", FormatRate(dUp), FormatRate(dDown)];
}

static BOOL SetLabelText(NSString *text) {
    if (!r_is_objc_ptr(gLabel) || text.length == 0) return NO;
    uint64_t obj = r_nsstr_retained(text.UTF8String);
    if (!r_is_objc_ptr(obj)) return NO;
    r_msg2_main(gLabel, "setText:", obj, 0, 0, 0);
    r_msg2(obj, "release", 0, 0, 0, 0);
    return r_last_main_ok();
}

static BOOL InstallLabel(void) {
    if (r_is_objc_ptr(gLabel) && SetLabelText(SpeedText())) return YES;

    uint64_t UIApplication = r_class("UIApplication");
    uint64_t app = r_msg2_main(UIApplication, "sharedApplication", 0, 0, 0, 0);
    uint64_t key = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
    if (!r_is_objc_ptr(key)) {
        uint64_t windows = r_msg2_main(app, "windows", 0, 0, 0, 0);
        uint64_t count = r_msg2_main(windows, "count", 0, 0, 0, 0);
        if (count > 0 && count < 64) key = r_msg2_main(windows, "objectAtIndex:", 0, 0, 0, 0);
    }
    uint64_t scene = r_msg2_main(key, "windowScene", 0, 0, 0, 0);
    if (!r_is_objc_ptr(scene)) return NO;

    uint64_t UIWindow = r_class("UIWindow");
    uint64_t win = r_msg2_main(r_msg2_main(UIWindow, "alloc", 0, 0, 0, 0), "initWithWindowScene:", scene, 0, 0, 0);
    if (!r_is_objc_ptr(win)) return NO;

    uint64_t clear = r_msg2_main(r_class("UIColor"), "clearColor", 0, 0, 0, 0);
    if (r_is_objc_ptr(clear)) r_msg2_main(win, "setBackgroundColor:", clear, 0, 0, 0);
    r_msg2_main(win, "setUserInteractionEnabled:", 0, 0, 0, 0);
    double level = 10000010.0;
    r_msg2_main_raw(win, "setWindowLevel:", &level, sizeof(level), NULL, 0, NULL, 0, NULL, 0);

    CGRect frame = CGRectMake(8, 54, 150, 18);
    uint64_t UILabel = r_class("UILabel");
    uint64_t label = r_msg2_main(r_msg2_main(UILabel, "alloc", 0, 0, 0, 0), "init", 0, 0, 0, 0);
    if (!r_is_objc_ptr(label)) return NO;
    r_msg2_main_raw(label, "setFrame:", &frame, sizeof(frame), NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main(label, "setTextAlignment:", 1, 0, 0, 0);
    uint64_t white = r_msg2_main(r_class("UIColor"), "whiteColor", 0, 0, 0, 0);
    if (r_is_objc_ptr(white)) r_msg2_main(label, "setTextColor:", white, 0, 0, 0);
    r_msg2_main(win, "addSubview:", label, 0, 0, 0);
    r_msg2_main(win, "setHidden:", 0, 0, 0, 0);
    gLabel = label;
    return SetLabelText(@"↑0b ↓0b");
}

static void TearDownLocked(void) {
    [gTimer invalidate];
    gTimer = nil;
    if (gProc) {
        ch_remote_set_session(nil);
        [gProc destroyRemoteCall];
        gProc = nil;
    }
    if (gReady || ds_is_ready()) {
        ds_fini();
    }
    gReady = NO;
    gHavePrev = NO;
    gFails = 0;
}

static void Tick(void) {
    pthread_mutex_lock(&gLock);
    if (!gReady || !gProc) {
        pthread_mutex_unlock(&gLock);
        return;
    }
    BOOL ok = SetLabelText(SpeedText());
    if (!ok) gFails++;
    else gFails = 0;
    if (gFails >= 3) {
        NSLog(@"[TerminusHUD] SpringBoard label stopped answering; closing kernel session");
        TearDownLocked();
    }
    pthread_mutex_unlock(&gLock);
}

static BOOL StartLocked(void) {
    if (gReady) return YES;
    if (!VersionIsSupported()) {
        NSLog(@"[TerminusHUD] iOS %@ is outside 27.0–27.2.1; not starting", UIDevice.currentDevice.systemVersion);
        return NO;
    }
    offsets_init();
    int rc = ds_run();
    if (rc != 0) {
        NSLog(@"[TerminusHUD] ds_run failed %d; kernel left closed", rc);
        ds_fini();
        return NO;
    }
    if (krw_selftest() != 0) {
        NSLog(@"[TerminusHUD] self-test failed; closing kernel session");
        ds_fini();
        return NO;
    }
    if (proc_find_by_name("SpringBoard") == 0) {
        NSLog(@"[TerminusHUD] SpringBoard not found; closing kernel session");
        ds_fini();
        return NO;
    }
    RemoteCall *proc = [[RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:NO];
    if (!proc) {
        NSLog(@"[TerminusHUD] RemoteCall init failed; closing kernel session");
        ds_fini();
        return NO;
    }
    ch_remote_set_session(proc);
    gProc = proc;
    gReady = YES;
    if (!InstallLabel()) {
        NSLog(@"[TerminusHUD] label install failed; closing kernel session");
        TearDownLocked();
        return NO;
    }
    gTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
        Tick();
    }];
    NSLog(@"[TerminusHUD] speed label installed in SpringBoard");
    return YES;
}

BOOL TerminusSpeedIsOn(void) {
    pthread_mutex_lock(&gLock);
    BOOL on = gWanted;
    pthread_mutex_unlock(&gLock);
    return on;
}

BOOL TerminusSpeedStart(void) {
    pthread_mutex_lock(&gLock);
    gWanted = YES;
    BOOL ok = StartLocked();
    if (!ok) gWanted = NO;
    pthread_mutex_unlock(&gLock);
    return ok;
}

void TerminusSpeedStop(void) {
    pthread_mutex_lock(&gLock);
    gWanted = NO;
    TearDownLocked();
    pthread_mutex_unlock(&gLock);
}

@interface TerminusHUDLifecycle : NSObject
@end

@implementation TerminusHUDLifecycle
+ (void)load {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
        pthread_mutex_lock(&gLock);
        TearDownLocked();
        pthread_mutex_unlock(&gLock);
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
        pthread_mutex_lock(&gLock);
        if (gWanted) StartLocked();
        pthread_mutex_unlock(&gLock);
    }];
}
@end

#endif
