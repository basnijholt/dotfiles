// SPDX-License-Identifier: MIT
#define main virtualDisplayMain
#include "virtual-display.m"
#undef main
#include <assert.h>
#include <poll.h>

static Layout snapshots[10];
static unsigned nextSnapshot, snapshotCount;
static int ownerWriter;

static bool testConsole(void) { return true; }

static Layout snapshotAtClose(void) {
    assert(nextSnapshot < snapshotCount);
    // Deliver EOF during a snapshot, including when trial teardown is first visible.
    if (nextSnapshot + 1 == snapshotCount) assert(close(ownerWriter) == 0);
    return snapshots[nextSnapshot++];
}

static void expectRelease(Goal goal, Layout before, Layout after, bool early, int result) {
    int channel[2];
    assert(pipe(channel) == 0);
    ownerWriter = channel[1];
    snapshots[0] = before;
    snapshots[1] = after;
    snapshotCount = 2;
    nextSnapshot = early ? 1 : 0;
    assert(write(ownerWriter, &goal, sizeof(goal)) == sizeof(goal));
    assert(watch(channel[0], testConsole, snapshotAtClose) == result);
    assert(nextSnapshot == 2);
    close(channel[0]);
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

static void expectViews(Goal goal, const Layout *script, size_t count,
                        const char *const *views, size_t viewCount) {
    int channel[2];
    assert(pipe(channel) == 0);
    ownerWriter = channel[1];
    assert(count <= sizeof(snapshots) / sizeof(*snapshots));
    memcpy(snapshots, script, count * sizeof(*script));
    snapshotCount = (unsigned)count;
    nextSnapshot = 0;
    int notes, saved = captureNotes(&notes);
    assert(write(ownerWriter, &goal, sizeof(goal)) == sizeof(goal));
    int result = watch(channel[0], testConsole, snapshotAtClose);
    restoreNotes(saved);
    close(channel[0]);
    assert(result == 0 && nextSnapshot == snapshotCount);
    FILE *log = fdopen(notes, "r");
    assert(log);
    char line[160];
    for (size_t i = 0; i < viewCount; i++)
        assert(fgets(line, sizeof(line), log) && strstr(line, views[i]));
    assert(!fgets(line, sizeof(line), log) && feof(log));
    fclose(log);
}

static void expectStage(Goal goal, Layout pair, Layout sole) {
    Layout script[] = {sole, pair, sole, sole, pair, {.error = kCGErrorFailure}, pair, pair};
    const char *views[] = {"unverified/degraded", "verified additive pair",
                           "verified sole native main", "verified additive pair",
                           "unverified/degraded", "verified additive pair"};
    expectViews(goal, script, sizeof(script) / sizeof(*script), views, sizeof(views) / sizeof(*views));
}

static Display migrationDisplay(void) {
    return (Display){9, 0x0896, 0xceed, 1, CGRectMake(0, 0, 2560, 1440),
                     2560, 1440, 5120, 2880, 60, true, false, false, true, false};
}

static bool testPin(CGDirectDisplayID id) { assert(id == 9); return true; }
static bool noPin(CGDirectDisplayID id) { assert(id == 9); return false; }

static void expectService(Layout sole, Layout panelMain, Layout nativeMain) {
    Display original = migrationDisplay(), extension = sole.screens[0];
    extension.bounds.origin.x = 2560;
    Layout pair = {{original, extension}, 2, original.id, kCGErrorSuccess};
    Layout sleeping = panelMain, overlap = nativeMain, changed = pair;
    sleeping.screens[1].asleep = true;
    assert(sleeping.screens[1].id == extension.id);
    overlap.screens[1].bounds.origin.x++;
    changed.screens[0].serial++;
    // An additive pair cannot establish verification of a sleeping native panel pair.
    // An awake panel pair can retain verification through native display sleep.
    Layout script[] = {pair, sleeping, pair, changed, sole, panelMain, sleeping, nativeMain, overlap, pair};
    const char *views[] = {"verified additive pair", "unverified/degraded", "verified additive pair",
                          "unverified/degraded", "verified sole native main", "verified built-in pair",
                          "native display asleep", "verified built-in pair", "unverified/degraded"};
    Goal goal = {.owned = extension.id, .original = original, .mode = Serve};
    expectViews(goal, script, sizeof(script) / sizeof(*script), views, sizeof(views) / sizeof(*views));
}

static void expectServiceRefusal(Layout native, Layout panel) {
    CFUUIDRef uuid = CFUUIDGetConstantUUIDWithBytes(NULL, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
    CFStringRef pin = CFSTR("00000000-0000-0000-0000-000000000001");
    assert(pinMatches(pin, uuid));
    assert(!pinMatches(NULL, uuid) && !pinMatches(pin, NULL) && !pinMatches(kCFBooleanTrue, uuid));
    assert(!pinMatches(CFSTR("00000000-0000-0000-0000-000000000002"), uuid));
    assert(!pinMatches(CFSTR("00000000-0000-0000-0000-000000000001 "), uuid));

    Display d = migrationDisplay();
    Layout prior = {{d}, 1, d.id, kCGErrorSuccess};
    assert(runOwner(0, Serve, 0, prior, noPin, NULL, NULL) == 1);
    Layout bad[] = {prior, prior, prior, prior, prior, prior, prior, prior, prior, prior, prior,
                    native, panel, {.error = kCGErrorFailure}};
    bad[0].screens[0].vendor++;
    bad[1].screens[0].model++;
    bad[2].screens[0].serial = 0;
    bad[3].screens[0].bounds.origin.x++;
    bad[4].screens[0].asleep = true;
    bad[5].screens[0].mirrored = true;
    bad[6].screens[0].usable = false;
    bad[7].screens[0].hz = 59.94;
    bad[8].screens[0].pixelsWide--;
    bad[9].primary++;
    bad[10].screens[bad[10].count++] = panel.screens[0];
    bad[12].screens[0].width = 0;
    // Admission must precede the pin lookup for unsafe layouts, the verifier and the creator.
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++)
        assert(runOwner(0, Serve, 0, bad[i], NULL, NULL, NULL) == 1);
}

static void expectDegraded(Goal goal, Layout pair, Layout sole, Layout original) {
    Layout bad[] = {pair, pair, pair, pair, pair, pair, pair, sole, sole, original, {0},
                    {.error = kCGErrorFailure}};
    bad[0].primary = goal.owned;
    bad[1].screens[0].bounds.origin.x--;
    bad[2].screens[1].bounds.origin.x--; // Real overlap, not an additive pair.
    bad[3].screens[1].bounds.origin.x = INFINITY;
    bad[4].screens[0].serial++;
    bad[5].screens[0].asleep = true;
    bad[6].screens[bad[6].count++] = sole.screens[0];
    bad[6].screens[2].id++;
    bad[7].screens[0].asleep = true;
    bad[8].screens[0].id++;
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++)
        assert(retainedState(goal, bad[i], Verified) == Degraded);
}

static enum { StopHealthy, LoseVerifier, FailSetup, BlockSetup } ownerCase;
static bool displayReleased;
static pid_t stageChild;
static OwnerMode testMode;
static CGDirectDisplayID expectedOriginal;

@interface StageTestDisplay : NSObject
@end
@implementation StageTestDisplay
- (BOOL)applySettings:(id)settings {
    assert(settings);
    if (ownerCase == BlockSetup) {
        fputs("test: mode setup blocked\n", stderr);
        for (;;) pause();
    }
    return ownerCase != FailSetup;
}
- (CGDirectDisplayID)displayID { return 17; }
- (void)dealloc {
    assert(!displayReleased);
    if (stageChild > 0) {
        assert(stopping);
        fputs("test: display released on stop\n", stderr);
    }
    displayReleased = true;
}
@end

static id testCreator(id *settings) {
    *settings = [NSObject new];
    return [StageTestDisplay new];
}

static id stageCreator(id *settings) {
    assert(stageChild > 0); // Verifier preflight must precede acquisition.
    assert(alarm(0) == 0); // A fatal preflight alarm must not reach the creator.
    return testCreator(settings);
}

static pid_t stageVerifier(int reader, int writer) {
    assert((stageChild = fork()) >= 0);
    if (stageChild) return stageChild;
    alarm(startupSeconds);
    close(writer);
    Goal g;
    ssize_t n = read(reader, &g, sizeof(g));
    if (n == 0 && ownerCase == FailSetup) _exit(0);
    if (n != sizeof(g) || ownerCase == FailSetup || ownerCase == BlockSetup ||
        g.mode != testMode || g.owned != 17 || g.original.id != expectedOriginal || g.original.builtin) _exit(2);
    if (ownerCase == LoseVerifier) raise(SIGALRM);
    static const char received[] = "test: verifier received goal\n";
    (void)write(STDERR_FILENO, received, sizeof(received) - 1);
    _exit(read(reader, &g, 1) != 0);
}

static int testRetainedOwner(OwnerMode mode, const char *scenario) {
    testMode = mode;
    if (!strcmp(scenario, "lost")) ownerCase = LoseVerifier;
    if (!strcmp(scenario, "failed")) ownerCase = FailSetup;
    if (!strcmp(scenario, "wedged")) ownerCase = BlockSetup;
    Display d = {9, 1, 2, 3, CGRectMake(0, 0, 1920, 1080),
                 1920, 1080, 3840, 2160, 60, true, false, false, true, false};
    if (mode == Serve) d = migrationDisplay();
    Layout prior = {{d}, 1, d.id, kCGErrorSuccess};
    if (!strcmp(scenario, "panel")) prior.screens[0].builtin = true;
    if (!strcmp(scenario, "empty")) prior = (Layout){0};
    expectedOriginal = prior.count && !prior.screens[0].builtin ? d.id : 0;
    alarm(10);
    // Even a release time in the past applies only to trial, not retained owners.
    return runOwner(mode == Stage ? d.id : 0, mode, 0, prior, testPin, stageCreator, stageVerifier);
}

static void expectOwnerStop(char *command, const char *scenario, const char *trigger, int sig, bool released) {
    // A test owner can exit from the signal handler without terminating the test runner.
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    assert(_NSGetExecutablePath(exe, &size) == 0);
    char *args[] = {exe, command, (char *)scenario, NULL};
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
    if (!eof || !sent || status) fputs(text, stderr);
    assert(eof && sent && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert((strstr(text, "display released on stop") != NULL) == released);
    if (!released) assert(strstr(text, "mode setup blocked") && !strstr(text, "verifier received goal"));
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--test-stage")) return testRetainedOwner(Stage, argv[2]);
    if (argc == 3 && !strcmp(argv[1], "--test-serve")) return testRetainedOwner(Serve, argv[2]);
    // Exercise the same fresh exec with a missing handshake; it stops before any display query.
    if (argc > 1) return virtualDisplayMain(argc, argv);
    Display owned = {17, vendor, model, serial, CGRectMake(0, 0, 2560, 1440),
                     2560, 1440, 5120, 2880, 60, true, false, false, true, false};
    assert(ready(owned));
    Display bad[] = {owned, owned, owned, owned, owned, owned, owned, owned, owned};
    bad[0].serial++;
    bad[1].mirrored = true;
    bad[2].asleep = true;
    bad[3].usable = false;
    bad[4].width = 5120;
    bad[5].pixelsHigh = 1440;
    bad[6].hz = 59.94;
    bad[7].bounds.size.width = 5120;
    bad[8].hz = 0;
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++) assert(!ready(bad[i]));

    Display old = {9, 1, 2, 3, CGRectMake(0, 0, 1920, 1080),
                   1920, 1080, 3840, 2160, 60, true, false, false, true, true};
    Layout empty = {0};
    Layout enumerationFailure = {.error = kCGErrorFailure};
    Layout prior = {{old}, 1, old.id, kCGErrorSuccess};
    Layout headless = {{owned}, 1, owned.id, kCGErrorSuccess};
    assert(canStart(empty, 0));
    assert(canStart(prior, 0));
    Goal hold = makeGoal(owned.id, 0, &prior);
    assert(hold.owned == owned.id);
    assert(!canStart(enumerationFailure, 0));
    assert(!canStart(headless, 0));
    assert(!canStart(headless, owned.id));
    assert(!canStart(empty, old.id));
    assert(!canStart(prior, old.id + 1));
    assert(canStart(prior, old.id));
    Layout badMode = prior;
    badMode.screens[0].width = 0;
    assert(!canStart(badMode, old.id));
    badMode = prior;
    badMode.screens[0].pixelsHigh = 0;
    assert(!canStart(badMode, old.id));
    prior.screens[0].asleep = true;
    assert(!canStart(prior, old.id));
    assert(!canStart(prior, 0));
    prior.screens[0] = old;
    prior.screens[0].mirrored = true;
    assert(!canStart(prior, old.id));
    prior.screens[0] = old;

    assert(check(hold, empty, Starting, false) == Waiting);
    assert(check(hold, empty, Starting, true) == Failed);
    assert(check(hold, headless, Starting, false) == Ready);
    assert(check(hold, headless, Starting, true) == Failed);
    assert(check(hold, headless, Releasing, false) == Failed);
    assert(check(hold, empty, Verified, false) == Failed);
    assert(check(hold, enumerationFailure, Verified, false) == Failed);

    Layout paired = {{old, owned}, 2, old.id, kCGErrorSuccess};
    paired.screens[1].bounds.origin.x = 1920;
    assert(!canStart(paired, 0));
    assert(!canStart(paired, old.id));
    assert(check(hold, paired, Starting, false) == Ready);
    assert(check(hold, headless, Verified, false) == Ready);
    Layout virtualMain = {{owned, old}, 2, owned.id, kCGErrorSuccess};
    virtualMain.screens[1].bounds.origin.x = -1920;
    assert(check(hold, virtualMain, Verified, false) == Ready);
    assert(check(hold, virtualMain, Starting, false) == Ready);
    virtualMain.screens[0].active = false;
    virtualMain.screens[0].asleep = true;
    assert(check(hold, virtualMain, Verified, true) == HeldAsleep);
    assert(check(hold, virtualMain, Starting, false) == Waiting);
    assert(check(hold, virtualMain, Starting, true) == Failed);
    virtualMain.screens[0] = owned;
    assert(check(hold, virtualMain, Verified, false) == Ready);

    Layout transitioning = paired;
    transitioning.screens[0].active = false;
    assert(check(hold, transitioning, Verified, false) == Ready);
    transitioning.screens[0].asleep = true;
    assert(check(hold, transitioning, Verified, false) == Ready);
    transitioning.screens[0].mirrored = true;
    assert(check(hold, transitioning, Verified, false) == Failed);
    transitioning.screens[0].mirrored = false;

    Display impostor = owned;
    impostor.builtin = true;
    assert(!ready(impostor));
    impostor.id = old.id;
    impostor.bounds = old.bounds;
    Display badPanels[] = {old, old, old, old, old, old, old, impostor};
    badPanels[0].builtin = false; // Another provider or an external screen.
    badPanels[1].mirrored = true;
    badPanels[2].usable = false;
    badPanels[3].bounds.origin.x = NAN;
    badPanels[4].bounds.size.width = INFINITY;
    badPanels[5].bounds.size.height = 0;
    badPanels[6].id = 0;
    for (size_t i = 0; i < sizeof(badPanels) / sizeof(*badPanels); i++) {
        Layout invalid = paired;
        invalid.screens[0] = badPanels[i];
        assert(check(hold, invalid, Verified, false) == Failed);
        Layout alone = {{badPanels[i]}, 1, badPanels[i].id, kCGErrorSuccess};
        assert(!canStart(alone, 0));
        if (i) assert(!canStart(alone, old.id));
    }
    Layout invalid = transitioning;
    invalid.screens[0].bounds.origin.x++;
    assert(check(hold, invalid, Verified, false) == Failed);
    invalid = paired;
    invalid.screens[0].id = owned.id;
    invalid.primary = owned.id;
    assert(check(hold, invalid, Verified, false) == Failed);
    invalid = transitioning;
    invalid.primary = 0;
    assert(check(hold, invalid, Verified, false) == Failed);
    assert(!canStart((Layout){{old}, 1, owned.id, kCGErrorSuccess}, 0));
    invalid = paired;
    invalid.screens[1].builtin = true;
    assert(check(hold, invalid, Verified, false) == Failed);
    invalid = paired;
    invalid.screens[1].asleep = true;
    invalid.screens[2] = badPanels[0];
    invalid.screens[2].id++;
    invalid.screens[2].bounds.origin.y = 1440;
    invalid.count++;
    assert(check(hold, invalid, Verified, false) == Failed);
    Layout nonBuiltin = {{badPanels[0]}, 1, old.id, kCGErrorSuccess};
    nonBuiltin.screens[0].hz = 0; // An unspecified original refresh rate is valid.
    assert(canStart(nonBuiltin, old.id)); // Trial still accepts an existing non-Nix main.
    Display secondary = nonBuiltin.screens[0];
    secondary.id++;
    secondary.bounds.origin.x = -1920;
    assert(!canStart((Layout){{secondary, old}, 2, old.id, kCGErrorSuccess}, old.id));

    // A verified sole display can still be online with the same mode while asleep.
    Layout sleeping = headless;
    sleeping.screens[0].active = false;
    sleeping.screens[0].asleep = true;
    assert(!ready(sleeping.screens[0]));
    assert(check(hold, sleeping, Verified, true) == HeldAsleep);
    assert(check(hold, sleeping, Starting, false) == Waiting);
    assert(check(hold, sleeping, Starting, true) == Failed);
    sleeping.screens[0].asleep = false;
    assert(check(hold, sleeping, Verified, false) == Failed);
    sleeping.screens[0].asleep = true;
    sleeping.primary = 0;
    assert(check(hold, sleeping, Verified, false) == Failed);
    sleeping.primary = owned.id;
    sleeping.screens[0].serial++;
    assert(check(hold, sleeping, Verified, false) == Failed);
    sleeping.screens[0].serial--;
    sleeping.screens[0].pixelsWide--;
    assert(check(hold, sleeping, Verified, false) == Failed);

    headless.screens[0].id++;
    assert(check(hold, headless, Verified, false) == Failed);
    headless.screens[0] = owned;
    headless.primary = 0;
    assert(check(hold, headless, Verified, false) == Failed);
    headless.primary = owned.id;
    headless.screens[1] = owned;
    headless.screens[1].id++;
    headless.count++;
    assert(check(hold, headless, Verified, false) == Failed);

    Goal trial = makeGoal(owned.id, old.id, &prior);
    assert(check(trial, enumerationFailure, Starting, false) == Failed);
    assert(check(trial, virtualMain, Verified, false) == Failed);
    Layout extended = {{old, owned}, 2, old.id, kCGErrorSuccess};
    assert(check(trial, extended, Starting, false) == Waiting); // Overlap.
    extended.screens[1].bounds.origin.x = 1920;
    assert(check(trial, extended, Starting, false) == Ready);
    Layout invalidTrial = extended;
    invalidTrial.screens[1].builtin = true;
    assert(check(trial, invalidTrial, Verified, false) == Failed);
    invalidTrial = extended;
    invalidTrial.screens[1].bounds.origin.x = INFINITY;
    assert(check(trial, invalidTrial, Verified, false) == Failed);
    extended.screens[1].asleep = true;
    assert(check(trial, extended, Verified, false) == Failed);
    extended.screens[1].asleep = false;
    extended.primary = owned.id;
    assert(check(trial, extended, Verified, false) == Failed);
    extended.primary = old.id;
    extended.screens[0].pixelsWide = 1920;
    assert(check(trial, extended, Verified, false) == Failed);
    invalidTrial = extended;
    invalidTrial.screens[0] = old;
    invalidTrial.screens[0].builtin = false;
    assert(check(trial, invalidTrial, Verified, false) == Failed);
    extended.screens[0] = old;
    extended.screens[0].mirrored = true;
    assert(check(trial, extended, Verified, false) == Failed);
    assert(check(trial, extended, Releasing, false) == Failed);
    extended.screens[0] = old;
    assert(check(trial, extended, Releasing, false) == Waiting);
    assert(check(trial, extended, Releasing, true) == Failed);
    assert(check(trial, prior, Releasing, false) == Done);
    assert(check(trial, prior, Verified, false) == Failed);
    invalidTrial.count = 1; // Only the original ID remains, but its identity changed.
    assert(check(trial, invalidTrial, Releasing, false) == Failed);
    assert(check(trial, (Layout){{old, secondary}, 2, old.id, kCGErrorSuccess}, Releasing, false) == Failed);
    assert(check(trial, (Layout){{old, old}, 2, old.id, kCGErrorSuccess}, Releasing, false) == Failed);
    assert(check(trial, (Layout){{old, extended.screens[1], secondary}, 3, old.id, kCGErrorSuccess}, Releasing, false) == Failed);

    expectRelease(trial, extended, prior, false, 0);
    expectRelease(trial, extended, prior, true, 1);
    expectRelease(hold, (Layout){{owned}, 1, owned.id, kCGErrorSuccess}, empty, false, 1);

    // Neither the creator nor the verifier may start after admission fails.
    assert(runOwner(old.id, Stage, 0, paired, NULL, NULL, NULL) == 1);
    assert(runOwner(old.id + 1, Stage, 0, nonBuiltin, NULL, NULL, NULL) == 1);
    Goal stage = trial;
    stage.mode = Stage;
    Layout sole = {{owned}, 1, owned.id, kCGErrorSuccess};
    expectStage(stage, extended, sole);
    expectDegraded(stage, extended, sole, prior);
    expectOwnerStop("--test-stage", "healthy", "verifier received goal", SIGINT, true);
    expectOwnerStop("--test-stage", "lost", "verifier unavailable", SIGTERM, true);
    expectOwnerStop("--test-stage", "failed", "mode setup failed; retaining native ownership", SIGTERM, true);
    expectOwnerStop("--test-stage", "wedged", "verifier unavailable", SIGINT, false);
    expectOwnerStop("--test-stage", "wedged", "verifier unavailable", SIGTERM, false);

    expectServiceRefusal(sole, prior);
    expectService(sole, transitioning, virtualMain);
    expectOwnerStop("--test-serve", "healthy", "verifier received goal", SIGINT, true);
    expectOwnerStop("--test-serve", "panel", "verifier received goal", SIGTERM, true);
    expectOwnerStop("--test-serve", "empty", "verifier received goal", SIGTERM, true);
    expectOwnerStop("--test-serve", "lost", "verifier unavailable", SIGTERM, true);
    expectOwnerStop("--test-serve", "failed", "mode setup failed; retaining native ownership", SIGTERM, true);

    // Legacy owners still release and fail before starting a verifier if mode setup fails.
    ownerCase = FailSetup;
    for (unsigned i = 0; i < 2; i++) {
        displayReleased = false;
        assert(runOwner(i ? old.id : 0, Legacy, 0, prior, NULL, testCreator, NULL) == 1);
        assert(displayReleased);
    }

    assert(virtualDisplayMain(1, (char *[]){"virtual-display", NULL}) == 2);
    assert(virtualDisplayMain(2, (char *[]){"virtual-display", "unknown", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]){"virtual-display", "trial", "-1", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]){"virtual-display", "trial", "4294967296", NULL}) == 2);
    assert(virtualDisplayMain(4, (char *[]){"virtual-display", "hold", "user", "extra", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]){"virtual-display", "serve", "root", NULL}) == 1);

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
    puts("synthetic virtual-display checks passed");
}
