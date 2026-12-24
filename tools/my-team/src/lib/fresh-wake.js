/**
 * Fresh wake (docs/fresh-wake-design.md): a role-worker idle for longer than the prompt cache lives is woken in a new
 * conversation (/clear, then the line a team restart gives a worker in a new conversation: its protocol, the board,
 * its mailbox) instead of rewriting its whole old context into the cache. Its work goes on from the board. What tells
 * how long it idled is the session file Claude Code keeps per process, and what tells whether the user typed to it is
 * its transcript: both are Claude Code's undocumented files, so a read that fails falls back to the plain trigger.
 */

import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync } from 'fs';
import { homedir } from 'os';
import { join } from 'path';

import { recoverNotice } from './startup-notice.js';

/** The prompt cache's longest lifetime: idle longer and the next call rewrites the whole context into the cache. */
export const IDLE_LIMIT_MS = 60 * 60 * 1000;

const CLAUDE_DIR = join(homedir(), '.claude');

/** The Claude Code session in tmux pane `paneId` ('%12') from ~/.claude/sessions, or null. */
export function readPaneSession(paneId, sessionsDir = join(CLAUDE_DIR, 'sessions')) {
    let names;
    try {
        names = readdirSync(sessionsDir).filter((n) => n.endsWith('.json'));
    } catch {
        return null;
    }
    // a process that died without cleaning up leaves its file, and tmux may have given its pane id to a new pane
    let found = null;
    for (const name of names) {
        let o;
        try {
            o = JSON.parse(readFileSync(join(sessionsDir, name), 'utf-8'));
        } catch {
            continue;
        }
        if (typeof o?.tmux !== 'string' || !o.tmux.endsWith(`.${paneId}`) || !processAlive(o.pid)) continue;
        if (!found || (o.updatedAt ?? 0) > (found.updatedAt ?? 0)) found = o;
    }
    if (!found) return null;
    const { sessionId, cwd, status, statusUpdatedAt } = found;
    if (typeof sessionId !== 'string' || typeof cwd !== 'string' || typeof status !== 'string' || !Number.isFinite(statusUpdatedAt)) return null;
    return { sessionId, cwd, status, statusUpdatedAt };
}

function processAlive(pid) {
    if (!Number.isInteger(pid) || pid <= 0) return false;
    try {
        process.kill(pid, 0);
        return true;
    } catch (err) {
        return err.code === 'EPERM';
    }
}

/** The session's transcript text, or null. The folder name is Claude Code's: every UTF-16 unit not [A-Za-z0-9] becomes '-'. */
export function readTranscript(session, projectsDir = join(CLAUDE_DIR, 'projects')) {
    const file = `${session.sessionId}.jsonl`;
    let path = join(projectsDir, session.cwd.replace(/[^A-Za-z0-9]/g, '-'), file);
    if (!existsSync(path)) {
        let dirs = [];
        try {
            dirs = readdirSync(projectsDir);
        } catch {
            return null;
        }
        path = dirs.map((d) => join(projectsDir, d, file)).find((p) => existsSync(p));
        if (!path) return null;
    }
    try {
        return readFileSync(path, 'utf-8');
    } catch {
        return null;
    }
}

// user lines that a tool, my-team or the harness typed, not the person at the pane
const NOT_TYPED = ['new-message', 'Team is live', '<', '[Request interrupted', 'Another Claude session'];

/**
 * Whether the person at the pane typed to the worker after its last board-land (anywhere in the conversation when it
 * never landed). What a person said there is only in the conversation, so a new one would lose it.
 */
export function paneInputSinceLand(jsonl) {
    let typed = false;
    let first = true;
    for (const raw of jsonl.split('\n')) {
        let o;
        try {
            o = JSON.parse(raw);
        } catch {
            continue;
        }
        if (o.isSidechain) continue;
        if (o.type === 'assistant') {
            const content = Array.isArray(o.message?.content) ? o.message.content : [];
            // the API call itself: a grep, a doc read or a commit message that names board-land is not a land
            if (content.some((b) => b?.type === 'tool_use' && b.name === 'Bash' && /\bapi board-land\b/.test(b.input?.command ?? ''))) typed = false;
            continue;
        }
        if (o.type !== 'user' || o.isMeta) continue;
        const c = o.message?.content;
        if (Array.isArray(c) && c.some((b) => b?.type === 'tool_result')) continue;
        const text = (typeof c === 'string' ? c : Array.isArray(c) ? c.map((b) => b?.text ?? '').join(' ') : '').trim();
        if (first) {
            first = false;
            continue;
        }
        if (text && !NOT_TYPED.some((p) => text.startsWith(p))) typed = true;
    }
    return typed;
}

/**
 * The first cut, from the recipient and its session alone: 'trigger' (wake it as before), 'skipped' (a candidate
 * whose idle time cannot be told) or 'idle' (a candidate idle past the limit; the transcript decides the rest).
 */
export function decideWake(recipient, session, now) {
    if (recipient?.role !== 'worker' || recipient.long_lived || !recipient.resume) return { result: 'trigger' };
    if (!session) return { result: 'skipped', reason: 'no Claude Code session file names the pane' };
    if (session.status !== 'idle' || now - session.statusUpdatedAt < IDLE_LIMIT_MS) return { result: 'trigger' };
    return { result: 'idle' };
}

/**
 * What wakeRecipient needs of a manifest worker entry: its role, long_lived, and `resume`, the line that starts a new
 * conversation's work (protocol, then the board when the team has one, then the mailbox). Null for no entry.
 */
export function wakeTarget(entry, board) {
    if (!entry) return null;
    return {
        role: entry.role ?? null,
        long_lived: entry.long_lived === true,
        resume: entry.overlay_path ? recoverNotice(entry.overlay_path, { board: Boolean(board) }) : null,
    };
}

/**
 * One fresh wake at a time per pane: two senders that both saw it idle would both type /clear, the second one
 * possibly into the first one's new conversation. The lock lives under HOME, not the temp dir: senders are different
 * processes (a worker's shell, a board command) whose TMPDIR may differ. A lock left by a crashed sender is taken
 * over after five minutes, longer than a live wake takes (a permission modal wait, the /clear wait and two sends).
 * A lock that cannot be made for another reason than being held does not stop the wake.
 */
export function lockPane(paneId, dir = join(homedir(), '.my-team', 'locks', 'fresh-wake')) {
    const path = join(dir, paneId);
    const release = () => rmSync(path, { recursive: true, force: true });
    try {
        mkdirSync(dir, { recursive: true });
    } catch {
        return () => {};
    }
    for (let attempt = 0; attempt < 2; attempt++) {
        try {
            mkdirSync(path);
            return release;
        } catch (err) {
            if (err.code !== 'EEXIST') return () => {};
            try {
                if (Date.now() - statSync(path).mtimeMs < 5 * 60_000) return null;
                rmSync(path, { recursive: true, force: true });
            } catch {
                return null;
            }
        }
    }
    return null;
}

/**
 * Wake `recipient` (wakeTarget's {role, long_lived, resume}, or null) for a message: type `trigger` as before, or, for
 * a role-worker idle past IDLE_LIMIT_MS that nobody typed to since its last board-land, start a new conversation in
 * its pane and type its `resume` line. `send(text)` types a line into the pane and resolves to
 * sendToWorker's answer. Returns the answer for the last line typed ({sent: false} when another sender is waking the
 * pane) and, when the recipient was a candidate, `wake` {result, reason}.
 */
export async function wakeRecipient(trigger, recipient, deps) {
    const {
        send, paneId, readSession = readPaneSession, readTranscript: read = readTranscript, lock = lockPane,
        now = Date.now, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), clearWaitMs = 10_000,
    } = deps;
    const plain = async (wake) => ({ ...await send(trigger), ...(wake ? { wake } : {}) });

    const session = readSession(paneId);
    const first = decideWake(recipient, session, now());
    if (first.result === 'trigger') return plain();
    if (first.result === 'skipped') return plain(first);

    const transcript = read(session);
    if (transcript === null) return plain({ result: 'skipped', reason: 'its transcript could not be read' });
    if (paneInputSinceLand(transcript)) return plain({ result: 'skipped', reason: 'the user typed in its pane after its last board-land' });

    // the sender holding the lock is waking it: its resume line runs mailbox-list, which takes this message too,
    // so typing anything here would only land in the middle of that wake
    const release = lock(paneId);
    if (!release) return { sent: false, wake: { result: 'skipped', reason: 'another message is waking it now' } };
    try {
        // it may have started a turn since the first read: /clear would cut that turn off
        const again = readSession(paneId);
        if (again?.sessionId !== session.sessionId || again.status !== 'idle') return plain();

        // Once /clear is in the pane it may be in a new conversation that knows nothing of my-team, where the trigger
        // means nothing: every way out tries the resume line, which also works in the old conversation.
        const cleared = await send('/clear');
        if (!cleared.sent && !cleared.typed) return { ...cleared, wake: { result: 'failed', reason: '/clear was not typed' } };
        let changed = false;
        for (let waited = 0; waited < clearWaitMs && !changed; waited += 250) {
            await sleep(250);
            const after = readSession(paneId);
            changed = Boolean(after && after.sessionId !== session.sessionId);
        }
        const sent = await send(recipient.resume);
        if (!sent.sent) return { ...sent, wake: { result: 'failed', reason: 'the resume line was not typed' } };
        if (changed) return { ...sent, wake: { result: 'fresh' } };
        return { ...sent, wake: { result: 'failed', reason: cleared.sent ? `its session id did not change within ${clearWaitMs / 1000}s of /clear` : '/clear was not submitted' } };
    } finally {
        release();
    }
}
