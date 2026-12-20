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
                     2560, 1440, 5120, 2880, 60, true, false, false, true};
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
                   1920, 1080, 3840, 2160, 60, true, false, false, true};
    Layout empty = {0};
    Layout enumerationFailure = {.error = kCGErrorFailure};
    Layout prior = {{old}, 1, old.id, kCGErrorSuccess};
    Layout headless = {{owned}, 1, owned.id, kCGErrorSuccess};
    Goal hold = {.owned = owned.id};
    assert(canStart(empty, 0));
    assert(!canStart(enumerationFailure, 0));
    assert(!canStart(prior, 0));  // Don't try to classify another provider as physical.
    assert(!canStart(headless, owned.id));
    assert(!canStart(empty, old.id));
    assert(!canStart(prior, old.id + 1));
    assert(canStart(prior, old.id));
    prior.screens[0].asleep = true;
    assert(!canStart(prior, old.id));
    prior.screens[0] = old;
    prior.screens[0].mirrored = true;
    assert(!canStart(prior, old.id));
    prior.screens[0] = old;

    assert(check(hold, empty, Starting, false) == Waiting);
    assert(check(hold, empty, Starting, true) == Failed);
    assert(check(hold, headless, Starting, false) == Ready);
    assert(check(hold, headless, Starting, true) == Failed);
    assert(check(hold, empty, Verified, false) == Failed);
    assert(check(hold, enumerationFailure, Verified, false) == Failed);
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

    Goal trial = {owned.id, old};
    Layout extended = {{old, owned}, 2, old.id, kCGErrorSuccess};
    assert(check(trial, extended, Starting, false) == Waiting); // Overlap.
    extended.screens[1].bounds.origin.x = 1920;
    assert(check(trial, extended, Starting, false) == Ready);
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
