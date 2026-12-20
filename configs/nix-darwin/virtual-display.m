// SPDX-License-Identifier: MIT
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
enum { logicalWidth = 2560, logicalHeight = 1440, refresh = 60, startupSeconds = 5, trialSeconds = 12 };
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "stop flag must be safe in a signal handler");
static atomic_int stopping;
static void stop(int sig) { stopping = sig; }
// Only an explicit stop may exit while a retained owner is blocked in a private call.
static void stopRetainedSetup(int sig) { (void)sig; _exit(0); }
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
typedef enum { Legacy, Stage, Serve } OwnerMode;
typedef struct { CGDirectDisplayID owned; Display original; OwnerMode mode; } Goal;
_Static_assert(sizeof(Goal) <= PIPE_BUF, "verifier handshake must fit one atomic pipe write");
typedef enum { Waiting, Ready, HeldAsleep, Done, Failed } Check;
typedef enum { Starting, Verified, Releasing } Phase;
typedef enum { UnknownLayout, Degraded, AdditivePair, NativeSole, NativePanel, NativeAsleep } RetainedState;

static Goal makeGoal(CGDirectDisplayID owned, CGDirectDisplayID originalMain, const Layout *before) {
    Goal goal = {.owned = owned};
    if (originalMain) goal.original = before->screens[0];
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
static bool mode5K(Display d) {
    return d.width == logicalWidth && d.height == logicalHeight &&
           d.bounds.size.width == logicalWidth && d.bounds.size.height == logicalHeight &&
           d.pixelsWide == 2 * logicalWidth && d.pixelsHigh == 2 * logicalHeight && fabs(d.hz - refresh) <= 0.01;
}
static bool expectedDesktop(Display d) {
    return d.id && !d.builtin && validBounds(d.bounds) && identity(d) && independent(d) && mode5K(d);
}
static bool ready(Display d) { return awake(d) && expectedDesktop(d); }

static bool validOriginal(Display d) {
    return d.id && !identity(d) && validBounds(d.bounds) && usable(d) &&
           d.width && d.height && d.pixelsWide && d.pixelsHigh && isfinite(d.hz) && d.hz >= 0;
}

static bool canStart(Layout l, CGDirectDisplayID primary) {
    if (l.error != kCGErrorSuccess) return false;
    if (!primary && !l.count) return true;
    Display d = l.screens[0];
    return l.count == 1 && d.id == l.primary &&
           (primary ? d.id == primary && validOriginal(d) : awake(d) && builtinDesktop(d));
}

static bool pinMatches(CFPropertyListRef pin, CFUUIDRef uuid) {
    if (!pin || CFGetTypeID(pin) != CFStringGetTypeID() || !uuid) return false;
    CFStringRef canonical = CFUUIDCreateString(NULL, uuid);
    bool match = canonical && CFEqual(pin, canonical);
    if (canonical) CFRelease(canonical);
    return match;
}

static bool hasMigrationPin(CGDirectDisplayID id) {
    // Read only the exact per-user domain written by defaults, with no fallback search.
    CFPropertyListRef pin = CFPreferencesCopyValue(CFSTR("MigrationDisplayUUID"), CFSTR("org.nixos.virtual-display"),
                                                    kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!pin) return false;
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(id);
    bool match = pinMatches(pin, uuid);
    if (uuid) CFRelease(uuid);
    CFRelease(pin);
    return match;
}

static bool canServe(Layout l, bool (*pinned)(CGDirectDisplayID)) {
    if (l.error != kCGErrorSuccess) return false;
    if (!l.count) return true;
    Display d = l.screens[0];
    return l.count == 1 && d.id == l.primary && validOriginal(d) &&
           (d.builtin || (d.vendor == 0x0896 && d.model == 0xceed && d.serial &&
                          d.bounds.origin.x == 0 && d.bounds.origin.y == 0 && mode5K(d) && pinned(d.id)));
}

static bool sameOriginal(Display d, Display original) {
    return validOriginal(d) && d.id == original.id && d.vendor == original.vendor &&
           d.model == original.model && d.serial == original.serial && d.builtin == original.builtin &&
           CGRectEqualToRect(d.bounds, original.bounds) &&
           d.width == original.width && d.height == original.height &&
           d.pixelsWide == original.pixelsWide && d.pixelsHigh == original.pixelsHigh && d.hz == original.hz;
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
    bool trial = g.original.id != 0;
    if (l.error != kCGErrorSuccess) return !trial && phase == Starting && !expired ? Waiting : Failed;
    Display owned = {0}, original = {0};
    for (uint32_t i = 0; i < l.count; i++) {
        Display d = l.screens[i];
        if (d.id == g.owned) owned = d;
        if (trial && d.id == g.original.id) {
            if (original.id) return Failed;
            original = d;
        }
    }
    if (trial && (g.owned == g.original.id || l.primary != g.original.id ||
                  !sameOriginal(original, g.original))) return Failed;
    if (phase == Releasing) {
        if (!trial) return Failed;
        if (l.count == 1) return Done;
        if (l.count != 2 || !owned.id) return Failed;
        return expired ? Failed : Waiting;
    }
    if ((phase == Verified || !expired) && expectedDesktop(owned) &&
        (trial ? (l.count == 2 && CGRectIsEmpty(CGRectIntersection(owned.bounds, original.bounds)))
               : holdLayout(l, owned))) {
        if (awake(owned)) return Ready;
        // Sleep can preserve verification of an otherwise valid hold layout, but cannot establish it.
        if (!trial && phase == Verified && owned.asleep) return HeldAsleep;
    }
    return phase == Verified || expired ? Failed : Waiting;
}

static RetainedState retainedState(Goal g, Layout l, Phase phase) {
    if (g.original.id && check(g, l, Starting, false) == Ready) return AdditivePair;
    g.original.id = 0; // Check the current native layout independently of the additive proof.
    Check result = check(g, l, phase, false);
    if (g.mode == Stage) return phase == Verified && l.count == 1 && result == Ready ? NativeSole : Degraded;
    if (result == Ready) return l.count == 1 ? NativeSole : NativePanel;
    return result == HeldAsleep ? NativeAsleep : Degraded;
}

static void retainedNote(OwnerMode mode, const char *message) {
    char text[128];
    snprintf(text, sizeof(text), "%s: %s", mode == Stage ? "stage" : "serve", message);
    note(text);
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
        (goal.mode == Stage && !goal.original.id) ||
        fcntl(channel, F_SETFL, O_NONBLOCK) == -1) return error("missing verifier handshake");
    Phase phase = Starting;
    RetainedState last = UnknownLayout;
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
        if (goal.mode != Legacy) {
            if (n == 0) return 0;
            RetainedState state = retainedState(goal, l, phase);
            if (state != last) {
                retainedNote(goal.mode, state == AdditivePair ? "verified additive pair; original still usable main" :
                   state == NativeSole ? "verified sole native main; original absent" :
                   state == NativePanel ? "verified built-in pair" :
                   state == NativeAsleep ? "native display asleep; retaining prior verification" :
                                          "unverified/degraded layout; retaining native ownership");
                last = state;
            }
            if (goal.mode == Serve) // A pinned pair is not proof of a native-only or built-in layout.
                phase = state == NativeSole || state == NativePanel || state == NativeAsleep ? Verified : Starting;
            else if (state == AdditivePair) phase = Verified; // Stage latches initial pair proof.
            nanosleep(phase == Verified || now() >= until ? &steadyInterval : &settleInterval, NULL);
            continue;
        }
        if (n == 0 && phase != Releasing) {
            if (!goal.original.id || phase == Starting) return error("owner closed the verifier channel unexpectedly");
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

static pid_t openVerifier(int *writer, pid_t (*spawn)(int, int)) {
    int channel[2];
    if (pipe(channel)) { note("cannot open verifier channel"); return -1; }
    pid_t child = spawn(channel[0], channel[1]);
    close(channel[0]);
    if (child < 0) {
        close(channel[1]);
        note("cannot start verifier");
    } else {
        *writer = channel[1];
    }
    return child;
}

static int runRetained(Goal goal, id (*create)(id *), pid_t (*spawn)(int, int)) {
    // Preflight the verifier before risking any display creation.
    int writer = -1;
    pid_t child = openVerifier(&writer, spawn);
    if (child < 0) return 1;
    alarm(0); // Never time out an owner that might already have acquired a display in SPI.
    setStopHandler(stopRetainedSetup);
    if (stopping) { close(writer); return 0; }

    // Observe verifier loss even if the main thread never returns from the private API.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
        if (!stopping) retainedNote(goal.mode, "unverified/degraded; verifier unavailable");
    });
    note("creating one Nix 5K desktop");
    __attribute__((objc_precise_lifetime)) id display;
    CGDirectDisplayID owned = setupDisplay(create, &display);
    setStopHandler(stop);
    if (!display) {
        close(writer);
        return error("CGVirtualDisplay creation failed");
    }

    goal.owned = owned;
    if (!owned) retainedNote(goal.mode, "unverified/degraded; mode setup failed; retaining native ownership");
    if (!owned || write(writer, &goal, sizeof(goal)) != sizeof(goal)) {
        close(writer);
        writer = -1;
    }
    while (!stopping) sleep(1);
    if (writer >= 0) close(writer); // The retained verifier exits on EOF or owner exit.
    return 0;
}

static int runOwner(CGDirectDisplayID originalMain, OwnerMode mode, double releaseAt, Layout before,
                    bool (*pinned)(CGDirectDisplayID), id (*create)(id *), pid_t (*spawn)(int, int)) {
    bool trial = originalMain && mode == Legacy;
    if (mode == Serve ? !canServe(before, pinned) : !canStart(before, originalMain))
        return error("existing display layout is not safe for this command");
    setStopHandler(stop);
    signal(SIGPIPE, SIG_IGN);
    if (stopping) return trial ? error("trial cancelled") : 0;
    if (mode == Serve && before.count && !before.screens[0].builtin) originalMain = before.primary;
    Goal goal = makeGoal(0, originalMain, &before);
    goal.mode = mode;
    if (mode != Legacy) return runRetained(goal, create, spawn);

    note("creating one Nix 5K desktop");
    __attribute__((objc_precise_lifetime)) id display;
    CGDirectDisplayID owned = setupDisplay(create, &display);
    if (!owned) return error("CGVirtualDisplay creation or mode setup failed");
    goal.owned = owned;
    int writer = -1;
    pid_t child = openVerifier(&writer, spawn);
    if (child < 0) return 1;
    if (write(writer, &goal, sizeof(goal)) != sizeof(goal)) {
        close(writer);
        return error("cannot start verifier");
    }
    if (!trial) alarm(0);
    int status = 0;
    pid_t ended = 0;
    while (!stopping) {
        ended = waitpid(child, &status, WNOHANG);
        if (ended < 0 && errno == EINTR) { ended = 0; continue; }
        if (ended) break;
        if (trial && display && now() >= releaseAt) {
            close(writer); // Announce release before WindowServer can see the display disappear.
            display = nil;
        }
        usleep(100000);
    }
    if (stopping && ended == 0) kill(child, SIGTERM);
    if (stopping && !trial) return 0;
    if (trial && !display && ended == child && WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
    return error(stopping ? "trial cancelled" : "verifier stopped before successful completion");
}

static int own(CGDirectDisplayID originalMain, OwnerMode mode) {
    double releaseAt = now() + trialSeconds;
    signal(SIGALRM, SIG_DFL);
    alarm(originalMain && mode == Legacy ? 20 : 10); // Bound preflight, and legacy trial/hold setup.
    if (!console()) return error("requires the active Aqua console");
    if (ownerLock() < 0) return error("cannot acquire the per-user owner lock"); // Held until process exit.
    return runOwner(originalMain, mode, releaseAt, layout(), hasMigrationPin, createDisplay, verifier);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "inspect")) return inspect();
        if (argc == 3 && !strcmp(argv[1], "inspect") && !strcmp(argv[2], "--watch")) return watch(STDIN_FILENO, console, layout);
        bool serve = argc == 3 && !strcmp(argv[1], "serve");
        if (argc == 3 && (serve || !strcmp(argv[1], "hold")) && argv[2][0] && argv[2][0] != '-') {
            struct passwd *user = getpwnam(argv[2]);
            if (!user || !user->pw_uid) return error(serve ? "serve requires a valid non-root user" : "hold requires a valid non-root user");
            // A direct invocation must also match the requested user.
            return user->pw_uid == getuid() ? own(0, serve ? Serve : Legacy) : 0;
        }
        bool stage = argc == 3 && !strcmp(argv[1], "stage");
        if (argc == 3 && (stage || !strcmp(argv[1], "trial")) && strspn(argv[2], "0123456789") == strlen(argv[2])) {
            unsigned long id = strtoul(argv[2], NULL, 10);
            if (id && id <= UINT32_MAX) return own((CGDirectDisplayID)id, stage ? Stage : Legacy);
        }
        fprintf(stderr, "usage: virtual-display {hold|serve} <primary-user> | inspect | trial <main-display-id> | stage <main-display-id>\n");
        return 2;
    }
}
