/**
 * createTeamSession's topology (T5): called from inside tmux it splits the caller's window, unless the
 * team asks for a detached session. Detached wins over new_window: the team then has a session of its own
 * and no window in the caller's. On a tmux server of this file's own.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, realpathSync, rmSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { createTeamSession } from '../../src/lib/tmux-session.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';

// the tests below close every session they did not find at their start: on the run's server that is another file's too
if (process.env.MY_TEAM_TEST_TMUX) {
    const own = `${process.env.MY_TEAM_TEST_TMUX}-mode`;
    process.env.MY_TEAM_TEST_TMUX = own;
    // open to the end: a server whose last session closes exits, and a session made at that moment fails
    tmuxExec(['new-session', '-d', '-s', 'keep', 'exec cat'], { stdio: 'pipe' });
    test.after(() => {
        try { tmuxExec(['kill-server'], { stdio: 'pipe' }); } catch { /* none left */ }
        rmSync(`/tmp/tmux-${process.getuid()}/${own}`, { force: true });
    });
}

const sessions = () => tmuxExec(['list-sessions', '-F', '#{session_name}'], { stdio: 'pipe' }).trim().split('\n');
const windows = (s) => tmuxExec(['list-windows', '-t', s, '-F', '#{window_index}'], { stdio: 'pipe' }).trim().split('\n');

/** Run fn as if called from a pane of a caller session on the test server: TMUX and TMUX_PANE point at it. */
async function fromCallerPane(fn) {
    const caller = `my-team-mode-caller-${process.pid}-${Date.now().toString(36)}`;
    const cwd = realpathSync(mkdtempSync(join(tmpdir(), 'my-team-mode-')));
    tmuxExec(['new-session', '-d', '-s', caller, 'sleep 60'], { stdio: 'pipe' });
    const pane = tmuxExec(['display-message', '-p', '-t', caller, '#{pane_id}'], { stdio: 'pipe' }).trim();
    const socket = tmuxExec(['display-message', '-p', '-t', caller, '#{socket_path},#{pid},0'], { stdio: 'pipe' }).trim();
    const saved = { TMUX: process.env.TMUX, TMUX_PANE: process.env.TMUX_PANE };
    const before = new Set(sessions());
    process.env.TMUX = socket;
    process.env.TMUX_PANE = pane;
    try {
        return await fn({ caller, cwd });
    } finally {
        for (const [k, v] of Object.entries(saved)) if (v === undefined) delete process.env[k]; else process.env[k] = v;
        for (const s of sessions()) {
            if (!before.has(s) || s === caller) try { tmuxExec(['kill-session', '-t', s], { stdio: 'pipe' }); } catch { /* gone */ }
        }
        rmSync(cwd, { recursive: true, force: true });
    }
}

test('inside tmux without detached, the team splits the caller window', async () => {
    await fromCallerPane(async ({ caller, cwd }) => {
        const s = await createTeamSession('mode-split', [{ name: 'a', cwd }], {});
        assert.equal(s.sessionMode, 'split-pane');
        assert.equal(s.sessionName.split(':')[0], caller);
    });
});

test('inside tmux with detached, the team gets a session of its own and the caller window is left alone', async () => {
    await fromCallerPane(async ({ caller, cwd }) => {
        const s = await createTeamSession('mode-detached', [{ name: 'a', cwd }], { detached: true });
        assert.equal(s.sessionMode, 'detached-session');
        assert.match(s.sessionName, /^my-team-mode-detached-/);
        assert.deepEqual(windows(caller), ['0']);
        assert.equal(tmuxExec(['list-panes', '-t', caller, '-F', '#{pane_id}'], { stdio: 'pipe' }).trim().split('\n').length, 1);
    });
});

test('detached together with new_window: detached wins, no window is added to the caller session', async () => {
    await fromCallerPane(async ({ caller, cwd }) => {
        const s = await createTeamSession('mode-both', [{ name: 'a', cwd }], { detached: true, newWindow: true });
        assert.equal(s.sessionMode, 'detached-session');
        assert.match(s.sessionName, /^my-team-mode-both-/);
        assert.deepEqual(windows(caller), ['0']);
    });
});

test('a team whose panes cannot all be made leaves none of them: no session, no window, no split', async () => {
    await fromCallerPane(async ({ caller, cwd }) => {
        const panes = () => tmuxExec(['list-panes', '-s', '-t', caller, '-F', '#{pane_id}'], { stdio: 'pipe' }).trim().split('\n');
        const callerPanes = panes();
        const workers = [{ name: 'a', cwd }, { name: 'b' }];  // b has no folder: its pane fails after a's was made
        for (const options of [{}, { newWindow: true }, { detached: true }]) {
            await assert.rejects(createTeamSession('mode-fails', workers, options), /'b' missing cwd/);
            assert.deepEqual(panes(), callerPanes, JSON.stringify(options));
            assert.deepEqual(sessions().filter((s) => s.startsWith('my-team-mode-fails-')), []);
        }
    });
});

test('a split-pane team started from a pane a grouped session shows (control-tower\'s ct-<session>) records the caller session, not the grouped one', async () => {
    await fromCallerPane(async ({ caller, cwd }) => {
        tmuxExec(['new-session', '-d', '-t', caller, '-s', `ct-${caller}`], { stdio: 'pipe' });
        assert.equal(tmuxExec(['display-message', '-p', '-t', process.env.TMUX_PANE, '#S'], { stdio: 'pipe' }).trim(), `ct-${caller}`,
            'tmux names the grouped session for the pane: the case this test is about');
        const s = await createTeamSession('mode-grouped', [{ name: 'a', cwd }], {});
        assert.equal(s.sessionMode, 'split-pane');
        assert.equal(s.sessionName.split(':')[0], caller);
    });
});
