// Nix prepends the same app IDs and commands used by COSMIC.
// StartUnit ignores a second launch while an earlier process is still alive.
let launchId = Date.now();
function launch(key) {
    const unit = `air-app@${key}-${launchId++}.service`;
    callDBus("org.freedesktop.systemd1", "/org/freedesktop/systemd1",
             "org.freedesktop.systemd1.Manager", "StartUnit", unit, "replace");
}

Object.keys(apps).forEach(function (key) {
    const ids = apps[key].map(id => id.toLowerCase());
    registerShortcut("AirApp_" + key, "Switch to " + ids[0], "Ctrl+Alt+Shift+" + key.toUpperCase(), function () {
        const match = workspace.windowList().find(w => w.normalWindow &&
            [w.resourceClass, w.desktopFileName].some(id => id && ids.includes(String(id).toLowerCase())));
        if (match) {
            match.minimized = false;
            workspace.activeWindow = match;
        } else {
            launch(key);
        }
    });
});
registerShortcut("AirTerminal", "Open Ghostty", "Meta+Return", () => launch("t"));

const directions = {
    Left: "Left", Right: "Right", Up: "Top", Down: "Bottom",
    U: "TopLeft", I: "TopRight", J: "BottomLeft", K: "BottomRight"
};
Object.keys(directions).forEach(function (key) {
    const direction = directions[key];
    registerShortcut("AirTile" + direction, "Snap " + direction, "Ctrl+Alt+" + key,
                     () => workspace["slotWindowQuickTile" + direction]());
});
registerShortcut("AirMaximize", "Toggle maximize", "Ctrl+Alt+Return", () => workspace.slotWindowMaximize());
