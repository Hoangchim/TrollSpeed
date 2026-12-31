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
#import "offsets_profile.h"
#import "utils.h"
#import "CHRemote.h"

#import <UIKit/UIKit.h>
#import <notify.h>
#import <pthread.h>
#import <unistd.h>
#import <ifaddrs.h>
#import <net/if.h>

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
static uint64_t gWin = 0;
static uint64_t gLabel = 0;
static NSTimer *gTimer = nil;
static uint64_t gPrevUp = 0;
static uint64_t gPrevDown = 0;
static BOOL gHaveBase = NO;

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
    if (gTimer) {
        [gTimer invalidate];
        gTimer = nil;
    }
    if (gProc) {
        ch_remote_set_session(nil);
        [gProc destroyRemoteCall];
        gProc = nil;
    }
    if (gExploit || ds_is_ready()) ds_fini();
    gExploit = NO;
    gHaveBase = NO;
    if (why.length) Note(why);
}

static NSString *RateText(uint64_t bytes) {
    if (bytes < 1024ull) return @"0 KB/s";
    if (bytes < 1024ull * 1024ull) return [NSString stringWithFormat:@"%.0f KB/s", bytes / 1024.0];
    return [NSString stringWithFormat:@"%.2f MB/s", bytes / (1024.0 * 1024.0)];
}

static void SampleSpeed(uint64_t *up, uint64_t *down) {
    struct ifaddrs *list = NULL;
    *up = 0;
    *down = 0;
    if (getifaddrs(&list) != 0) return;
    for (struct ifaddrs *ifa = list; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_name || !ifa->ifa_addr || !ifa->ifa_data) continue;
        if (ifa->ifa_addr->sa_family != AF_LINK) continue;
        if (!(ifa->ifa_flags & IFF_UP) && !(ifa->ifa_flags & IFF_RUNNING)) continue;
        if (strncmp(ifa->ifa_name, "en", 2) && strncmp(ifa->ifa_name, "pdp_ip", 6)) continue;
        struct if_data *data = (struct if_data *)ifa->ifa_data;
        *down += data->ifi_ibytes;
        *up += data->ifi_obytes;
    }
    freeifaddrs(list);
}

static BOOL SetSpeedText(NSString *text) {
    if (!gLabel || !gProc) return NO;
    ch_remote_set_session(gProc);
    uint64_t str = r_nsstr_retained(text.UTF8String);
    if (!str) return NO;
    r_msg2_main(gLabel, "setText:", str, 0, 0, 0);
    return r_last_main_ok();
}

static void SpeedTick(void) {
    pthread_mutex_lock(&gLock);
    if (!gProc || !gLabel || gProc.isBroken) {
        pthread_mutex_unlock(&gLock);
        return;
    }
    uint64_t up = 0, down = 0;
    SampleSpeed(&up, &down);
    uint64_t upDiff = 0, downDiff = 0;
    if (gHaveBase) {
        if (up > gPrevUp) upDiff = up - gPrevUp;
        if (down > gPrevDown) downDiff = down - gPrevDown;
    }
    gPrevUp = up;
    gPrevDown = down;
    gHaveBase = YES;
    NSString *text = [NSString stringWithFormat:@"▲ %@\t▼ %@", RateText(upDiff), RateText(downDiff)];
    SetSpeedText(text);
    pthread_mutex_unlock(&gLock);
}

static BOOL InstallSpeedHUD(RemoteCall *proc) {
    ch_remote_set_session(proc);
    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
    if (!r_is_objc_ptr(app)) {
        Note(@"SpringBoard không có UIApplication");
        return NO;
    }
    uint64_t keyWin = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
    if (!r_is_objc_ptr(keyWin)) {
        uint64_t windows = r_msg2_main(app, "windows", 0, 0, 0, 0);
        uint64_t count = r_is_objc_ptr(windows) ? r_msg2_main(windows, "count", 0, 0, 0, 0) : 0;
        if (count > 0 && count < 64) keyWin = r_msg2_main(windows, "objectAtIndex:", 0, 0, 0, 0);
    }
    uint64_t scene = r_is_objc_ptr(keyWin) ? r_msg2_main(keyWin, "windowScene", 0, 0, 0, 0) : 0;
    Note([NSString stringWithFormat:@"keyWindow=0x%llx scene=0x%llx", keyWin, scene]);
    if (!r_is_objc_ptr(scene)) {
        Note(@"không có windowScene, HUD không thể hiện");
        return NO;
    }
    uint64_t win = r_msg2_main(r_class("UIWindow"), "alloc", 0, 0, 0, 0);
    win = r_msg2_main(win, "initWithWindowScene:", scene, 0, 0, 0);
    if (!r_is_objc_ptr(win)) {
        Note(@"initWithWindowScene thất bại");
        return NO;
    }
    CGFloat width = 176;
    CGFloat height = 16;
    CGRect bounds = CGRectZero;
    uint64_t screen = r_msg2_main(r_class("UIScreen"), "mainScreen", 0, 0, 0, 0);
    if (!r_is_objc_ptr(screen) || !r_msg2_main_struct_ret(screen, "bounds", &bounds, sizeof(bounds), NULL, 0, NULL, 0, NULL, 0, NULL, 0) || bounds.size.width < 100) {
        bounds = CGRectMake(0, 0, 390, 844);
    }
    CGRect frame = CGRectMake((bounds.size.width - width) / 2.0, 48, width, height);
    r_msg2_main_raw(win, "setFrame:", &frame, sizeof(frame), NULL, 0, NULL, 0, NULL, 0);
    double level = 10000010.0;
    r_msg2_main_raw(win, "setWindowLevel:", &level, sizeof(level), NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main(win, "setUserInteractionEnabled:", 0, 0, 0, 0);
    uint64_t clear = r_msg2_main(r_class("UIColor"), "clearColor", 0, 0, 0, 0);
    if (r_is_objc_ptr(clear)) r_msg2_main(win, "setBackgroundColor:", clear, 0, 0, 0);

    uint64_t label = r_msg2_main(r_class("UILabel"), "alloc", 0, 0, 0, 0);
    label = r_msg2_main(label, "init", 0, 0, 0, 0);
    if (!r_is_objc_ptr(label)) {
        Note(@"không tạo được nhãn tốc độ");
        return NO;
    }
    CGRect labelFrame = CGRectMake(0, 0, width, height);
    r_msg2_main_raw(label, "setFrame:", &labelFrame, sizeof(labelFrame), NULL, 0, NULL, 0, NULL, 0);
    uint64_t white = r_msg2_main(r_class("UIColor"), "whiteColor", 0, 0, 0, 0);
    uint64_t black = r_msg2_main(r_class("UIColor"), "blackColor", 0, 0, 0, 0);
    if (r_is_objc_ptr(white)) r_msg2_main(label, "setTextColor:", white, 0, 0, 0);
    if (r_is_objc_ptr(black)) r_msg2_main(label, "setBackgroundColor:", black, 0, 0, 0);
    r_msg2_main(label, "setTextAlignment:", 1, 0, 0, 0);
    r_msg2_main(label, "setClipsToBounds:", 1, 0, 0, 0);
    double fontSize = 9;
    uint64_t font = r_msg2_main_raw(r_class("UIFont"), "boldSystemFontOfSize:", &fontSize, sizeof(fontSize), NULL, 0, NULL, 0, NULL, 0);
    if (r_is_objc_ptr(font)) r_msg2_main(label, "setFont:", font, 0, 0, 0);
    uint64_t hello = r_nsstr_retained("▲ 0 KB/s  ▼ 0 KB/s");
    r_msg2_main(label, "setText:", hello, 0, 0, 0);
    r_msg2_main(label, "setTag:", 0x7473, 0, 0, 0);
    r_msg2_main(win, "addSubview:", label, 0, 0, 0);
    r_msg2_main(win, "setHidden:", 0, 0, 0, 0);
    if (!r_last_main_ok()) {
        Note(@"SpringBoard không hiện cửa sổ");
        return NO;
    }
    gWin = win;
    gLabel = label;
    gHaveBase = NO;
    Note([NSString stringWithFormat:@"HUD TrollSpeed trên scene, window=0x%llx", win]);
    return YES;
}

static void RemoveSpeedHUD(void) {
    if (gTimer) {
        [gTimer invalidate];
        gTimer = nil;
    }
    if (gProc && gWin) {
        ch_remote_set_session(gProc);
        r_msg2_main(gWin, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(gWin, "removeFromSuperview", 0, 0, 0, 0);
    }
    gWin = 0;
    gLabel = 0;
    gHaveBase = NO;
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

static BOOL FetchSignedProfile(void) {
    const char *machine = lara_profile_current_machine();
    const char *build = lara_profile_current_build();
    const char *uuid = lara_profile_current_kernel_uuid();
    Note([NSString stringWithFormat:@"máy %s / %s", machine, build]);
    if (uuid && uuid[0]) Note([NSString stringWithFormat:@"kernel %@", uuid]);
    if (lara_profile_supported(machine, build)) {
        Note(@"profile đã ký có trong cache");
        return YES;
    }
    NSString *m = [NSString stringWithUTF8String:machine ?: ""];
    NSString *b = [NSString stringWithUTF8String:build ?: ""];
    NSCharacterSet *allowed = [NSCharacterSet URLPathAllowedCharacterSet];
    NSString *em = [m stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSString *eb = [b stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSArray<NSString *> *bases = @[
        @"https://lara-f2-profiles.pages.dev/v1",
        @"https://lara-f2.pages.dev/v1",
    ];
    for (NSString *base in bases) {
        NSString *urlStr = [NSString stringWithFormat:@"%@/profile/%@/%@.json", base, em, eb];
        Note([NSString stringWithFormat:@"tải %@", urlStr]);
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) continue;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *body = nil;
        __block NSInteger status = 0;
        __block NSString *netErr = nil;
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 20;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            if ([resp isKindOfClass:[NSHTTPURLResponse class]]) status = ((NSHTTPURLResponse *)resp).statusCode;
            body = data;
            netErr = error.localizedDescription;
            dispatch_semaphore_signal(sem);
        }] resume];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC)) != 0) {
            [session invalidateAndCancel];
            Note(@"tải profile quá giờ");
            continue;
        }
        [session finishTasksAndInvalidate];
        if (status != 200 || body.length == 0) {
            Note([NSString stringWithFormat:@"HTTP %ld %@", (long)status, netErr ?: @"không có profile cho bản này"]);
            continue;
        }
        char err[160] = {0};
        if (!lara_profile_verify_signed_bytes((const uint8_t *)body.bytes, body.length, machine, build, false, err, sizeof(err))) {
            Note([NSString stringWithFormat:@"từ chối profile: %s", err[0] ? err : "chữ ký sai"]);
            continue;
        }
        lara_profile_cache_dir();
        NSString *path = [NSString stringWithUTF8String:lara_profile_cached_path(machine, build)];
        NSError *writeErr = nil;
        if (![body writeToFile:path options:NSDataWritingAtomic error:&writeErr]) {
            Note([NSString stringWithFormat:@"không ghi cache: %@", writeErr.localizedDescription ?: @"?"]);
            return NO;
        }
        Note(@"profile hợp lệ, đã lưu");
        return YES;
    }
    Note(@"không có profile đã ký cho máy này. Không chạy exploit.");
    return NO;
}

BOOL TerminusRunExploit(void) {
    pthread_mutex_lock(&gLock);
    if (gExploit && ds_is_ready()) {
        Note(@"Exploit đã sẵn sàng");
        pthread_mutex_unlock(&gLock);
        return YES;
    }
    pthread_mutex_unlock(&gLock);
    if (!VersionIsSupported()) {
        Note([NSString stringWithFormat:@"iOS %@ ngoài 27.0–27.2.1, không chạy", UIDevice.currentDevice.systemVersion]);
        return NO;
    }
    if (!FetchSignedProfile()) return NO;
    pthread_mutex_lock(&gLock);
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
    BOOL ok = InstallSpeedHUD(gProc);
    if (ok) {
        ApplyPerformanceHUD(gProc, -1);
    } else {
        Note(@"nhãn TrollSpeed không hiện, giữ HUD lara");
        ok = ApplyPerformanceHUD(gProc, 0);
    }
    if (ok) {
        Remember(YES);
        gTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
            SpeedTick();
        }];
        Note(@"HUD tốc độ TrollSpeed. Thoát app vẫn còn chữ cuối.");
    }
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
    RemoveSpeedHUD();
    ApplyPerformanceHUD(gProc, -1);
    Remember(NO);
    Note(@"đã tắt HUD TrollSpeed");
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
