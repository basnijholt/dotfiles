// SPDX-License-Identifier: MIT
#define main virtualDisplayMain
#include "virtual-display.m"
#undef main
#include <assert.h>
#include <poll.h>

static const Display native = {17, vendor, model, serial, {{0, 0}, {2560, 1440}},
                              2560, 1440, 5120, 2880, 60, true, false, false, true, false};
static const Display panel = {9, 1, 2, 3, {{0, 0}, {1920, 1080}},
                             1920, 1080, 3840, 2160, 60, true, false, false, true, true};

static Layout panelMain(void) {
    Layout pair = {{panel, native}, 2, panel.id, kCGErrorSuccess};
    pair.screens[1].bounds.origin.x = 1920;
    return pair;
}

static Layout nativeMain(void) {
    Layout pair = {{native, panel}, 2, native.id, kCGErrorSuccess};
    pair.screens[1].bounds.origin.x = -1920;
    return pair;
}

static void testNativeLayouts(void) {
    Layout sole = {{native}, 1, native.id, kCGErrorSuccess};
    Layout empty = {0}, failed = {.error = kCGErrorFailure};
    assert(ready(native));
    assert(verifyLayout(sole, native.id, Unseen) == NativeSole);
    assert(verifyLayout(sole, native.id, NativeSole) == NativeSole);
    assert(verifyLayout(empty, native.id, Unseen) == Degraded);
    assert(verifyLayout(empty, native.id, NativeSole) == Degraded);
    assert(verifyLayout(failed, native.id, NativeSole) == Degraded);

    Display bad[] = {native, native, native, native, native, native, native, native, native, native};
    bad[0].serial++;
    bad[1].mirrored = true;
    bad[2].asleep = true;
    bad[3].usable = false;
    bad[4].width = 5120;
    bad[5].pixelsHigh = 1440;
    bad[6].hz = 59.94;
    bad[7].bounds.size.width = 5120;
    bad[8].hz = 0;
    bad[9].builtin = true;
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++) {
        assert(!ready(bad[i]));
        assert(verifyLayout((Layout){{bad[i]}, 1, native.id, kCGErrorSuccess}, native.id, Unseen) == Degraded);
    }

    Layout sleeping = sole;
    sleeping.screens[0].active = false;
    sleeping.screens[0].asleep = true;
    assert(!ready(sleeping.screens[0]));
    assert(verifyLayout(sleeping, native.id, NativeSole) == NativeAsleep);
    assert(verifyLayout(sleeping, native.id, NativeAsleep) == NativeAsleep);
    assert(verifyLayout(sleeping, native.id, Unseen) == Degraded);
    Layout invalid[] = {sleeping, sleeping, sleeping, sleeping, sole, sole, sole};
    invalid[0].screens[0].asleep = false;
    invalid[1].primary = 0;
    invalid[2].screens[0].serial++;
    invalid[3].screens[0].pixelsWide--;
    invalid[4].screens[0].id++;
    invalid[5].primary = 0;
    invalid[6].screens[1] = native;
    invalid[6].screens[1].id++;
    invalid[6].count++;
    for (size_t i = 0; i < sizeof(invalid) / sizeof(*invalid); i++)
        assert(verifyLayout(invalid[i], native.id, NativeSole) == Degraded);
}

static void testBuiltInPair(void) {
    Layout pair = panelMain(), reversed = nativeMain();
    assert(verifyLayout(pair, native.id, Unseen) == NativePanel);
    assert(verifyLayout(reversed, native.id, Unseen) == NativePanel);
    assert(verifyLayout(reversed, native.id, NativePanel) == NativePanel);
    Layout sleeping = reversed;
    sleeping.screens[0].active = false;
    sleeping.screens[0].asleep = true;
    assert(verifyLayout(sleeping, native.id, NativePanel) == NativeAsleep);
    assert(verifyLayout(sleeping, native.id, Unseen) == Degraded);
    assert(verifyLayout(reversed, native.id, NativeAsleep) == NativePanel);

    Layout transitioning = pair;
    transitioning.screens[0].active = false;
    assert(verifyLayout(transitioning, native.id, NativePanel) == NativePanel);
    transitioning.screens[0].asleep = true;
    assert(verifyLayout(transitioning, native.id, NativePanel) == NativePanel);

    Display bad[] = {panel, panel, panel, panel, panel, panel, panel, panel};
    bad[0].builtin = false;
    bad[1].mirrored = true;
    bad[2].usable = false;
    bad[3].bounds.origin.x = NAN;
    bad[4].bounds.size.width = INFINITY;
    bad[5].bounds.size.height = 0;
    bad[6].id = 0;
    bad[7].vendor = vendor; bad[7].model = model; bad[7].serial = serial;
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++) {
        Layout invalid = pair;
        invalid.screens[0] = bad[i];
        assert(verifyLayout(invalid, native.id, NativePanel) == Degraded);
        assert(!canServe((Layout){{bad[i]}, 1, bad[i].id, kCGErrorSuccess}));
    }
    Layout invalid[] = {transitioning, transitioning, pair, transitioning, pair, sleeping, reversed};
    invalid[0].screens[0].mirrored = true;
    invalid[1].screens[0].bounds.origin.x++;
    invalid[2].screens[0].id = invalid[2].primary = native.id;
    invalid[3].primary = 0;
    invalid[4].screens[1].builtin = true;
    invalid[5].screens[2] = bad[0];
    invalid[5].screens[2].id++;
    invalid[5].screens[2].bounds.origin.y = 1440;
    invalid[5].count++;
    invalid[6].screens[0].bounds.origin.x = INFINITY;
    for (size_t i = 0; i < sizeof(invalid) / sizeof(*invalid); i++)
        assert(verifyLayout(invalid[i], native.id, NativePanel) == Degraded);
}

static void testAdmission(void) {
    Layout builtIn = {{panel}, 1, panel.id, kCGErrorSuccess};
    assert(canServe((Layout){0}));
    assert(canServe(builtIn));
    builtIn.screens[0].hz = 0;
    assert(canServe(builtIn));
    builtIn.screens[0] = panel;
    Display external = native;
    external.id = 23;
    external.vendor = 7;
    Layout bad[] = {builtIn, builtIn, builtIn, builtIn, builtIn, builtIn, builtIn, builtIn, builtIn, builtIn, builtIn,
                    {{native}, 1, native.id, kCGErrorSuccess}, {{external}, 1, external.id, kCGErrorSuccess},
                    panelMain(), {.error = kCGErrorFailure}};
    bad[0].screens[0].builtin = false;
    bad[1].primary = native.id;
    bad[2].screens[0].asleep = true;
    bad[3].screens[0].mirrored = true;
    bad[4].screens[0].active = false;
    bad[5].screens[0].width = 0;
    bad[6].screens[0].height = 0;
    bad[7].screens[0].pixelsWide = 0;
    bad[8].screens[0].pixelsHigh = 0;
    bad[9].screens[0].hz = NAN;
    bad[10].screens[0].hz = -1;
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++) {
        assert(!canServe(bad[i]));
        // Neither the verifier nor the creator may run after a refusal.
        assert(serve(bad[i], NULL, NULL) == 1);
    }
}

static int captureNotes(int *reader) {
    int notes[2];
    assert(pipe(notes) == 0);
    int saved = dup(STDERR_FILENO);
    assert(saved >= 0 && dup2(notes[1], STDERR_FILENO) == STDERR_FILENO);
    close(notes[1]);
    *reader = notes[0];
    return saved;
}

static void restoreNotes(int saved) {
    assert(dup2(saved, STDERR_FILENO) == STDERR_FILENO);
    close(saved);
}

static const Layout *nextSnapshot, *endSnapshot;
static int ownerWriter;
static bool testConsole(void) { return true; }

static Layout snapshotAtClose(void) {
    assert(nextSnapshot < endSnapshot);
    // EOF must win over a degraded snapshot taken during owner teardown.
    if (nextSnapshot + 1 == endSnapshot) assert(close(ownerWriter) == 0);
    return *nextSnapshot++;
}

static void testVerifierLog(void) {
    Layout sole = {{native}, 1, native.id, kCGErrorSuccess};
    Layout pair = panelMain(), reversed = nativeMain(), overlap = reversed;
    pair.screens[0].active = false;
    pair.screens[0].asleep = true;
    Layout sleeping = pair;
    sleeping.screens[1].asleep = true;
    overlap.screens[1].bounds.origin.x++;
    Layout script[] = {sleeping, sole, sole, pair, sleeping, reversed, overlap, reversed,
                       {.error = kCGErrorFailure}, sleeping, reversed, {0}};
    const char *lines[] = {
        "unverified/degraded layout; retaining native ownership", "verified sole native main",
        "verified built-in pair", "native display asleep; retaining prior verification",
        "verified built-in pair", "unverified/degraded layout; retaining native ownership",
        "verified built-in pair", "unverified/degraded layout; retaining native ownership", "verified built-in pair",
    };
    int channel[2], notes;
    assert(pipe(channel) == 0);
    ownerWriter = channel[1];
    nextSnapshot = script;
    endSnapshot = script + sizeof(script) / sizeof(*script);
    int saved = captureNotes(&notes);
    assert(write(ownerWriter, &native.id, sizeof(native.id)) == sizeof(native.id));
    int result = watch(channel[0], testConsole, snapshotAtClose);
    restoreNotes(saved);
    close(channel[0]);
    assert(result == 0 && nextSnapshot == endSnapshot);
    FILE *log = fdopen(notes, "r");
    assert(log);
    char line[160], expected[160];
    for (size_t i = 0; i < sizeof(lines) / sizeof(*lines); i++) {
        snprintf(expected, sizeof(expected), "virtual-display: serve: %s\n", lines[i]);
        assert(fgets(line, sizeof(line), log) && !strcmp(line, expected));
    }
    assert(!fgets(line, sizeof(line), log) && feof(log));
    fclose(log);
}

static enum { StopHealthy, LoseVerifier, FailSetup, BlockSetup } ownerCase;
static pid_t verifierChild;
static bool displayReleased;

@interface TestDisplay : NSObject
@end
@implementation TestDisplay
- (BOOL)applySettings:(id)settings {
    assert(settings);
    if (ownerCase == BlockSetup) {
        fputs("test: mode setup blocked\n", stderr);
        for (;;) pause();
    }
    return ownerCase != FailSetup;
}
- (CGDirectDisplayID)displayID { return native.id; }
- (void)dealloc {
    assert(stopping);
    assert(!displayReleased);
    displayReleased = true;
    fputs("test: display released on stop\n", stderr);
}
@end

static id testCreator(id *settings) {
    assert(verifierChild > 0); // The display must not exist before verifier preflight.
    assert(alarm(0) == 0);
    *settings = [NSObject new];
    return [TestDisplay new];
}

static pid_t testVerifier(int reader, int writer) {
    assert((verifierChild = fork()) >= 0);
    if (verifierChild) return verifierChild;
    alarm(startupSeconds);
    close(writer);
    CGDirectDisplayID owned;
    ssize_t n = read(reader, &owned, sizeof(owned));
    if (n == 0 && ownerCase == FailSetup) _exit(0);
    if (n != sizeof(owned) || ownerCase == FailSetup || ownerCase == BlockSetup || owned != native.id) _exit(2);
    static const char received[] = "test: verifier received display ID\n";
    (void)write(STDERR_FILENO, received, sizeof(received) - 1);
    if (ownerCase == LoseVerifier) raise(SIGALRM);
    _exit(read(reader, &owned, 1) != 0);
}

static int testOwner(const char *scenario) {
    if (!strcmp(scenario, "lost")) ownerCase = LoseVerifier;
    if (!strcmp(scenario, "failed")) ownerCase = FailSetup;
    if (!strcmp(scenario, "wedged")) ownerCase = BlockSetup;
    Layout before = {{panel}, 1, panel.id, kCGErrorSuccess};
    if (!strcmp(scenario, "empty")) before = (Layout){0};
    alarm(10);
    return serve(before, testCreator, testVerifier);
}

static void expectOwnerStop(const char *scenario, const char *trigger, int sig, bool released) {
    // A test owner can exit from the signal handler without terminating the test runner.
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    assert(_NSGetExecutablePath(exe, &size) == 0);
    char *args[] = {exe, "--test-serve", (char *)scenario, NULL};
    extern char **environ;
    int notes, saved = captureNotes(&notes);
    pid_t owner;
    assert(posix_spawn(&owner, exe, NULL, NULL, args, environ) == 0);
    restoreNotes(saved);
    struct pollfd log = {.fd = notes, .events = POLLIN};
    double deadline = now() + 9;
    char text[2048] = {0};
    size_t used = 0;
    bool sent = false, eof = false;
    while (used + 1 < sizeof(text)) {
        double remaining = deadline - now();
        if (remaining <= 0 || poll(&log, 1, (int)(remaining * 1000)) <= 0) break;
        ssize_t n = read(notes, text + used, sizeof(text) - 1 - used);
        if (n <= 0) { eof = n == 0; break; }
        used += (size_t)n;
        if (!sent && strstr(text, trigger)) {
            assert(kill(owner, sig) == 0);
            sent = true;
        }
    }
    if (!eof) kill(owner, SIGKILL); // Do not leave behind a stuck regression fixture.
    close(notes);
    int status;
    assert(waitpid(owner, &status, 0) == owner);
    if (!eof || !sent || status) fprintf(stderr, "%s owner (signal %d): %s", scenario, sig, text);
    assert(eof && sent && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert((strstr(text, "display released on stop") != NULL) == released);
    if (!strcmp(scenario, "lost")) {
        const char *received = strstr(text, "verifier received display ID");
        assert(received && strstr(received, trigger));
    }
    if (!released) assert(strstr(text, "mode setup blocked") && !strstr(text, "verifier received display ID"));
}

static void testOwners(void) {
    expectOwnerStop("panel", "verifier received display ID", SIGINT, true);
    expectOwnerStop("panel", "verifier received display ID", SIGTERM, true);
    expectOwnerStop("empty", "verifier received display ID", SIGTERM, true);
    expectOwnerStop("lost", "serve: unverified/degraded; verifier unavailable", SIGTERM, true);
    expectOwnerStop("failed", "serve: unverified/degraded; mode setup failed; retaining native ownership", SIGTERM, true);
    expectOwnerStop("wedged", "serve: unverified/degraded; verifier unavailable", SIGINT, false);
    expectOwnerStop("wedged", "serve: unverified/degraded; verifier unavailable", SIGTERM, false);
}

static void testCommands(void) {
    assert(virtualDisplayMain(1, (char *[]) {"virtual-display", NULL}) == 2);
    assert(virtualDisplayMain(2, (char *[]) {"virtual-display", "unknown", NULL}) == 2);
    assert(virtualDisplayMain(2, (char *[]) {"virtual-display", "serve", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]) {"virtual-display", "serve", "-user", NULL}) == 2);
    assert(virtualDisplayMain(4, (char *[]) {"virtual-display", "serve", "user", "extra", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]) {"virtual-display", "serve", "root", NULL}) == 1);
    assert(virtualDisplayMain(3, (char *[]) {"virtual-display", "hold", "root", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]) {"virtual-display", "trial", "4294967295", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]) {"virtual-display", "stage", "4294967295", NULL}) == 2);
}

static void testVerifierProcess(void) {
    int channel[2], status;
    assert(pipe(channel) == 0);
    pid_t child = verifier(channel[0], channel[1]);
    assert(child > 0);
    close(channel[0]);
    close(channel[1]);
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 1);

    // A wedged handshake cannot leave an apparently healthy verifier.
    assert(pipe(channel) == 0);
    child = verifier(channel[0], channel[1]);
    assert(child > 0);
    close(channel[0]);
    assert(waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGALRM);
    close(channel[1]);
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--test-serve")) return testOwner(argv[2]);
    // The fresh verifier exec tests stop before any display query.
    if (argc > 1) return virtualDisplayMain(argc, argv);
    testNativeLayouts();
    testBuiltInPair();
    testAdmission();
    testVerifierLog();
    testOwners();
    testCommands();
    testVerifierProcess();
    puts("synthetic virtual-display checks passed");
}
