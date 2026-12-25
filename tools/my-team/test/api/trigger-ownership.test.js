/**
 * A notice types into a pane only while that pane is still the recipient's (T63e1, R70 R1). A manifest goes
 * stale: after a team stops or tmux restarts, its pane ids can belong to another team's panes. Before the
 * trigger, the pane's session and @worker_name must match the manifest's session and the recipient; when
 * they do not, or tmux cannot say, nothing is typed and the message waits in the mailbox, with a warning.
 * send-message and the board's notices go through the same check.
 *
 * On a tmux server of this file's own (under the run's -L server): panes record what is typed into them.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { runApiSendMessage } from '../../src/commands/api/send-message.js';
import { boardFor } from '../../src/board/compose.js';
import { createMemoryStore } from '../../src/board/store/memory/index.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';
import { runStatus } from '../../src/commands/status.js';
import { fakeCli, waitForFakeCli } from '../lib/fake-cli.js';

if (process.env.MY_TEAM_TEST_TMUX) {
    const own = `${process.env.MY_TEAM_TEST_TMUX}-owner`;
    process.env.MY_TEAM_TEST_TMUX = own;
    // open to the end: a server whose last session closes exits, and a session made at that moment fails
    tmuxExec(['new-session', '-d', '-s', 'keep', 'exec cat'], { stdio: 'pipe' });
    test.after(() => {
        try { tmuxExec(['kill-server'], { stdio: 'pipe' }); } catch { /* none */ }
        rmSync(`/tmp/tmux-${process.getuid()}/${own}`, { force: true });
    });
}

/** A session with one pane tagged as `worker`; returns its pane id and what has been typed into it. */
function pane(t, base, session, worker, command = fakeCli) {
    const log = join(base, `${session}.typed`);
    tmuxExec(['new-session', '-d', '-s', session, command(log)], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', session], { stdio: 'pipe' }); } catch { /* gone */ } });
    const id = tmuxExec(['display-message', '-p', '-t', session, '#{pane_id}'], { stdio: 'pipe' }).trim();
    tmuxExec(['set-option', '-p', '-t', id, '@worker_name', worker], { stdio: 'pipe' });
    if (command === fakeCli) waitForFakeCli([id]);
    return { id, typed: () => (existsSync(log) ? readFileSync(log, 'utf-8').split('\n').filter(Boolean) : []) };
}

function team(t, { session, workers }) {
    const base = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-')));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const root = join(base, 'own-team');
    mkdirSync(join(root, 'mailbox'), { recursive: true });
    const manifest = { team_name: 'own-team', state_root: root, session_name: `${session}:0`, board: { store: 'memory' }, workers };
    writeFileSync(join(root, 'manifest.json'), JSON.stringify(manifest));
    const savedBase = process.env.MY_TEAM_STATE_ROOT_BASE;
    process.env.MY_TEAM_STATE_ROOT_BASE = base;
    t.after(() => {
        if (savedBase === undefined) delete process.env.MY_TEAM_STATE_ROOT_BASE; else process.env.MY_TEAM_STATE_ROOT_BASE = savedBase;
        delete process.env.MY_TEAM_STATE_ROOT;
    });
    const spool = (w) => (existsSync(join(root, 'incoming-spool', w)) ? readdirSync(join(root, 'incoming-spool', w)).length : 0);
    return { base, root, manifest, spool };
}

const env = {};

test('a manifest pane id that now belongs to another team\'s pane: nothing typed there, the message in the mailbox, a warning', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const mine = pane(t, scratch, 'own-session', 'alice');
    const theirs = pane(t, scratch, 'other-team-session', 'bob');
    const { spool, root } = team(t, { session: 'own-session', workers: [{ name: 'alice', pane_id: mine.id }, { name: 'bob', pane_id: theirs.id }] });

    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'hello' }, { env });
    assert.equal(r.ok, true);
    assert.deepEqual(theirs.typed(), [], 'the other team\'s pane got nothing');
    assert.equal(spool('bob'), 1, 'the message waits in bob\'s mailbox');
    assert.match(r.warning ?? '', /not typed/);

    // R70a R1: the refusal is on the team's timeline, and status shows bob's mail as stuck
    const lines = readFileSync(join(root, 'events.jsonl'), 'utf-8').trim().split('\n').map((l) => JSON.parse(l));
    const refused = lines.filter((e) => e.type === 'trigger-refused');
    assert.equal(refused.length, 1);
    // T65: the message first, then the refusal of its trigger, as monitor reads them
    assert.deepEqual(lines.map((e) => e.type), ['message', 'trigger-refused']);
    assert.deepEqual([refused[0].team, refused[0].worker, refused[0].to, refused[0].pane], ['own-team', 'alice', 'bob', theirs.id]);
    assert.match(refused[0].reason, /not bob's/);
    const out = [];
    const log = console.log;
    console.log = (x) => out.push(String(x));
    try { await runStatus({ team: 'own-team', json: true }); } finally { console.log = log; }
    assert.equal(JSON.parse(out.join('\n')).workers.find((w) => w.name === 'bob').spool, 1);
});

test('a pane in the team\'s own session that now carries another worker\'s name: nothing typed (a split-pane team\'s case)', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const mine = pane(t, scratch, 'own-session5', 'alice');
    const otherPane = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', 'own-session5', fakeCli(join(scratch, 'carol5.typed'))], { stdio: 'pipe' }).trim();
    tmuxExec(['set-option', '-p', '-t', otherPane, '@worker_name', 'carol'], { stdio: 'pipe' });
    const { spool } = team(t, { session: 'own-session5', workers: [{ name: 'alice', pane_id: mine.id }, { name: 'bob', pane_id: otherPane }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'x' }, { env });
    assert.equal(existsSync(join(scratch, 'carol5.typed')), false, 'carol\'s pane got nothing');
    assert.equal(spool('bob'), 1);
    assert.match(r.warning ?? '', /not typed/);
});

test('a pane that is gone, or a manifest without a session: nothing typed, the message kept, a warning', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const mine = pane(t, scratch, 'own-session2', 'alice');
    const { spool, root, manifest } = team(t, { session: 'own-session2', workers: [{ name: 'alice', pane_id: mine.id }, { name: 'bob', pane_id: '%9999' }] });
    const gone = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'x' }, { env });
    assert.equal(spool('bob'), 1);
    assert.match(gone.warning ?? '', /not typed/);

    delete manifest.session_name;
    manifest.workers[1].pane_id = mine.id;
    writeFileSync(join(root, 'manifest.json'), JSON.stringify(manifest));
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'bob', to_worker: 'alice', body: 'y' }, { env });
    assert.deepEqual(mine.typed(), [], 'no session to check against: no trigger');
    assert.equal(spool('alice'), 1);
    assert.match(r.warning ?? '', /not typed/);
});

test('the team\'s own pane still gets the trigger, with no warning', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const alice = pane(t, scratch, 'own-session3', 'alice');
    const bobPane = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', 'own-session3', fakeCli(join(scratch, 'bob3.typed'))], { stdio: 'pipe' }).trim();
    tmuxExec(['set-option', '-p', '-t', bobPane, '@worker_name', 'bob'], { stdio: 'pipe' });
    waitForFakeCli([bobPane]);
    const { spool } = team(t, { session: 'own-session3', workers: [{ name: 'alice', pane_id: alice.id }, { name: 'bob', pane_id: bobPane }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'hi' }, { env });
    assert.equal(r.warning, undefined, r.warning);
    assert.equal(spool('bob'), 1);
    const typed = readFileSync(join(scratch, 'bob3.typed'), 'utf-8').split('\n').filter(Boolean);
    assert.deepEqual(typed, ['new-message:alice']);
});

test('board notices take the same check, and leave process.env as it was (R70 L3)', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const mine = pane(t, scratch, 'own-session4', 'pm');
    const theirs = pane(t, scratch, 'other-team-session4', 'core');
    const { manifest, spool } = team(t, { session: 'own-session4', workers: [{ name: 'pm', role: 'orchestrator', pane_id: mine.id }, { name: 'core', role: 'worker', pane_id: theirs.id }] });
    const before = process.env.MY_TEAM_STATE_ROOT;
    const roster = manifest.workers.map((w) => ({ name: w.name, role: w.role }));
    const r = await boardFor({ store: createMemoryStore(), roster, manifest, actor: 'pm' }).add({ id: 'T1', title: 't', assignee: 'core' });
    assert.equal(r.ok, true);
    assert.deepEqual(theirs.typed(), []);
    assert.equal(spool('core'), 1);
    assert.match(r.warning ?? '', /not typed/);
    assert.equal(process.env.MY_TEAM_STATE_ROOT, before);
    const events = readFileSync(join(manifest.state_root, 'events.jsonl'), 'utf-8').trim().split('\n').map((l) => JSON.parse(l));
    const refused = events.filter((e) => e.type === 'trigger-refused');
    assert.deepEqual(refused.map((e) => [e.worker, e.to]), [['pm', 'core']], 'board notices log their refusals too');
    assert.deepEqual(events.map((e) => e.type), ['board', 'trigger-refused'], 'T65: the board change first, then its notice\'s refusal');
});

test('a pane whose CLI has ended, with only the shell left: nothing typed, the reason in the warning, the timeline and status', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const alice = pane(t, scratch, 'own-session10', 'alice');
    const bobPane = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', 'own-session10', 'exec /bin/sh'], { stdio: 'pipe' }).trim();
    tmuxExec(['set-option', '-p', '-t', bobPane, '@worker_name', 'bob'], { stdio: 'pipe' });
    const { spool, root } = team(t, { session: 'own-session10', workers: [{ name: 'alice', pane_id: alice.id }, { name: 'bob', pane_id: bobPane }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'x' }, { env });
    assert.doesNotMatch(tmuxExec(['capture-pane', '-p', '-t', bobPane], { stdio: 'pipe' }), /new-message/, 'the shell was given no command');
    assert.equal(spool('bob'), 1);
    assert.match(r.warning ?? '', /not typed .*only a shell \(\w+\) runs/);
    const events = readFileSync(join(root, 'events.jsonl'), 'utf-8').trim().split('\n').map((l) => JSON.parse(l));
    assert.deepEqual(events.map((e) => e.type), ['message', 'trigger-refused']);
    assert.match(events[1].reason, /only a shell/);

    const status = async (json) => {
        const out = [], log = console.log;
        console.log = (x) => out.push(String(x));
        try { await runStatus({ team: 'own-team', json }); } finally { console.log = log; }
        return out.join('\n');
    };
    const workers = JSON.parse(await status(true)).workers;
    assert.deepEqual(workers.map((w) => [w.name, w.alive, w.cli_running]), [['alice', true, true], ['bob', true, false]]);
    assert.match(await status(false), /bob .*alive.*\n +no CLI: only a shell runs in the pane/);
});

test('a board notice is in every recipient\'s mailbox, and typed into the free panes, while one pane still waits on a prompt', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const screen = join(scratch, 'modal');
    writeFileSync(screen, 'Do you want to proceed?\n❯ 1. Yes\n  2. No\n\nEsc to cancel\n');
    const pm = pane(t, scratch, 'own-session11', 'pm');
    const [core, rv] = [['core', screen], ['rv', '']].map(([name, shown]) => {
        const id = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', 'own-session11', fakeCli(join(scratch, name), shown)], { stdio: 'pipe' }).trim();
        tmuxExec(['set-option', '-p', '-t', id, '@worker_name', name], { stdio: 'pipe' });
        return { name, id, typed: () => (existsSync(join(scratch, name)) ? readFileSync(join(scratch, name), 'utf-8') : '') };
    });
    waitForFakeCli([core.id, rv.id]);
    while (!tmuxExec(['capture-pane', '-p', '-t', core.id], { stdio: 'pipe' }).includes('Esc to cancel')) await new Promise((r) => setTimeout(r, 50));
    const { manifest, spool } = team(t, { session: 'own-session11', workers: [
        { name: 'pm', role: 'orchestrator', pane_id: pm.id }, { name: 'core', role: 'worker', pane_id: core.id }, { name: 'rv', role: 'worker', pane_id: rv.id }] });
    const roster = manifest.workers.map((w) => ({ name: w.name, role: w.role }));
    let answered = false;
    const announced = boardFor({ store: createMemoryStore(), roster, manifest, actor: 'pm' }).announce({ body: 'a' }).then((r) => { answered = true; return r; });
    for (const end = Date.now() + 15_000; Date.now() < end && !(spool('rv') && rv.typed());) await new Promise((r) => setTimeout(r, 50));
    assert.deepEqual([spool('core'), spool('rv'), answered], [1, 1, false], 'both messages are stored while core\'s pane still waits');
    assert.match(rv.typed(), /new-message:pm/);
    tmuxExec(['kill-pane', '-t', core.id], { stdio: 'pipe' });
    const r = await announced;
    assert.equal(core.typed(), '');
    assert.match(r.warning ?? '', /notice to core not typed/);
});

test('a pane the team\'s session shares with a grouped session (control-tower\'s ct-<session>) still gets the trigger', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const alice = pane(t, scratch, 'own-session6', 'alice');
    const bobPane = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', 'own-session6', fakeCli(join(scratch, 'bob6.typed'))], { stdio: 'pipe' }).trim();
    tmuxExec(['set-option', '-p', '-t', bobPane, '@worker_name', 'bob'], { stdio: 'pipe' });
    waitForFakeCli([bobPane]);
    tmuxExec(['new-session', '-d', '-t', 'own-session6', '-s', 'ct-own-session6'], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', 'ct-own-session6'], { stdio: 'pipe' }); } catch { /* gone */ } });
    assert.equal(tmuxExec(['display-message', '-p', '-t', bobPane, '#{session_name}'], { stdio: 'pipe' }).trim(), 'ct-own-session6',
        'tmux names the grouped session for the pane: the case this test is about');
    const { spool } = team(t, { session: 'own-session6', workers: [{ name: 'alice', pane_id: alice.id }, { name: 'bob', pane_id: bobPane }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'hi' }, { env });
    assert.equal(r.warning, undefined, r.warning);
    assert.equal(spool('bob'), 1);
    assert.deepEqual(readFileSync(join(scratch, 'bob6.typed'), 'utf-8').split('\n').filter(Boolean), ['new-message:alice']);
});

test('a pane of another team\'s session group, with the recipient\'s name: nothing typed', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const mine = pane(t, scratch, 'own-session7', 'alice');
    const theirs = pane(t, scratch, 'other-team-session7', 'bob');
    tmuxExec(['new-session', '-d', '-t', 'other-team-session7', '-s', 'ct-other-team-session7'], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', 'ct-other-team-session7'], { stdio: 'pipe' }); } catch { /* gone */ } });
    const { spool } = team(t, { session: 'own-session7', workers: [{ name: 'alice', pane_id: mine.id }, { name: 'bob', pane_id: theirs.id }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'x' }, { env });
    assert.deepEqual(theirs.typed(), [], 'the other team\'s pane got nothing');
    assert.equal(spool('bob'), 1);
    assert.match(r.warning ?? '', /not typed/);
});

test('a stopped team whose panes live on in a grouped session (its own session killed): nothing typed', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const alice = pane(t, scratch, 'other-session8', 'alice');
    const bob = pane(t, scratch, 'own-session8', 'bob');
    tmuxExec(['new-session', '-d', '-t', 'own-session8', '-s', 'ct-own-session8'], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', 'ct-own-session8'], { stdio: 'pipe' }); } catch { /* gone */ } });
    tmuxExec(['kill-session', '-t', 'own-session8'], { stdio: 'pipe' });
    assert.equal(tmuxExec(['display-message', '-p', '-t', bob.id, '#{session_group}'], { stdio: 'pipe' }).trim(), 'own-session8',
        'the group keeps the killed session\'s name: the case this test is about');
    const { spool } = team(t, { session: 'own-session8', workers: [{ name: 'alice', pane_id: alice.id }, { name: 'bob', pane_id: bob.id }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'x' }, { env });
    assert.deepEqual(bob.typed(), [], 'the stopped team\'s pane got nothing');
    assert.equal(spool('bob'), 1);
    assert.match(r.warning ?? '', /not typed/);
});

test('a team session that is itself grouped under another session\'s name still gets the trigger', async (t) => {
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), 'mt-owner-panes-')));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const bob = pane(t, scratch, 'work9', 'bob');
    tmuxExec(['new-session', '-d', '-t', 'work9', '-s', 'own-session9'], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', 'own-session9'], { stdio: 'pipe' }); } catch { /* gone */ } });
    tmuxExec(['new-session', '-d', '-t', 'work9', '-s', 'ct-own-session9'], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', 'ct-own-session9'], { stdio: 'pipe' }); } catch { /* gone */ } });
    const { spool } = team(t, { session: 'own-session9', workers: [{ name: 'bob', pane_id: bob.id }, { name: 'alice', pane_id: '%9998' }] });
    const r = await runApiSendMessage({ kind: 'notice', team_name: 'own-team', from_worker: 'alice', to_worker: 'bob', body: 'hi' }, { env });
    assert.equal(r.warning, undefined, r.warning);
    assert.equal(spool('bob'), 1);
    assert.deepEqual(bob.typed(), ['new-message:alice']);
});
