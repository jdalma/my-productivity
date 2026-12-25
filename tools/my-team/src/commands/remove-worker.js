/**
 * `my-team remove-worker` — remove ONE worker from a running team mid-session.
 *
 * Exact inverse of add-worker, in reverse order: add-worker commits by
 * APPENDING to `manifest.workers` (the roster send-message enforces per call),
 * so remove commits by SPLICING it out. That single write is the transaction
 * point — once it lands, peers can no longer address the worker and the pane is
 * just a leftover process to kill.
 *
 * State (mailbox/archive/AGENTS.md) is deliberately left on disk: state_root
 * outlives the run (`start --continue` reuses it, a new `start` moves it to
 * `.bak`). So is a --worktree dir, unless --remove-worktree asks for it to go and
 * nothing in it can be lost (lib/worktree.js).
 */

import { realpathSync } from 'fs';
import { sep } from 'path';

import { resolveTeamManifest, updateManifest } from './_manifest.js';
import { applyTeamLayout, isTmuxPaneNotFoundError, sendToWorker } from '../lib/tmux-session.js';
import { readMailboxFile } from '../lib/tmux-comm.js';
import { tmuxExecAsync } from '../lib/tmux-utils.js';
import { listPanes, liveness } from '../lib/team-liveness.js';
import { removeMergedWorktree } from '../lib/worktree.js';

const realpath = (path) => { try { return realpathSync(path); } catch { return path; } };

export async function runRemoveWorker(opts, deps = {}) {
    const {
        sendToWorker: _sendToWorker = sendToWorker,
        killPane: _killPane = (id) => tmuxExecAsync(['kill-pane', '-t', id]),
        listPanes: _listPanes = listPanes,
    } = deps;

    if (!opts.team) throw new Error('--team is required');
    if (!opts.name) throw new Error('--name is required');

    // Same team-OR-session-name resolution as add-worker/shutdown; adopt the
    // canonical team name so the reload below keys off the real one.
    const { teamName } = resolveTeamManifest(opts.team, opts.stateRoot);
    opts.team = teamName;

    // Who is live, asked before the roster changes: with no answer, a worker taken off the roster would keep a pane
    // nothing points to any more. A stopped team answers too (no panes), and its roster can be fixed.
    let panes;
    try {
        panes = await _listPanes();
    } catch (err) {
        throw new Error(`Worker '${opts.name}' was not removed: tmux did not say which panes are open (${err.stderr?.trim() || err.message}). Nothing has changed; run remove-worker again.`);
    }

    // Commit: from here the worker is off the roster and send-message rejects it.
    let removed;
    const fresh = updateManifest(opts.team, opts.stateRoot, (manifest) => {
        const idx = manifest.workers.findIndex((w) => w.name === opts.name);
        if (idx === -1) throw new Error(`Worker '${opts.name}' is not in team '${opts.team}'.`);
        [removed] = manifest.workers.splice(idx, 1);
    });
    // A stopped team keeps its manifest, and after a tmux restart its pane ids may be another team's
    // panes: only a live worker's pane is killed or typed to.
    const { alive } = liveness({ ...fresh, workers: [...fresh.workers, removed] }, panes);

    // Kill the pane. Never the leader — a worker's pane_id can equal
    // leader_pane in split-pane mode only for the host, which is not a worker,
    // but guard anyway so we never take out the user's own pane.
    const killable = alive[removed.name] && removed.pane_id && removed.pane_id !== fresh.leader_pane;
    let notClosed = null;
    if (killable) {
        try {
            await _killPane(removed.pane_id);
        } catch (err) {
            if (!isTmuxPaneNotFoundError(err)) notClosed = err.stderr?.trim() || err.message;
        }
        try { await applyTeamLayout(fresh.session_name); } catch { /* cosmetic */ }
    }

    // Departure notice — sent only to workers it actually affects, so a removal
    // does not cost one message per remaining worker. Two disjoint groups:
    //
    //   1. Anyone with an open question addressed to the removed worker. That
    //      is a fact on disk: `sent_pending` entries carry `to_worker`
    //      (tmux-comm.js:290). Without the notice they stall on a reply that
    //      can never arrive.
    //   2. The orchestrator(s), who keep the team's ticket record and need to
    //      mark the removed worker's assignment as finished.
    //
    // Everyone else learns the worker is gone from the `roster` field of their
    // next mailbox-list, and send-message would reject the name anyway.
    // Pin the state paths to this team, as every other command does after loading its manifest:
    // TeamPaths prefers MY_TEAM_STATE_ROOT, which a worker pane carries for its OWN team, so without
    // this the mailboxes below would be read from the caller's team instead of this one.
    process.env.MY_TEAM_STATE_ROOT = fresh.state_root;
    const parentDir = fresh.state_root.replace(/\/[^/]+$/, '');
    const waiting = [];
    for (const w of fresh.workers) {
        let mailbox;
        try {
            mailbox = await readMailboxFile(opts.team, w.name, parentDir);
        } catch { continue; } // unreadable mailbox must not block the removal
        const pending = Object.values(mailbox.sent_pending ?? {});
        if (pending.some((p) => p?.to_worker === opts.name)) waiting.push(w);
    }
    const orchestrators = fresh.workers.filter((w) => w.role === 'orchestrator');

    // In a legacy peer team there is no orchestrator and nobody may be waiting,
    // which would leave the removal silent. Fall back to telling everyone —
    // the old behaviour — only in that case.
    let recipients = [...new Set([...waiting, ...orchestrators])];
    if (recipients.length === 0) recipients = fresh.workers;

    const notice =
        `Worker '${opts.name}' finished its assignment and has LEFT team '${opts.team}'. `
        + 'Do not send it messages; if you were waiting on a reply from it, stop waiting and proceed.';
    for (const w of recipients.filter((r) => alive[r.name])) {
        const sent = await _sendToWorker(fresh.session_name, w.pane_id, notice).catch((err) => ({ sent: false, refused: err.message }));
        if (!sent.sent) console.warn(`[my-team] '${w.name}' was not told that '${opts.name}' left (pane ${w.pane_id}): ${sent.refused}`);
    }

    const kept = alive[removed.name] && !killable;
    const paneNote = notClosed ? `pane ${removed.pane_id} NOT closed`
        : killable ? `pane ${removed.pane_id} killed`
            : kept ? `pane ${removed.pane_id} kept (leader)` : 'no live pane';
    console.log(`[my-team] Removed worker '${opts.name}' from team '${opts.team}' (${paneNote}). State kept under ${fresh.state_root}.`);
    if (opts.removeWorktree) {
        const tree = realpath(removed.cwd);
        const sharing = fresh.workers.filter((w) => `${realpath(w.cwd)}${sep}`.startsWith(`${tree}${sep}`));
        const inUse = notClosed || kept ? `the worker's pane is still open`
            : sharing.length ? `${sharing.map((w) => `'${w.name}'`).join(', ')} works in it` : null;
        console.log(`[my-team] ${removeMergedWorktree(removed.cwd, inUse)}`);
    }
    if (notClosed) {
        throw new Error(`'${opts.name}' is off the roster, but its pane ${removed.pane_id} is still open (${notClosed}). Close it with: tmux kill-pane -t ${removed.pane_id}`);
    }
    return { name: opts.name, pane_id: removed.pane_id };
}
