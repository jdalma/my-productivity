/**
 * The real kill functions shutdown calls end the team's tmux side right away (T62a, R63 R1): the grace wait
 * removed in 56da3ce sat both in shutdown.js and in these functions, and runShutdown's own test stubs them.
 * On a tmux server of this file's own, under the run's (run-isolated.sh names it; tmux-utils adds -L).
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { runShutdown } from '../../src/commands/shutdown.js';
import { killTeamSession, killWorkerPanes } from '../../src/lib/tmux-session.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';

// in some full runs the run's shared server went away during the grouped-session test below; other files cannot reach this one
if (process.env.MY_TEAM_TEST_TMUX) {
    const own = `${process.env.MY_TEAM_TEST_TMUX}-kill`;
    process.env.MY_TEAM_TEST_TMUX = own;
    // open to the end: a server whose last session closes exits, and a session made at that moment fails
    tmuxExec(['new-session', '-d', '-s', 'keep', 'exec cat'], { stdio: 'pipe' });
    test.after(() => {
        try { tmuxExec(['kill-server'], { stdio: 'pipe' }); } catch { /* none left */ }
        rmSync(`/tmp/tmux-${process.getuid()}/${own}`, { force: true });
    });
}

/**
 * The old wait was 10 s by default (MY_TEAM_GRACE_MS). 9 s still catches it, a wait plus any tmux call
 * passing 10 s, and leaves a single tmux call room for the seconds a loaded full suite can make it take.
 */
const LIMIT_MS = 9000;

const alive = (target) => {
    try { tmuxExec(['has-session', '-t', target], { stdio: 'pipe' }); return true; } catch { return false; }
};

test('killTeamSession ends a detached team session at once', async () => {
    const name = `my-team-kill-test-${process.pid}`;
    tmuxExec(['new-session', '-d', '-s', name, 'sleep 60'], { stdio: 'pipe' });
    assert.equal(alive(name), true);
    const t0 = Date.now();
    await killTeamSession(`${name}:0`, ['%999'], '%998', { sessionMode: 'detached-session' });
    const took = Date.now() - t0;
    assert.equal(alive(name), false, 'the session is gone');
    assert.ok(took < LIMIT_MS, `killTeamSession took ${took}ms: a wait is back`);
});

test('killWorkerPanes ends the worker panes at once and leaves the leader pane', async () => {
    const name = `my-team-kill-panes-${process.pid}`;
    tmuxExec(['new-session', '-d', '-s', name, 'sleep 60'], { stdio: 'pipe' });
    const leader = tmuxExec(['display-message', '-p', '-t', name, '#{pane_id}'], { stdio: 'pipe' }).trim();
    const worker = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', name, 'sleep 60'], { stdio: 'pipe' }).trim();
    try {
        const t0 = Date.now();
        await killWorkerPanes({ paneIds: [leader, worker], leaderPaneId: leader });
        const took = Date.now() - t0;
        const panes = tmuxExec(['list-panes', '-t', name, '-F', '#{pane_id}'], { stdio: 'pipe' }).trim().split('\n');
        assert.deepEqual(panes, [leader]);
        assert.ok(took < LIMIT_MS, `killWorkerPanes took ${took}ms: a wait is back`);
    } finally {
        try { tmuxExec(['kill-session', '-t', name], { stdio: 'pipe' }); } catch { /* gone */ }
    }
});

test('killTeamSession leaves the session it runs in even when a grouped session (control-tower\'s ct-<session>) shares the pane', async (t) => {
    const name = `my-team-kill-self-${process.pid}`;
    tmuxExec(['new-session', '-d', '-s', name, 'sleep 60'], { stdio: 'pipe' });
    tmuxExec(['new-session', '-d', '-t', name, '-s', `ct-${name}`], { stdio: 'pipe' });
    const pane = tmuxExec(['display-message', '-p', '-t', name, '#{pane_id}'], { stdio: 'pipe' }).trim();
    const saved = { TMUX: process.env.TMUX, TMUX_PANE: process.env.TMUX_PANE };
    // as a shutdown run from the team's own pane: tmux finds the current session through TMUX_PANE
    process.env.TMUX = 'set';
    process.env.TMUX_PANE = pane;
    t.after(() => {
        for (const [k, v] of Object.entries(saved)) if (v === undefined) delete process.env[k]; else process.env[k] = v;
        for (const s of [name, `ct-${name}`]) { try { tmuxExec(['kill-session', '-t', s], { stdio: 'pipe' }); } catch { /* gone */ } }
    });
    await killTeamSession(`${name}:0`, [pane], '%998', { sessionMode: 'detached-session' });
    assert.equal(alive(name), true, 'the session the shutdown runs in is left alive');
});

test('shutdown run in the team\'s own session fails and names the command to run elsewhere; run elsewhere it closes the team', async (t) => {
    const name = `my-team-kill-own-${process.pid}`;
    tmuxExec(['new-session', '-d', '-s', name, 'sleep 60'], { stdio: 'pipe' });
    const pane = tmuxExec(['display-message', '-p', '-t', name, '#{pane_id}'], { stdio: 'pipe' }).trim();
    tmuxExec(['set-option', '-p', '-t', pane, '@worker_name', 'pm'], { stdio: 'pipe' });
    const root = mkdtempSync(join(tmpdir(), 'my-team-kill-own-'));
    writeFileSync(join(root, 'manifest.json'), JSON.stringify({
        team_name: 'own', state_root: root, session_name: `${name}:0`, session_mode: 'detached-session', leader_pane: '%999',
        workers: [{ name: 'pm', pane_id: pane }],
    }));
    const saved = Object.fromEntries(['TMUX', 'TMUX_PANE', 'MY_TEAM_STATE_ROOT'].map((k) => [k, process.env[k]]));
    t.after(() => {
        for (const [k, v] of Object.entries(saved)) if (v === undefined) delete process.env[k]; else process.env[k] = v;
        try { tmuxExec(['kill-session', '-t', name], { stdio: 'pipe' }); } catch { /* gone */ }
        rmSync(root, { recursive: true, force: true });
    });
    process.env.TMUX = 'set';
    process.env.TMUX_PANE = pane;
    await assert.rejects(() => runShutdown({ team: 'own', stateRoot: root }), new RegExp(`was not shut down.*another terminal.*my-team shutdown --team own.*tmux kill-session -t ${name}`, 's'));
    assert.equal(alive(name), true);
    delete process.env.TMUX;
    delete process.env.TMUX_PANE;
    await runShutdown({ team: 'own', stateRoot: root });
    assert.equal(alive(name), false);
});

test('shutdown closes the workers of a team another session shows (control-tower\'s ct-<session>), not just the team\'s session', async (t) => {
    const name = `my-team-kill-shown-${process.pid}`;
    tmuxExec(['new-session', '-d', '-s', name, 'sleep 60'], { stdio: 'pipe' });
    tmuxExec(['new-session', '-d', '-t', name, '-s', `ct-${name}`], { stdio: 'pipe' });
    tmuxExec(['new-session', '-d', '-s', `${name}-other`, 'sleep 60'], { stdio: 'pipe' });
    const pane = tmuxExec(['display-message', '-p', '-t', name, '#{pane_id}'], { stdio: 'pipe' }).trim();
    const root = mkdtempSync(join(tmpdir(), 'my-team-kill-shown-'));
    writeFileSync(join(root, 'manifest.json'), JSON.stringify({
        team_name: 'shown', state_root: root, session_name: `${name}:0`, session_mode: 'detached-session', leader_pane: '%999',
        workers: [{ name: 'pm', pane_id: pane }],
    }));
    const saved = Object.fromEntries(['TMUX', 'TMUX_PANE', 'MY_TEAM_STATE_ROOT'].map((k) => [k, process.env[k]]));
    delete process.env.TMUX;
    delete process.env.TMUX_PANE;
    t.after(() => {
        for (const [k, v] of Object.entries(saved)) if (v === undefined) delete process.env[k]; else process.env[k] = v;
        for (const s of [name, `ct-${name}`, `${name}-other`]) { try { tmuxExec(['kill-session', '-t', `=${s}`], { stdio: 'pipe' }); } catch { /* gone */ } }
        rmSync(root, { recursive: true, force: true });
    });
    await runShutdown({ team: 'shown', stateRoot: root });
    assert.deepEqual([name, `ct-${name}`, `${name}-other`].map((s) => alive(`=${s}`)), [false, false, true], 'and a session of another name stays');
});
