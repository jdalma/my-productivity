/**
 * How my-team starts tmux: straight from node, never through a shell, which can take seconds to start on a busy
 * Mac; and what it says when tmux is missing or slow.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { fileURLToPath } from 'url';

const src = (path) => JSON.stringify(fileURLToPath(new URL(`../../src/${path}`, import.meta.url)));

function run(t, tmuxScript, script) {
    const bin = mkdtempSync(join(tmpdir(), 'mt-direct-'));
    t.after(() => rmSync(bin, { recursive: true, force: true }));
    if (tmuxScript !== null) {
        writeFileSync(join(bin, 'tmux'), tmuxScript);
        chmodSync(join(bin, 'tmux'), 0o755);
    }
    const r = spawnSync(process.execPath, ['--input-type=module', '-e', script], { env: { ...process.env, PATH: bin }, encoding: 'utf-8', timeout: 60_000 });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    return JSON.parse(r.stdout);
}

test('a tmux format in the arguments starts no shell: list-panes, a pane\'s state, a new team\'s panes', (t) => {
    const echo = '#!/bin/sh\nfor a in "$@"; do printf "[%s]" "$a"; done\n';
    const out = run(t, echo, `
        import cp from 'node:child_process';
        const files = [];
        const start = cp.ChildProcess.prototype.spawn;
        cp.ChildProcess.prototype.spawn = function (options) { files.push(options.file); return start.call(this, options); };
        const { listPanes } = await import(${src('lib/team-liveness.js')});
        const { addWorkerPane, isWorkerAlive } = await import(${src('lib/tmux-session.js')});
        const panes = await listPanes();
        await isWorkerAlive('%1');
        await addWorkerPane('s:0', '%1', { name: "it's", cwd: '/a b' });
        console.log(JSON.stringify({ files, panes }));
    `);
    assert.ok(out.files.length >= 3, 'tmux ran');
    assert.deepEqual(out.files.filter((f) => !f.endsWith('/tmux')), []);
    assert.match(out.panes[0].paneId, /\[-F\]\[#\{pane_id\}$/, 'the format reached tmux as one argument');
});

const caught = (call) => `try { await (${call}); console.log(JSON.stringify('no error')); } catch (e) { console.log(JSON.stringify(e.message)); }`;
const newTeam = `(await import(${src('lib/tmux-session.js')})).createTeamSession('demo', [{ name: 'a', cwd: '/' }], { detached: true })`;

test('"install tmux" is said when there is no tmux file, and only then', (t) => {
    assert.match(run(t, null, caught(newTeam)), /^tmux is not available\. Install it:/);
    const broken = run(t, '#!/bin/sh\necho "lost server" >&2\nexit 1\n', caught(newTeam));
    assert.match(broken, /lost server/);
    assert.doesNotMatch(broken, /Install it/);
});

test('board-status does not wait for a tmux that hangs: the panes are unknown, not gone', (t) => {
    const manifest = { session_name: 's:0', workers: [{ name: 'core', pane_id: '%1' }] };
    const out = run(t, '#!/bin/sh\nexec /bin/sleep 30\n', `
        const { paneStates } = await import(${src('board/compose.js')});
        const from = Date.now();
        const panes = await paneStates(${JSON.stringify(manifest)});
        console.log(JSON.stringify({ panes, ms: Date.now() - from }));
    `);
    assert.deepEqual(out.panes, { core: 'unknown' });
    assert.ok(out.ms < 3000, `${out.ms} ms: control-tower gives the whole command 3 seconds`);
});
