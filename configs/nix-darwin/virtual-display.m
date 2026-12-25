// SPDX-License-Identifier: MIT
//
// launchd runs serve in the primary user's Aqua session.
// The serve process owns one Nix 5K display for its lifetime.
// Once acquired, the display stays up even if setup or verification fails.
// A stop signal ends the owner and releases the display.
// The owner starts inspect --watch before creating the display and sends its ID.
// The verifier is a fresh exec that never created a display, so its view of the mode is independent of the owner's.
// The verifier reports layout changes but cannot release the display.
// The verifier stops when it sees the pipe close, even if the owner keeps the display.

#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <os/log.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static const uint32_t vendor = 0x4e58, model = 0x0501, serial = 0x4e495835;
// startupSeconds is both the handshake timeout and the initial window for faster polling.
enum { logicalWidth = 2560, logicalHeight = 1440, refresh = 60, startupSeconds = 5 };
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "stop flag must be safe in a signal handler");
static atomic_int stopping;
static void stop(int sig) { stopping = sig; }
// Only an explicit stop may exit while the owner is blocked in a private call.
static void stopDuringSetup(int sig) { (void)sig; _exit(0); }
static void setStopHandler(void (*action)(int)) {
    struct sigaction handler = {.sa_handler = action};
    sigaction(SIGINT, &handler, NULL);
    sigaction(SIGTERM, &handler, NULL);
}
static void note(const char *text) {
    fprintf(stderr, "virtual-display: %s\n", text);
    os_log(OS_LOG_DEFAULT, "virtual-display: %{public}s", text);
}
static int error(const char *text) { note(text); return 1; }

// Only messages to dynamically looked-up classes; no private class symbols or framework linkage.
@interface NSObject (VirtualDisplayMessages)
- (void)setName:(NSString *)name;
- (void)setVendorID:(unsigned int)n;
- (void)setProductID:(unsigned int)n;
- (void)setSerialNum:(unsigned int)n;
- (void)setSerialNumber:(unsigned int)n;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setMaxPixelsWide:(unsigned int)n;
- (void)setMaxPixelsHigh:(unsigned int)n;
- (void)setQueue:(dispatch_queue_t)queue;
- (instancetype)initWithDescriptor:(id)descriptor;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
- (void)setHiDPI:(unsigned int)n;
- (void)setModes:(NSArray *)modes;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

static id createDisplay(id *settingsOut) {
    id descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    [descriptor setName:@"Nix 5K"];
    [descriptor setVendorID:vendor];
    [descriptor setProductID:model];
    if ([descriptor respondsToSelector:@selector(setSerialNum:)]) [descriptor setSerialNum:serial];
    if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) [descriptor setSerialNumber:serial];
    [descriptor setSizeInMillimeters:CGSizeMake(597, 336)];
    [descriptor setMaxPixelsWide:2 * logicalWidth];
    [descriptor setMaxPixelsHigh:2 * logicalHeight];
    [descriptor setQueue:dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0)];
    id settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    id mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:logicalWidth height:logicalHeight refreshRate:refresh];
    if (!descriptor || !settings || !mode) return nil;
    [settings setHiDPI:1];
    [settings setModes:@[mode]];
    *settingsOut = settings;
    return [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
}

static CGDirectDisplayID setupDisplay(id (*create)(id *), id __strong *display) {
    // Drain SPI autoreleases while preserving ownership even if mode setup fails.
    @autoreleasepool {
        @try {
            id settings = nil;
            *display = create(&settings);
            return [*display applySettings:settings] ? [*display displayID] : 0;
        } @catch (NSException *exception) {
            (void)exception;
            note("private API exception");
            return 0;
        }
    }
}

typedef struct {
    CGDirectDisplayID id;
    uint32_t vendor, model, serial;
    CGRect bounds;
    size_t width, height, pixelsWide, pixelsHigh;
    double hz;
    bool active, asleep, mirrored, usable, builtin;
} Display;

typedef struct { Display screens[8]; uint32_t count; CGDirectDisplayID primary; CGError error; } Layout;
typedef enum { Unseen, Degraded, NativeSole, NativePanel, NativeAsleep } Verification;

static Layout layout(void) {
    Layout l = {0};
    CGDirectDisplayID ids[8];
    l.error = CGGetOnlineDisplayList(8, ids, &l.count);
    if (l.error != kCGErrorSuccess) return l;
    if (l.count) l.primary = CGMainDisplayID();
    for (uint32_t i = 0; i < l.count; i++) {
        CGDirectDisplayID id = ids[i];
        CGDisplayModeRef m = CGDisplayCopyDisplayMode(id);
        l.screens[i] = (Display){id, CGDisplayVendorNumber(id), CGDisplayModelNumber(id),
            CGDisplaySerialNumber(id), CGDisplayBounds(id), m ? CGDisplayModeGetWidth(m) : 0,
            m ? CGDisplayModeGetHeight(m) : 0, m ? CGDisplayModeGetPixelWidth(m) : 0,
            m ? CGDisplayModeGetPixelHeight(m) : 0, m ? CGDisplayModeGetRefreshRate(m) : 0,
            CGDisplayIsActive(id), CGDisplayIsAsleep(id), CGDisplayIsInMirrorSet(id),
            m && CGDisplayModeIsUsableForDesktopGUI(m), CGDisplayIsBuiltin(id)};
        if (m) CGDisplayModeRelease(m);
    }
    return l;
}

// Nix 5K names the identity; native adds the expected 5K mode and desktop checks; owned is this owner's display ID.
static bool isNixDisplay(Display d) { return d.vendor == vendor && d.model == model && d.serial == serial; }
static bool awake(Display d) { return d.active && !d.asleep; }
static bool independentDesktop(Display d) { return !d.mirrored && d.usable && !CGRectIsEmpty(d.bounds); }
static bool validBounds(CGRect r) {
    return !CGRectIsInfinite(r) && r.size.width > 0 && r.size.height > 0 &&
           isfinite(r.origin.x) && isfinite(r.origin.y) &&
           isfinite(r.origin.x + r.size.width) && isfinite(r.origin.y + r.size.height);
}
static bool builtInDesktop(Display d) {
    return d.id && d.builtin && !isNixDisplay(d) && validBounds(d.bounds) && independentDesktop(d);
}
static bool nativeDesktop(Display d) {
    return d.id && !d.builtin && isNixDisplay(d) && validBounds(d.bounds) && independentDesktop(d) &&
           d.width == logicalWidth && d.height == logicalHeight &&
           d.bounds.size.width == logicalWidth && d.bounds.size.height == logicalHeight &&
           d.pixelsWide == 2 * logicalWidth && d.pixelsHigh == 2 * logicalHeight && fabs(d.hz - refresh) <= 0.01;
}
static bool ready(Display d) { return awake(d) && nativeDesktop(d); }

static bool canServe(Layout l) {
    if (l.error != kCGErrorSuccess) return false;
    if (!l.count) return true;
    Display d = l.screens[0];
    // CoreGraphics can report zero when the panel's refresh rate is unspecified.
    return l.count == 1 && d.id == l.primary && awake(d) && builtInDesktop(d) &&
           d.width && d.height && d.pixelsWide && d.pixelsHigh && isfinite(d.hz) && d.hz >= 0;
}

static bool verified(Verification state) {
    return state == NativeSole || state == NativePanel || state == NativeAsleep;
}

static Verification verifyLayout(Layout l, CGDirectDisplayID owned, Verification previous) {
    if (l.error != kCGErrorSuccess) return Degraded;
    Display native = {0};
    for (uint32_t i = 0; i < l.count; i++)
        if (l.screens[i].id == owned) native = l.screens[i];
    if (!nativeDesktop(native)) return Degraded;

    Verification awakeState;
    if (l.count == 1 && l.primary == owned) {
        awakeState = NativeSole;
    } else if (l.count == 2) {
        Display panel = l.screens[l.screens[0].id == owned ? 1 : 0];
        if (panel.id == owned || !builtInDesktop(panel) ||
            (l.primary != owned && l.primary != panel.id) ||
            !CGRectIsEmpty(CGRectIntersection(native.bounds, panel.bounds))) return Degraded;
        awakeState = NativePanel;
    } else {
        return Degraded;
    }
    if (awake(native)) return awakeState;
    // Sleep preserves verification only if the previous state was verified.
    return native.asleep && verified(previous) ? NativeAsleep : Degraded;
}

static bool console(void) {
    @autoreleasepool {
        NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
        NSNumber *uid = session[(__bridge NSString *)kCGSessionUserIDKey];
        return getuid() != 0 && uid && uid.unsignedIntValue == getuid() &&
               [session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] &&
               [session[(__bridge NSString *)kCGSessionLoginDoneKey] boolValue];
    }
}

static double now(void) { return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC) / NSEC_PER_SEC; }

static int inspect(void) {
    Layout l = layout();
    if (l.error != kCGErrorSuccess) return error("cannot enumerate online displays");
    if (!l.count) return error("no online displays");
    unsigned matches = 0;
    Display target = {0};
    for (uint32_t i = 0; i < l.count && l.screens[i].id; i++) {
        Display d = l.screens[i];
        printf("%u%s%s%s [%04x:%04x:%08x] %zux%zu / %zux%zu @ %.2f Hz%s\n",
               d.id, d.id == l.primary ? " main" : "", d.builtin ? " built-in" : " non-built-in",
               isNixDisplay(d) ? " Nix 5K" : "",
               d.vendor, d.model, d.serial, d.width, d.height, d.pixelsWide, d.pixelsHigh, d.hz,
               awake(d) && independentDesktop(d) ? "" : " (not an awake independent desktop)");
        matches += isNixDisplay(d);
        if (ready(d)) target = d;
    }
    if (!target.id || matches != 1 || l.count == sizeof(l.screens) / sizeof(*l.screens)) return 1;
    for (uint32_t i = 0; i < l.count; i++)
        if (l.screens[i].id != target.id && !CGRectIsEmpty(CGRectIntersection(target.bounds, l.screens[i].bounds))) return 1;
    return 0;
}

static int watch(int channel, bool (*onConsole)(void), Layout (*snapshot)(void)) {
    const struct timespec steadyInterval = {.tv_sec = 1}, settleInterval = {.tv_nsec = 250000000};
    CGDirectDisplayID owned;
    signal(SIGALRM, SIG_DFL);
    alarm(startupSeconds);
    if (read(channel, &owned, sizeof(owned)) != sizeof(owned) || !owned ||
        fcntl(channel, F_SETFL, O_NONBLOCK) == -1) return error("missing verifier handshake");
    Verification last = Unseen;
    double until = now() + startupSeconds;
    pid_t owner = getppid();
    while (owner != 1 && getppid() == owner) {
        // End the verifier if a system call stalls during a snapshot.
        alarm(4);
        if (!onConsole()) return error("no longer on the intended Aqua console");
        Layout l = snapshot();
        alarm(0);
        // If the snapshot saw teardown, the owner's earlier close is already visible here.
        char unused;
        ssize_t n = read(channel, &unused, 1);
        if (n == 0) return 0;
        if (n > 0 || (n < 0 && errno != EAGAIN)) return error("invalid verifier handshake");

        Verification state = verifyLayout(l, owned, last);
        if (state != last) {
            note(state == NativeSole ? "serve: verified sole native main" :
                 state == NativePanel ? "serve: verified built-in pair" :
                 state == NativeAsleep ? "serve: native display asleep; retaining prior verification" :
                                        "serve: unverified/degraded layout; retaining native ownership");
            last = state;
        }
        nanosleep(verified(state) || now() >= until ? &steadyInterval : &settleInterval, NULL);
    }
    return error("display owner exited");
}

// Per-user advisory lock, not a recovery marker; never unlink a lock another process might hold.
static int ownerLock(void) {
    char dir[PATH_MAX], path[PATH_MAX];
    size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof(dir));
    if (!n || n > sizeof(dir) || snprintf(path, sizeof(path), "%s/nix-virtual-display.lock", dir) >= (int)sizeof(path)) return -1;
    int fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    close(fd);
    return -1;
}

static pid_t verifier(int readEnd, int writeEnd) {
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    posix_spawn_file_actions_t actions;
    if (_NSGetExecutablePath(exe, &size) || posix_spawn_file_actions_init(&actions)) return -1;
    char *args[] = {exe, "inspect", "--watch", NULL};
    extern char **environ;
    pid_t pid;
    int result = posix_spawn_file_actions_addclose(&actions, writeEnd) ||
                 posix_spawn_file_actions_adddup2(&actions, readEnd, STDIN_FILENO) ||
                 (readEnd != STDIN_FILENO && posix_spawn_file_actions_addclose(&actions, readEnd)) ||
                 posix_spawn(&pid, exe, &actions, NULL, args, environ);
    posix_spawn_file_actions_destroy(&actions);
    return result ? -1 : pid;
}

static int serve(Layout before, id (*create)(id *), pid_t (*spawn)(int, int)) {
    if (!canServe(before)) return error("existing display layout is not safe for this command");
    setStopHandler(stop);
    signal(SIGPIPE, SIG_IGN);
    if (stopping) return 0;

    // Preflight the verifier before risking any display creation.
    int channel[2];
    if (pipe(channel)) return error("cannot open verifier channel");
    pid_t child = spawn(channel[0], channel[1]);
    close(channel[0]);
    int writer = channel[1];
    if (child < 0) {
        close(writer);
        return error("cannot start verifier");
    }
    alarm(0); // Never time out an owner that might already have acquired a display.
    setStopHandler(stopDuringSetup);
    if (stopping) { close(writer); return 0; }

    // Observe verifier loss even if the main thread never returns from the private API.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
        if (!stopping) note("serve: unverified/degraded; verifier unavailable");
    });
    note("creating one Nix 5K desktop");
    __attribute__((objc_precise_lifetime)) id display;
    CGDirectDisplayID owned = setupDisplay(create, &display);
    setStopHandler(stop);
    if (!display) {
        close(writer);
        return error("CGVirtualDisplay creation failed");
    }

    if (!owned) note("serve: unverified/degraded; mode setup failed; retaining native ownership");
    if (!owned || write(writer, &owned, sizeof(owned)) != sizeof(owned)) {
        close(writer);
        writer = -1;
    }
    while (!stopping) sleep(1);
    if (writer >= 0) close(writer);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "inspect")) return inspect();
        if (argc == 3 && !strcmp(argv[1], "inspect") && !strcmp(argv[2], "--watch")) return watch(STDIN_FILENO, console, layout);
        if (argc == 3 && !strcmp(argv[1], "serve") && argv[2][0] && argv[2][0] != '-') {
            struct passwd *user = getpwnam(argv[2]);
            if (!user || !user->pw_uid) return error("serve requires a valid non-root user");
            // A direct invocation must also match the requested user.
            if (user->pw_uid != getuid()) return 0;
            signal(SIGALRM, SIG_DFL);
            // End preflight if a system call stalls before we create a display.
            alarm(10);
            if (!console()) return error("requires the active Aqua console");
            if (ownerLock() < 0) return error("cannot acquire the per-user owner lock"); // Held until process exit.
            return serve(layout(), createDisplay, verifier);
        }
        fprintf(stderr, "usage: virtual-display serve <primary-user> | inspect\n");
        return 2;
    }
}
