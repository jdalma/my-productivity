/**
 * `my-team api guide --topic review|pm`: the reviewer's and pm's board rules, read right before that work instead of
 * at boot. The text is the one the overlay generator makes for that worker's role, so it has one source; a board
 * command these rules govern names the topic when it refuses.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { fileURLToPath } from 'url';

import { generateGuide } from '../../src/lib/worker-bootstrap.js';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));

function team(t, extra = {}) {
    const base = mkdtempSync(join(tmpdir(), 'mt-guide-'));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const root = join(base, 'gt');
    mkdirSync(root, { recursive: true });
    writeFileSync(join(root, 'manifest.json'), JSON.stringify({
        team_name: 'gt', state_root: root, session_name: 'my-team-gt-x:0', board: { store: 'sqlite' }, solo: false, ...extra,
        workers: [{ name: 'pm', role: 'orchestrator' }, { name: 'core', role: 'worker' }].map((w) => ({ ...w, agent_type: 'claude', pane_id: '%999' })),
    }));
    return base;
}

function run(base, args, worker) {
    // HOME is the temp folder, so the guide reads that folder's worker presets, never the user's
    const env = { ...process.env, MY_TEAM_STATE_ROOT_BASE: base, HOME: base };
    for (const k of ['MY_TEAM_WORKER', 'OMC_TEAM_WORKER', 'MY_TEAM_STATE_ROOT', 'TMUX', 'TMUX_PANE']) delete env[k];
    if (worker) env.MY_TEAM_WORKER = worker;
    const r = spawnSync(process.execPath, [MY_TEAM, 'api', ...args], { env, encoding: 'utf-8' });
    let json = null;
    try { json = JSON.parse(r.stdout); } catch { /* not JSON */ }
    return { code: r.status, out: r.stdout, json, err: r.stderr };
}

test('guide prints the text the overlay generator makes for the worker\'s role, with the team filled in', (t) => {
    const base = team(t);
    const review = run(base, ['guide', '--topic', 'review'], 'gt/core');
    assert.equal(review.code, 0, review.err);
    assert.equal(review.out, `${generateGuide('review', { teamName: 'gt', workerRole: 'worker' })}\n`);
    assert.match(review.out, /"Reviewing a landing"[\s\S]*board-verdict/);

    const pm = run(base, ['guide', '--topic', 'pm', '--json'], 'gt/pm');
    assert.equal(pm.code, 0, pm.err);
    assert.deepEqual(pm.json, { ok: true, topic: 'pm', guide: generateGuide('pm', { teamName: 'gt', workerRole: 'orchestrator' }) });
    assert.match(pm.json.guide, /~\/\.my-team\/docs\/gt\/goals\//);
    assert.match(pm.json.guide, /the four conditions in Delegation discipline/, 'an orchestrator has Delegation discipline');
});

test('guide of a solo team spells out what the solo dev has no Delegation discipline for', (t) => {
    const base = team(t, { solo: true });
    const pm = run(base, ['guide', '--topic', 'pm'], 'gt/pm');
    assert.equal(pm.code, 0, pm.err);
    assert.doesNotMatch(pm.out, /Delegation discipline/);
    assert.match(pm.out, /expensive to undo \(a DB migration/);
});

test('guide of a team whose manifest does not say solo spells it out too: its pm may be a solo dev started before', (t) => {
    const base = team(t, { solo: undefined });
    const pm = run(base, ['guide', '--topic', 'pm'], 'gt/pm');
    assert.equal(pm.code, 0, pm.err);
    assert.doesNotMatch(pm.out, /Delegation discipline/);
    assert.match(pm.out, /expensive to undo \(a DB migration/);
});

test('guide from the user\'s shell takes --team; an unknown topic or no team is refused with what to give', (t) => {
    const base = team(t);
    assert.match(run(base, ['guide', '--topic', 'review', '--team', 'gt']).out, /^As a reviewer/);
    const bad = run(base, ['guide', '--topic', 'nope', '--json'], 'gt/core');
    assert.equal(bad.code, 1);
    assert.equal(bad.json.code, 'invalid');
    assert.match(bad.json.message, /topic is one of review, pm/);
    assert.match(run(base, ['guide', '--topic', 'pm', '--json']).json.message, /team_name is required[^\n]*--team/);
});

test('a refused board command of the reviewer or of pm names the guide to read; pm\'s guide is not offered to a worker', (t) => {
    const base = team(t);
    const verdict = run(base, ['board-verdict', '--input', JSON.stringify({}), '--json'], 'gt/core');
    assert.equal(verdict.code, 1);
    assert.equal(verdict.json.guide, 'my-team api guide --topic review');
    assert.match(verdict.err, /the rules of this command: my-team api guide --topic review/);

    const pmAdd = run(base, ['board-add', '--input', JSON.stringify({ title: '' }), '--json'], 'gt/pm');
    assert.equal(pmAdd.code, 1);
    assert.equal(pmAdd.json.guide, 'my-team api guide --topic pm');

    const workerAdd = run(base, ['board-add', '--input', JSON.stringify({ title: 'x', single: true }), '--json'], 'gt/core');
    assert.equal(workerAdd.code, 1);
    assert.equal(workerAdd.json.guide, undefined);
    assert.doesNotMatch(workerAdd.err, /guide --topic/);

    const take = run(base, ['board-take', '--input', JSON.stringify({ id: 'T404' }), '--json'], 'gt/core');
    assert.equal(take.code, 1);
    assert.equal(take.json.guide, undefined, 'a worker\'s own command has no guide');
});

test('only a rule\'s refusal names the guide: not-found and a bad --input do not', (t) => {
    const base = team(t);
    const missing = run(base, ['board-verdict', '--input', JSON.stringify({ landing: 'T1#1', verdict: 'approve' }), '--json'], 'gt/core');
    assert.equal(missing.json.code, 'not-found');
    assert.equal(missing.json.guide, undefined);
    const badJson = run(base, ['board-add', '--input', '{not json', '--json'], 'gt/pm');
    assert.equal(badJson.code, 1);
    assert.equal(badJson.json.guide, undefined);
    assert.doesNotMatch(badJson.err, /guide --topic/);
});

test('in the user\'s shell the guide a refusal names carries --team, and runs as named', (t) => {
    const base = team(t);
    const refused = run(base, ['board-add', '--input', JSON.stringify({ team_name: 'gt', by: 'pm', title: '' }), '--json']);
    assert.equal(refused.code, 1);
    assert.equal(refused.json.guide, 'my-team api guide --topic pm --team gt');
    const named = run(base, refused.json.guide.split(' ').slice(2));
    assert.equal(named.code, 0, named.err);
    assert.match(named.out, /^As pm:/);
});

test('pm guide lists the worker presets of ~/.my-team/workers by name and description; a broken one is a warning', (t) => {
    const base = team(t);
    const presets = join(base, '.my-team', 'workers');
    mkdirSync(presets, { recursive: true });
    writeFileSync(join(presets, 'infra.json'), JSON.stringify({ agent_type: 'claude', description: 'read-only cloud and log lookups', extra_prompt: 'x' }));
    writeFileSync(join(presets, 'db.json'), JSON.stringify({ agent_type: 'claude', description: 'read-only DB schema lookups', extra_prompt: 'x' }));
    writeFileSync(join(presets, 'broken.json'), '{not json');
    writeFileSync(join(presets, 'notes.txt'), 'not a preset');

    const pm = run(base, ['guide', '--topic', 'pm', '--json'], 'gt/pm');
    assert.equal(pm.code, 0, pm.err);
    assert.match(pm.json.guide, /\nWorker presets \(~\/\.my-team\/workers\/<name>\.json[^\n]*\n- db: read-only DB schema lookups\n- infra: read-only cloud and log lookups$/);
    assert.doesNotMatch(pm.json.guide, /broken|notes/);
    assert.deepEqual(pm.json.warnings, ['worker preset broken.json is not JSON: left out of the list']);
    assert.match(run(base, ['guide', '--topic', 'pm'], 'gt/pm').err, /warning: worker preset broken\.json/);

    const review = run(base, ['guide', '--topic', 'review', '--json'], 'gt/core');
    assert.doesNotMatch(review.json.guide, /Worker presets/);
    assert.equal(review.json.warnings, undefined);
});

test('pm guide has no preset list when ~/.my-team/workers is missing or empty', (t) => {
    const base = team(t);
    assert.doesNotMatch(run(base, ['guide', '--topic', 'pm'], 'gt/pm').out, /Worker presets/);
    mkdirSync(join(base, '.my-team', 'workers'), { recursive: true });
    const empty = run(base, ['guide', '--topic', 'pm', '--json'], 'gt/pm');
    assert.doesNotMatch(empty.json.guide, /Worker presets/);
    assert.equal(empty.json.warnings, undefined);
});
