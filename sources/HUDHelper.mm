//
//  HUDHelper.mm
//  TrollSpeed
//
//  Created by Lessica on 2024/1/24.
//

#import <spawn.h>
#import <notify.h>
#import <mach-o/dyld.h>

#import "HUDHelper.h"
#import "HUDMainApplicationDelegate.h"
#import "NSUserDefaults+Private.h"

extern "C" char **environ;

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern "C" int posix_spawnattr_set_persona_np(const posix_spawnattr_t* __restrict, uid_t, uint32_t);
extern "C" int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t* __restrict, uid_t);
extern "C" int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t* __restrict, uid_t);

NSString *HUDPidPath(void)
{
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
        path = [caches stringByAppendingPathComponent:@"ch.xxtou.hudapp.pid"];
    });
    return path;
}

static NSString *HUDEmbeddedFlagPath(void)
{
    return [HUDPidPath() stringByAppendingString:@".embedded"];
}

static NSString *ExecutablePath(void)
{
    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    char *path = (char *)calloc(1, size);
    _NSGetExecutablePath(path, &size);
    NSString *string = [NSString stringWithUTF8String:path];
    free(path);
    return string;
}

static int SpawnSelf(const char *path, const char *argument, BOOL persona, pid_t *outPid)
{
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
#if !TARGET_OS_SIMULATOR
    if (persona) {
        posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
        posix_spawnattr_set_persona_uid_np(&attr, 0);
        posix_spawnattr_set_persona_gid_np(&attr, 0);
    }
#endif
    if (argument && strcmp(argument, "-hud") == 0) {
        posix_spawnattr_setpgroup(&attr, 0);
        short flags = 0;
        posix_spawnattr_getflags(&attr, &flags);
        posix_spawnattr_setflags(&attr, (short)(flags | POSIX_SPAWN_SETPGROUP));
    }
    const char *args[] = { path, argument, NULL };
    int rc = posix_spawn(outPid, path, NULL, &attr, (char **)args, environ);
    posix_spawnattr_destroy(&attr);
    return rc;
}

BOOL IsHUDEnabled(void)
{
    if (access(HUDEmbeddedFlagPath().UTF8String, F_OK) == 0) {
        return YES;
    }
    NSString *pidString = [NSString stringWithContentsOfFile:HUDPidPath()
                                                     encoding:NSUTF8StringEncoding
                                                        error:nil];
    pid_t pid = (pid_t)[pidString intValue];
    if (pid <= 0) return NO;
    return kill(pid, 0) == 0;
}

#define LAUNCH_DAEMON_PATH JBROOT_PATH_CSTRING("/Library/LaunchDaemons/ch.xxtou.hudservices.plist")

void SetHUDEnabled(BOOL isEnabled)
{
    notify_post(NOTIFY_DISMISSAL_HUD);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);

#if !TARGET_OS_SIMULATOR
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);
#endif

    if (access(LAUNCH_DAEMON_PATH, F_OK) == 0)
    {
        if (!isEnabled) {
            [NSThread sleepForTimeInterval:FADE_OUT_DURATION];
        }

        int rc;
        pid_t task_pid;
        static const char *executablePath = JBROOT_PATH_CSTRING("/usr/bin/launchctl");
        const char *args[] = { executablePath, isEnabled ? "load" : "unload", LAUNCH_DAEMON_PATH, NULL };
        rc = posix_spawn(&task_pid, executablePath, NULL, &attr, (char **)args, environ);
        if (rc != 0) {
            log_debug(OS_LOG_DEFAULT, "posix_spawn error %s", strerror(rc));
        }

        posix_spawnattr_destroy(&attr);

        if (rc != 0) {
            return;
        }

        log_debug(OS_LOG_DEFAULT, "spawned %{public}s -exit pid = %{public}d", executablePath, task_pid);

        int status;
        do {
            if (waitpid(task_pid, &status, 0) != -1)
            {
                log_debug(OS_LOG_DEFAULT, "child status %d", WEXITSTATUS(status));
            }
        } while (!WIFEXITED(status) && !WIFSIGNALED(status));

        return;
    }

    posix_spawnattr_destroy(&attr);

    NSString *executable = ExecutablePath();
    const char *executablePath = executable.UTF8String;

    if (isEnabled)
    {
        pid_t task_pid = 0;
        int rc = SpawnSelf(executablePath, "-hud", YES, &task_pid);
        if (rc != 0) {
            log_debug(OS_LOG_DEFAULT, "TrollStore persona spawn failed (%s), retrying inside the app sandbox", strerror(rc));
            rc = SpawnSelf(executablePath, "-hud", NO, &task_pid);
        }
        if (rc != 0) {
            log_debug(OS_LOG_DEFAULT, "posix_spawn -hud failed (%s); presenting SpringBoard window in-process", strerror(rc));
            [HUDMainApplicationDelegate presentEmbeddedHUD];
            return;
        }
        log_debug(OS_LOG_DEFAULT, "spawned %{public}s -hud pid = %{public}d", executablePath, task_pid);
        int unused;
        waitpid(task_pid, &unused, WNOHANG);
    }
    else
    {
        [HUDMainApplicationDelegate dismissEmbeddedHUD];
        [NSThread sleepForTimeInterval:FADE_OUT_DURATION];

        pid_t task_pid = 0;
        int rc = SpawnSelf(executablePath, "-exit", YES, &task_pid);
        if (rc != 0) {
            rc = SpawnSelf(executablePath, "-exit", NO, &task_pid);
        }
        if (rc != 0) {
            NSString *pidString = [NSString stringWithContentsOfFile:HUDPidPath() encoding:NSUTF8StringEncoding error:nil];
            pid_t pid = (pid_t)[pidString intValue];
            if (pid > 0 && pid != getpid()) kill(pid, SIGKILL);
            unlink(HUDPidPath().UTF8String);
            return;
        }
        int status;
        do {
            if (waitpid(task_pid, &status, 0) != -1) {}
        } while (!WIFEXITED(status) && !WIFSIGNALED(status));
    }
}

#if DEBUG
void SimulateMemoryPressure(void)
{
    static NSString *nsExecutablePath = nil;
    static const char *executablePath = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *mainBundle = [NSBundle mainBundle];
        nsExecutablePath = [mainBundle pathForResource:@"memory_pressure" ofType:nil];
        if (nsExecutablePath) {
            executablePath = [nsExecutablePath UTF8String];
        }
    });

    if (!executablePath) {
        return;
    }

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);

#if !TARGET_OS_SIMULATOR
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);
#endif

    pid_t task_pid;
    const char *args[] = { executablePath, "-l", "critical", NULL };
    posix_spawn(&task_pid, executablePath, NULL, &attr, (char **)args, environ);
    posix_spawnattr_destroy(&attr);

    log_debug(OS_LOG_DEFAULT, "spawned %{public}s -l critical pid = %{public}d", executablePath, task_pid);
}
#endif

NSUserDefaults *GetStandardUserDefaults(void)
{
    static NSUserDefaults *_userDefaults = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *containerPath = [[NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject] stringByDeletingLastPathComponent];
        NSURL *containerURL = [NSURL fileURLWithPath:containerPath];
        _userDefaults = [[NSUserDefaults alloc] _initWithSuiteName:nil container:containerURL];
        [_userDefaults registerDefaults:@{
            HUDUserDefaultsKeyUsesCustomOffset: @NO,
            HUDUserDefaultsKeyRealCustomOffsetX: @0,
            HUDUserDefaultsKeyRealCustomOffsetY: @0,
            HUDUserDefaultsKeyUsesCustomFontSize: @NO,
            HUDUserDefaultsKeyRealCustomFontSize: @9,
        }];
    });
    return _userDefaults;
}
