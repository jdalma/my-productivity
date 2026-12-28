/**
 * `my-team add-worker` — add ONE worker to an ALREADY-RUNNING team mid-session.
 *
 * Counterpart to `start` (AC-28 rejects a second `start` on a live team; this
 * command REQUIRES the team be live). The single sufficient condition for the
 * new worker to send/receive peer messages is its presence in
 * `manifest.workers` — `send-message` enforces roster membership per call
 * (send-message.js:58,65). So the manifest append is the transaction commit
 * point; everything before it is reversible by killing the new pane, and
 * nothing after it can fail destructively.
 *
 * Existing workers learn about the new peer via an in-pane notice (the only
 * runtime-awareness channel — a running worker CLI has already loaded its
 * AGENTS.md, so rewriting it on disk would not reach the live LLM). Per the
 * confirmed design decision we do NOT rewrite existing workers' AGENTS.md.
 *
 * The tmux-touching functions are injected via `deps` so the validation /
 * manifest / rollback logic is unit-testable without a real tmux session.
 */

import { join, resolve } from 'path';
import { homedir } from 'os';

import { loadManifest, resolveTeamManifest, updateManifest } from './_manifest.js';
import { validateWorker } from '../config/parser.js';
import { validateAgentCLIs } from './start.js';
import { tryPidLock } from '../lib/pid-lock.js';
import { trustLine } from '../lib/startup-notice.js';
import { workerNameKey } from '../lib/team-name.js';
import { listPanes, liveness } from '../lib/team-liveness.js';
import { spawnedByNote } from '../lib/worker-bootstrap.js';
import { AGENT_CLI, manifestEntry, overlayPathOf, prepareWorker, rosterEntry, stripSessionArgs } from '../lib/worker-launch.js';
import { createWorktree } from '../lib/worktree.js';
import {
    ASKS_TRUST, addWorkerPane, sendToWorker,
    spawnWorkerInPane, waitForPaneReady,
} from '../lib/tmux-session.js';
import { tmuxExecAsync } from '../lib/tmux-utils.js';

const MAX_WORKERS = 10;

/**
 * Canonical form for comparing two `cwd` values. The manifest stores absolute,
 * tilde-expanded paths (validateWorker does the expansion), but `--cwd` may
 * arrive as `~/foo`, a relative path, or with a trailing slash. Compare only
 * after putting both through this.
 *
 * Deliberately no realpath(): it touches the filesystem and would throw for a
 * path that does not exist yet — this guard must stay side-effect free. A
 * symlinked duplicate therefore slips through, which is the accepted limit.
 */
function normalizeCwd(cwd) {
    if (typeof cwd !== 'string' || cwd === '') return '';
    const expanded = cwd === '~' || cwd.startsWith('~/')
        ? join(homedir(), cwd.slice(1))
        : cwd;
    return resolve(expanded);
}

/**
 * Refuses a worker that the team as `manifest` and `panes` show it cannot take. `cwd` is null while the worker's own
 * worktree is still to be made. Returns the live worker whose pane the new one is split from: not blindly the first,
 * whose pane may be gone, and not the leader pane, which in split-pane mode is the user's own and proves nothing.
 */
function checkRoster(manifest, panes, { name, cwd, allowSharedCwd }) {
    const { alive } = liveness(manifest, panes);
    const anchor = manifest.workers.find((w) => alive[w.name]);
    if (!anchor) {
        throw new Error(`Team '${manifest.team_name}' session is not live (no alive worker pane). Is the team running?`);
    }
    if (manifest.workers.length + 1 > MAX_WORKERS) {
        throw new Error(`workers cannot exceed ${MAX_WORKERS}. Team already has ${manifest.workers.length}.`);
    }
    const twin = manifest.workers.find((w) => workerNameKey(w.name) === workerNameKey(name));
    if (twin?.name === name) throw new Error(`Duplicate worker name '${name}' — already in team '${manifest.team_name}'.`);
    if (twin) throw new Error(`Worker name '${name}' collides with '${twin.name}' after sanitization (names are compared ignoring case, up to 50 characters).`);

    // Shared-cwd guard. Two workers in ONE working tree is the single case git
    // cannot rescue: same branch, same files, so there is no merge conflict to
    // resolve — one worker's edit silently overwrites the other's. (Separate
    // worktrees are fine: different dirs, different branches, conflicts surface
    // at merge.) my-team deliberately does not track file ownership, so this
    // guard is what makes that omission safe.
    const sharing = cwd === null || allowSharedCwd ? [] : manifest.workers.filter((w) => normalizeCwd(w.cwd) === normalizeCwd(cwd));
    if (sharing.length > 0) {
        throw new Error(
            `--cwd ${cwd} is already used by ${sharing.map((w) => `'${w.name}'`).join(', ')}. `
            + 'Two workers in one working tree overwrite each other silently (same branch, so git '
            + 'never reports a conflict). Use --worktree <branch> to give this worker its own '
            + 'working tree. --allow-shared-cwd is the user\'s decision, not a worker\'s.'
        );
    }
    return anchor;
}

export async function runAddWorker(opts, deps = {}) {
    const { listPanes: _listPanes = listPanes } = deps;

    // ── Step 1: validation gates (no side effects; throw on failure) ──
    if (!opts.team) throw new Error('--team is required');
    if (!opts.name) throw new Error('--name is required');
    if (!opts.cwd) throw new Error('--cwd is required');
    if (!opts.agentType) throw new Error('--agent-type is required');

    // Commander camelCases --agent-type → opts.agentType; the validators read
    // snake_case w.agent_type, so map explicitly (a bare opts.agent_type would
    // be undefined and slip through to a crash at spawn).
    // With --worktree, --cwd only says which repository, so a relative one will do.
    const newWorker = { name: opts.name, cwd: opts.worktree ? normalizeCwd(opts.cwd) : opts.cwd, agent_type: opts.agentType };
    if (opts.role !== undefined) newWorker.role = opts.role;
    if (opts.description !== undefined) newWorker.description = opts.description;
    // deny rules are this worker's own (--deny push,repo-write): never inherited from the caller (T59)
    if (opts.deny !== undefined) newWorker.deny = String(opts.deny).split(',').map((r) => r.trim()).filter(Boolean);
    if (opts.longLived) newWorker.long_lived = true;

    // Resolve --team as EITHER a team name OR a tmux session name (what
    // `tmux ls` shows). resolveTeamManifest scans manifests by session_name
    // when the value is not a team dir. CRITICAL: adopt the canonical team
    // name it returns — every downstream step (overlay teamName, MY_TEAM_WORKER
    // env, greeting, and the reload via opts.team) must key off the real
    // team name, not the session-name input. Without this, a session-name input
    // would split a pane and then fail the commit-point reload (dir not found),
    // rolling back and killing the just-spawned pane.
    const { manifest: found, teamName } = resolveTeamManifest(opts.team, opts.stateRoot);
    opts.team = teamName;

    // A worker that runs this command is known by MY_TEAM_WORKER=<team>/<name>; the user has none.
    const caller = found.workers.find((w) => process.env.MY_TEAM_WORKER === `${teamName}/${w.name}`);
    newWorker.extra_prompt = [opts.extraPrompt?.trim() && opts.extraPrompt, caller && spawnedByNote(caller.name, found.board)].filter(Boolean).join('\n\n');

    // Launch flags: explicit --launch-arg wins; otherwise a worker-initiated add inherits the caller's flags, so a peer
    // spawned from a bypass-permissions worker does not stall on prompts. Another agent type's CLI does not know them.
    newWorker.launch_args = opts.launchArgs?.length ? opts.launchArgs
        : caller?.agent_type === opts.agentType ? stripSessionArgs(caller.launch_args ?? [], caller.agent_type) : [];

    // Every check of the arguments and the roster comes before the worktree, the first side effect. validateWorker
    // returns a normalized worker whose `cwd` is tilde-EXPANDED — use that from here on, so `~/foo` reaches tmux
    // split-window and the manifest as the absolute path (matching what start.js stores), never the literal "~/foo".
    const worker = validateWorker(newWorker, found.workers.length, new Set());

    // One add of a name at a time. Two would write one AGENTS.md, and of two `git worktree add` on one path the one
    // that fails can delete the folder the other made.
    const adding = tryPidLock(join(found.state_root, `add-worker-${workerNameKey(worker.name)}.lock`));
    if (!adding.release) throw new Error(`Another add-worker is adding '${worker.name}' to team '${teamName}' right now (pid ${adding.heldBy}).`);
    try {
        const manifest = loadManifest(teamName, opts.stateRoot);
        const anchor = checkRoster(manifest, await _listPanes(), {
            name: worker.name, cwd: opts.worktree ? null : worker.cwd, allowSharedCwd: opts.allowSharedCwd,
        });
        validateAgentCLIs({ workers: [worker] });

        // Role: in a role-declaring team, an added worker without --role defaults
        // to 'worker' (same rule as validateConfig). In a legacy peer team it
        // stays null so no guard activates.
        const teamUsesRoles = manifest.workers.some((w) => w.role === 'orchestrator' || w.role === 'worker');
        worker.role ??= teamUsesRoles ? 'worker' : null;

        if (!opts.worktree) return await addValidatedWorker(opts, deps, manifest, anchor, worker);
        const worktree = await createWorktree(worker.cwd, worker.name, opts.worktree);
        worker.cwd = worktree.path;
        worker.description ||= `worktree ${opts.worktree} of ${worktree.repo}`;
        try {
            return await addValidatedWorker(opts, deps, manifest, anchor, worker);
        } catch (err) {
            try { worktree.remove(); } catch { /* best effort */ }
            throw err;
        }
    } finally {
        adding.release();
    }
}

async function addValidatedWorker(opts, deps, manifest, anchor, worker) {
    const {
        listPanes: _listPanes = listPanes,
        addWorkerPane: _addWorkerPane = addWorkerPane,
        spawnWorkerInPane: _spawnWorkerInPane = spawnWorkerInPane,
        waitForPaneReady: _waitForPaneReady = waitForPaneReady,
        sendToWorker: _sendToWorker = sendToWorker,
        killPane: _killPane = (id) => tmuxExecAsync(['kill-pane', '-t', id]),
    } = deps;
    const { cwd } = worker;

    // ── Step 2: state dir + new worker AGENTS.md (idempotent; no pane yet) ──
    // The roster is the existing workers (the manifest keeps their descriptions) + the newcomer.
    const { launch } = await prepareWorker(manifest, worker, [...manifest.workers, worker].map(rosterEntry));
    const overlayPath = overlayPathOf(manifest, opts.name);

    // ── Step 3: split a new pane (every failure past here kills this pane) ──
    const { paneId } = await _addWorkerPane(
        manifest.session_name, anchor.pane_id, { name: opts.name, cwd }
    );
    const holdsNewPane = (team, panes) => liveness({ ...team, workers: [{ name: worker.name, pane_id: paneId }] }, panes).team_alive;

    try {
        // ── Step 4: spawn the worker CLI (full envVars block, like start) ──
        const launched = await _spawnWorkerInPane(manifest.session_name, paneId, launch);
        if (launched === false) {
            console.warn(`[my-team] '${opts.name}' pane ${paneId} created but CLI NOT launched (see warning above)`);
        }

        // ── Step 5: wait for the pane to be ready ──
        // Best-effort, matching start.js:238 — waitForPaneReady returns false on
        // timeout (it does not throw), and we deliberately ignore that: we still
        // commit the worker even if its CLI didn't signal ready within 30s, just
        // as `start` does for its initial workers. The worker may simply be slow.
        await _waitForPaneReady(paneId, { timeoutMs: 30000 });

        // ── Step 6: the same checks again on the manifest as it is now, then append (commit point) ──
        // Booting took a while: another add may have taken the name or the cwd, or the team may be down (its manifest
        // stays, its panes do not) or up again in a new session.
        const panes = await _listPanes();
        updateManifest(opts.team, opts.stateRoot, (fresh) => {
            checkRoster(fresh, panes, { name: worker.name, cwd, allowSharedCwd: opts.allowSharedCwd });
            if (!holdsNewPane(fresh, panes)) {
                throw new Error(`Worker '${worker.name}' was not added: its new pane ${paneId} is gone from the team's session.`);
            }
            fresh.workers.push(manifestEntry(fresh, worker, paneId));
        });
    } catch (err) {
        // Rollback: discard the orphan pane, leave the manifest untouched. Not by its id alone: a new tmux server counts
        // from %0 again, so in a team started again meanwhile the id can be another worker's.
        try {
            if (holdsNewPane(manifest, await _listPanes())) await _killPane(paneId);
        } catch (e) {
            console.warn(`[my-team] '${worker.name}' was not added, but its pane ${paneId} may still be open (${e.message}). To close it: tmux kill-pane -t ${paneId}`);
        }
        throw err;
    }

    // ── Step 7: join notice (the new worker reports in) ──
    // Awareness of a new peer is ALREADY solved by `mailbox-list`'s `roster`
    // field, which every worker polls each cycle — so a greeting to every peer
    // is a duplicate channel that costs 2N messages per join (N greetings, N
    // answers).
    //
    // So: in a role-declaring team the newcomer reports ONLY to the
    // orchestrator(s), one notice (kind notice), so the orchestrator can
    // tell the user who joined and why. File overlap is deliberately NOT part
    // of that report — parallel work on one repo runs on separate git
    // worktrees, so workers do not share a working tree and git resolves the
    // rest at merge time. In a legacy peer team there is no orchestrator, so
    // the newcomer stays silent and peers learn of it through the roster.
    //
    // The notice embeds the ABSOLUTE overlayPath (same as start.js:259), not a
    // bare "your AGENTS.md": the worker CLI boots in its own cwd and nothing
    // wires the overlay (which lives under state_root, far from cwd) into it, so
    // without the explicit path the worker cannot find its roster and falls back
    // to an unrelated team source. overlayPath is built from runtime values
    // (state_root + worker name) — no session/team name is hardcoded.
    const orchestrators = manifest.workers
        .filter((w) => w.role === 'orchestrator')
        .map((w) => w.name);
    const reportIn = orchestrators.length > 0
        ? ` Then send ONE notice (kind notice) to ${orchestrators.join(', ')} `
          + 'stating your name, your cwd, and your assignment in one line. '
          + 'Do not message any other worker.'
        : ' Do not introduce yourself to peers — they see you in the `roster` '
          + 'field of their next mailbox-list.';
    // T71: an assignment can arrive during this first turn; a worker told only "read, report in" stops there
    const startWork = manifest.board
        ? ' Then run board-inbox and start each task assigned to you with board-take; do not wait for the user.'
        : '';
    const greeting =
        `You just joined team '${opts.team}'. First action: read ${overlayPath} `
        + `for the roster + peer protocol.${reportIn}${startWork}`;
    try {
        const sent = await _sendToWorker(manifest.session_name, paneId, greeting, { afterTrust: true });
        if (sent.refused === ASKS_TRUST) {
            console.warn(trustLine({ name: opts.name, pane_id: paneId, cwd }));
        } else if (!sent.sent) {
            // Surface it: a silently-dropped greeting means the worker never
            // learns its roster path — the exact failure this command exists
            // to prevent.
            console.warn(
                `[my-team] join greeting was NOT delivered to '${opts.name}' (pane ${paneId}): ${sent.refused}. `
                + `The worker may not know its AGENTS.md path — point it to ${overlayPath} manually.`
            );
        }
    } catch { /* warn-only */ }

    console.log(`[my-team] Added worker '${opts.name}' to team '${opts.team}' (pane ${paneId}, cwd: ${cwd}, cli: ${AGENT_CLI[opts.agentType].bin}).`);
    return { name: opts.name, pane_id: paneId, overlay_path: overlayPath };
}
