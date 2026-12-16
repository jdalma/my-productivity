/**
 * Fresh wake: the reads and the decision (docs/fresh-wake-design.md). Fixture directories stand in for
 * ~/.claude/sessions and ~/.claude/projects.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { IDLE_LIMIT_MS, decideWake, paneInputSinceLand, readPaneSession, readTranscript, wakeRecipient } from '../../src/lib/fresh-wake.js';

function withDir(fn) {
    const dir = mkdtempSync(join(tmpdir(), 'my-team-fresh-wake-'));
    try {
        return fn(dir);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
}

const sessionFile = (over = {}) => JSON.stringify({
    pid: 1, sessionId: 's-1', cwd: '/w/repo', status: 'idle', statusUpdatedAt: 1_000, updatedAt: 1_000,
    tmux: 'my-team-t:@3.%12', ...over,
});

test('readPaneSession finds the session of the pane and ignores other panes', () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ tmux: 'my-team-t:@3.%1' }));
        writeFileSync(join(dir, '2.json'), sessionFile({ sessionId: 's-12' }));
        assert.deepEqual(readPaneSession('%12', dir), { sessionId: 's-12', cwd: '/w/repo', status: 'idle', statusUpdatedAt: 1_000 });
        assert.equal(readPaneSession('%2', dir), null);
    });
});

test('readPaneSession takes the most recently updated file when two name the pane', () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ sessionId: 'old', updatedAt: 1 }));
        writeFileSync(join(dir, '2.json'), sessionFile({ sessionId: 'new', updatedAt: 2 }));
        assert.equal(readPaneSession('%12', dir).sessionId, 'new');
    });
});

test('readPaneSession is null for a missing directory, broken JSON or a missing field', () => {
    withDir((dir) => {
        assert.equal(readPaneSession('%12', join(dir, 'none')), null);
        writeFileSync(join(dir, '1.json'), '{broken');
        assert.equal(readPaneSession('%12', dir), null);
        writeFileSync(join(dir, '2.json'), sessionFile({ statusUpdatedAt: undefined }));
        assert.equal(readPaneSession('%12', dir), null);
    });
});

test('readTranscript reads the file under the cwd folder, else under any folder, else null', () => {
    withDir((dir) => {
        const session = { sessionId: 's-1', cwd: '/w/my.repo' };
        assert.equal(readTranscript(session, dir), null);
        mkdirSync(join(dir, 'elsewhere'));
        writeFileSync(join(dir, 'elsewhere', 's-1.jsonl'), 'B');
        assert.equal(readTranscript(session, dir), 'B');
        mkdirSync(join(dir, '-w-my-repo'));
        writeFileSync(join(dir, '-w-my-repo', 's-1.jsonl'), 'A');
        assert.equal(readTranscript(session, dir), 'A');
    });
});

const line = (o) => JSON.stringify(o);
const user = (content, extra = {}) => line({ type: 'user', message: { role: 'user', content }, ...extra });
const land = line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Bash', input: { command: "my-team api board-land --input '{}'" } }] } });
const tool = line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Bash', input: { command: 'ls' } }] } });
const result = user([{ type: 'tool_result', content: 'ok' }]);
const BOOT = user('Team is live. Follow /x/AGENTS.md for the peer protocol');

test('paneInputSinceLand: a person typing after the last board-land counts, typing before it does not', () => {
    assert.equal(paneInputSinceLand([BOOT, user('추천 방법으로 진행'), tool, result, land].join('\n')), false);
    assert.equal(paneInputSinceLand([BOOT, land, user('finding 2건 처리해')].join('\n')), true);
});

test('paneInputSinceLand: with no board-land, any typing in the conversation counts', () => {
    assert.equal(paneInputSinceLand([BOOT, tool, result, user('T120 시작해')].join('\n')), true);
});

test('paneInputSinceLand: the first line, triggers, harness lines, sidechains and meta lines are not typing', () => {
    const notTyped = [
        user('do whatever the bootstrap says'),
        user('new-message:pm'),
        user('Team is live again; your AGENTS.md is unchanged.'),
        user('<command-name>/workflow:my-team-resume</command-name>'),
        user('[Request interrupted by user]'),
        user('Another Claude session sent a message: hi'),
        user([{ type: 'text', text: 'typed inside a sub-agent' }], { isSidechain: true }),
        user('Caveat: meta', { isMeta: true }),
        result,
        'not json',
    ];
    assert.equal(paneInputSinceLand(notTyped.join('\n')), false);
});

test('decideWake: only a role-worker that is not long_lived and idle past the limit is a candidate', () => {
    const now = 10 * IDLE_LIMIT_MS;
    const idle = (ms) => ({ sessionId: 's', cwd: '/w', status: 'idle', statusUpdatedAt: now - ms });
    const worker = { role: 'worker', long_lived: false };
    assert.deepEqual(decideWake(null, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: 'orchestrator', long_lived: false }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: null, long_lived: false }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: 'worker', long_lived: true }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.equal(decideWake(worker, null, now).result, 'skipped');
    assert.deepEqual(decideWake(worker, { ...idle(2 * IDLE_LIMIT_MS), status: 'busy' }, now), { result: 'trigger' });
    assert.deepEqual(decideWake(worker, idle(IDLE_LIMIT_MS - 60_000), now), { result: 'trigger' });
    assert.deepEqual(decideWake(worker, idle(IDLE_LIMIT_MS + 60_000), now), { result: 'idle' });
});

// ── wakeRecipient: what is typed into the pane, with the pane, files and clock faked ──

function fake({ sessions, transcript = [BOOT, land].join('\n'), sendOk = true }) {
    const typed = [];
    let i = 0;
    return {
        typed,
        deps: {
            paneId: '%12',
            send: async (text) => { typed.push(text); return sendOk; },
            // each read returns the next session in the list, then keeps the last
            readSession: () => sessions[Math.min(i++, sessions.length - 1)],
            readTranscript: () => transcript,
            now: () => 10 * IDLE_LIMIT_MS,
            sleep: async () => {},
            clearWaitMs: 1_000,
        },
    };
}

const WORKER = { role: 'worker', long_lived: false };
const idleSince = (ms, id = 's-old') => ({ sessionId: id, cwd: '/w', status: 'idle', statusUpdatedAt: 10 * IDLE_LIMIT_MS - ms });

test('wakeRecipient: idle past the limit with no typing since the land → /clear, then the resume skill once the session id changes', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(0, 's-new')] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['/clear', '/workflow:my-team-resume']);
    assert.deepEqual(r, { sent: true, wake: { result: 'fresh' } });
});

test('wakeRecipient: a recipient that is not a candidate gets the plain trigger and no wake', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)] });
    assert.deepEqual(await wakeRecipient('new-message:pm', { role: 'worker', long_lived: true }, f.deps), { sent: true });
    assert.deepEqual(f.typed, ['new-message:pm']);
});

test('wakeRecipient: idle under the limit gets the plain trigger', async () => {
    const f = fake({ sessions: [idleSince(60_000)] });
    assert.deepEqual(await wakeRecipient('new-message:pm', WORKER, f.deps), { sent: true });
    assert.deepEqual(f.typed, ['new-message:pm']);
});

test('wakeRecipient: no session file → plain trigger, skipped', async () => {
    const f = fake({ sessions: [null] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['new-message:pm']);
    assert.equal(r.wake.result, 'skipped');
});

test('wakeRecipient: the user typed since the last land, or the transcript cannot be read → plain trigger, skipped', async () => {
    const typedAfter = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], transcript: [BOOT, land, user('push해줘')].join('\n') });
    const r1 = await wakeRecipient('new-message:pm', WORKER, typedAfter.deps);
    assert.deepEqual(typedAfter.typed, ['new-message:pm']);
    assert.equal(r1.wake.result, 'skipped');
    const unreadable = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], transcript: null });
    const r2 = await wakeRecipient('new-message:pm', WORKER, unreadable.deps);
    assert.deepEqual(unreadable.typed, ['new-message:pm']);
    assert.equal(r2.wake.result, 'skipped');
});

test('wakeRecipient: the worker turned busy before /clear → plain trigger, no /clear', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), { ...idleSince(2 * IDLE_LIMIT_MS), status: 'busy' }] });
    assert.deepEqual(await wakeRecipient('new-message:pm', WORKER, f.deps), { sent: true });
    assert.deepEqual(f.typed, ['new-message:pm']);
});

test('wakeRecipient: the session id never changes after /clear → plain trigger, failed', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['/clear', 'new-message:pm']);
    assert.equal(r.wake.result, 'failed');
});
