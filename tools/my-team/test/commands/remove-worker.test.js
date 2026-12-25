/**
 * Unit tests for `my-team remove-worker` (mid-session worker removal).
 *
 * Same fixture pattern as add-worker.test.js: mkdtemp state_root +
 * MY_TEAM_STATE_ROOT_BASE so loadManifest resolves by team name. tmux-touching
 * functions (killPane / sendToWorker) are injected via the `deps` seam; the
 * manifest write runs for real and is asserted on disk.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'child_process';
import { appendFileSync, existsSync, mkdtempSync, mkdirSync, realpathSync, writeFileSync, readFileSync, rmSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { runRemoveWorker } from '../../src/commands/remove-worker.js';
import { paneInputSinceLand } from '../../src/lib/fresh-wake.js';
import { tryPidLock } from '../../src/lib/pid-lock.js';
import { MAILBOX_SCHEMA_VERSION } from '../../src/lib/tmux-comm.js';

function setupTeam({ teamName = 't1', workers = ['alice', 'bob', 'carol'] } = {}) {
    const base = mkdtempSync(join(tmpdir(), 'my-team-test-'));
    const stateRoot = join(base, teamName);
    mkdirSync(stateRoot, { recursive: true });
    const manifest = {
        team_name: teamName,
        state_root: stateRoot,
        session_name: 'test-session',
        session_mode: 'split-pane',
        leader_pane: '%0',
        workers: workers.map((w, i) => {
            // Accept a bare name (legacy peer team) or {name, role} so a test
            // can build a role-declaring team.
            const { name, role } = typeof w === 'string' ? { name: w, role: undefined } : w;
            const entry = { name, pane_id: `%${i + 1}`, cwd: tmpdir(), agent_type: 'claude', overlay_path: '' };
            if (role !== undefined) entry.role = role;
            return entry;
        }),
    };
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify(manifest), 'utf-8');
    process.env.MY_TEAM_STATE_ROOT_BASE = base;
    return { base, stateRoot, teamName };
}

function cleanup(ctx) {
    delete process.env.MY_TEAM_STATE_ROOT_BASE;
    rmSync(ctx.base, { recursive: true, force: true });
}

/**
 * Write worker `from`'s mailbox with one open question addressed to `to`.
 * This is the on-disk fact remove-worker reads to decide who is actually
 * affected by the removal (tmux-comm.js records to_worker in sent_pending).
 */
function seedPendingQuestion(ctx, from, to) {
    mkdirSync(join(ctx.stateRoot, 'mailbox'), { recursive: true });
    writeFileSync(join(ctx.stateRoot, 'mailbox', `${from}.json`), JSON.stringify({
        schema_version: MAILBOX_SCHEMA_VERSION,
        worker: from,
        inbox: {},
        sent_pending: { 'msg-1': { to_worker: to, body: 'still there?', kind: 'question', sent_at: '2026-01-01T00:00:00Z' } },
    }), 'utf-8');
}

const readManifest = (ctx) => JSON.parse(readFileSync(join(ctx.stateRoot, 'manifest.json'), 'utf-8'));

/** Every worker of the team live in its session, as `tmux list-panes -a` would show it. */
const livePanes = (ctx) => async () => readManifest(ctx).workers.map((w) => ({
    session: 'test-session', paneId: w.pane_id, worker: w.name,
}));

function spyDeps(ctx) {
    const killed = [];
    const notified = [];
    return {
        killed, notified,
        deps: {
            listPanes: livePanes(ctx),
            killPane: async (id) => { killed.push(id); },
            sendToWorker: async (_s, paneId, msg) => { notified.push([paneId, msg]); return { sent: true }; },
        },
    };
}

test('removes the worker from the roster, kills its pane, notifies the rest', async () => {
    const ctx = setupTeam();
    const { killed, notified, deps } = spyDeps(ctx);
    try {
        const res = await runRemoveWorker({ team: 't1', name: 'bob' }, deps);
        assert.equal(res.pane_id, '%2');
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol']);
        assert.deepEqual(killed, ['%2']);
        // Peer team, nobody waiting on bob: the notice falls back to everyone
        // (otherwise the removal would be silent for a team with no orchestrator).
        assert.deepEqual(notified.map(([p]) => p), ['%1', '%3']);
        assert.match(notified[0][1], /'bob' finished its assignment and has LEFT/);
        const typed = (content) => JSON.stringify({ type: 'user', message: { content } });
        assert.equal(paneInputSinceLand([typed('Team is live.'), typed(notified[0][1])].join('\n')), false, 'a fresh wake does not take the notice for the user typing');
    } finally { cleanup(ctx); }
});

test('rejects an unknown worker without touching the manifest or any pane', async () => {
    const ctx = setupTeam();
    const { killed, deps } = spyDeps(ctx);
    try {
        await assert.rejects(
            () => runRemoveWorker({ team: 't1', name: 'nobody' }, deps),
            /not in team/
        );
        assert.equal(readManifest(ctx).workers.length, 3);
        assert.deepEqual(killed, []);
    } finally { cleanup(ctx); }
});

test('never kills the leader pane', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    // Force the worker's pane_id to equal leader_pane (split-pane host edge case).
    const m = readManifest(ctx);
    m.workers[0].pane_id = m.leader_pane;
    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    const { killed, deps } = spyDeps(ctx);
    try {
        await runRemoveWorker({ team: 't1', name: 'alice' }, deps);
        assert.deepEqual(killed, []);
        assert.equal(readManifest(ctx).workers.length, 0);
    } finally { cleanup(ctx); }
});

test('a failing departure notice does not undo the removal', async () => {
    const ctx = setupTeam();
    const { killed } = spyDeps(ctx);
    try {
        await runRemoveWorker({ team: 't1', name: 'bob' }, {
            listPanes: livePanes(ctx),
            killPane: async (id) => { killed.push(id); },
            sendToWorker: async () => { throw new Error('pane busy'); },
        });
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol']);
        assert.deepEqual(killed, ['%2']);
    } finally { cleanup(ctx); }
});

test('only the waiting worker and the orchestrator are told about a removal', async () => {
    // alice orchestrates; carol has an open question to bob; dave is unrelated.
    const ctx = setupTeam({
        workers: [
            { name: 'alice', role: 'orchestrator' },
            { name: 'bob', role: 'worker' },
            { name: 'carol', role: 'worker' },
            { name: 'dave', role: 'worker' },
        ],
    });
    seedPendingQuestion(ctx, 'carol', 'bob');
    const { notified, deps } = spyDeps(ctx);
    try {
        await runRemoveWorker({ team: 't1', name: 'bob' }, deps);
        const panes = notified.map(([p]) => p).sort();
        // %1 = alice (orchestrator, keeps the work map), %3 = carol (waiting).
        // %4 = dave learns from the roster on his next mailbox-list instead.
        assert.deepEqual(panes, ['%1', '%3']);
        assert.match(notified[0][1], /finished its assignment/);
    } finally { cleanup(ctx); }
});

test('waiting workers are read from the removed team, not the caller\'s MY_TEAM_STATE_ROOT', async () => {
    // A worker pane carries MY_TEAM_STATE_ROOT for its own team. remove-worker must still read the
    // mailboxes of the team it removes from.
    const ctx = setupTeam({
        workers: [{ name: 'alice', role: 'orchestrator' }, { name: 'bob', role: 'worker' }, { name: 'carol', role: 'worker' }],
    });
    seedPendingQuestion(ctx, 'carol', 'bob');
    const other = mkdtempSync(join(tmpdir(), 'my-team-other-'));
    const saved = process.env.MY_TEAM_STATE_ROOT;
    process.env.MY_TEAM_STATE_ROOT = other;
    const { notified, deps } = spyDeps(ctx);
    try {
        await runRemoveWorker({ team: 't1', name: 'bob' }, deps);
        assert.deepEqual(notified.map(([p]) => p).sort(), ['%1', '%3']);
    } finally {
        if (saved === undefined) delete process.env.MY_TEAM_STATE_ROOT; else process.env.MY_TEAM_STATE_ROOT = saved;
        rmSync(other, { recursive: true, force: true });
        cleanup(ctx);
    }
});

test('an unreadable mailbox does not block the removal or the other notices', async () => {
    const ctx = setupTeam({
        workers: [{ name: 'alice', role: 'orchestrator' }, { name: 'bob', role: 'worker' }, { name: 'carol', role: 'worker' }],
    });
    mkdirSync(join(ctx.stateRoot, 'mailbox'), { recursive: true });
    writeFileSync(join(ctx.stateRoot, 'mailbox', 'carol.json'), '{ not json', 'utf-8');
    const { notified, deps } = spyDeps(ctx);
    try {
        await runRemoveWorker({ team: 't1', name: 'bob' }, deps);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol']);
        // carol's mailbox is unreadable so she cannot be classified as waiting;
        // the orchestrator is still notified.
        assert.deepEqual(notified.map(([p]) => p), ['%1']);
    } finally { cleanup(ctx); }
});

test('a stopped team: the roster is fixed, but no pane is killed and nobody is typed to (M1)', async () => {
    // after shutdown and a tmux restart, the manifest's pane ids belong to another team's live panes
    const ctx = setupTeam();
    const { killed, notified, deps } = spyDeps(ctx);
    deps.listPanes = async () => [1, 2, 3].map((i) => ({ session: 'my-team-other-zz', paneId: `%${i}`, worker: `x${i}` }));
    try {
        await runRemoveWorker({ team: 't1', name: 'bob' }, deps);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol']);
        assert.deepEqual(killed, []);
        assert.deepEqual(notified, []);
    } finally { cleanup(ctx); }
});

test('a worker whose pane is gone is not killed; only live workers hear about the removal', async () => {
    const ctx = setupTeam();
    const { killed, notified, deps } = spyDeps(ctx);
    deps.listPanes = async () => [{ session: 'test-session', paneId: '%1', worker: 'alice' }];
    try {
        await runRemoveWorker({ team: 't1', name: 'bob' }, deps);
        assert.deepEqual(killed, []);
        assert.deepEqual(notified.map(([pane]) => pane), ['%1']);
    } finally { cleanup(ctx); }
});

test('two workers removed at once are both off the roster', async () => {
    const ctx = setupTeam();
    let waiting = 2;
    let go;
    const both = new Promise((resolve) => { go = resolve; });
    const { killed, deps } = spyDeps(ctx);
    const panes = await livePanes(ctx)();
    deps.listPanes = async () => { waiting -= 1; if (waiting === 0) go(); await both; return panes; };
    try {
        await Promise.all(['alice', 'bob'].map((name) => runRemoveWorker({ team: 't1', name }, deps)));
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['carol']);
        assert.deepEqual(killed.sort(), ['%1', '%2']);
    } finally { cleanup(ctx); }
});

test('a my-team in another process that is changing the roster is waited for, and its change stays', async () => {
    const ctx = setupTeam();
    const lock = tryPidLock(join(ctx.stateRoot, 'manifest.json.lock'));
    const src = (path) => JSON.stringify(new URL(`../../src/${path}`, import.meta.url).href);
    const child = spawn(process.execPath, ['--input-type=module', '-e', `
        import { runRemoveWorker } from ${src('commands/remove-worker.js')};
        await runRemoveWorker({ team: 't1', name: 'bob' }, { listPanes: async () => { console.log('ASKED'); return []; } });
    `], { stdio: ['ignore', 'pipe', 'inherit'] });
    const exited = new Promise((resolve) => { child.on('exit', resolve); });
    let out = '';
    try {
        await new Promise((resolve) => { child.stdout.on('data', (d) => { out += d; if (out.includes('ASKED')) resolve(); }); });
        await new Promise((resolve) => { setTimeout(resolve, 200); });
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'bob', 'carol'], 'not saved while the lock is held');
        const m = readManifest(ctx);
        m.workers.push({ ...m.workers[0], name: 'dave', pane_id: '%4' });
        writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
        lock.release();
        assert.equal(await exited, 0);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol', 'dave']);
        assert.equal(existsSync(join(ctx.stateRoot, 'manifest.json.lock')), false);
    } finally {
        lock.release();
        child.kill();
        cleanup(ctx);
    }
});

test('a tmux that does not answer stops the removal before the roster changes, and says so', async () => {
    const ctx = setupTeam();
    const { killed, deps } = spyDeps(ctx);
    deps.listPanes = async () => { throw new Error('Command failed: tmux list-panes'); };
    try {
        await assert.rejects(() => runRemoveWorker({ team: 't1', name: 'bob' }, deps), /'bob' was not removed.*tmux list-panes.*run remove-worker again/is);
        assert.equal(readManifest(ctx).workers.length, 3);
        assert.deepEqual(killed, []);
    } finally { cleanup(ctx); }
});

test('a pane tmux does not close is a failure that says how to close it; a pane already gone is not', async () => {
    const ctx = setupTeam();
    const { notified, deps } = spyDeps(ctx);
    try {
        deps.killPane = async () => { throw Object.assign(new Error('Command failed'), { stderr: 'server refused' }); };
        await assert.rejects(() => runRemoveWorker({ team: 't1', name: 'bob' }, deps), /off the roster.*%2 is still open.*server refused.*tmux kill-pane -t %2/is);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol']);
        assert.equal(notified.length, 2, 'the others are told: it is off the roster');

        deps.killPane = async () => { throw Object.assign(new Error('Command failed'), { stderr: "can't find pane: %1" }); };
        await runRemoveWorker({ team: 't1', name: 'alice' }, deps);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['carol']);
    } finally { cleanup(ctx); }
});

// ── --remove-worktree: a real git repo in tmp, tmux still stubbed ──

const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, '-c', 'user.email=t@t', '-c', 'user.name=t', ...args], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();

/** A team whose worker bob works in the worktree `<repo>/.worktrees/bob`, on the branch feat with one commit main does not have. */
function setupWorktree(t) {
    const ctx = setupTeam();
    const repo = realpathSync(mkdtempSync(join(tmpdir(), 'my-team-repo-')));
    const tree = join(repo, '.worktrees', 'bob');
    git(repo, 'init', '-q', '-b', 'main');
    git(repo, 'commit', '-q', '--allow-empty', '-m', 'init');
    git(repo, 'worktree', 'add', '-q', '-b', 'feat', tree);
    writeFileSync(join(tree, 'work.txt'), 'done\n');
    git(tree, 'add', 'work.txt');
    git(tree, 'commit', '-q', '-m', 'work');
    const place = (name, cwd) => {
        const m = readManifest(ctx);
        m.workers.find((w) => w.name === name).cwd = cwd;
        writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    };
    place('bob', tree);
    t.after(() => { cleanup(ctx); rmSync(repo, { recursive: true, force: true }); });
    const lines = [];
    const remove = async (opts = { removeWorktree: true }, over = {}) => {
        const log = console.log;
        console.log = (line) => { lines.push(line); };
        try {
            return await runRemoveWorker({ team: 't1', name: 'bob', ...opts }, { ...spyDeps(ctx).deps, ...over });
        } finally { console.log = log; }
    };
    return { ctx, repo, tree, place, remove, said: () => lines.join('\n') };
}

/** bob is off the roster, its folder is where it was, and the output gives the reason and the command that deletes it once that is settled. */
function assertKept({ ctx, repo, tree, said }, reason) {
    assert.equal(readManifest(ctx).workers.some((w) => w.name === 'bob'), false);
    assert.equal(existsSync(tree), true);
    assert.match(said(), reason);
    assert.ok(said().includes(`Once that is settled, delete it with: git -C '${repo}' worktree remove '${tree}'`), said());
}

test('--remove-worktree deletes the folder of a merged branch with nothing unsaved; the branch stays', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'merge', '-q', '--no-ff', '-m', 'merge', 'feat');
    await w.remove();
    assert.equal(existsSync(w.tree), false);
    assert.doesNotMatch(git(w.repo, 'worktree', 'list'), /bob/);
    assert.equal(git(w.repo, 'branch', '--list', 'feat'), 'feat');
    assert.match(w.said(), /Removed its worktree/);
});

test('a branch merged on the remote only counts as merged', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'update-ref', 'refs/remotes/origin/trunk', 'feat');
    git(w.repo, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/trunk');
    await w.remove();
    assert.equal(existsSync(w.tree), false);
});

test('without --remove-worktree the folder stays, merged or not', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'merge', '-q', 'feat');
    await w.remove({});
    assert.equal(existsSync(w.tree), true);
    assert.doesNotMatch(w.said(), /worktree/);
});

test('--remove-worktree keeps the folder of a branch that is not merged', async (t) => {
    const w = setupWorktree(t);
    await w.remove();
    assertKept(w, /'feat' is not merged/);
});

test('a branch named main/… or master/… is not the default branch: unmerged, its folder stays', async (t) => {
    for (const name of ['main/x', 'master/x']) {
        const w = setupWorktree(t);
        git(w.repo, 'branch', '-m', 'main', 'develop');
        git(w.repo, 'branch', '-m', 'feat', name);
        await w.remove();
        assertKept(w, new RegExp(`'${name}' is not merged`));
    }
});

test('--remove-worktree keeps a folder with unsaved work: a changed file, or one git does not know yet', async (t) => {
    const changed = setupWorktree(t);
    git(changed.repo, 'merge', '-q', 'feat');
    appendFileSync(join(changed.tree, 'work.txt'), 'more\n');
    await changed.remove();
    assertKept(changed, /uncommitted/);
    const fresh = setupWorktree(t);
    git(fresh.repo, 'merge', '-q', 'feat');
    writeFileSync(join(fresh.tree, 'notes.md'), 'mine');
    await fresh.remove();
    assertKept(fresh, /uncommitted/);
});

test('--remove-worktree keeps a folder with a new file for a user whose git status does not show new files', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'merge', '-q', 'feat');
    git(w.repo, 'config', 'status.showUntrackedFiles', 'no');
    writeFileSync(join(w.tree, 'notes.md'), 'mine');
    await w.remove();
    assertKept(w, /uncommitted/);
});

test('--remove-worktree keeps a worktree that is on no branch: its commits may be nowhere else', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'merge', '-q', 'feat');
    git(w.tree, 'checkout', '-q', '--detach');
    await w.remove();
    assertKept(w, /not on a branch/);
});

test('--remove-worktree keeps a folder another worker of the team works in, or in a folder below it', async (t) => {
    for (const below of ['', 'sub']) {
        const w = setupWorktree(t);
        git(w.repo, 'merge', '-q', 'feat');
        w.place('carol', join(w.tree, below));
        await w.remove();
        assertKept(w, /'carol' works in it/);
    }
});

test('--remove-worktree keeps a folder that holds another worktree: git status does not show the unsaved work in it', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'merge', '-q', 'feat');
    appendFileSync(join(w.repo, '.git', 'info', 'exclude'), '.worktrees/\n');
    const inner = join(w.tree, '.worktrees', 'kid');
    git(w.tree, 'worktree', 'add', '-q', '-b', 'kid', inner);
    writeFileSync(join(inner, 'notes.md'), 'mine');
    await w.remove();
    assert.equal(existsSync(join(inner, 'notes.md')), true);
    assertKept(w, /another worktree is inside it: .*kid/);
});

test('--remove-worktree keeps the folder when the pane was not closed', async (t) => {
    const w = setupWorktree(t);
    git(w.repo, 'merge', '-q', 'feat');
    await assert.rejects(() => w.remove(undefined, { killPane: async () => { throw new Error('refused'); } }), /still open/);
    assertKept(w, /pane is still open/);
});

test('--remove-worktree never deletes a main checkout or a folder that is no git repo', async (t) => {
    const w = setupWorktree(t);
    w.place('bob', w.repo);
    await w.remove();
    assert.equal(existsSync(join(w.repo, '.git')), true);
    assert.match(w.said(), /Folder kept: .*not a worktree/);
    const plain = setupWorktree(t);
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'my-team-plain-')));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    plain.place('bob', dir);
    await plain.remove();
    assert.equal(existsSync(dir), true);
    assert.match(plain.said(), /Folder kept: .*not a worktree/);
});
