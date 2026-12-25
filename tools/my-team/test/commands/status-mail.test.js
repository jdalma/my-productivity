/**
 * `my-team status` must surface what a worker cannot shout about itself:
 * its self-reported state (status.json) and mail that is stuck — spool files
 * never absorbed, inbox entries never consumed, questions never answered.
 * Without these the only way to notice a stalled worker is to open its pane.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync } from 'fs';
import { execFileSync } from 'child_process';
import { fileURLToPath } from 'url';
import { tmpdir } from 'os';
import { join } from 'path';

import { runStatus } from '../../src/commands/status.js';
import { MAILBOX_SCHEMA_VERSION } from '../../src/lib/tmux-comm.js';

const CLI = fileURLToPath(new URL('../../src/cli.js', import.meta.url));

function setup() {
    const base = mkdtempSync(join(tmpdir(), 'my-team-status-'));
    const stateRoot = join(base, 'demo');
    for (const d of ['mailbox', 'incoming-spool/dev', 'workers/pm', 'workers/dev']) {
        mkdirSync(join(stateRoot, d), { recursive: true });
    }
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify({
        team_name: 'demo', group: 'shop', state_root: stateRoot, session_name: 'my-team-demo-x:0',
        session_mode: 'detached-session', started_at: '2026-01-01T00:00:00Z',
        workers: [
            { name: 'pm', pane_id: '%1', cwd: '/tmp/a', agent_type: 'claude' },
            { name: 'dev', pane_id: '%2', cwd: '/tmp/b', agent_type: 'claude', deny: ['push'], extra_prompt: 'a long brief', env: { TOKEN: 'secret' } },
        ],
    }));
    writeFileSync(join(stateRoot, 'workers/dev/status.json'), JSON.stringify({
        state: 'blocked', reason: 'aws sso login needed', updated_at: '2026-01-02T00:00:00Z',
    }));
    writeFileSync(join(stateRoot, 'mailbox/pm.json'), JSON.stringify({
        schema_version: MAILBOX_SCHEMA_VERSION, worker: 'pm',
        inbox: { m1: { message_id: 'm1', from_worker: 'dev', body: 'x', created_at: '2026-01-01T01:00:00Z' } },
        sent_pending: {
            q1: { message_id: 'q1', to_worker: 'dev', body: 'q', kind: 'question', sent_at: '2026-01-01T02:00:00Z' },
            q2: { message_id: 'q2', to_worker: 'dev', body: 'q', kind: 'question', sent_at: '2026-01-01T03:00:00Z' },
        },
    }));
    writeFileSync(join(stateRoot, 'incoming-spool/dev/s1.json'), JSON.stringify({ message_id: 's1', from_worker: 'pm', body: 'y' }));
    process.env.MY_TEAM_STATE_ROOT_BASE = base;
    return base;
}

async function statusJson() {
    const lines = [];
    const orig = console.log;
    console.log = (s) => lines.push(String(s));
    try { await runStatus({ team: 'demo', json: true }); } finally { console.log = orig; }
    return JSON.parse(lines.join('\n'));
}

test('status --json reports self-reported state and stuck mail per worker', async () => {
    const base = setup();
    try {
        const out = await statusJson();
        assert.equal(out.group, 'shop', 'the group the manifest keeps');
        const pm = out.workers.find((w) => w.name === 'pm');
        const dev = out.workers.find((w) => w.name === 'dev');

        assert.equal(pm.state, null, 'no status.json → null state');
        assert.equal(pm.unread, 1);
        assert.equal(pm.sent_pending, 2);
        assert.equal(pm.oldest_pending_at, '2026-01-01T02:00:00Z');
        assert.equal(pm.spool, 0);

        assert.deepEqual([dev.deny, 'env' in dev, 'extra_prompt' in dev], [['push'], false, false], 'the env of a worker can hold a secret');
        assert.equal(dev.state, 'blocked');
        assert.equal(dev.reason, 'aws sso login needed');
        assert.equal(dev.spool, 1, 'a spool file the worker never absorbed');
        assert.equal(dev.unread, 0);
        assert.equal(dev.sent_pending, 0);
        assert.equal(dev.oldest_pending_at, null);
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    }
});

test('status shows a task with no record for over 24 hours, as JSON and as a line', async () => {
    const base = setup();
    const { createSqliteStore } = await import('../../src/board/store/sqlite/index.js');
    const { createBoard } = await import('../../src/board/core/service.js');
    const stateRoot = join(base, 'demo');
    const manifest = JSON.parse(readFileSync(join(stateRoot, 'manifest.json'), 'utf-8'));
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify({ ...manifest, board: { store: 'sqlite' } }));
    const store = createSqliteStore(join(stateRoot, 'board.db'));
    await store.open();
    const roster = [{ name: 'pm', role: 'orchestrator' }, { name: 'dev', role: 'worker' }];
    const at = (iso, actor) => createBoard({ store, roster: () => roster, actor, now: () => iso });
    const fresh = new Date().toISOString();
    await at('2026-01-01T00:00:00.000Z', 'pm').add({ id: 'T1', title: 'old', assignee: 'dev' });
    await at('2026-01-01T00:00:00.000Z', 'dev').take({ id: 'T1' });
    await at(fresh, 'pm').add({ id: 'T2', title: 'new', assignee: 'dev' });
    await at(fresh, 'dev').take({ id: 'T2' });
    const brief = { question: 'A or B?', context: 'c', options: [{ label: 'A', detail: 'd', pros: ['p'], cons: ['c'] }, { label: 'B', detail: 'd', pros: ['p'], cons: ['c'] }],
        recommendation: { option: 'A', reason: 'r' }, impact: 'i', refs: [] };
    await at('2026-01-01T00:00:00.000Z', 'dev').ask({ tasks: ['T1'], ...brief });
    await store.close();
    try {
        assert.deepEqual((await statusJson()).stale_doing, [{ task_id: 'T1', assignee: 'dev', state: 'doing', last_at: '2026-01-01T00:00:00.000Z', open_decisions: ['D#1'] }]);
        const lines = [];
        const orig = console.log;
        console.log = (s) => lines.push(String(s));
        try { await runStatus({ team: 'demo' }); } finally { console.log = orig; }
        const text = lines.join('\n');
        assert.match(text, /Doing or changes with no record for over 24h \(1\):\n {2}T1 {2}dev {2}doing {2}last record 2026-01-01T00:00:00\.000Z \(\d+h ago\) {2}open decisions: D#1$/);
        assert.doesNotMatch(text, /T2/);
        assert.match(text, /\nBoard: 0 open findings over 7d, 1 open decision over 8h, 0 backlog findings/);
        assert.match(text, /\nWaiting on the user: 1 open decision, 0 waiting tasks/);
        assert.deepEqual((await statusJson()).stale_counts, { old_open_findings: 0, old_open_decisions: 1, backlog_findings: 0 });
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    }
});

test('status prints how many decisions are open and how many tasks wait, whatever their age', async () => {
    const base = setup();
    const { createSqliteStore } = await import('../../src/board/store/sqlite/index.js');
    const { createBoard } = await import('../../src/board/core/service.js');
    const stateRoot = join(base, 'demo');
    const manifest = JSON.parse(readFileSync(join(stateRoot, 'manifest.json'), 'utf-8'));
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify({ ...manifest, board: { store: 'sqlite' } }));
    const store = createSqliteStore(join(stateRoot, 'board.db'));
    await store.open();
    const fresh = new Date().toISOString();
    const as = (actor) => createBoard({ store, roster: () => [{ name: 'pm', role: 'orchestrator' }, { name: 'dev', role: 'worker' }], actor, now: () => fresh });
    const brief = (question) => ({ question, context: 'c', options: [{ label: 'A', detail: 'd', pros: ['p'], cons: ['c'] }, { label: 'B', detail: 'd', pros: ['p'], cons: ['c'] }],
        recommendation: { option: 'A', reason: 'r' }, impact: 'i', refs: [] });
    for (const id of ['T1', 'T2']) {
        await as('pm').add({ id, title: id, assignee: 'dev' });
        await as('dev').take({ id });
    }
    await as('dev').ask({ tasks: ['T1'], ...brief('A or B?') });
    await as('dev').wait({ id: 'T2', ...brief('C or D?') });
    await store.close();
    try {
        const lines = [];
        const orig = console.log;
        console.log = (s) => lines.push(String(s));
        try { await runStatus({ team: 'demo' }); } finally { console.log = orig; }
        const text = lines.join('\n');
        assert.match(text, /\nWaiting on the user: 2 open decisions, 1 waiting task$/m, 'the wait of T2 is an open decision too');
        assert.doesNotMatch(text, /\nBoard: /, 'neither is old');
        assert.deepEqual((await statusJson()).waiting_counts, { open_decisions: 2, waiting_tasks: 1 });
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    }
});

test('status of a team without a board has no stale_doing and prints no such heading', async () => {
    const base = setup();
    try {
        assert.equal('stale_doing' in (await statusJson()), false);
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    }
});

test('status reads the board of a manifest whose board names no store, as the board commands do', async () => {
    const base = setup();
    const { createSqliteStore } = await import('../../src/board/store/sqlite/index.js');
    const { createBoard } = await import('../../src/board/core/service.js');
    const stateRoot = join(base, 'demo');
    const manifest = JSON.parse(readFileSync(join(stateRoot, 'manifest.json'), 'utf-8'));
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify({ ...manifest, board: {} }));
    const store = createSqliteStore(join(stateRoot, 'board.db'));
    await store.open();
    const as = (actor) => createBoard({ store, roster: () => [{ name: 'pm', role: 'orchestrator' }, { name: 'dev', role: 'worker' }], actor, now: () => '2026-01-01T00:00:00.000Z' });
    await as('pm').add({ id: 'T1', title: 'old', assignee: 'dev' });
    await as('dev').take({ id: 'T1' });
    await store.close();
    try {
        const lines = [];
        const orig = console.log;
        console.log = (s) => lines.push(String(s));
        try { await runStatus({ team: 'demo' }); } finally { console.log = orig; }
        assert.doesNotMatch(lines.join('\n'), /\nBoard: /, 'no line when every count is 0');
        assert.doesNotMatch(lines.join('\n'), /Waiting on the user/, 'no line with no open decision and no waiting task');
        assert.deepEqual((await statusJson()).stale_doing.map((t) => t.task_id), ['T1']);
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    }
});

test('status of a team whose board file cannot be read still shows the team, with the error in board_error', async () => {
    const base = setup();
    const stateRoot = join(base, 'demo');
    const manifest = JSON.parse(readFileSync(join(stateRoot, 'manifest.json'), 'utf-8'));
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify({ ...manifest, board: { store: 'sqlite' } }));
    writeFileSync(join(stateRoot, 'board.db'), 'not a database, and long enough to pass for a file of some other kind'.repeat(100));
    try {
        // a process of its own: a status of one team pins the state root of this one
        const all = execFileSync(process.execPath, [CLI, 'status', '--all', '--json'], { env: { ...process.env, MY_TEAM_STATE_ROOT_BASE: base }, encoding: 'utf-8' });
        assert.match(JSON.parse(all).teams[0].board_error, /not a database/, '--all gives every team');
        const out = await statusJson();
        assert.equal(out.workers.length, 2);
        assert.equal('stale_doing' in out, false);
        assert.match(out.board_error, /not a database/);
        const lines = [];
        const orig = console.log;
        console.log = (s) => lines.push(String(s));
        try {
            await runStatus({ team: 'demo' });
        } finally { console.log = orig; }
        assert.match(lines.join('\n'), /\nBoard not read: .*not a database/);
    } finally {
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    }
});
