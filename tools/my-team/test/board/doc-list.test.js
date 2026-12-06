/**
 * `my-team api doc-list` through the real CLI: a team's documents, each with the board entries that point at it.
 * The state base is <tmp>/sessions, so documents live in <tmp>/docs/<team>, never the user's.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { dirname, join } from 'path';
import { fileURLToPath } from 'url';

import { createBoard } from '../../src/board/core/service.js';
import { createSqliteStore } from '../../src/board/store/sqlite/index.js';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));
const hasSqlite = await import('node:sqlite').then(() => true, () => false);
const needsSqlite = hasSqlite ? {} : { skip: 'node:sqlite needs Node >= 22.13' };
const ROSTER = [{ name: 'pm', role: 'orchestrator' }, { name: 'core', role: 'worker' }, { name: 'rv', role: 'worker' }];
const H = (c) => c.repeat(40);

function team(t, name, { manifest = true, board = { store: 'sqlite' } } = {}) {
    const top = realpathSync(mkdtempSync(join(tmpdir(), 'mt-doc-list-')));
    t.after(() => rmSync(top, { recursive: true, force: true }));
    const base = join(top, 'sessions'), root = join(base, name), docs = join(top, 'docs', name);
    if (manifest) {
        mkdirSync(root, { recursive: true });
        writeFileSync(join(root, 'manifest.json'), JSON.stringify({
            team_name: name, state_root: root, session_name: `my-team-${name}-x:0`,
            workers: ROSTER.map((w) => ({ name: w.name, role: w.role, agent_type: 'claude', pane_id: '%999' })),
            ...(board ? { board } : {}),
        }));
    }
    const file = (rel) => { mkdirSync(dirname(join(docs, rel)), { recursive: true }); writeFileSync(join(docs, rel), 'x'); return join(docs, rel); };
    const run = (input = { team_name: name }) => {
        const env = { ...process.env, MY_TEAM_STATE_ROOT_BASE: base };
        for (const k of ['MY_TEAM_WORKER', 'OMC_TEAM_WORKER', 'MY_TEAM_STATE_ROOT', 'TMUX', 'TMUX_PANE']) delete env[k];
        const r = spawnSync(process.execPath, [MY_TEAM, 'api', 'doc-list', '--input', JSON.stringify(input), '--json'], { env, encoding: 'utf-8' });
        return { code: r.status, err: r.stderr, json: JSON.parse(r.stdout) };
    };
    return { root, docs, file, run };
}

test('each file names the board entries that point at it; a file none points at is unreferenced', needsSqlite, async (t) => {
    const { root, docs, file, run } = team(t, 'd1');
    const ticket = file('tickets/T1-x.md'), report = file('reports/T1-1.md'), review = file('reviews/T1-review-1.md');
    const asked = file('analysis/2026-01-01-why.md');
    file('notes/question.md'); file('reports/T1-assets/shot.png'); file('.DS_Store'); file('spikes/.build/debug/x.o');

    const store = createSqliteStore(join(root, 'board.db'));
    await store.open();
    let tick = 0;
    const as = (actor) => createBoard({ store, roster: () => ROSTER, actor, now: () => new Date(Date.UTC(2026, 0, 1, 0, 0, tick++)).toISOString(),
        git: { range: async (repo, base, commit) => ({ ancestor: true, commits: [commit] }) } });
    await as('pm').add({ id: 'T1', title: 't', assignee: 'core', reviewer: 'rv', ticket, base: H('0'), single: true });
    // a ticket outside the folder, one that is a relative path, and a report that is text: none is a file here
    await as('pm').add({ id: 'T2', title: 't', assignee: 'core', reviewer: 'rv', ticket: '/elsewhere/T2.md', base: H('0'), single: true });
    await as('pm').add({ id: 'T3', title: 't', assignee: 'core', reviewer: 'rv', ticket: 'notes/question.md', base: H('0'), single: true });
    await as('core').take({ id: 'T1' });
    const landed = await as('core').land({ id: 'T1', commit: H('1'), repo: '/r', check: { cmd: 'c', result: 'ok' }, focus: ['f'], report, review_report: review, unverified: [] });
    await as('rv').verdict({ landing: landed.landing.id, verdict: 'changes', verified_commit: H('1'), report: review, rerun: { cmd: 'c', result: 'ok' },
        findings: [{ code: 'M1', severity: 'must', summary: 's', repro: 'r' }] });
    await as('core').take({ id: 'T1' });
    await as('core').land({ id: 'T1', commit: H('2'), repo: '/r', check: { cmd: 'c', result: 'ok' }, focus: ['f'], report: 'done, see the commit', unverified: [] });
    await as('core').ask({ question: 'A or B?', context: 'c', options: [{ label: 'A', pros: ['p'], cons: ['c'] }, { label: 'B', pros: ['p'], cons: ['c'] }],
        recommendation: { option: 'A', reason: 'r' }, impact: 'i', refs: [`${asked}:12`, 'src/x.js:3'], tasks: ['T1'] });
    await store.close();

    const r = run();
    assert.equal(r.code, 0, r.err);
    assert.deepEqual(r.json, {
        ok: true, root: docs, board: true, unreferenced: 2,
        files: [
            { path: asked, refs: [{ field: 'decision', decision: 'D#1' }], unreferenced: false },
            { path: join(docs, 'notes/question.md'), refs: [], unreferenced: true },
            { path: report, refs: [{ field: 'report', task: 'T1' }], unreferenced: false },
            { path: join(docs, 'reports/T1-assets/shot.png'), refs: [], unreferenced: true },
            { path: review, refs: [{ field: 'review_report', task: 'T1' }, { field: 'review', task: 'T1' }], unreferenced: false },
            { path: ticket, refs: [{ field: 'ticket', task: 'T1' }], unreferenced: false },
        ],
    });
});

test('a team with no board, or with no manifest at all, lists its files with every one unreferenced', (t) => {
    for (const [name, options] of [['d2', { board: null }], ['d3', { manifest: false }]]) {
        const { docs, file, run } = team(t, name, options);
        const note = file('notes/a.md');
        assert.deepEqual(run().json, { ok: true, root: docs, board: false, unreferenced: 1, files: [{ path: note, refs: [], unreferenced: true }] });
    }
});

test('skip leaves out folders directly under the documents folder', (t) => {
    const { docs, file, run } = team(t, 'd6', { manifest: false });
    const note = file('notes/a.md');
    file('spikes/app/node_modules/x/index.js'); file('notes/spikes/kept.md');
    assert.deepEqual(run({ team_name: 'd6', skip: ['spikes'] }).json.files.map((f) => f.path), [note, join(docs, 'notes/spikes/kept.md')]);
    const bad = run({ team_name: 'd6', skip: 'spikes' });
    assert.deepEqual([bad.code, bad.json.code], [1, 'invalid']);
});

test('no documents folder: no files; a worker of another team is refused', (t) => {
    const { docs, run } = team(t, 'd4', { manifest: false });
    assert.deepEqual(run().json, { ok: true, root: docs, board: false, unreferenced: 0, files: [] });
    const env = { ...process.env, MY_TEAM_WORKER: 'elsewhere/dev' };
    const r = spawnSync(process.execPath, [MY_TEAM, 'api', 'doc-list', '--input', '{"team_name":"d4"}', '--json'], { env, encoding: 'utf-8' });
    assert.deepEqual([r.status, JSON.parse(r.stdout).code], [1, 'forbidden']);
});
