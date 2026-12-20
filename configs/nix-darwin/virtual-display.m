// SPDX-License-Identifier: MIT
#import <CoreGraphics/CoreGraphics.h>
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
#include <stdbool.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static const uint32_t vendor = 0x4e58, model = 0x0501, serial = 0x4e495835;
enum { logicalWidth = 2560, logicalHeight = 1440, refresh = 60, startupSeconds = 5, trialSeconds = 12 };
static volatile sig_atomic_t stopping;
static void stop(int sig) { stopping = sig; }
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

static id createDisplay(void) {
    @try {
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
        id display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
        return [display applySettings:settings] && [display displayID] ? display : nil;
    } @catch (NSException *exception) {
        note(exception.reason.UTF8String ?: "private API exception");
        return nil;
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
enum { maxOriginals = 2 };
typedef struct { CGDirectDisplayID owned, primary; uint32_t count; Display originals[maxOriginals]; } Goal;
_Static_assert(sizeof(Goal) <= PIPE_BUF, "verifier handshake must fit one atomic pipe write");
typedef enum { Waiting, Ready, HeldAsleep, Done, Failed } Check;
typedef enum { Starting, Verified, Releasing } Phase;

static Goal makeGoal(CGDirectDisplayID owned, CGDirectDisplayID trialMain, const Layout *before) {
    Goal goal = {.owned = owned, .primary = trialMain, .count = trialMain ? before->count : 0};
    for (uint32_t i = 0; i < goal.count; i++) goal.originals[i] = before->screens[i];
    return goal;
}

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

static bool identity(Display d) { return d.vendor == vendor && d.model == model && d.serial == serial; }
static bool awake(Display d) { return d.active && !d.asleep; }
static bool independent(Display d) { return !d.mirrored && d.usable && !CGRectIsEmpty(d.bounds); }
static bool usable(Display d) { return awake(d) && independent(d); }
static bool validBounds(CGRect r) {
    return !CGRectIsInfinite(r) && r.size.width > 0 && r.size.height > 0 &&
           isfinite(r.origin.x) && isfinite(r.origin.y) &&
           isfinite(r.origin.x + r.size.width) && isfinite(r.origin.y + r.size.height);
}
static bool builtinDesktop(Display d) {
    return d.id && d.builtin && !identity(d) && validBounds(d.bounds) && independent(d);
}
static bool expectedDesktop(Display d) {
    return d.id && !d.builtin && validBounds(d.bounds) && identity(d) && independent(d) &&
           d.width == logicalWidth && d.height == logicalHeight &&
           d.bounds.size.width == logicalWidth && d.bounds.size.height == logicalHeight &&
           d.pixelsWide == 2 * logicalWidth && d.pixelsHigh == 2 * logicalHeight && fabs(d.hz - refresh) <= 0.01;
}
static bool ready(Display d) { return awake(d) && expectedDesktop(d); }

static bool validOriginal(Display d) {
    return d.id && !identity(d) && validBounds(d.bounds) && usable(d) &&
           d.width && d.height && d.pixelsWide && d.pixelsHigh && isfinite(d.hz) && d.hz >= 0;
}

static bool disjoint(Display a, Display b) { return CGRectIsEmpty(CGRectIntersection(a.bounds, b.bounds)); }

static bool canStart(Layout l, CGDirectDisplayID primary) {
    if (l.error != kCGErrorSuccess) return false;
    if (!primary) {
        Display d = l.screens[0];
        return !l.count || (l.count == 1 && d.id == l.primary && awake(d) && builtinDesktop(d));
    }
    if (l.primary != primary || !l.count || l.count > maxOriginals) return false;
    bool foundMain = false;
    for (uint32_t i = 0; i < l.count; i++) {
        Display d = l.screens[i];
        if (!validOriginal(d)) return false;
        foundMain |= d.id == primary;
        for (uint32_t j = 0; j < i; j++)
            if (d.id == l.screens[j].id || !disjoint(d, l.screens[j])) return false;
    }
    return foundMain;
}

static bool sameOriginal(Display d, Display original) {
    return d.vendor == original.vendor && d.model == original.model && d.serial == original.serial &&
           d.builtin == original.builtin && CGRectEqualToRect(d.bounds, original.bounds) &&
           d.width == original.width && d.height == original.height &&
           d.pixelsWide == original.pixelsWide && d.pixelsHigh == original.pixelsHigh && d.hz == original.hz && validOriginal(d);
}

static bool holdLayout(Layout l, Display owned) {
    if (l.count == 1) return l.primary == owned.id;
    if (l.count != 2) return false;
    Display panel = l.screens[l.screens[0].id == owned.id ? 1 : 0];
    return panel.id != owned.id && builtinDesktop(panel) &&
           (l.primary == owned.id || l.primary == panel.id) &&
           CGRectIsEmpty(CGRectIntersection(owned.bounds, panel.bounds));
}

static Check check(Goal g, Layout l, Phase phase, bool expired) {
    bool trial = g.count != 0;
    if (l.error != kCGErrorSuccess) return !trial && phase == Starting && !expired ? Waiting : Failed;
    Display owned = {0};
    for (uint32_t i = 0; i < l.count; i++)
        if (l.screens[i].id == g.owned) owned = l.screens[i];
    if (trial && l.primary != g.primary) return Failed;
    bool desktop = expectedDesktop(owned);
    bool additive = desktop && l.count == g.count + 1;
    for (uint32_t i = 0; i < g.count; i++) {
        Display original = g.originals[i];
        if (original.id == g.owned) return Failed;
        unsigned matches = 0;
        for (uint32_t j = 0; j < l.count; j++) {
            Display d = l.screens[j];
            if (d.id != original.id) continue;
            if (!sameOriginal(d, original)) return Failed;
            matches++;
        }
        if (matches != 1) return Failed;
        additive = additive && disjoint(owned, original);
    }
    if (phase == Releasing) {
        if (!trial) return Failed;
        if (l.count == g.count) return Done;
        if (l.count != g.count + 1 || !owned.id) return Failed;
        return expired ? Failed : Waiting;
    }
    if ((phase == Verified || !expired) && desktop && (trial ? additive : holdLayout(l, owned))) {
        if (awake(owned)) return Ready;
        // Sleep can preserve verification of an otherwise valid hold layout, but cannot establish it.
        if (!trial && phase == Verified && owned.asleep) return HeldAsleep;
    }
    return phase == Verified || expired ? Failed : Waiting;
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
               identity(d) ? " Nix 5K" : "",
               d.vendor, d.model, d.serial, d.width, d.height, d.pixelsWide, d.pixelsHigh, d.hz,
               usable(d) ? "" : " (not an awake independent desktop)");
        matches += identity(d);
        if (ready(d)) target = d;
    }
    if (!target.id || matches != 1 || l.count == sizeof(l.screens) / sizeof(*l.screens)) return 1;
    for (uint32_t i = 0; i < l.count; i++)
        if (l.screens[i].id != target.id && !CGRectIsEmpty(CGRectIntersection(target.bounds, l.screens[i].bounds))) return 1;
    return 0;
}

// This exec has never created a display, so its view of the active mode is independent.
static int watch(int channel, bool (*onConsole)(void), Layout (*snapshot)(void)) {
    const struct timespec steadyInterval = {.tv_sec = 1}, settleInterval = {.tv_nsec = 250000000};
    Goal goal;
    signal(SIGALRM, SIG_DFL);
    alarm(startupSeconds);
    if (read(channel, &goal, sizeof(goal)) != sizeof(goal) || !goal.owned ||
        goal.count > maxOriginals || (goal.count == 0) != (goal.primary == 0) ||
        fcntl(channel, F_SETFL, O_NONBLOCK) == -1) return error("missing verifier handshake");
    Phase phase = Starting;
    double until = now() + startupSeconds;
    pid_t owner = getppid();
    while (owner != 1 && getppid() == owner) {
        alarm(4);
        if (!onConsole()) return error("no longer on the intended Aqua console");
        Layout l = snapshot();
        alarm(0);
        // If the snapshot saw teardown, the owner's earlier close is already visible here.
        char unused;
        ssize_t n = read(channel, &unused, 1);
        if (n > 0 || (n < 0 && errno != EAGAIN)) return error("invalid verifier handshake");
        if (n == 0 && phase != Releasing) {
            if (!goal.count || phase == Starting) return error("owner closed the verifier channel unexpectedly");
            phase = Releasing;
            until = now() + 3;
        }
        switch (check(goal, l, phase, now() >= until)) {
            case Done: note("trial released; original main preserved"); return 0;
            case Failed: return error(phase == Starting ? "desktop failed verification" : "verified desktop or original layout lost");
            case Ready:
                if (phase == Starting) note("verified desktop at 2560x1440 / 5120x2880 @ 60 Hz");
                phase = Verified;
                break;
            case HeldAsleep:
            case Waiting: break;
        }
        nanosleep(phase == Verified ? &steadyInterval : &settleInterval, NULL);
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

static int own(CGDirectDisplayID trialMain) {
    double releaseAt = now() + trialSeconds;
    signal(SIGALRM, SIG_DFL);
    alarm(trialMain ? 20 : 10);  // Hard deadline independent of polling and WindowServer calls.
    if (!console()) return error("requires the active Aqua console");
    if (ownerLock() < 0) return error("cannot acquire the per-user owner lock"); // Held until process exit.
    Layout before = layout();
    if (!canStart(before, trialMain)) return error("existing display layout is not safe for this command");
    struct sigaction handler = {.sa_handler = stop};
    sigaction(SIGINT, &handler, NULL);
    sigaction(SIGTERM, &handler, NULL);
    signal(SIGPIPE, SIG_IGN);
    if (stopping) return trialMain ? error("trial cancelled") : 0;
    note("creating one Nix 5K desktop");
    // Drain any autoreleases from SPI before promising the trial can release it.
    __attribute__((objc_precise_lifetime)) id display;
    @autoreleasepool { display = createDisplay(); }
    if (!display) return error("CGVirtualDisplay creation or mode setup failed");
    Goal goal = makeGoal([display displayID], trialMain, &before);
    int channel[2];
    if (pipe(channel)) return error("cannot open verifier channel");
    pid_t child = verifier(channel[0], channel[1]);
    close(channel[0]);
    if (child < 0 || write(channel[1], &goal, sizeof(goal)) != sizeof(goal)) return error("cannot start verifier");
    if (!trialMain) alarm(0);
    int status = 0;
    pid_t ended = 0;
    while (!stopping && (ended = waitpid(child, &status, WNOHANG)) == 0) {
        if (trialMain && display && now() >= releaseAt) {
            close(channel[1]); // Announce release before WindowServer can see the display disappear.
            display = nil;
        }
        usleep(100000);
    }
    if (stopping && ended == 0) kill(child, SIGTERM);
    if (stopping && !trialMain) return 0;
    if (trialMain && !display && ended == child && WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
    return error(stopping ? "trial cancelled" : "verifier stopped before successful completion");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "inspect")) return inspect();
        if (argc == 3 && !strcmp(argv[1], "inspect") && !strcmp(argv[2], "--watch")) return watch(STDIN_FILENO, console, layout);
        if (argc == 3 && !strcmp(argv[1], "hold") && argv[2][0] && argv[2][0] != '-') {
            struct passwd *user = getpwnam(argv[2]);
            if (!user || !user->pw_uid) return error("hold requires a valid non-root user");
            // /Library/LaunchAgents can be loaded by secondary users too; do nothing there.
            return user->pw_uid == getuid() ? own(0) : 0;
        }
        if (argc == 3 && !strcmp(argv[1], "trial") && strspn(argv[2], "0123456789") == strlen(argv[2])) {
            unsigned long id = strtoul(argv[2], NULL, 10);
            if (id && id <= UINT32_MAX) return own((CGDirectDisplayID)id);
        }
        fprintf(stderr, "usage: virtual-display hold <primary-user> | inspect | trial <main-display-id>\n");
        return 2;
    }
}
