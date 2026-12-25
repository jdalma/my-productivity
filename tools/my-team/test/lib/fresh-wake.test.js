/**
 * Fresh wake: the reads and the decision (docs/fresh-wake-design.md). Fixture directories stand in for
 * ~/.claude/sessions and ~/.claude/projects.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, utimesSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { IDLE_LIMIT_MS, decideWake, lockPane, paneInputSinceLand, readPaneSession, readTranscript, wakeRecipient, wakeTarget } from '../../src/lib/fresh-wake.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';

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
        assert.deepEqual(readPaneSession('%12', dir), { pid: 1, sessionId: 's-12', cwd: '/w/repo', status: 'idle', statusUpdatedAt: 1_000, parked: false });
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

test('readPaneSession ignores the file of a process that is gone', () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ pid: 2 ** 22 + 7, sessionId: 'dead', updatedAt: 9 }));
        writeFileSync(join(dir, '2.json'), sessionFile({ pid: process.pid, sessionId: 'live', updatedAt: 1 }));
        assert.equal(readPaneSession('%12', dir).sessionId, 'live');
    });
});

test('readPaneSession finds a session with no tmux field by its parent, the pane\'s own process', (t) => {
    const name = `fw-${process.pid}`;
    const dir = mkdtempSync(join(tmpdir(), 'my-team-fresh-wake-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const pidFile = join(dir, 'pid');
    tmuxExec(['new-session', '-d', '-s', name, `sleep 60 & echo $! > '${pidFile}.part'; mv '${pidFile}.part' '${pidFile}'; wait`], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', name], { stdio: 'pipe' }); } catch { /* gone */ } });
    const pane = tmuxExec(['display-message', '-p', '-t', name, '#{pane_id}'], { stdio: 'pipe' }).trim();
    for (const until = Date.now() + 20_000; !existsSync(pidFile) && Date.now() < until;) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    const pid = Number(readFileSync(pidFile, 'utf-8'));

    writeFileSync(join(dir, 'other.json'), sessionFile({ pid: process.pid, sessionId: 'elsewhere', tmux: undefined, updatedAt: 9 }));
    assert.equal(readPaneSession(pane, dir), null, 'a session of another parent is not the pane\'s');
    writeFileSync(join(dir, 'worker.json'), sessionFile({ pid, sessionId: 'worker', tmux: undefined }));
    assert.equal(readPaneSession(pane, dir).sessionId, 'worker');
});

test('readPaneSession, given the pid it found before, reads that process\'s file only', () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ sessionId: 'same process', updatedAt: 1 }));
        writeFileSync(join(dir, '2.json'), sessionFile({ pid: process.pid, sessionId: 'newer', updatedAt: 2 }));
        assert.equal(readPaneSession('%12', dir, 1).sessionId, 'same process');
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
const bash = (command) => line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Bash', input: { command } }] } });
const land = bash("my-team api board-land --input '{}'");
const verdict = bash("my-team api board-verdict --input '{}'");
const tool = line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Bash', input: { command: 'ls' } }] } });
const result = user([{ type: 'tool_result', content: 'ok' }]);
const BOOT = user('Team is live. Follow /x/AGENTS.md for the peer protocol');

test('paneInputSinceLand: a person typing after the last board-land counts, typing before it does not', () => {
    assert.equal(paneInputSinceLand([BOOT, user('추천 방법으로 진행'), tool, result, land].join('\n')), false);
    assert.equal(paneInputSinceLand([BOOT, land, user('finding 2건 처리해')].join('\n')), true);
});

test('paneInputSinceLand: a reviewer never lands, so its last board-verdict counts the same way', () => {
    assert.equal(paneInputSinceLand([BOOT, user('이 landing부터 봐줘'), tool, result, verdict].join('\n')), false);
    assert.equal(paneInputSinceLand([BOOT, verdict, user('다음 판정은 보류해')].join('\n')), true);
    assert.equal(paneInputSinceLand([BOOT, user('이 landing부터 봐줘'), verdict, user('new-message:pm'), result].join('\n')), false);
});

test('paneInputSinceLand: a tool call that only names board-land or board-verdict is neither', () => {
    const grep = bash('grep -rn "board-land\\|board-verdict" src');
    const read = line({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Read', input: { file_path: '/x/docs/board-land.md' } }] } });
    assert.equal(paneInputSinceLand([BOOT, user('T13 먼저, T12는 보류'), grep, result, read, result].join('\n')), true);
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

test('paneInputSinceLand: a compaction summary is not typing, and a line typed after one that opens the file still counts', () => {
    const summary = user('This session is being continued from a previous conversation', { isCompactSummary: true });
    assert.equal(paneInputSinceLand([BOOT, tool, summary, tool].join('\n')), false);
    assert.equal(paneInputSinceLand([summary, user('push는 하지 마')].join('\n')), true);
});

test('decideWake: only a role-worker that is not long_lived and idle past the limit is a candidate', () => {
    const now = 10 * IDLE_LIMIT_MS;
    const idle = (ms) => ({ sessionId: 's', cwd: '/w', status: 'idle', statusUpdatedAt: now - ms });
    const worker = { role: 'worker', long_lived: false, resume: 'R' };
    assert.deepEqual(decideWake({ role: 'worker', long_lived: false, resume: null }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake(null, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: 'orchestrator', long_lived: false }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: null, long_lived: false }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.deepEqual(decideWake({ role: 'worker', long_lived: true }, idle(2 * IDLE_LIMIT_MS), now), { result: 'trigger' });
    assert.equal(decideWake(worker, null, now).result, 'skipped');
    assert.deepEqual(decideWake(worker, { ...idle(2 * IDLE_LIMIT_MS), status: 'busy' }, now), { result: 'trigger' });
    assert.deepEqual(decideWake(worker, idle(IDLE_LIMIT_MS - 60_000), now), { result: 'trigger' });
    assert.deepEqual(decideWake(worker, idle(IDLE_LIMIT_MS + 60_000), now), { result: 'idle' });
});

test('a worker whose conversation was moved to the background is never woken in a new one: its pane reads idle while it works', async () => {
    withDir((dir) => {
        writeFileSync(join(dir, '1.json'), sessionFile({ parkedJobId: 'job-1' }));
        const wake = decideWake(WORKER, readPaneSession('%12', dir), 10 * IDLE_LIMIT_MS);
        assert.deepEqual(wake, { result: 'skipped', reason: 'its conversation was moved to the background' });
    });
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), { ...idleSince(2 * IDLE_LIMIT_MS), parked: true }] });
    await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['new-message:pm'], 'moved just before /clear');
});

// ── wakeRecipient: what is typed into the pane, with the pane, files and clock faked ──

const STUCK = { sent: false, typed: true, refused: 'the text is still in the input line' };

function fake({ sessions, transcript = [BOOT, land].join('\n'), sendOk = () => true, refusal = STUCK, locked = false }) {
    const typed = [];
    let i = 0;
    const lock = { held: false, released: false };
    return {
        typed,
        lock,
        deps: {
            paneId: '%12',
            send: async (text) => { typed.push(text); return sendOk(text) ? { sent: true } : refusal; },
            lock: () => {
                if (locked) return null;
                lock.held = true;
                return () => { lock.released = true; };
            },
            // each read returns the next session in the list, then keeps the last
            readSession: () => sessions[Math.min(i++, sessions.length - 1)],
            readTranscript: () => transcript,
            now: () => 10 * IDLE_LIMIT_MS,
            sleep: async () => {},
            clearWaitMs: 1_000,
        },
    };
}

const RESUME = 'Team is live again in a new conversation. Follow /x/AGENTS.md …';
const WORKER = { role: 'worker', long_lived: false, resume: RESUME };
const idleSince = (ms, id = 's-old') => ({ sessionId: id, cwd: '/w', status: 'idle', statusUpdatedAt: 10 * IDLE_LIMIT_MS - ms });

test('wakeRecipient: idle past the limit with no typing since the land → /clear, then the resume line once the session id changes', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(0, 's-new')] });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['/clear', RESUME]);
    assert.deepEqual(r, { sent: true, wake: { result: 'fresh' } });
    assert.deepEqual(f.lock, { held: true, released: true });
});

test('wakeRecipient: a recipient that is not a candidate gets the plain trigger and no wake', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)] });
    f.deps.readSession = () => assert.fail('its session is not looked up');
    assert.deepEqual(await wakeRecipient('new-message:pm', { ...WORKER, long_lived: true }, f.deps), { sent: true });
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

test('wakeRecipient: once /clear was typed, every way out types the resume line, never the trigger', async () => {
    const unchanged = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)] });
    const r1 = await wakeRecipient('new-message:pm', WORKER, unchanged.deps);
    assert.deepEqual(unchanged.typed, ['/clear', RESUME]);
    assert.deepEqual(r1, { sent: true, wake: { result: 'failed', reason: 'its session id did not change within 1s of /clear' } });

    const clearNotTyped = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], sendOk: (text) => text !== '/clear' });
    const r2 = await wakeRecipient('new-message:pm', WORKER, clearNotTyped.deps);
    assert.deepEqual(clearNotTyped.typed, ['/clear', RESUME]);
    assert.deepEqual(r2.wake, { result: 'failed', reason: '/clear was not submitted' });

    const lateButCleared = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(0, 's-new')], sendOk: (text) => text !== '/clear' });
    assert.deepEqual((await wakeRecipient('new-message:pm', WORKER, lateButCleared.deps)).wake, { result: 'fresh' });
    assert.deepEqual(lateButCleared.typed, ['/clear', RESUME]);
});

test('wakeRecipient: the resume line not typed → failed, so the timeline does not say it woke', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS), idleSince(2 * IDLE_LIMIT_MS), idleSince(0, 's-new')], sendOk: (text) => text !== RESUME });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(r, { ...STUCK, wake: { result: 'failed', reason: 'the resume line was not typed' } });
    assert.equal(f.lock.released, true);
});

test('wakeRecipient: a pane that takes no text (the user is writing in it) → its conversation is kept and the reason is passed on', async () => {
    const refusal = { sent: false, typed: false, refused: 'the input line holds unsent text' };
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], sendOk: () => false, refusal });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, ['/clear'], 'no resume line after a /clear that never reached the pane');
    assert.deepEqual(r, { ...refusal, wake: { result: 'failed', reason: '/clear was not typed' } });
    assert.equal(f.lock.released, true);
});

test('wakeRecipient: another sender is waking the pane → nothing typed, the message waits for that wake', async () => {
    const f = fake({ sessions: [idleSince(2 * IDLE_LIMIT_MS)], locked: true });
    const r = await wakeRecipient('new-message:pm', WORKER, f.deps);
    assert.deepEqual(f.typed, []);
    assert.deepEqual(r, { sent: false, wake: { result: 'skipped', reason: 'another message is waking it now' } });
});

test('lockPane: one holder per pane, released on release, and a lock older than five minutes is taken over', () => {
    withDir((dir) => {
        const release = lockPane('%12', dir);
        assert.equal(typeof release, 'function');
        assert.equal(lockPane('%12', dir), null, 'a second sender does not get the pane');
        assert.equal(typeof lockPane('%13', dir), 'function', 'another pane is free');
        release();
        assert.equal(existsSync(join(dir, '%12')), false);
        lockPane('%12', dir);
        const recent = (Date.now() - 2 * 60_000) / 1000;
        utimesSync(join(dir, '%12'), recent, recent);
        assert.equal(lockPane('%12', dir), null, 'a live wake that takes minutes keeps its lock');
        const old = (Date.now() - 6 * 60_000) / 1000;
        utimesSync(join(dir, '%12'), old, old);
        assert.equal(typeof lockPane('%12', dir), 'function', 'a crashed sender\'s lock does not block the pane forever');
    });
});

test('lockPane: a lock folder that cannot be made does not stop the wake', () => {
    withDir((dir) => {
        writeFileSync(join(dir, 'file'), '');
        const release = lockPane('%12', join(dir, 'file', 'locks'));
        assert.equal(typeof release, 'function');
        release();
    });
});

test('wakeTarget: role, long_lived and the restart line of the entry; no resume line without an overlay', () => {
    const t = wakeTarget({ name: 'dev', role: 'worker', overlay_path: '/s/workers/dev/AGENTS.md' }, { store: 'sqlite' });
    assert.equal(t.role, 'worker');
    assert.equal(t.long_lived, false);
    assert.match(t.resume, /^Team is live again in a new conversation\. Follow \/s\/workers\/dev\/AGENTS\.md.*board-status.*mailbox-list/);
    assert.doesNotMatch(wakeTarget({ role: 'worker', overlay_path: '/a' }, undefined).resume, /board-status/);
    assert.equal(wakeTarget({ role: 'worker' }, null).resume, null);
    assert.equal(wakeTarget(undefined, null), null);
});
