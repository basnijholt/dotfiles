// Run with `node tests/test-air-plasma.js` from the repository root.
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { readFileSync } = require('node:fs');
const { runInNewContext } = require('node:vm');

const host = 'configs/nixos/hosts/macbook-air-intel';
const apps = JSON.parse(execFileSync('nix-instantiate', ['--eval', '--strict', '--json', `${host}/air-apps.nix`]));
const shortcuts = new Map();
const calls = [];
const windows = [];
const workspace = { windowList: () => windows };
runInNewContext(readFileSync(`${host}/plasma-keys.js`, 'utf8'), {
    apps, workspace,
    callDBus: (...args) => calls.push(args),
    registerShortcut(name, label, chord, action) {
        assert(!shortcuts.has(chord), `Duplicate shortcut: ${chord}`);
        shortcuts.set(chord, action);
    },
});

for (const [key, ids] of Object.entries(apps)) {
    const press = shortcuts.get(`Ctrl+Alt+Shift+${key.toUpperCase()}`);
    press();
    const call = calls.pop();
    assert.equal(call[3], 'StartUnit');
    assert.match(call[4], new RegExp(`^air-app@${key}-[0-9]+[.]service$`));
    assert.equal(call[5], 'replace');
    for (const id of ids) {
        const window = { normalWindow: true, resourceClass: id.toUpperCase(), minimized: true };
        windows.push(window);
        press();
        assert.equal(workspace.activeWindow, window);
        assert.equal(window.minimized, false);
        windows.pop();
    }
}
assert.equal(calls.length, 0, 'An existing window should not launch another process');

const tiles = {
    Left: 'Left', Right: 'Right', Up: 'Top', Down: 'Bottom',
    U: 'TopLeft', I: 'TopRight', J: 'BottomLeft', K: 'BottomRight',
};
for (const direction of Object.values(tiles)) {
    workspace[`slotWindowQuickTile${direction}`] = () => calls.push(direction);
}
workspace.slotWindowMaximize = () => calls.push('maximize');
for (const [key, expected] of Object.entries({ ...tiles, Return: 'maximize' })) {
    shortcuts.get(`Ctrl+Alt+${key}`)();
    assert.equal(calls.pop(), expected);
}

// StartUnit is a no-op if a previous instance is still running.
shortcuts.get('Meta+Return')();
shortcuts.get('Meta+Return')();
assert.notEqual(calls[0][4], calls[1][4]);
