/**
 * Where my-team keeps its teams' state: `~/.my-team/sessions`, or `MY_TEAM_STATE_ROOT_BASE` when it is set.
 * Every command finds a team through this one function.
 */

import { homedir } from 'os';
import { dirname, join, normalize } from 'path';

function expandTilde(p) {
    if (p === '~') return homedir();
    if (p.startsWith('~/') || p.startsWith('~\\')) return join(homedir(), p.slice(2));
    return p;
}

/** Base directory for sessions. */
export function getStateRootBase() {
    const override = process.env.MY_TEAM_STATE_ROOT_BASE?.trim();
    if (override) return normalize(expandTilde(override));
    return join(homedir(), '.my-team', 'sessions');
}

/** A team's documents folder: docs/<team> next to the sessions base, so MY_TEAM_STATE_ROOT_BASE moves it too. */
export function getDocsDir(team) {
    return join(dirname(getStateRootBase()), 'docs', team);
}
