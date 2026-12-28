/**
 * Unit tests for `my-team add-worker` (mid-session worker add).
 *
 * Mirrors the send-message.test.js fixture pattern (mkdtemp state_root +
 * MY_TEAM_STATE_ROOT_BASE so loadManifest finds the manifest by team name),
 * but with a 5-field manifest worker shape {name, pane_id, cwd, agent_type,
 * overlay_path} — the shape start.js actually writes and add-worker appends to.
 *
 * No real tmux session exists in tests, so the tmux-touching functions
 * (listPanes / addWorkerPane / spawnWorkerInPane / waitForPaneReady /
 * sendToWorker / killPane) are injected via runAddWorker's `deps` seam. The
 * disk side (ensureWorkerStateDir / generateWorkerOverlay / writeFile /
 * atomicWriteJson / loadManifest) runs for real against the mkdtemp dir and is
 * asserted on disk.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync } from 'fs';
import { tmpdir, homedir } from 'os';
import { join } from 'path';
import { execFileSync } from 'child_process';

import { runAddWorker } from '../../src/commands/add-worker.js';
import { ASKS_TRUST } from '../../src/lib/tmux-session.js';
import { stripSessionArgs } from '../../src/lib/worker-launch.js';

/** A real, existing dir to use as a valid --cwd (the worker's cwd must exist). */
const VALID_CWD = tmpdir();

/**
 * add-worker refuses a --cwd an existing worker already uses, so fixture
 * workers must NOT sit on VALID_CWD (the dir the new worker asks for).
 * stateRoot is real, unique per fixture, and irrelevant to the assertions.
 */
function fixtureWorkerCwd(stateRoot) {
    return stateRoot;
}

function setupTeam({ teamName = 't1', workers = ['alice', 'bob'] } = {}) {
    const base = mkdtempSync(join(tmpdir(), 'my-team-test-'));
    const stateRoot = join(base, teamName);
    mkdirSync(stateRoot, { recursive: true });
    mkdirSync(join(stateRoot, 'mailbox'), { recursive: true });

    const manifest = {
        team_name: teamName,
        state_root: stateRoot,
        session_name: 'test-session',
        session_mode: 'split-pane',
        leader_pane: '%0',
        workers: workers.map((w, i) => {
            // Accept either a bare name (legacy peer team) or {name, role}
            // so a test can build a role-declaring team.
            const { name, role } = typeof w === 'string' ? { name: w, role: undefined } : w;
            const entry = {
                name,
                pane_id: `%${i + 1}`,
                cwd: fixtureWorkerCwd(stateRoot),
                agent_type: 'claude',
                overlay_path: '',
            };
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
    delete process.env.MY_TEAM_STATE_ROOT;
    rmSync(ctx.base, { recursive: true, force: true });
}

function readManifest(ctx) {
    return JSON.parse(readFileSync(join(ctx.stateRoot, 'manifest.json'), 'utf-8'));
}

const pane = (paneId, worker, session = 'test-session') => ({ session, paneId, worker });

/** The panes tmux would list: every worker of the manifest live, and the new worker's pane. */
const livePanes = async () => {
    const path = join(process.env.MY_TEAM_STATE_ROOT_BASE ?? '', 't1', 'manifest.json');
    const { workers } = existsSync(path) ? JSON.parse(readFileSync(path, 'utf-8')) : { workers: [] };
    return [...workers.map((w) => pane(w.pane_id, w.name)), pane('%9', 'carol'), pane('%9', 'cody')];
};

/** Default tmux stubs: everything succeeds, new pane id is %9. */
function okDeps(overrides = {}) {
    return {
        listPanes: livePanes,
        addWorkerPane: async () => ({ paneId: '%9' }),
        spawnWorkerInPane: async () => {},
        waitForPaneReady: async () => true,
        sendToWorker: async () => ({ sent: true }),
        killPane: async () => {},
        ...overrides,
    };
}

/** What add-worker adds to a claude worker's launch arguments: the settings file with its hooks (T59, protocol reload). */
const settingsArgs = (ctx, name = 'carol') => ['--settings', join(ctx.stateRoot, 'workers', name, 'guard-settings.json')];

const validOpts = (over = {}) => ({
    team: 't1', name: 'carol', cwd: VALID_CWD, agentType: 'claude', ...over,
});

// ── Step 1: required-flag gates (no manifest needed for the first ones) ──

test('rejects missing --team', async () => {
    await assert.rejects(
        () => runAddWorker({}, okDeps()),
        /team/i
    );
});

test('rejects missing --name', async () => {
    const ctx = setupTeam();
    try {
        await assert.rejects(() => runAddWorker({ team: 't1' }, okDeps()), /name/i);
    } finally { cleanup(ctx); }
});

test('rejects missing --cwd', async () => {
    const ctx = setupTeam();
    try {
        await assert.rejects(() => runAddWorker({ team: 't1', name: 'carol' }, okDeps()), /cwd/i);
    } finally { cleanup(ctx); }
});

test('rejects missing --agent-type', async () => {
    const ctx = setupTeam();
    try {
        await assert.rejects(
            () => runAddWorker({ team: 't1', name: 'carol', cwd: VALID_CWD }, okDeps()),
            /agent/i
        );
    } finally { cleanup(ctx); }
});

// ── Step 1: manifest / membership / cap gates ──

test('rejects when team manifest is missing (team not running)', async () => {
    // No setupTeam → no manifest on disk. Point base at an empty temp dir.
    const base = mkdtempSync(join(tmpdir(), 'my-team-test-'));
    process.env.MY_TEAM_STATE_ROOT_BASE = base;
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps()), /running|not found|manifest/i);
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        rmSync(base, { recursive: true, force: true });
    }
});

test('rejects duplicate worker name (raw)', async () => {
    const ctx = setupTeam({ workers: ['alice', 'bob'] });
    try {
        await assert.rejects(() => runAddWorker(validOpts({ name: 'alice' }), okDeps()), /duplicate|alice/i);
    } finally { cleanup(ctx); }
});

test('T173 (R159 S1): rejects the name user, which board-answer keeps for the user', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await assert.rejects(() => runAddWorker(validOpts({ name: 'user' }), okDeps()), /user/);
    } finally { cleanup(ctx); }
});

test('rejects sanitized name collision (50-char truncation)', async () => {
    // Two names that differ only past the 50-char sanitize cap collide.
    const prefix = 'a'.repeat(50);
    const existing = prefix + 'XXXX';
    const incoming = prefix + 'YYYY';
    const ctx = setupTeam({ workers: [existing] });
    try {
        await assert.rejects(
            () => runAddWorker(validOpts({ name: incoming }), okDeps()),
            /collision|saniti/i
        );
    } finally { cleanup(ctx); }
});

// ── --team accepts a tmux session name, not just the team name ──

test('resolves --team given a tmux session name (with :window suffix)', async () => {
    // The fixture session_name is 'test-session'; pass it (with a :0 suffix, as
    // a manifest stores it) as --team and confirm it resolves to team t1: the
    // worker is appended and the greeting embeds the t1 overlay path.
    const ctx = setupTeam({ workers: ['alice'] });
    const notices = [];
    try {
        const deps = okDeps({
            sendToWorker: async (_s, paneId, msg) => { notices.push({ paneId, msg }); return { sent: true }; },
        });
        await runAddWorker(validOpts({ team: 'test-session:0' }), deps);
        const m = readManifest(ctx);
        assert.ok(m.workers.some((w) => w.name === 'carol'), 'worker appended via session-name resolve');
        // Canonical team name (t1) — not the session name — drives the overlay path.
        const expectedOverlay = join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md');
        assert.ok(notices[0]?.msg.includes(expectedOverlay), 'greeting uses canonical-team overlay path');
    } finally { cleanup(ctx); }
});

test('errors clearly when --team matches no team dir and no session name', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await assert.rejects(
            () => runAddWorker(validOpts({ team: 'my-team-nope-deadbeef' }), okDeps()),
            /No team matched|running/i
        );
    } finally { cleanup(ctx); }
});

test('rejects when cap (10 workers) would be exceeded', async () => {
    const ten = Array.from({ length: 10 }, (_, i) => `w${i}`);
    const ctx = setupTeam({ workers: ten });
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps()), /10|cap|exceed/i);
    } finally { cleanup(ctx); }
});

test('rejects non-existent --cwd (via validateWorker)', async () => {
    const ctx = setupTeam();
    try {
        await assert.rejects(
            () => runAddWorker(validOpts({ cwd: '/no/such/path/at/all' }), okDeps()),
            /exist|director/i
        );
    } finally { cleanup(ctx); }
});

// ── Success + disk assertions ──

test('success: appends 5-field entry to manifest on disk', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        const res = await runAddWorker(validOpts(), okDeps());
        const m = readManifest(ctx);
        const carol = m.workers.find((w) => w.name === 'carol');
        assert.ok(carol, 'carol appended to manifest');
        assert.equal(carol.pane_id, '%9');
        assert.equal(carol.cwd, VALID_CWD);
        assert.equal(carol.agent_type, 'claude');
        assert.equal(typeof carol.overlay_path, 'string');
        assert.ok(carol.overlay_path.length > 0, 'overlay_path is set');
        // existing worker untouched
        assert.ok(m.workers.find((w) => w.name === 'alice'), 'alice still present');
        // return value
        assert.equal(res.name, 'carol');
        assert.equal(res.pane_id, '%9');
    } finally { cleanup(ctx); }
});

test('--long-lived puts long_lived: true on the new worker in the manifest', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await runAddWorker(validOpts({ longLived: true }), okDeps());
        assert.equal(readManifest(ctx).workers.find((w) => w.name === 'carol').long_lived, true);
    } finally {
        cleanup(ctx);
    }
});

test('without --long-lived the new worker is long_lived: false', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await runAddWorker(validOpts(), okDeps());
        assert.equal(readManifest(ctx).workers.find((w) => w.name === 'carol').long_lived, false);
    } finally {
        cleanup(ctx);
    }
});

test('success: writes new worker AGENTS.md containing the new roster', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await runAddWorker(validOpts(), okDeps());
        const overlay = join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md');
        assert.ok(existsSync(overlay), 'carol AGENTS.md written');
        const body = readFileSync(overlay, 'utf-8');
        assert.match(body, /carol/, 'roster lists self');
        assert.match(body, /alice/, 'roster lists existing peer');
    } finally { cleanup(ctx); }
});

test('(T68 c) a new worker of a team with knowledge gets the Team Knowledge section from the manifest', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        const m = readManifest(ctx);
        m.knowledge = [{ path: '/docs/example.com/guide.md', about: 'lookup steps; read before a cloud CLI' }];
        writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
        await runAddWorker(validOpts(), okDeps());
        const body = readFileSync(join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md'), 'utf-8');
        assert.match(body, /## Team Knowledge/);
        assert.ok(body.includes('/docs/example.com/guide.md') && body.includes('lookup steps; read before a cloud CLI'));
        assert.deepEqual(readManifest(ctx).knowledge, m.knowledge, 'the manifest keeps its knowledge');
    } finally { cleanup(ctx); }
});

test('a board team\'s new worker gets the board section; a team without a board does not (T63g)', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        const m = readManifest(ctx);
        m.board = { store: 'sqlite' };
        writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
        await runAddWorker(validOpts(), okDeps());
        assert.match(readFileSync(join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md'), 'utf-8'), /## Team Board/);
        assert.deepEqual(readManifest(ctx).board, { store: 'sqlite' }, 'the manifest keeps its board');
    } finally { cleanup(ctx); }
    const plain = setupTeam({ workers: ['alice'] });
    try {
        await runAddWorker(validOpts(), okDeps());
        assert.doesNotMatch(readFileSync(join(plain.stateRoot, 'workers', 'carol', 'AGENTS.md'), 'utf-8'), /Team Board|board-/);
    } finally { cleanup(plain); }
});

test('does NOT rewrite existing workers\' AGENTS.md (decision §0 #1)', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        // pre-seed alice's overlay with a marker
        const aliceDir = join(ctx.stateRoot, 'workers', 'alice');
        mkdirSync(aliceDir, { recursive: true });
        const aliceOverlay = join(aliceDir, 'AGENTS.md');
        writeFileSync(aliceOverlay, 'MARKER-DO-NOT-TOUCH', 'utf-8');

        await runAddWorker(validOpts(), okDeps());

        assert.equal(readFileSync(aliceOverlay, 'utf-8'), 'MARKER-DO-NOT-TOUCH',
            'existing worker overlay must be unchanged');
    } finally { cleanup(ctx); }
});

test('rollback: spawn failure kills the new pane and does NOT append manifest', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let killed = null;
    try {
        const deps = okDeps({
            spawnWorkerInPane: async () => { throw new Error('boom'); },
            killPane: async (id) => { killed = id; },
        });
        await assert.rejects(() => runAddWorker(validOpts(), deps), /boom/);
        assert.equal(killed, '%9', 'new pane was killed on rollback');
        const m = readManifest(ctx);
        assert.equal(m.workers.find((w) => w.name === 'carol'), undefined,
            'manifest must NOT contain carol after rollback');
    } finally { cleanup(ctx); }
});

// ── Name pattern boundary ──

test('rejects name with invalid characters (underscore)', async () => {
    const ctx = setupTeam();
    try {
        await assert.rejects(
            () => runAddWorker(validOpts({ name: 'alice_bob' }), okDeps()),
            /match|pattern|name/i
        );
    } finally { cleanup(ctx); }
});

// ── Liveness gate (also guards against the async-.find anchor trap) ──

test('rejects when no worker pane is alive (team session not live)', async () => {
    const ctx = setupTeam({ workers: ['alice', 'bob'] });
    try {
        const deps = okDeps({ listPanes: async () => [] });
        await assert.rejects(() => runAddWorker(validOpts(), deps), /not live|session/i);
    } finally { cleanup(ctx); }
});

test('anchors on the first ALIVE worker when an earlier pane is dead', async () => {
    // workers[0]=alice is dead, workers[1]=bob is alive. add-worker must still
    // succeed, anchoring the split on bob's pane (%2), not the dead alice (%1).
    const ctx = setupTeam({ workers: ['alice', 'bob'] });
    let splitAnchor = null;
    try {
        const deps = okDeps({
            listPanes: async () => [pane('%2', 'bob'), pane('%9', 'carol')],
            addWorkerPane: async (_session, anchorPaneId) => { splitAnchor = anchorPaneId; return { paneId: '%9' }; },
        });
        await runAddWorker(validOpts(), deps);
        assert.equal(splitAnchor, '%2', 'split must anchor on the alive worker (bob), not the dead one');
    } finally { cleanup(ctx); }
});

// ── Shared-cwd guard: two workers in one working tree overwrite each other ──

test('refuses a --cwd an existing worker already uses, before any side effect', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    // Put alice on the very dir carol will ask for.
    const m = readManifest(ctx);
    m.workers[0].cwd = VALID_CWD;
    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    let split = false;
    try {
        const deps = okDeps({ addWorkerPane: async () => { split = true; return { paneId: '%9' }; } });
        await assert.rejects(
            () => runAddWorker(validOpts(), deps),
            /already used by 'alice'.*--worktree.*--allow-shared-cwd is the user's decision, not a worker's/s
        );
        assert.equal(split, false, 'refused before the pane split — no side effect');
        assert.equal(readManifest(ctx).workers.length, 1, 'manifest untouched');
        assert.ok(!existsSync(join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md')), 'no overlay written');
    } finally { cleanup(ctx); }
});

test('the shared-cwd guard compares canonical paths (tilde, trailing slash)', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    const m = readManifest(ctx);
    m.workers[0].cwd = homedir();
    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    try {
        // `~` and `<home>/` must both resolve onto alice's plain homedir().
        await assert.rejects(() => runAddWorker(validOpts({ cwd: '~' }), okDeps()), /already used by 'alice'/);
        await assert.rejects(() => runAddWorker(validOpts({ cwd: `${homedir()}/` }), okDeps()), /already used by 'alice'/);
    } finally { cleanup(ctx); }
});

test('--allow-shared-cwd overrides the guard', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    const m = readManifest(ctx);
    m.workers[0].cwd = VALID_CWD;
    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    try {
        await runAddWorker(validOpts({ allowSharedCwd: true }), okDeps());
        const names = readManifest(ctx).workers.map((w) => w.name);
        assert.deepEqual(names, ['alice', 'carol']);
    } finally { cleanup(ctx); }
});

test('--worktree bypasses the guard: the worker lands in its own working tree', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    const repo = mkdtempSync(join(tmpdir(), 'my-team-repo-'));
    execFileSync('git', ['-C', repo, 'init', '-q']);
    execFileSync('git', ['-C', repo, 'commit', '-q', '--allow-empty', '-m', 'init']);
    // alice already occupies the repo root — without --worktree this is refused.
    const m = readManifest(ctx);
    m.workers[0].cwd = repo;
    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    try {
        await runAddWorker(validOpts({ cwd: repo, worktree: 'feature-x' }), okDeps());
        const carol = readManifest(ctx).workers.find((w) => w.name === 'carol');
        // git reports the resolved path (/private/var vs /var on macOS), so
        // compare through realpath rather than string-equal on `repo`.
        assert.equal(realpathSync(carol.cwd), join(realpathSync(repo), '.worktrees', 'carol'),
            'carol got her own working tree');
        assert.notEqual(realpathSync(carol.cwd), realpathSync(m.workers[0].cwd),
            'not the dir alice occupies');
    } finally {
        rmSync(repo, { recursive: true, force: true });
        cleanup(ctx);
    }
});

// ── Join notice: D reports in to the orchestrator only; peers are untouched ──

test('in a role team, the join notice tells the newcomer to report in to the orchestrator only', async () => {
    const ctx = setupTeam({ workers: [{ name: 'alice', role: 'orchestrator' }, { name: 'bob', role: 'worker' }] });
    const notices = [];
    try {
        const deps = okDeps({
            sendToWorker: async (_session, paneId, msg) => { notices.push({ paneId, msg }); return { sent: true }; },
        });
        await runAddWorker(validOpts(), deps);
        // The ONLY sendToWorker call targets the new pane (%9). Existing panes
        // are never poked — peers learn of the newcomer via mailbox-list roster.
        assert.equal(notices.length, 1, 'exactly one notice — to the new pane only');
        assert.equal(notices[0].paneId, '%9', 'notice targets the new worker pane');
        assert.match(notices[0].msg, /alice/, 'the newcomer is pointed at the orchestrator by name');
        assert.doesNotMatch(notices[0].msg, /bob/, 'non-orchestrator peers are not named as recipients');
        // The greeting-to-everyone behaviour is gone: the notice must say the
        // report-in is one-way, not request an ack from every peer.
        assert.match(notices[0].msg, /ONE notice \(kind notice\)/, 'report-in is explicitly one-way, no ack storm');
        assert.match(notices[0].msg, /Do not message any other worker/i, 'no fan-out to peers');
        assert.match(notices[0].msg, /cwd/, 'report-in carries cwd so the orchestrator can narrate the join');
        assert.doesNotMatch(notices[0].msg, /files\/dirs you expect to touch/,
            'file scope is NOT reported — worktrees keep working trees separate');
        // The notice MUST carry the absolute overlay path. The worker boots in
        // its own cwd with nothing wiring the overlay in, so a bare "your
        // AGENTS.md" leaves it unable to find its roster (the bug this fixes).
        const expectedOverlay = join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md');
        assert.ok(
            notices[0].msg.includes(expectedOverlay),
            `notice must embed the absolute overlay path (${expectedOverlay})`
        );
    } finally { cleanup(ctx); }
});

test('a worker whose claude asks whether to trust its folder is added, and the user is told the pane to answer in', async (t) => {
    const ctx = setupTeam();
    const saved = console.warn, warned = [];
    console.warn = (...a) => { warned.push(a.join(' ')); };
    t.after(() => { console.warn = saved; });
    try {
        let sentWith;
        await runAddWorker(validOpts(), okDeps({ sendToWorker: async (_s, _pane, _text, opts) => { sentWith = opts; return { sent: false, typed: false, refused: ASKS_TRUST }; } }));
        assert.deepEqual(sentWith, { afterTrust: true }, 'the greeting is sent once the user has answered');
        assert.ok(readManifest(ctx).workers.some((w) => w.name === 'carol'));
        assert.equal(warned.length, 1, warned.join('\n'));
        assert.match(warned[0], /'carol'.*pane %9.*trust/);
        assert.doesNotMatch(warned[0], /NOT delivered/);
    } finally { cleanup(ctx); }
});

test('T71: in a board team the join notice has the newcomer start the tasks already assigned to it, without waiting', async () => {
    // In another team, a worker read its `T<n> assign` notice during the join turn, sent its report-in and
    // stopped there: "I haven't taken it yet". An assignment can land before the newcomer's first turn ends.
    const ctx = setupTeam({ workers: [{ name: 'alice', role: 'orchestrator' }, { name: 'bob', role: 'worker' }] });
    const notices = [];
    try {
        const m = readManifest(ctx);
        m.board = { store: 'sqlite' };
        writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
        await runAddWorker(validOpts(), okDeps({ sendToWorker: async (_s, paneId, msg) => { notices.push(msg); return { sent: true }; } }));
        assert.match(notices[0], /board-inbox[^.]*board-take[^.]*do not wait for the user/i);
        assert.ok(notices[0].length <= 500, `sendToWorker refuses past 500 chars: ${notices[0].length}`);
    } finally { cleanup(ctx); }
    const plain = setupTeam({ workers: [{ name: 'alice', role: 'orchestrator' }] });
    const plainNotices = [];
    try {
        await runAddWorker(validOpts(), okDeps({ sendToWorker: async (_s, _p, msg) => { plainNotices.push(msg); return { sent: true }; } }));
        assert.doesNotMatch(plainNotices[0], /board-/);
    } finally { cleanup(plain); }
});

test('in a peer team (no roles) the newcomer is told NOT to introduce itself', async () => {
    const ctx = setupTeam({ workers: ['alice', 'bob'] });
    const notices = [];
    try {
        const deps = okDeps({
            sendToWorker: async (_session, paneId, msg) => { notices.push({ paneId, msg }); return { sent: true }; },
        });
        await runAddWorker(validOpts(), deps);
        assert.equal(notices.length, 1, 'still exactly one notice — to the new pane only');
        assert.equal(notices[0].paneId, '%9');
        assert.match(notices[0].msg, /Do not introduce yourself/i, 'no peer greeting in a roleless team');
        assert.doesNotMatch(notices[0].msg, /kind question|expects_reply/, 'no ack storm');
        assert.match(notices[0].msg, /roster/, 'peers learn of it through the roster instead');
        const existingPanes = notices.filter((n) => n.paneId === '%1' || n.paneId === '%2');
        assert.equal(existingPanes.length, 0, 'existing worker panes are NOT poked in-pane');
    } finally { cleanup(ctx); }
});

// ── Reload-ENOENT mid-operation abort (decision §0 #3) ──

test('aborts + kills pane if manifest disappears before the commit-point reload', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let killed = null;
    try {
        const deps = okDeps({
            killPane: async (id) => { killed = id; },
            // simulate a concurrent shutdown: remove the manifest after the pane is split
            addWorkerPane: async () => {
                rmSync(join(ctx.stateRoot, 'manifest.json'), { force: true });
                return { paneId: '%9' };
            },
        });
        await assert.rejects(() => runAddWorker(validOpts(), deps), /shut down|mid-operation|manifest/i);
        assert.equal(killed, '%9', 'orphan pane killed on mid-operation abort');
    } finally { cleanup(ctx); }
});

// ── Tilde cwd expansion (validateWorker's expanded path must be used) ──

test('expands ~ in --cwd before storing in manifest and splitting the pane', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let splitCwd = null;
    try {
        const deps = okDeps({
            addWorkerPane: async (_session, _anchor, worker) => { splitCwd = worker.cwd; return { paneId: '%9' }; },
        });
        // ~ always exists; validateWorker expands it to homedir()
        await runAddWorker(validOpts({ cwd: '~' }), deps);
        assert.equal(splitCwd, homedir(), 'pane split must use the expanded cwd, not "~"');
        const carol = readManifest(ctx).workers.find((w) => w.name === 'carol');
        assert.equal(carol.cwd, homedir(), 'manifest must store the expanded cwd, not "~"');
    } finally { cleanup(ctx); }
});

// ── launch_args forwarding (--launch-arg) ──

test('forwards launchArgs to the spawned worker CLI', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let spawned = null;
    try {
        const deps = okDeps({
            spawnWorkerInPane: async (_session, _pane, config) => { spawned = config; },
        });
        await runAddWorker(validOpts({ launchArgs: ['--dangerously-skip-permissions'] }), deps);
        assert.deepEqual(spawned.launchArgs, ['--dangerously-skip-permissions', ...settingsArgs(ctx)],
            'launch args must reach the spawned CLI');
    } finally { cleanup(ctx); }
});

test('defaults launchArgs to empty array when not provided', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let spawned = null;
    try {
        const deps = okDeps({
            spawnWorkerInPane: async (_session, _pane, config) => { spawned = config; },
        });
        await runAddWorker(validOpts(), deps);
        assert.deepEqual(spawned.launchArgs, settingsArgs(ctx), 'no launch argument of the caller\'s: only the settings file');
    } finally { cleanup(ctx); }
});

test('--description is persisted in the manifest and existing peers\' descriptions reach the new roster', async () => {
    const ctx = setupTeam();
    try {
        // start.js persisted alice's description; add-worker must render it.
        const manifestPath = join(ctx.stateRoot, 'manifest.json');
        const m = JSON.parse(readFileSync(manifestPath, 'utf-8'));
        m.workers[0].description = 'alice owns the API';
        writeFileSync(manifestPath, JSON.stringify(m), 'utf-8');

        await runAddWorker(validOpts({ description: 'carol reviews PRs' }), okDeps());

        const carol = readManifest(ctx).workers.find((w) => w.name === 'carol');
        assert.equal(carol.description, 'carol reviews PRs');

        const body = readFileSync(join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md'), 'utf-8');
        assert.match(body, /\*\*alice\*\* \[claude\] — alice owns the API/, 'peer description from manifest');
        assert.match(body, /\*\*carol\*\* \(you\) \[claude\] — carol reviews PRs/);
    } finally {
        cleanup(ctx);
    }
});

test('--description is stored as one line, like start does', async () => {
    const ctx = setupTeam();
    try {
        await runAddWorker(validOpts({ description: 'first line\nsecond line' }), okDeps());
        assert.equal(readManifest(ctx).workers.find((w) => w.name === 'carol').description, 'first line');
    } finally {
        cleanup(ctx);
    }
});

// ── --worktree: real git repo in tmp, tmux still stubbed ──
import { execSync } from 'child_process';
import { realpathSync } from 'fs';

function makeRepo() {
    // realpath: macOS tmpdir is a symlink (/var → /private/var) and git reports the resolved path.
    const repo = realpathSync(mkdtempSync(join(tmpdir(), 'my-team-repo-')));
    execSync('git init -q -b main && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init', { cwd: repo });
    return repo;
}
const git = (cwd, args) => execSync(`git ${args}`, { cwd, encoding: 'utf-8' }).trim();

test('--worktree creates <repo>/.worktrees/<name> on a new branch and boots the worker there', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    try {
        let paneCwd;
        await runAddWorker(
            validOpts({ cwd: repo, worktree: 'feat-cart' }),
            okDeps({ addWorkerPane: async (_s, _anchor, w) => { paneCwd = w.cwd; return { paneId: '%9' }; } })
        );
        const wt = join(repo, '.worktrees', 'carol');
        assert.equal(paneCwd, wt, 'pane opens in the worktree');
        const carol = readManifest(ctx).workers.find((w) => w.name === 'carol');
        assert.equal(carol.cwd, wt);
        assert.equal(git(wt, 'rev-parse --abbrev-ref HEAD'), 'feat-cart');
        assert.match(carol.description, /feat-cart/, 'roster one-liner names the branch when --description is omitted');
        assert.match(readFileSync(join(repo, '.git', 'info', 'exclude'), 'utf-8'), /^\.worktrees\/$/m,
            'worktree dir is excluded locally so git status of the main checkout stays clean');
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

test('--worktree checks out an existing branch instead of failing on -b', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    try {
        git(repo, 'branch feat-old');
        await runAddWorker(validOpts({ cwd: repo, worktree: 'feat-old' }), okDeps());
        assert.equal(git(join(repo, '.worktrees', 'carol'), 'rev-parse --abbrev-ref HEAD'), 'feat-old');
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

test('--worktree rejects a --cwd that is not a git repo before any pane is split', async () => {
    const ctx = setupTeam();
    const plain = mkdtempSync(join(tmpdir(), 'my-team-plain-'));
    try {
        let split = false;
        await assert.rejects(
            () => runAddWorker(validOpts({ cwd: plain, worktree: 'x' }), okDeps({ addWorkerPane: async () => { split = true; return { paneId: '%9' }; } })),
            /not a git repository/i
        );
        assert.equal(split, false);
        assert.equal(existsSync(join(plain, '.worktrees')), false);
    } finally {
        cleanup(ctx);
        rmSync(plain, { recursive: true, force: true });
    }
});

test('--worktree removes the worktree it just created when a later step fails', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    try {
        await assert.rejects(
            () => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-x' }), okDeps({ addWorkerPane: async () => { throw new Error('split failed'); } })),
            /split failed/
        );
        assert.equal(existsSync(join(repo, '.worktrees', 'carol')), false, 'worktree dir removed');
        assert.doesNotMatch(git(repo, 'worktree list'), /\.worktrees\/carol/, 'git no longer tracks it');
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

test('inherits launch_args from the calling worker (MY_TEAM_WORKER) when --launch-arg is omitted', async () => {
    const ctx = setupTeam();
    try {
        const manifestPath = join(ctx.stateRoot, 'manifest.json');
        const m = JSON.parse(readFileSync(manifestPath, 'utf-8'));
        m.workers[0].launch_args = ['--dangerously-skip-permissions'];
        writeFileSync(manifestPath, JSON.stringify(m), 'utf-8');
        process.env.MY_TEAM_WORKER = 't1/alice';

        let spawned;
        await runAddWorker(validOpts(), okDeps({ spawnWorkerInPane: async (_s, _p, config) => { spawned = config; } }));
        assert.deepEqual(spawned.launchArgs, ['--dangerously-skip-permissions', ...settingsArgs(ctx)], 'a worker-spawned peer must not stall on permission prompts');
        assert.deepEqual(readManifest(ctx).workers.find((w) => w.name === 'carol').launch_args, ['--dangerously-skip-permissions'],
            'persisted so the next add-worker can inherit again');
    } finally {
        delete process.env.MY_TEAM_WORKER;
        cleanup(ctx);
    }
});

test('--worktree: a failure AFTER the pane split kills the pane and removes the worktree', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    try {
        const killed = [];
        await assert.rejects(
            () => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-x' }), okDeps({
                spawnWorkerInPane: async () => { throw new Error('spawn failed'); },
                killPane: async (id) => { killed.push(id); },
            })),
            /spawn failed/
        );
        assert.deepEqual(killed, ['%9'], 'orphan pane killed');
        assert.equal(existsSync(join(repo, '.worktrees', 'carol')), false, 'worktree removed');
        assert.equal(readManifest(ctx).workers.length, 2, 'manifest untouched');
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

test('--extra-prompt renders into the new worker\'s AGENTS.md Role Context', async () => {
    const ctx = setupTeam();
    try {
        await runAddWorker(validOpts({ extraPrompt: '## 목적\n주문 API 구현' }), okDeps());
        const body = readFileSync(join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md'), 'utf-8');
        assert.match(body, /## Role Context\n## 목적\n주문 API 구현/, 'extra prompt lands in Role Context');
    } finally { cleanup(ctx); }
});

test('without --extra-prompt the new worker\'s AGENTS.md has no Role Context section', async () => {
    const ctx = setupTeam();
    try {
        await runAddWorker(validOpts(), okDeps());
        const body = readFileSync(join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md'), 'utf-8');
        assert.doesNotMatch(body, /^## Role Context/m);
    } finally { cleanup(ctx); }
});

test('stripSessionArgs drops claude session-binding args and keeps the rest', () => {
    assert.deepEqual(
        stripSessionArgs(['--dangerously-skip-permissions', '--resume', 'sid-a', '-r', 'sid-b', '--resume=sid-c',
            '--session-id', 'sid-d', '--continue', '-c', '--fork-session', '--model', 'opus'], 'claude'),
        ['--dangerously-skip-permissions', '--model', 'opus'],
    );
    assert.deepEqual(stripSessionArgs(['--resume', '--verbose'], 'claude'), ['--verbose'], 'bare --resume (picker) does not eat the next flag');
    // codex `-c <key=value>` is a config flag, not claude's --continue
    assert.deepEqual(stripSessionArgs(['-c', 'model_reasoning_effort=high'], 'codex'), ['-c', 'model_reasoning_effort=high']);
});

test('does not inherit or persist the caller\'s --resume <sid> (a peer must not open the caller\'s session)', async () => {
    const ctx = setupTeam();
    try {
        const manifestPath = join(ctx.stateRoot, 'manifest.json');
        const m = JSON.parse(readFileSync(manifestPath, 'utf-8'));
        m.workers[0].launch_args = ['--dangerously-skip-permissions', '--resume', 'alice-sid'];
        writeFileSync(manifestPath, JSON.stringify(m), 'utf-8');
        process.env.MY_TEAM_WORKER = 't1/alice';

        let spawned;
        await runAddWorker(validOpts(), okDeps({ spawnWorkerInPane: async (_s, _p, config) => { spawned = config; } }));
        assert.deepEqual(spawned.launchArgs, ['--dangerously-skip-permissions', ...settingsArgs(ctx)]);
        assert.deepEqual(readManifest(ctx).workers.find((w) => w.name === 'carol').launch_args, ['--dangerously-skip-permissions']);
    } finally {
        delete process.env.MY_TEAM_WORKER;
        cleanup(ctx);
    }
});

// ── deny rules (T59): a hook installed by --settings, not inherited, not in the manifest ──

test('the manifest keeps the new worker\'s deny rules and brief, so a restart from it can give them back', async () => {
    const ctx = setupTeam();
    try {
        await runAddWorker(validOpts({ deny: 'push,repo-write', extraPrompt: 'Review only.\nNever edit.', longLived: true }), okDeps());
        const added = readManifest(ctx).workers.find((w) => w.name === 'carol');
        assert.deepEqual([added.deny, added.extra_prompt, added.env, added.long_lived], [['push', 'repo-write'], 'Review only.\nNever edit.', {}, true]);
        assert.equal(added.description, 'Review only.', 'no --description: peers see the first line of its brief, as for a worker start launches');
    } finally { cleanup(ctx); }
});

test('--deny installs the guard hook for this worker only: --settings at launch, not in the manifest (T59 e)', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let spawned = null;
    try {
        const deps = okDeps({ spawnWorkerInPane: async (_s, _p, config) => { spawned = config; } });
        await runAddWorker(validOpts({ deny: 'push,repo-write', launchArgs: ['--model', 'haiku'] }), deps);
        const settings = join(ctx.stateRoot, 'workers', 'carol', 'guard-settings.json');
        assert.deepEqual(spawned.launchArgs, ['--model', 'haiku', '--settings', settings]);
        assert.match(readFileSync(settings, 'utf-8'), /--deny 'push,repo-write'/);
        assert.deepEqual(Object.keys(JSON.parse(readFileSync(settings, 'utf-8')).hooks).sort(), ['Interrupt', 'Notification', 'PreToolUse', 'SessionStart', 'Stop', 'StopFailure', 'UserPromptSubmit'], 'the guard, the protocol reload and the status writes share the one file');
        const carol = readManifest(ctx).workers.find((w) => w.name === 'carol');
        assert.deepEqual(carol.launch_args, ['--model', 'haiku'], 'a peer inheriting these flags does not inherit the rules');
    } finally { cleanup(ctx); }
});

test('without --deny no guard hook is installed (T59 d): a claude worker\'s settings hold the protocol reload and the status writes, and another agent gets none', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let spawned = null;
    try {
        const deps = okDeps({ spawnWorkerInPane: async (_s, _p, config) => { spawned = config; } });
        await runAddWorker(validOpts(), deps);
        assert.deepEqual(spawned.launchArgs, settingsArgs(ctx));
        const { hooks } = JSON.parse(readFileSync(settingsArgs(ctx)[1], 'utf-8'));
        assert.deepEqual(Object.keys(hooks).sort(), ['Interrupt', 'Notification', 'SessionStart', 'Stop', 'StopFailure', 'UserPromptSubmit'], 'no PreToolUse without deny');
        assert.match(hooks.Stop[0].hooks[0].command, new RegExp(`--file '${join(ctx.stateRoot, 'workers', 'carol', 'status.json')}' --state idle`));
        assert.equal(hooks.SessionStart[0].matcher, 'compact');
        const overlay = join(ctx.stateRoot, 'workers', 'carol', 'AGENTS.md');
        assert.ok(hooks.SessionStart[0].hooks.length >= 2, 'an AGENTS.md over one hook\'s output limit goes out in parts');
        hooks.SessionStart[0].hooks.forEach((h, i) => assert.ok(h.command.endsWith(`--file '${overlay}' --part ${i + 1}`), h.command));
        assert.deepEqual(readManifest(ctx).workers.find((w) => w.name === 'carol').launch_args, [], 'not in the manifest: a peer inheriting flags does not inherit this worker\'s file');

        await runAddWorker(validOpts({ name: 'cody', agentType: 'codex', allowSharedCwd: true }), deps);
        assert.equal(spawned.launchArgs.includes('--settings'), false);
        assert.equal(existsSync(join(ctx.stateRoot, 'workers', 'cody', 'guard-settings.json')), false);
        await assert.rejects(runAddWorker(validOpts({ name: 'dave', deny: 'force-push', allowSharedCwd: true }), deps), /deny/);
    } finally { cleanup(ctx); }
});

// ── the roster is checked on tmux's own answer, and again right before the save ──

/** Lets everyone go on once `n` have arrived. */
function barrier(n) {
    let open;
    const all = new Promise((resolve) => { open = resolve; });
    return () => { n -= 1; if (n === 0) open(); return all; };
}

/**
 * Two add-worker calls that both passed the first check before either is saved; which one saves first is open.
 * Returns the pane of the one that joined, the other's pane and error, and the panes killed.
 */
async function addTwoAtOnce(first, second) {
    const ready = barrier(2);
    const killed = [];
    const add = (opts, paneId) => runAddWorker(validOpts(opts), okDeps({
        addWorkerPane: async () => ({ paneId }),
        waitForPaneReady: ready,
        listPanes: async () => [...await livePanes(), pane('%8', first.name), pane('%9', second.name)],
        killPane: async (id) => { killed.push(id); },
    }));
    const results = await Promise.allSettled([add(first, '%8'), add(second, '%9')]);
    assert.deepEqual(results.map((r) => r.status).sort(), ['fulfilled', 'rejected']);
    const lost = results.findIndex((r) => r.status === 'rejected');
    return { joined: ['%9', '%8'][lost], refused: ['%8', '%9'][lost], error: results[lost].reason.message, killed };
}

test('of two add-worker calls with one name, one goes on and the other stops before it makes anything', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    const repo = makeRepo();
    const killed = [];
    const add = (n) => runAddWorker(validOpts({ cwd: repo, worktree: `feat-${n}`, extraPrompt: `Brief ${n}.` }), okDeps({
        killPane: async (id) => { killed.push(id); },
    }));
    try {
        const results = await Promise.allSettled([add(0), add(1)]);
        assert.deepEqual(results.map((r) => r.status).sort(), ['fulfilled', 'rejected']);
        const lost = results.findIndex((r) => r.status === 'rejected');
        assert.match(results[lost].reason.message, /Another add-worker is adding 'carol'/);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice', 'carol']);
        assert.deepEqual(killed, [], 'the other opened no pane');
        assert.deepEqual(branches(repo), [`feat-${1 - lost}`, 'main']);
        assert.equal(git(join(repo, '.worktrees', 'carol'), 'rev-parse --abbrev-ref HEAD'), `feat-${1 - lost}`);
        assert.match(roleContext(ctx), new RegExp(`Brief ${1 - lost}\\.`), 'the worker reads its own brief');
        await assert.rejects(() => add(2), /Duplicate worker name 'carol'/);
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

test('a name the roster has by the time of the save is refused, and the new pane closed', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let killed = null;
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps({
            waitForPaneReady: async () => {
                const m = readManifest(ctx);
                m.workers.push({ ...m.workers[0], name: 'carol', pane_id: '%8' });
                writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
            },
            killPane: async (id) => { killed = id; },
        })), /Duplicate worker name 'carol'/);
        assert.equal(killed, '%9');
        assert.deepEqual(readManifest(ctx).workers.map((w) => [w.name, w.pane_id]), [['alice', '%1'], ['carol', '%8']]);
    } finally { cleanup(ctx); }
});

test('two add-worker calls with one cwd: one joins, the other is refused, as when they come one after the other', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        const { joined, refused, error, killed } = await addTwoAtOnce({ name: 'carol' }, { name: 'dave' });
        assert.match(error, /already used by '(carol|dave)'/);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.pane_id), ['%1', joined]);
        assert.deepEqual(killed, [refused]);
    } finally { cleanup(ctx); }
});

test('a team that is shut down while the worker starts does not get it: shutdown leaves the manifest in place', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let down = false;
    let killed = null;
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps({
            waitForPaneReady: async () => { down = true; },
            listPanes: async () => (down ? [pane('%9', 'carol')] : livePanes()),
            killPane: async (id) => { killed = id; },
        })), /not live/);
        assert.equal(killed, '%9');
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice']);
    } finally { cleanup(ctx); }
});

test('a team that was shut down and started again meanwhile does not get a worker whose pane closed with the old session', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    let again = false;
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps({
            waitForPaneReady: async () => {
                again = true;
                const m = readManifest(ctx);
                m.session_name = 'my-team-t1-new:0';
                writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
            },
            listPanes: async () => (again ? [pane('%1', 'alice', 'my-team-t1-new')] : livePanes()),
        })), /pane %9 is gone/);
        assert.deepEqual(readManifest(ctx).workers.map((w) => w.name), ['alice']);
    } finally { cleanup(ctx); }
});

test('undoing an add does not close a pane that got the same id in the team started again meanwhile', async () => {
    for (const holder of ['dave', 'carol']) {
        const ctx = setupTeam({ workers: ['alice'] });
        let again = false;
        const killed = [];
        try {
            await assert.rejects(() => runAddWorker(validOpts(), okDeps({
                waitForPaneReady: async () => {
                    again = true;
                    const m = readManifest(ctx);
                    m.session_name = 'my-team-t1-new:0';
                    m.workers.push({ ...m.workers[0], name: holder, pane_id: '%9' });
                    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
                },
                listPanes: async () => (again ? [pane('%1', 'alice', 'my-team-t1-new'), pane('%9', holder, 'my-team-t1-new')] : livePanes()),
                killPane: async (id) => { killed.push(id); },
            })));
            assert.deepEqual(killed, [], `%9 is ${holder}'s now`);
        } finally { cleanup(ctx); }
    }
});

test('undoing an add while tmux does not answer closes nothing unseen, and says which pane may be open', async (t) => {
    const ctx = setupTeam({ workers: ['alice'] });
    const warn = t.mock.method(console, 'warn', () => {});
    let silent = false;
    const killed = [];
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps({
            waitForPaneReady: async () => { silent = true; },
            listPanes: async () => { if (silent) throw new Error('tmux: timed out'); return livePanes(); },
            killPane: async (id) => { killed.push(id); },
        })), /timed out/);
        assert.deepEqual(killed, []);
        assert.match(warn.mock.calls.map((c) => c.arguments[0]).join('\n'), /'carol'.*%9 may still be open.*tmux kill-pane -t %9/);
    } finally { cleanup(ctx); }
});

test('a stopped team whose pane ids are another session\'s panes now is not live: nothing is split there', async () => {
    const ctx = setupTeam({ workers: ['alice', 'bob'] });
    let split = false;
    try {
        await assert.rejects(() => runAddWorker(validOpts(), okDeps({
            listPanes: async () => [pane('%1', 'x1', 'my-team-other-zz'), pane('%2', '', 'editor')],
            addWorkerPane: async () => { split = true; return { paneId: '%9' }; },
        })), /not live/);
        assert.equal(split, false);
    } finally { cleanup(ctx); }
});

test('add-worker keeps the config\'s name rule: two characters or more, and no name that differs only in case', async () => {
    const ctx = setupTeam({ workers: ['Al'] });
    try {
        await assert.rejects(() => runAddWorker(validOpts({ name: 'c' }), okDeps()), /name must match/);
        await assert.rejects(() => runAddWorker(validOpts({ name: 'al' }), okDeps()), /'al' collides with 'Al'/);
    } finally { cleanup(ctx); }
});

// ── what the calling worker passes on ──

/** Runs add-worker as t1's worker alice, whose manifest entry gets `entry`, in a team whose manifest gets `team`. Returns carol. */
async function addAsAlice(ctx, opts = {}, { entry = {}, team = {} } = {}) {
    const m = readManifest(ctx);
    Object.assign(m, team);
    Object.assign(m.workers[0], entry);
    writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
    process.env.MY_TEAM_WORKER = 't1/alice';
    try {
        await runAddWorker(validOpts(opts), okDeps());
    } finally { delete process.env.MY_TEAM_WORKER; }
    return readManifest(ctx).workers.at(-1);
}
const roleContext = (ctx, name = 'carol') => readFileSync(join(ctx.stateRoot, 'workers', name, 'AGENTS.md'), 'utf-8').split(/^## Role Context$/m)[1];

test('launch_args are inherited between workers of one agent type only: another CLI does not know the flags', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        const entry = { launch_args: ['--dangerously-skip-permissions'] };
        assert.deepEqual((await addAsAlice(ctx, { name: 'cody', agentType: 'codex' }, { entry })).launch_args, []);
        assert.deepEqual((await addAsAlice(ctx, { allowSharedCwd: true }, { entry })).launch_args, ['--dangerously-skip-permissions']);
    } finally { cleanup(ctx); }
});

test('a worker added by a worker is told who added it and when to message it, after its own brief', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        const carol = await addAsAlice(ctx, { extraPrompt: 'Own the cart.' });
        assert.match(roleContext(ctx), /^\nOwn the cart\.\n\nSpawned by alice\.\nMessage alice ONLY \(a\) when you need a decision[^\n]*\(b\) when the ticket is done/);
        assert.match(carol.extra_prompt, /Spawned by alice\./, 'a restart from the manifest tells it again');
        assert.equal(carol.description, 'Own the cart.');
    } finally { cleanup(ctx); }
});

test('in a board team the new worker is told its work comes as a board task; without a brief that is its whole Role Context', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        await addAsAlice(ctx, {}, { team: { board: { store: 'sqlite' } } });
        assert.match(roleContext(ctx), /^\nSpawned by alice\.\nYour work comes as a board task: start it with board-take and record it with board-land\. Message alice ONLY when you need a decision/);
    } finally { cleanup(ctx); }
});

test('nobody is named when the user, a worker of another team or a removed worker runs add-worker', async () => {
    const ctx = setupTeam({ workers: ['alice'] });
    try {
        for (const [name, caller] of [['carol', undefined], ['cody', 'other/alice'], ['carol', 't1/gone']]) {
            if (caller) process.env.MY_TEAM_WORKER = caller;
            await runAddWorker(validOpts({ name, allowSharedCwd: true, extraPrompt: 'Own the cart.' }), okDeps());
            assert.doesNotMatch(roleContext(ctx, name), /Spawned by/, `caller ${caller}`);
            const m = readManifest(ctx);
            m.workers.length = 1;
            writeFileSync(join(ctx.stateRoot, 'manifest.json'), JSON.stringify(m), 'utf-8');
        }
    } finally {
        delete process.env.MY_TEAM_WORKER;
        cleanup(ctx);
    }
});

// ── --worktree: a refused or failed add leaves nothing behind ──

const branches = (repo) => git(repo, 'branch --format="%(refname:short)"').split('\n');

/** Whether a worktree was ever made here: making one lists .worktrees/ in the exclude file, and a rollback leaves that line. */
const touched = (repo) => /^\.worktrees\/$/m.test(readFileSync(join(repo, '.git', 'info', 'exclude'), 'utf-8'));

test('--worktree: a wrong argument or a missing CLI is refused before the worktree or the branch is made', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    const savedPath = process.env.PATH;
    const bin = mkdtempSync(join(ctx.base, 'bin-'));
    const realGit = execFileSync('/bin/sh', ['-c', 'command -v git'], { encoding: 'utf-8' }).trim();
    writeFileSync(join(bin, 'git'), `#!/bin/sh\nexec '${realGit}' "$@"\n`, { mode: 0o755 });
    writeFileSync(join(bin, 'which'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
    try {
        await assert.rejects(() => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-x', role: 'boss' }), okDeps()), /role must be one of/);
        assert.deepEqual([touched(repo), branches(repo)], [false, ['main']]);
        process.env.PATH = bin;
        await assert.rejects(() => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-y' }), okDeps()), /requires 'claude', but command not found/);
        process.env.PATH = savedPath;
        assert.deepEqual([touched(repo), branches(repo)], [false, ['main']]);
    } finally {
        process.env.PATH = savedPath;
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

const failingSplit = (before = () => {}) => okDeps({ addWorkerPane: async () => { before(); throw new Error('split failed'); } });

test('--worktree: a rollback deletes the branch it made, and only that one', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    try {
        await assert.rejects(() => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-new' }), failingSplit()), /split failed/);
        assert.deepEqual(branches(repo), ['main']);

        git(repo, 'branch feat-old');
        await assert.rejects(() => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-old' }), failingSplit()), /split failed/);
        assert.deepEqual(branches(repo), ['feat-old', 'main'], 'a branch that was there stays');

        const commit = () => execSync('git -c user.email=t@t -c user.name=t commit -q --allow-empty -m work', { cwd: join(repo, '.worktrees', 'carol') });
        await assert.rejects(() => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-work' }), failingSplit(commit)), /split failed/);
        assert.deepEqual(branches(repo), ['feat-old', 'feat-work', 'main'], 'a branch that got a commit stays');
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});

test('--worktree: a worktree git cannot make leaves no branch and does not touch what is in its place', async () => {
    const ctx = setupTeam();
    const repo = makeRepo();
    const taken = join(repo, '.worktrees', 'carol', 'notes.md');
    try {
        mkdirSync(join(repo, '.worktrees', 'carol'), { recursive: true });
        writeFileSync(taken, 'mine');
        await assert.rejects(() => runAddWorker(validOpts({ cwd: repo, worktree: 'feat-x' }), okDeps()), /already exists/);
        assert.deepEqual(branches(repo), ['main']);
        assert.equal(readFileSync(taken, 'utf-8'), 'mine');
    } finally {
        cleanup(ctx);
        rmSync(repo, { recursive: true, force: true });
    }
});
