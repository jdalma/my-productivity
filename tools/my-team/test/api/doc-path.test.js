/**
 * `my-team api doc-path` through the real CLI: the standard path of a team document, by kind.
 * The state base is <tmp>/sessions, so documents live in <tmp>/docs/<team>, never the user's.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { existsSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { fileURLToPath } from 'url';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));

function docs(t, team = 'demo') {
    const top = realpathSync(mkdtempSync(join(tmpdir(), 'mt-doc-path-')));
    t.after(() => rmSync(top, { recursive: true, force: true }));
    const run = (input, worker) => {
        const env = { ...process.env, MY_TEAM_STATE_ROOT_BASE: join(top, 'sessions') };
        for (const k of ['MY_TEAM_WORKER', 'OMC_TEAM_WORKER', 'MY_TEAM_STATE_ROOT', 'TMUX', 'TMUX_PANE']) delete env[k];
        if (worker) env.MY_TEAM_WORKER = worker;
        const r = spawnSync(process.execPath, [MY_TEAM, 'api', 'doc-path', '--input', JSON.stringify(input), '--json'], { env, encoding: 'utf-8' });
        return { code: r.status, err: r.stderr, json: JSON.parse(r.stdout) };
    };
    return { root: join(top, 'docs', team), run, path: (input) => run({ team_name: team, ...input }).json.path };
}

const today = () => { const d = new Date(); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; };

test('a ticket path is tickets/<task>-<slug>.md; the folder is made, the file is not, and no manifest is needed', (t) => {
    const { root, run } = docs(t);
    const r = run({ team_name: 'demo', kind: 'ticket', task: 'T3', slug: 'doc-path' });
    assert.equal(r.code, 0, r.err);
    assert.deepEqual(r.json, { ok: true, kind: 'ticket', path: join(root, 'tickets', 'T3-doc-path.md') });
    assert.equal(existsSync(join(root, 'tickets')), true);
    assert.equal(existsSync(r.json.path), false);
});

test('a report and a review report take the next number of their task: the same path until a file is written there', (t) => {
    const { root, path } = docs(t);
    assert.equal(path({ kind: 'report', task: 'T3' }), join(root, 'reports', 'T3-1.md'));
    assert.equal(path({ kind: 'report', task: 'T3' }), join(root, 'reports', 'T3-1.md'), 'nothing written yet');
    writeFileSync(join(root, 'reports', 'T3-1.md'), 'r');
    writeFileSync(join(root, 'reports', 'T30-7.md'), 'another task');
    assert.equal(path({ kind: 'report', task: 'T3' }), join(root, 'reports', 'T3-2.md'));
    assert.equal(path({ kind: 'review', task: 'T3a' }), join(root, 'reviews', 'T3a-review-1.md'));
    writeFileSync(join(root, 'reviews', 'T3a-review-4.md'), 'r');
    assert.equal(path({ kind: 'review', task: 'T3a' }), join(root, 'reviews', 'T3a-review-5.md'), 'after the largest number in use');
});

test('a task id board-add takes is one doc-path takes, with its own numbers', (t) => {
    const { root, path, run } = docs(t);
    assert.equal(path({ kind: 'ticket', task: 'api-parser', slug: 'x' }), join(root, 'tickets', 'api-parser-x.md'));
    assert.equal(path({ kind: 'report', task: 'v1.2_a' }), join(root, 'reports', 'v1.2_a-1.md'));
    writeFileSync(join(root, 'reports', 'v1x2_a-6.md'), 'another task');
    writeFileSync(join(root, 'reports', 'v1.2_a-2.md'), 'r');
    assert.equal(path({ kind: 'report', task: 'v1.2_a' }), join(root, 'reports', 'v1.2_a-3.md'));
    for (const task of ['../x', 'a/b', '.a', 'T1:2', `T${'1'.repeat(32)}`]) assert.equal(run({ team_name: 'demo', kind: 'report', task }).json.code, 'invalid', task);
});

test('analysis and closeout paths start with the date; notes is a folder, or a file with a slug', (t) => {
    const { root, path } = docs(t);
    assert.equal(path({ kind: 'analysis', slug: 'artifact-paths' }), join(root, 'analysis', `${today()}-artifact-paths.md`));
    assert.equal(path({ kind: 'closeout', slug: 'dev-DONE' }), join(root, 'closeouts', `${today()}-dev-DONE.md`));
    assert.equal(path({ kind: 'notes' }), join(root, 'notes'));
    assert.equal(existsSync(join(root, 'notes')), true);
    assert.equal(path({ kind: 'notes', slug: '질문-1' }), join(root, 'notes', '질문-1.md'));
});

test('a worker leaves team_name out; a worker of another team is refused', (t) => {
    const { root, run } = docs(t);
    assert.equal(run({ kind: 'notes' }, 'demo/dev').json.path, join(root, 'notes'));
    const other = run({ team_name: 'demo', kind: 'notes' }, 'other/dev');
    assert.deepEqual([other.code, other.json.code], [1, 'forbidden']);
});

test('what the path needs is said when it is missing or cannot be part of a file name', (t) => {
    const { root, run } = docs(t);
    const refused = (input, re) => {
        const r = run({ team_name: 'demo', ...input });
        assert.deepEqual([r.code, r.json.code], [1, 'invalid'], JSON.stringify(input));
        assert.match(r.json.message, re);
    };
    refused({ kind: 'memo' }, /kind is one of ticket, report, review, analysis, closeout, notes/);
    refused({ kind: 'report' }, /task is required/);
    refused({ kind: 'report', task: '3' }, /task is a task id/);
    refused({ kind: 'ticket', task: 'T3' }, /slug is required/);
    refused({ kind: 'analysis', slug: '../x' }, /slug/);
    refused({ kind: 'analysis', slug: 'a/b' }, /slug/);
    refused({ team_name: '../x', kind: 'notes' }, /Invalid team name/);
    refused({ team_name: undefined, kind: 'notes' }, /team_name is required/);
    assert.equal(existsSync(root), false, 'a refused call makes no folder');
});
