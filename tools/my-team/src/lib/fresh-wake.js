/**
 * Fresh wake (docs/fresh-wake-design.md): a role-worker idle for longer than the prompt cache lives is woken in a new
 * conversation (/clear, then /workflow:my-team-resume) instead of rewriting its whole old context into the cache.
 * Its work goes on from the board. What tells how long it idled is the session file Claude Code keeps per process,
 * and what tells whether the user typed to it is its transcript: both are Claude Code's undocumented files, so a
 * read that fails falls back to the plain trigger.
 */

import { existsSync, readdirSync, readFileSync } from 'fs';
import { homedir } from 'os';
import { join } from 'path';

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
    // a process that died without cleaning up leaves its file: the latest update is the live one
    let found = null;
    for (const name of names) {
        let o;
        try {
            o = JSON.parse(readFileSync(join(sessionsDir, name), 'utf-8'));
        } catch {
            continue;
        }
        if (typeof o?.tmux !== 'string' || !o.tmux.endsWith(`.${paneId}`)) continue;
        if (!found || (o.updatedAt ?? 0) > (found.updatedAt ?? 0)) found = o;
    }
    if (!found) return null;
    const { sessionId, cwd, status, statusUpdatedAt } = found;
    if (typeof sessionId !== 'string' || typeof cwd !== 'string' || typeof status !== 'string' || !Number.isFinite(statusUpdatedAt)) return null;
    return { sessionId, cwd, status, statusUpdatedAt };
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
            if (content.some((b) => b?.type === 'tool_use' && JSON.stringify(b.input ?? '').includes('board-land'))) typed = false;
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
    if (recipient?.role !== 'worker' || recipient.long_lived) return { result: 'trigger' };
    if (!session) return { result: 'skipped', reason: 'no Claude Code session file names the pane' };
    if (session.status !== 'idle' || now - session.statusUpdatedAt < IDLE_LIMIT_MS) return { result: 'trigger' };
    return { result: 'idle' };
}
