/**
 * A field name a command does not take is refused with the names it takes, through the real CLI: a misspelt
 * `findings` or `id` would otherwise be dropped, and a verdict cannot be given twice (docs/board.md, Input names).
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { fileURLToPath } from 'url';

import { createBoard } from '../../src/board/core/service.js';
import { createSqliteStore } from '../../src/board/store/sqlite/index.js';
import { INPUT_FIELDS, checkInput } from '../../src/commands/api/input-fields.js';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));
const hasSqlite = await import('node:sqlite').then(() => true, () => false);
const needsSqlite = hasSqlite ? {} : { skip: 'node:sqlite needs Node >= 22.13' };
const ROSTER = [{ name: 'pm', role: 'orchestrator' }, { name: 'core', role: 'worker' }, { name: 'rv', role: 'worker' }];
const COMMIT = '1'.repeat(40);

function run(base, args, worker) {
    const env = { ...process.env, MY_TEAM_STATE_ROOT_BASE: base };
    for (const k of ['MY_TEAM_WORKER', 'OMC_TEAM_WORKER', 'MY_TEAM_STATE_ROOT', 'TMUX', 'TMUX_PANE']) delete env[k];
    if (worker) env.MY_TEAM_WORKER = `bt/${worker}`;
    return spawnSync(process.execPath, [MY_TEAM, 'api', ...args], { env, encoding: 'utf-8' });
}
const cli = (base, command, input, worker) => {
    const r = run(base, [command, '--input', JSON.stringify(input), '--json'], worker);
    return { code: r.status, err: r.stderr, json: JSON.parse(r.stdout) };
};

/** A board team `bt` whose T1 of core waits for rv's verdict. */
async function world(t) {
    const base = mkdtempSync(join(tmpdir(), 'mt-fields-'));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const root = join(base, 'bt');
    mkdirSync(root);
    writeFileSync(join(root, 'manifest.json'), JSON.stringify({
        team_name: 'bt', state_root: root, session_name: 'none:0', board: { store: 'sqlite' },
        workers: ROSTER.map((w) => ({ ...w, agent_type: 'claude', pane_id: '%999', cwd: base })),
    }));
    const store = createSqliteStore(join(root, 'board.db'));
    await store.open();
    const as = (actor) => createBoard({ store, roster: () => ROSTER, actor, now: () => new Date().toISOString(),
        git: { range: async () => ({ ancestor: true, commits: [COMMIT] }) } });
    await as('pm').add({ id: 'T1', title: 'one', assignee: 'core', reviewer: 'rv', ticket: '/t.md', constraints: 'c', base: '0'.repeat(40) });
    await as('core').take({ id: 'T1' });
    await as('core').land({ id: 'T1', repo: '/r', commit: COMMIT, check: { cmd: 'npm test', result: '1/1' }, focus: ['f'], unverified: [], report: '/r.md' });
    await store.close();
    return base;
}
const verdict = { landing: 'T1#1', verdict: 'approve', verified_commit: COMMIT, report: '/R.md', rerun: { cmd: 'npm test', result: '1/1 passed' } };
const finding = { code: 'M1', severity: 'must', summary: 's', repro: 'r' };

test('a misspelt field is refused with the names the command takes, and nothing is recorded', needsSqlite, async (t) => {
    const base = await world(t);
    const bad = cli(base, 'board-verdict', { ...verdict, finding: [finding] }, 'rv');
    assert.deepEqual([bad.code, bad.json.code], [1, 'invalid']);
    assert.match(bad.json.message, /board-verdict does not take finding\b.*takes .*\bfindings\b/);
    const family = cli(base, 'board-status', { task: 'T1' }, 'rv').json;
    assert.deepEqual([family.root.state, family.verdicts], ['review', []], 'the verdict can still be given');

    const note = cli(base, 'board-note', { task: 'T1', body: 'b' }, 'core');
    assert.deepEqual([note.code, note.json.code], [1, 'invalid']);
    assert.match(note.json.message, /does not take task; it takes .*\bid\b/);
    assert.deepEqual(cli(base, 'board-status', { task: 'T1' }, 'rv').json.notes, []);

    const status = cli(base, 'board-status', { decision: 'D#1' }, 'pm');
    assert.match(status.json.message, /board-status does not take decision; it takes .*task, open/);
});

test('the names inside check, rerun and findings are checked too, and the message says where', needsSqlite, async (t) => {
    const base = await world(t);
    const refused = (command, input, worker, re) => {
        const r = cli(base, command, input, worker);
        assert.deepEqual([r.code, r.json.code], [1, 'invalid'], JSON.stringify(input));
        assert.match(r.json.message, re);
    };
    refused('board-verdict', { ...verdict, rerun: { ...verdict.rerun, failure: ['a'] } }, 'rv', /board-verdict rerun does not take failure; it takes cmd, result, counts, failures, excused/);
    refused('board-verdict', { ...verdict, rerun: { ...verdict.rerun, counts: { pass: 1, fail: 0, skipped: 3 } } }, 'rv', /rerun counts does not take skipped; it takes pass, fail, skip/);
    refused('board-verdict', { ...verdict, findings: [finding, { ...finding, code: 'M2', file: 'a.js' }] }, 'rv', /findings does not take file; it takes code, severity, summary, repro/);
    const land = { id: 'T1', commit: COMMIT, check: { cmd: 'c', result: '1/1', count: {} }, focus: ['f'], unverified: [], report: '/r.md' };
    refused('board-land', land, 'core', /board-land check does not take count; it takes cmd, result, counts, failures, excused/);
});

test('every command that reads the board or a document has its names in the table, and refuses one that is not there', (t) => {
    const base = mkdtempSync(join(tmpdir(), 'mt-fields-all-'));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const help = run(base, ['--help']).stdout;
    const commands = [...help.matchAll(/^ {2}((?:board|doc|goal|review)-[a-z-]+) /gm)].map((m) => m[1]);
    assert.ok(commands.length > 20, `commands read from --help: ${commands}`);
    assert.deepEqual(commands.sort(), Object.keys(INPUT_FIELDS).sort());
    for (const command of commands) {
        assert.throws(() => checkInput(command, { team_name: 'x', no_such: 1 }), (err) => err.code === 'invalid' && err.message.includes(`${command} does not take no_such`), command);
    }
});

test('what control-tower and the pre-push hook send is taken', () => {
    for (const [command, input] of [
        ['board-status', { team_name: 'x', task: 'T1' }], ['goal-order', { team_name: 'x' }], ['doc-format', { kind: 'decision' }],
        ['board-answer', { team_name: 'x', by: 'user', id: 'T1:1', chosen: 'A', answer: 'a' }],
        ['board-pushable', { team_name: 'x', repo: '/r', commit: COMMIT, upstream: COMMIT, baseline: COMMIT }],
        ['board-pushable', { team_name: 'x', repo: '/r', commit: COMMIT, remote: 'origin' }],
    ]) assert.doesNotThrow(() => checkInput(command, input), command);
});

test('an input that is no JSON object is refused as one, not by a Node error', (t) => {
    const base = mkdtempSync(join(tmpdir(), 'mt-fields-obj-'));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    for (const input of [null, ['T1'], 'T1']) {
        const r = cli(base, 'board-status', input);
        assert.deepEqual([r.code, r.json.code], [1, 'invalid'], JSON.stringify(input));
        assert.match(r.json.message, /must be a JSON object/);
    }
});

test('board-status takes open as true or false only: "true" would give the whole board', needsSqlite, async (t) => {
    const base = await world(t);
    for (const open of ['true', 1, null]) {
        const r = cli(base, 'board-status', { open }, 'pm');
        assert.deepEqual([r.code, r.json.code], [1, 'invalid'], JSON.stringify(open));
        assert.match(r.json.message, /open must be true or false/);
    }
    assert.equal(cli(base, 'board-status', { open: false }, 'pm').code, 0);
});
