// SPDX-License-Identifier: MIT
#define main virtualDisplayMain
#include "virtual-display.m"
#undef main
#include <assert.h>

static Layout snapshots[2];
static unsigned nextSnapshot;
static int ownerWriter;

static bool testConsole(void) { return true; }

static Layout snapshotAtRelease(void) {
    assert(nextSnapshot < 2);
    // Make EOF arrive during the snapshot that no longer sees the owned display.
    if (nextSnapshot == 1) assert(close(ownerWriter) == 0);
    return snapshots[nextSnapshot++];
}

static void expectRelease(Goal goal, Layout before, Layout after, bool early, int result) {
    int channel[2];
    assert(pipe(channel) == 0);
    ownerWriter = channel[1];
    snapshots[0] = before;
    snapshots[1] = after;
    nextSnapshot = early ? 1 : 0;
    assert(write(ownerWriter, &goal, sizeof(goal)) == sizeof(goal));
    assert(watch(channel[0], testConsole, snapshotAtRelease) == result);
    assert(nextSnapshot == 2);
    close(channel[0]);
}

int main(int argc, char **argv) {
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
    assert(canStart(nonBuiltin, old.id)); // Trial still accepts an existing non-Nix main.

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
    extended.screens[0] = old;
    extended.screens[0].mirrored = true;
    assert(check(trial, extended, Verified, false) == Failed);
    assert(check(trial, extended, Releasing, false) == Failed);
    extended.screens[0] = old;
    assert(check(trial, extended, Releasing, false) == Waiting);
    assert(check(trial, extended, Releasing, true) == Failed);
    assert(check(trial, prior, Releasing, false) == Done);
    assert(check(trial, prior, Verified, false) == Failed);

    Display secondary = {23, 4, 5, 6, CGRectMake(-1280, 0, 1280, 800),
                         1280, 800, 2560, 1600, 0, true, false, false, true, false};
    Layout originals = {{secondary, old}, 2, old.id, kCGErrorSuccess};
    assert(canStart(originals, old.id)); // The main is not enumerated first.
    assert(canStart((Layout){{old, secondary}, 2, old.id, kCGErrorSuccess}, old.id));
    assert(!canStart(originals, 0)); // Only trial can start with another desktop present.
    assert(!canStart(originals, secondary.id));
    assert(!canStart((Layout){{secondary, old}, 2, owned.id, kCGErrorSuccess}, owned.id));
    Display extra = secondary;
    extra.id++;
    extra.bounds.origin.x -= 1280;
    assert(!canStart((Layout){{old, secondary, extra}, 3, old.id, kCGErrorSuccess}, old.id));
    for (size_t i = 1; i < sizeof(badPanels) / sizeof(*badPanels); i++)
        assert(!canStart((Layout){{badPanels[i]}, 1, old.id, kCGErrorSuccess}, old.id));
    Display badSeconds[] = {secondary, secondary, secondary, secondary, secondary, secondary, secondary, secondary};
    badSeconds[0].id = old.id;
    badSeconds[1].id = 0;
    badSeconds[2].bounds.origin.x++;
    badSeconds[3].bounds.origin.y = NAN;
    badSeconds[4].asleep = true;
    badSeconds[5].mirrored = true;
    badSeconds[6].usable = false;
    badSeconds[7] = extended.screens[1]; // Existing Nix display, even without overlap.
    for (size_t i = 0; i < sizeof(badSeconds) / sizeof(*badSeconds); i++)
        assert(!canStart((Layout){{old, badSeconds[i]}, 2, old.id, kCGErrorSuccess}, old.id));

    Goal dual = makeGoal(owned.id, old.id, &originals);
    Layout added = {{old, extended.screens[1], secondary}, 3, old.id, kCGErrorSuccess};
    assert(check(dual, originals, Starting, false) == Waiting);
    assert(check(dual, added, Starting, false) == Ready);
    assert(check(dual, added, Verified, true) == Ready);
    assert(check(dual, added, Releasing, false) == Waiting);
    assert(check(dual, added, Releasing, true) == Failed);
    assert(check(dual, originals, Releasing, false) == Done);
    assert(check(dual, (Layout){{old, secondary}, 2, old.id, kCGErrorSuccess}, Releasing, false) == Done);
    Layout invalidDual = added;
    invalidDual.screens[1].bounds.origin.x = -2560; // Overlap only with the secondary.
    assert(check(dual, invalidDual, Starting, false) == Waiting);
    assert(check(dual, invalidDual, Verified, false) == Failed);
    Display changed[] = {extra, secondary, secondary, secondary, secondary, secondary, secondary};
    changed[1].builtin = true;
    changed[2].serial++;
    changed[3].pixelsHigh--;
    changed[4].hz = 60;
    changed[5].bounds.origin.x--;
    changed[6].active = false;
    for (Phase phase = Starting; phase <= Releasing; phase++) {
        assert(check(dual, extended, phase, false) == Failed); // Missing secondary, not even recovered at release.
        for (size_t i = 0; i < sizeof(changed) / sizeof(*changed); i++) {
            Layout changedLayout = added;
            changedLayout.screens[2] = changed[i];
            assert(check(dual, changedLayout, phase, false) == Failed);
        }
    }
    invalidDual = added;
    invalidDual.screens[1] = extra;
    assert(check(dual, invalidDual, Verified, false) == Failed);
    assert(check(dual, invalidDual, Releasing, false) == Failed);
    invalidDual.screens[1] = secondary;
    assert(check(dual, invalidDual, Releasing, false) == Failed);
    expectRelease(dual, added, originals, false, 0);
    expectRelease(trial, extended, prior, false, 0);
    expectRelease(trial, extended, prior, true, 1);
    expectRelease(hold, (Layout){{owned}, 1, owned.id, kCGErrorSuccess}, empty, false, 1);

    assert(virtualDisplayMain(1, (char *[]){"virtual-display", NULL}) == 2);
    assert(virtualDisplayMain(2, (char *[]){"virtual-display", "unknown", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]){"virtual-display", "trial", "-1", NULL}) == 2);
    assert(virtualDisplayMain(3, (char *[]){"virtual-display", "trial", "4294967296", NULL}) == 2);
    assert(virtualDisplayMain(4, (char *[]){"virtual-display", "hold", "user", "extra", NULL}) == 2);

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
