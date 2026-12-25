/**
 * Whether a team and its workers are live, from tmux alone. One rule for
 * status, start's running guard, remove-worker and shutdown.
 */

import { readFile } from 'fs/promises';
import { join } from 'path';

import { PANE_FORMAT, parsePaneLine, tmuxExecAsync } from './tmux-utils.js';

/**
 * All panes on the tmux server as {session, paneId, worker, command}. Empty when no
 * tmux server is running (every team is then dead). Any other failure throws:
 * an empty list would read as "nothing runs", and start would move a live
 * team's state aside. `timeout` (ms) is only for a caller that can do without the answer: past it, this throws too.
 */
export async function listPanes(run = tmuxExecAsync, timeout = undefined) {
    let stdout;
    try {
        ({ stdout } = await run(['list-panes', '-a', '-F', PANE_FORMAT], { timeout }));
    } catch (err) {
        // "server exited": it is on its way out, every pane with it, and closes a new client's connection.
        // "no current target": the server is up with no session left (a leftover client keeps it from exiting)
        if (/no server running|server exited|error connecting to|no current target/.test(err.stderr ?? '')) return [];
        throw err;
    }
    return stdout.split('\n').filter(Boolean).map(parsePaneLine);
}

/**
 * Liveness by (session, @worker_name, pane id), not by pane id alone: tmux pane
 * ids are server-global and get reused, so a stopped team's manifest can point
 * at another team's live pane. A worker is alive only if its team session holds
 * a pane tagged with the worker's name AND it is the manifest's pane (a
 * re-spawned worker with a new pane id means the manifest is stale). The team
 * is alive while one of its workers is: the session alone is not enough, since
 * a split-pane team's session is the user's and outlives the team.
 */
export function liveness(manifest, panes) {
    const session = manifest.session_name.split(':')[0];
    const inSession = panes.filter((p) => p.session === session);
    const alive = Object.fromEntries(manifest.workers.map((w) => [
        w.name,
        inSession.some((p) => p.worker === w.name && p.paneId === w.pane_id),
    ]));
    return { team_alive: Object.values(alive).some(Boolean), alive };
}

/** The team whose manifest is in `stateRoot` is live now; false with no manifest. */
export async function runningByManifest(stateRoot, panes = listPanes) {
    let manifest;
    try {
        manifest = JSON.parse(await readFile(join(stateRoot, 'manifest.json'), 'utf-8'));
    } catch {
        return false;
    }
    return liveness(manifest, await panes()).team_alive;
}
