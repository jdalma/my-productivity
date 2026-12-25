/**
 * `my-team shutdown` — end a running team's tmux side. Its state_root is left as it is.
 * Implements AC-17, AC-18.
 */

import { resolveTeamManifest } from './_manifest.js';
import { killTeamSession, killWorkerPanes } from '../lib/tmux-session.js';
import { listPanes, liveness } from '../lib/team-liveness.js';

/** The team's panes: all of a detached session, which is its own; else its live workers', for the session is the user's. */
function teamPanes(manifest, panes) {
    const inSession = panes.filter((p) => p.session === manifest.session_name.split(':')[0]);
    if (manifest.session_mode === 'detached-session') return inSession;
    const { alive } = liveness(manifest, panes);
    return inSession.filter((p) => manifest.workers.some((w) => alive[w.name] && w.pane_id === p.paneId));
}

/** Throws, saying what to do, unless tmux shows that no pane of the team is open any more. `before` are the panes there were. */
async function assertClosed(manifest, before, list) {
    const again = `my-team shutdown --team ${manifest.team_name}`;
    let panes;
    try {
        panes = await list();
    } catch (err) {
        throw new Error(`cannot tell whether team '${manifest.team_name}' was shut down: tmux did not answer (${err.stderr?.trim() || err.message}). Run it again: ${again}`);
    }
    const own = new Set([...teamPanes(manifest, before), ...teamPanes(manifest, panes)].map((p) => p.paneId));
    const open = panes.filter((p) => own.has(p.paneId));
    if (!open.length) return;
    const each = (list, sep) => [...new Set(list)].join(sep);
    // only a detached session may be named to be killed: in the other modes it is the user's
    const how = manifest.session_mode === 'detached-session'
        ? `A shutdown run inside the team's own session leaves it open: run it in another terminal (${again}), or close it from there (${each(open.map((p) => `tmux kill-session -t ${p.session}`), '; ')})`
        : `Run it again (${again}), or close each pane: ${each(open.map((p) => `tmux kill-pane -t ${p.paneId}`), '; ')}`;
    throw new Error(`Team '${manifest.team_name}' was not shut down: ${each(open.map((p) => p.worker || p.paneId), ', ')} still open in session '${each(open.map((p) => p.session), "', '")}'. ${how}.`);
}

export async function runShutdown(opts, deps = {}) {
    const {
        listPanes: _listPanes = listPanes,
        killTeamSession: _killTeamSession = killTeamSession,
        killWorkerPanes: _killWorkerPanes = killWorkerPanes,
    } = deps;
    if (!opts.team) throw new Error('--team is required');
    // Resolve --team as EITHER a team name OR a tmux session name (what
    // `tmux ls` shows), and report under the canonical team_name.
    const { manifest, teamName } = resolveTeamManifest(opts.team, opts.stateRoot);
    opts.team = teamName;
    process.env.MY_TEAM_STATE_ROOT = manifest.state_root;

    const workerPaneIds = manifest.workers.map((w) => w.pane_id);
    const leaderPaneId = manifest.leader_pane;

    console.log(`[my-team] Shutting down team '${opts.team}' (mode: ${manifest.session_mode})...`);

    // A detached session's name is the team's own (it carries a start time), so killing it is
    // always safe. Split-pane panes and a dedicated window live in the user's session, and after
    // a tmux restart their ids may be someone else's: only what is live as this team is killed.
    // When tmux cannot tell, nothing counts as live: only the team's own detached session is killed, and the check
    // after it says whether that closed the team.
    const panes = await _listPanes().catch(() => []);
    const { team_alive, alive } = liveness(manifest, panes);
    if (manifest.session_mode === 'split-pane') {
        // Kill worker panes only (preserve user's host pane)
        await _killWorkerPanes({ paneIds: manifest.workers.filter((w) => alive[w.name]).map((w) => w.pane_id), leaderPaneId });
    } else if (manifest.session_mode === 'dedicated-window' && !team_alive) {
        console.log(`[my-team] Team '${opts.team}' is not running; its window is left alone.`);
    } else {
        // detached-session or dedicated-window: kill whole session/window
        await _killTeamSession(
            manifest.session_name,
            workerPaneIds,
            leaderPaneId,
            { sessionMode: manifest.session_mode }
        );
    }

    await assertClosed(manifest, panes, _listPanes);

    // state_root stays: `start --continue` picks up its mail, work files and events.
    // The manifest stays too; with the session gone, status reads the team as stopped.
    console.log(`[my-team] Team '${opts.team}' shut down.`);
}
