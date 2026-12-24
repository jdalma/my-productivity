/**
 * One line format for events.jsonl (T60): every new line carries ts, type, team and worker (who acted),
 * only the keys its type lists, and bounded free text. Old lines (no type, session keys) read back in the
 * same shape. The files themselves are never rewritten.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { fileURLToPath } from 'url';

import { appendEvent, appendMessageEvent, eventLine, readEvent, TEXT_LIMIT } from '../../src/lib/events.js';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));

function lines(root) {
    return readFileSync(join(root, 'events.jsonl'), 'utf-8').trim().split('\n').map((l) => JSON.parse(l));
}

test('every kind of line carries ts, type, team and worker (a)', async (t) => {
    const root = mkdtempSync(join(tmpdir(), 'mt-events-'));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    await appendMessageEvent(root, { team: 'tt', from: 'pm', to: 'core', body: 'hi', message_id: 'm1', reply_to: null, kind: 'notice' });
    await appendEvent(root, { type: 'tmux-denied', team: 'tt', worker: 'rv', args: ['kill-server'] });
    await appendEvent(root, { type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push', target: 'git push' });
    const [m, x, y] = lines(root);
    for (const e of [m, x, y]) {
        assert.ok(!Number.isNaN(Date.parse(e.ts)), JSON.stringify(e));
        assert.equal(e.team, 'tt');
        assert.ok(e.worker);
    }
    assert.deepEqual([m.type, x.type, y.type], ['message', 'tmux-denied', 'tool-denied']);
    assert.deepEqual([m.worker, m.from, m.to], ['pm', 'pm', 'core'], 'a message keeps from/to; worker is its sender');
});

test('a key the format does not list is an error, and so is a missing one (b)', () => {
    assert.throws(() => eventLine({ type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push', target: 'x', extra: 1 }), /extra/);
    assert.throws(() => eventLine({ type: 'message', team: 'tt', worker: 'pm', from: 'pm', to: 'core', body: 'x', message_id: 'm', reply_to: null, kind: 'notice', to_session: 's' }), /to_session/);
    assert.throws(() => eventLine({ type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push' }), /target/);
    assert.throws(() => eventLine({ type: 'party', team: 'tt', worker: 'rv' }), /party/);
});

test('v1, session-keyed, mirrored and new lines read back in one shape (c)', () => {
    const base = { ts: '2026-11-11T00:00:00.000Z' };
    const v1 = readEvent({ ...base, from: 'pm', to: 'core', body: 'b' }, 'tt');
    const session = readEvent({ ...base, type: 'message', from: 'pm', to: 'lead', body: 'b', message_id: 'm', reply_to: null,
        expects_reply: false, from_session: 'my-team-tt-x', to_session: 'my-team-uu-y', to_team: 'uu' }, 'tt');
    const mirror = readEvent({ ...base, type: 'message', from: 'pm', to: 'lead', body: 'b', message_id: 'm', reply_to: null,
        expects_reply: false, from_team: 'tt', to_team: 'uu' }, 'uu');
    const fresh = readEvent(eventLine({ type: 'message', team: 'tt', worker: 'pm', from: 'pm', to: 'core', body: 'b',
        message_id: 'm', reply_to: null, kind: 'notice' }), 'tt');
    const shape = (e) => ['ts', 'type', 'team', 'worker', 'from', 'to', 'body', 'message_id', 'reply_to', 'kind'].map((k) => [k, k in e]);
    for (const e of [v1, session, mirror, fresh]) {
        assert.deepEqual(shape(e), shape(fresh), JSON.stringify(e));
        assert.equal(e.type, 'message');
        assert.equal(e.worker, 'pm');
    }
    assert.deepEqual([v1.message_id, v1.reply_to, v1.kind], [null, null, 'notice']);
    // a line before T54: expects_reply, no kind
    assert.equal(readEvent({ ...base, type: 'message', from: 'pm', to: 'core', body: 'b', message_id: 'm', reply_to: null, expects_reply: true }, 'tt').kind, 'question');
    assert.equal(mirror.team, 'tt', 'a mirrored line was written by the sender\'s team');
    assert.equal(session.to_session, 'my-team-uu-y', 'old optional keys stay readable');
    const denied = readEvent({ ...base, type: 'tmux-denied', team: 'tt', worker: 'rv', args: ['ls'] }, 'xx');
    assert.deepEqual([denied.team, denied.worker], ['tt', 'rv']);
});

test(`free text past ${TEXT_LIMIT} characters is cut, saying how much (d)`, () => {
    const long = 'x'.repeat(TEXT_LIMIT + 300);
    const e = eventLine({ type: 'tmux-denied', team: 'tt', worker: 'rv', args: ['send-keys', '-l', long] });
    assert.equal(e.args[1], '-l');
    assert.ok(e.args[2].length < long.length);
    assert.match(e.args[2], /…\[\+300 chars\]$/);
    const many = eventLine({ type: 'tmux-denied', team: 'tt', worker: 'rv', args: Array.from({ length: 100 }, (_, i) => `a${i}`) });
    assert.ok(JSON.stringify(many.args).length <= TEXT_LIMIT * 2, 'the whole list is bounded too');
    assert.match(many.args.at(-1), /^…\[\+\d+ args\]$/);
    const tool = eventLine({ type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push', target: long });
    assert.match(tool.target, /…\[\+300 chars\]$/);
    const msg = eventLine({ type: 'message', team: 'tt', worker: 'pm', from: 'pm', to: 'core', body: long, message_id: 'm', reply_to: null, kind: 'notice' });
    assert.equal(msg.body, long, 'a message body is the message itself and stays whole');
});

test('monitor prints old and new lines without undefined (e)', async (t) => {
    const base = mkdtempSync(join(tmpdir(), 'mt-events-mon-'));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const root = join(base, 'tt');
    mkdirSync(root);
    writeFileSync(join(root, 'manifest.json'), JSON.stringify({ team_name: 'tt', state_root: root, workers: [] }));
    const old = [
        { ts: '2026-11-11T00:00:00.000Z', from: 'pm', to: 'core', body: 'v1' },
        { ts: '2026-11-11T00:00:01.000Z', type: 'message', from: 'pm', to: 'lead', body: 'xs', message_id: 'm', reply_to: null, expects_reply: false, from_session: 's', to_session: 'u', to_team: 'uu' },
        eventLine({ type: 'tmux-denied', team: 'tt', worker: 'rv', args: ['kill-server'] }),
        eventLine({ type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push', target: 'git push' }),
        eventLine({ type: 'board', team: 'tt', worker: 'core', action: 'land', kind: 'landing', ref: 'T1#1', log_seq: 3, state_from: 'doing', state_to: 'review' }),
        eventLine({ type: 'board', team: 'tt', worker: 'pm', action: 'note', kind: 'note', ref: '-', log_seq: 4 }),
        eventLine({ type: 'trigger-refused', team: 'tt', worker: 'pm', to: 'core', pane: '%3', reason: 'pane %3 is not core\'s in s now' }),
    ];
    writeFileSync(join(root, 'events.jsonl'), old.map((e) => JSON.stringify(e)).join('\n') + '\n');
    // monitor watches forever: read until the last event is out, then stop it
    const monitor = spawn(process.execPath, [MY_TEAM, 'monitor', 'tt', '--state-root', root], {
        env: { PATH: process.env.PATH, HOME: process.env.HOME, MY_TEAM_STATE_ROOT_BASE: base }, stdio: ['ignore', 'pipe', 'inherit'], timeout: 20_000,
    });
    t.after(() => monitor.kill());
    let out = '';
    for await (const chunk of monitor.stdout.setEncoding('utf-8')) {
        out += chunk;
        if (out.includes("pane %3 is not core's in s now")) break;
    }
    assert.match(out, /pm → core \(notice\)/);   // a v1 line reads as kind notice (T54)
    assert.match(out, /tmux kill-server/);
    assert.match(out, /Bash.*git push/);
    assert.match(out, /core: board land T1#1 \(doing → review\)/);
    assert.match(out, /pm: board note -\n/);
    assert.match(out, /pm → core: 알림이 pane %3에 입력되지 않음 \(pane %3 is not core's in s now\)/);
    assert.doesNotMatch(out, /undefined/);
});

test('a cut never splits a surrogate pair (R61 L2)', () => {
    const text = 'x'.repeat(TEXT_LIMIT - 1) + '😀' + 'y'.repeat(10);
    const { target } = eventLine({ type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push', target: text });
    const kept = target.slice(0, target.indexOf('…'));
    assert.equal(/[\ud800-\udbff]$/.test(kept), false, 'no high surrogate left alone at the end');
    assert.equal(Buffer.from(kept, 'utf-8').toString('utf-8'), kept, 'valid UTF-16 all through');
    assert.match(target, /…\[\+12 chars\]$/, 'the whole pair went to the cut part');
});

test('a log that cannot be written is a warning, not a failure: appendEvent says so (R61 L1)', async (t) => {
    const root = mkdtempSync(join(tmpdir(), 'mt-events-ro-'));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    mkdirSync(join(root, 'events.jsonl'));   // a folder where the file should be
    const err = process.stderr.write;
    let warned = '';
    process.stderr.write = (s) => { warned += s; return true; };
    try {
        assert.equal(await appendEvent(root, { type: 'tmux-denied', team: 'tt', worker: 'rv', args: ['ls'] }), false);
    } finally { process.stderr.write = err; }
    assert.match(warned, /events\.jsonl append failed/);
});

test('a board line (T63e): the change\'s action, kind, ref and log seq, with its states when it moved one', async (t) => {
    const root = mkdtempSync(join(tmpdir(), 'mt-events-'));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    await appendEvent(root, { type: 'board', team: 'tt', worker: 'core', action: 'land', kind: 'landing', ref: 'T1#1', log_seq: 3, state_from: 'doing', state_to: 'review' });
    await appendEvent(root, { type: 'board', team: 'tt', worker: 'pm', action: 'note', kind: 'note', ref: '-', log_seq: 4 });
    const [a, b] = lines(root);
    assert.deepEqual([a.type, a.action, a.ref, a.log_seq, a.state_to], ['board', 'land', 'T1#1', 3, 'review']);
    assert.equal('state_from' in b, false);
    assert.throws(() => eventLine({ type: 'board', team: 'tt', worker: 'pm', action: 'add', kind: 'task', ref: 'T1' }), /log_seq/);
    assert.throws(() => eventLine({ type: 'board', team: 'tt', worker: 'pm', action: 'add', kind: 'task', ref: 'T1', log_seq: 1, body: 'x' }), /body/);
});

test('a fresh-wake line needs to, pane and result, and may carry a reason', () => {
    const l = eventLine({ type: 'fresh-wake', team: 'tt', worker: 'pm', to: 'dev', pane: '%3', result: 'skipped', reason: 'no Claude Code session file names the pane' });
    assert.equal(l.result, 'skipped');
    assert.throws(() => eventLine({ type: 'fresh-wake', team: 'tt', worker: 'pm', to: 'dev', pane: '%3' }), /needs result/);
});
