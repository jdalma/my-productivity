/**
 * `my-team status` — show team state and worker liveness.
 *
 * Besides tmux liveness, each worker line surfaces what only its own files
 * know: the self-reported state from status.json (blocked + reason is the
 * one that matters) and mail that is stuck — spool files never absorbed,
 * inbox entries never consumed, questions still waiting for an answer.
 * Those are the signals of a worker that stalled without saying so.
 */

import { existsSync } from 'fs';
import { readdir, readFile } from 'fs/promises';
import { join } from 'path';

import { loadManifest } from './_manifest.js';
import { openBoardFileReadonly } from '../board/compose.js';
import { approvedLandings, decisionsOf, staleCounts, staleDoing } from '../board/core/queries.js';
import { getStateRootBase } from '../lib/state-root.js';
import { listPanes, liveness } from '../lib/team-liveness.js';
import { readMailboxFile } from '../lib/tmux-comm.js';
import { TeamPaths } from '../lib/state-paths.js';
import { isShell } from '../lib/tmux-utils.js';

export async function mailAndState(teamName, workerName) {
    let state = null, reason = null;
    try {
        const s = JSON.parse(await readFile(TeamPaths.workerStatus(teamName, workerName), 'utf-8'));
        state = s.state ?? null;
        reason = s.reason ?? null;
    } catch { /* never written */ }

    let spool = 0;
    try {
        spool = (await readdir(TeamPaths.incomingSpoolDir(teamName, workerName))).filter((n) => n.endsWith('.json')).length;
    } catch { /* no spool dir */ }

    let unread = 0, sentPending = 0, oldestPendingAt = null;
    try {
        const mb = await readMailboxFile(teamName, workerName, process.cwd());
        unread = Object.keys(mb.inbox).length;
        const pending = Object.values(mb.sent_pending);
        sentPending = pending.length;
        oldestPendingAt = pending.map((p) => p.sent_at).filter(Boolean).sort()[0] ?? null;
    } catch (err) {
        reason = reason ?? `mailbox unreadable: ${err.message}`;
    }

    return { state, reason, spool, unread, sent_pending: sentPending, oldest_pending_at: oldestPendingAt };
}

function hoursSince(iso) {
    return Math.round((Date.now() - Date.parse(iso)) / 3_600_000);
}

/** Team dirs to scan for `--all`: `.bak` copies and `.omc` are not teams. */
export function teamDirs(names) {
    return names.filter((n) => !n.endsWith('.bak') && n !== '.omc');
}

/**
 * What status reads of the team's board: `{stale_doing, stale_counts, waiting_counts}`, the doing and changes
 * tasks with no record for over 24 hours, how many old open findings, old open decisions and backlog findings
 * there are (core/queries.js), and how many decisions are open and how many tasks wait, of any age; `{}` for a
 * team without a board file. A board that cannot be read (a broken file, a newer schema) gives
 * `{board_error}`: status is how the user looks at a team in trouble, so it shows the rest.
 */
async function boardOf(manifest) {
    const file = join(manifest.state_root, 'board.db');
    // as openBoard: a board item without a store is sqlite
    if (!manifest.board || manifest.board.store === 'memory' || !existsSync(file)) return {};
    try {
        const store = await openBoardFileReadonly(file);
        try {
            const tasks = await store.list('task', {}), log = await store.logSince(0, Number.MAX_SAFE_INTEGER);
            const decisions = decisionsOf(log, tasks, await store.list('decision', {}));
            return {
                stale_doing: staleDoing(tasks, log, decisions),
                stale_counts: staleCounts(await store.list('finding', {}), await approvedLandings(store), decisions),
                waiting_counts: {
                    open_decisions: decisions.filter((d) => d.state === 'open').length,
                    waiting_tasks: tasks.filter((t) => t.state === 'waiting').length,
                },
            };
        } finally {
            await store.close();
        }
    } catch (err) {
        return { board_error: err.message };
    }
}

async function teamStatus(manifest, panes) {
    process.env.MY_TEAM_STATE_ROOT = manifest.state_root;
    const { team_alive, alive } = liveness(manifest, panes);
    const shellPanes = new Set(panes.filter((p) => isShell(p.command)).map((p) => p.paneId));
    // env can hold a secret, and the brief is long: neither is what a status is read for
    const workers = await Promise.all(manifest.workers.map(async ({ env: _env, extra_prompt: _brief, ...w }) => ({
        ...w,
        alive: alive[w.name],
        cli_running: alive[w.name] && !shellPanes.has(w.pane_id),
        ...(await mailAndState(manifest.team_name, w.name)),
    })));
    return {
        team_name: manifest.team_name,
        group: manifest.group ?? null,
        state_root: manifest.state_root,
        session: manifest.session_name,
        session_mode: manifest.session_mode,
        started_at: manifest.started_at,
        team_alive,
        workers,
        ...(await boardOf(manifest)),
    };
}

async function runStatusAll() {
    const base = getStateRootBase();
    const panes = await listPanes();
    const teams = [];
    let entries;
    try {
        entries = await readdir(base, { withFileTypes: true });
    } catch (err) {
        if (err.code !== 'ENOENT') throw err;
        entries = []; // no team ever started on this machine
    }
    for (const name of teamDirs(entries.filter((d) => d.isDirectory()).map((d) => d.name)).sort()) {
        let manifest;
        try {
            manifest = JSON.parse(await readFile(join(base, name, 'manifest.json'), 'utf-8'));
        } catch (err) {
            if (err.code !== 'ENOENT') console.error(`skip ${name}: ${err.message}`);
            continue;
        }
        teams.push(await teamStatus(manifest, panes));
    }
    console.log(JSON.stringify({ teams }, null, 2));
}

export async function runStatus(opts) {
    if (opts.all) {
        if (!opts.json) throw new Error('--all requires --json');
        if (opts.team) throw new Error('--all and --team are mutually exclusive');
        return runStatusAll();
    }
    if (!opts.team) throw new Error('--team is required');
    const manifest = loadManifest(opts.team, opts.stateRoot);
    const status = await teamStatus(manifest, await listPanes());
    const workerStatus = status.workers;

    if (opts.json) {
        console.log(JSON.stringify(status, null, 2));
        return;
    }

    console.log(`Team: ${manifest.team_name}`);
    console.log(`State root: ${manifest.state_root}`);
    console.log(`Tmux session: ${manifest.session_name} (${manifest.session_mode})`);
    console.log(`Started: ${manifest.started_at}`);
    console.log(`\nWorkers (${workerStatus.length}):`);
    const nameWidth = Math.max(...workerStatus.map((w) => w.name.length));
    for (const w of workerStatus) {
        const dot = w.alive ? '●' : '○';
        const pending = w.sent_pending
            ? `pending=${w.sent_pending} (oldest ${hoursSince(w.oldest_pending_at)}h)`
            : 'pending=0';
        console.log(
            `  ${dot} ${w.name.padEnd(nameWidth)} ${(w.alive ? 'alive' : 'dead').padEnd(5)}  ` +
            `state=${(w.state ?? '-').padEnd(8)} spool=${w.spool} unread=${w.unread} ${pending}  cwd=${w.cwd}`
        );
        if (w.alive && !w.cli_running) console.log('      no CLI: only a shell runs in the pane');
        if (w.state === 'blocked' && w.reason) console.log(`      reason: ${w.reason}`);
    }
    const c = status.stale_counts, w = status.waiting_counts;
    const n = (count, noun) => `${count} ${noun}${count === 1 ? '' : 's'}`;
    if (c && (c.old_open_findings || c.old_open_decisions || c.backlog_findings)) {
        console.log(`\nBoard: ${n(c.old_open_findings, 'open finding')} over 7d, ${n(c.old_open_decisions, 'open decision')} over 8h, ${n(c.backlog_findings, 'backlog finding')}`);
    }
    if (w && (w.open_decisions || w.waiting_tasks)) console.log(`\nWaiting on the user: ${n(w.open_decisions, 'open decision')}, ${n(w.waiting_tasks, 'waiting task')}`);
    if (status.board_error) console.log(`\nBoard not read: ${status.board_error}`);
    if (status.stale_doing?.length) {
        console.log(`\nDoing or changes with no record for over 24h (${status.stale_doing.length}):`);
        for (const t of status.stale_doing) {
            const decisions = t.open_decisions.length ? `  open decisions: ${t.open_decisions.join(', ')}` : '';
            console.log(`  ${t.task_id}  ${t.assignee}  ${t.state}  last record ${t.last_at} (${hoursSince(t.last_at)}h ago)${decisions}`);
        }
    }
}
