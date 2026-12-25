/**
 * What it takes to launch a worker, one code path for a worker that starts with its team and one added to it later:
 * its state folder and AGENTS.md, its CLI's command line and environment, its manifest entry and its roster line.
 * `team` is a validated config or a manifest (both name team_name, state_root, board, knowledge and solo alike);
 * `worker` is what config/parser.js validateWorker returns.
 */

import { writeFile } from 'fs/promises';
import { join } from 'path';

import { protocolReloadHook } from './protocol-reload.js';
import { getStateRootBase } from './state-root.js';
import { statusHooks } from './status-hook.js';
import { ensureWorkerStateDir, generateWorkerOverlay } from './worker-bootstrap.js';
import { guardLaunch } from './worker-guard.js';

/** AGENT_TYPE → CLI binary name + install hint. */
export const AGENT_CLI = {
    claude: { bin: 'claude', hint: 'npm install -g @anthropic-ai/claude-code' },
    codex: { bin: 'codex', hint: 'npm install -g @openai/codex' },
    gemini: { bin: 'gemini', hint: 'npm install -g @google/gemini-cli' },
    cursor: { bin: 'cursor-agent', hint: 'install cursor-agent CLI' },
};

/**
 * Drop claude session-binding args (--resume <sid>, --session-id <uuid>, ...)
 * before launch_args are persisted to the manifest. They are valid for this one
 * launch only: add-worker copies the caller's persisted launch_args, so a kept
 * `--resume <sid>` would boot the new peer inside the caller's conversation.
 * Claude-only: other CLIs reuse these letters (codex `-c <key=value>` is config).
 */
export function stripSessionArgs(args, agentType) {
    if (agentType !== 'claude') return [...args];
    const out = [];
    for (let i = 0; i < args.length; i++) {
        const a = args[i];
        if (a === '--resume' || a === '-r' || a === '--session-id') {
            if (args[i + 1] !== undefined && !args[i + 1].startsWith('-')) i++;
        } else if (!(a.startsWith('--resume=') || a.startsWith('--session-id=')
            || a === '--continue' || a === '-c' || a === '--fork-session')) {
            out.push(a);
        }
    }
    return out;
}

export const overlayPathOf = (team, workerName) => join(team.state_root, 'workers', workerName, 'AGENTS.md');

/**
 * A worker as its peers' AGENTS.md lists it, from a config worker or a manifest entry. `description` is a one-liner
 * written for peers; a worker without one surfaces the first line of its own brief.
 */
export const rosterEntry = (w) => ({
    name: w.name, agentType: w.agent_type, role: w.description || w.extra_prompt || '', teamRole: w.role ?? null,
});

/** What the manifest keeps of a worker: what the other commands read, and all a restart needs to launch it the same. */
export function manifestEntry(team, worker, paneId) {
    return {
        name: worker.name,
        pane_id: paneId,
        cwd: worker.cwd,
        agent_type: worker.agent_type,
        role: worker.role ?? null,
        long_lived: worker.long_lived === true,
        description: rosterEntry(worker).role.split('\n')[0].trim(),
        extra_prompt: worker.extra_prompt,
        env: worker.env,
        deny: worker.deny,
        launch_args: stripSessionArgs(worker.launch_args, worker.agent_type),
        overlay_path: overlayPathOf(team, worker.name),
    };
}

/**
 * Writes the worker's AGENTS.md and hook settings under the team's state_root. Returns {overlay, launch}: the
 * AGENTS.md text, and what spawnWorkerInPane takes.
 */
export async function prepareWorker(team, worker, teamRoster) {
    await ensureWorkerStateDir(team.team_name, worker.name, team.state_root);
    const overlay = generateWorkerOverlay({
        teamName: team.team_name,
        workerName: worker.name,
        agentType: worker.agent_type,
        workerRole: worker.role ?? null,
        bootstrapInstructions: worker.extra_prompt,
        instructionStateRoot: team.state_root,
        cwd: worker.cwd,
        teamRoster,
        board: team.board ?? null,
        knowledge: team.knowledge ?? null,
        solo: Boolean(team.solo),
    });
    const overlayPath = overlayPathOf(team, worker.name);
    await writeFile(overlayPath, overlay, 'utf-8');

    // deny rules, the protocol reload after a compaction and the status.json writes: hooks passed with
    // --settings, kept out of the manifest's launch_args
    const workerDir = join(team.state_root, 'workers', worker.name);
    const guard = guardLaunch({
        agentType: worker.agent_type, deny: worker.deny, cwd: worker.cwd, workerDir, launchArgs: worker.launch_args,
        hooks: { SessionStart: [protocolReloadHook(overlayPath, overlay)], ...statusHooks(join(workerDir, 'status.json')) },
    });
    if (guard.warning) console.warn(`[my-team] worker '${worker.name}': ${guard.warning}`);

    const identity = `${team.team_name}/${worker.name}`;
    return {
        overlay,
        launch: {
            teamName: team.team_name,
            workerName: worker.name,
            launchBinary: AGENT_CLI[worker.agent_type].bin,
            launchArgs: [...worker.launch_args, ...guard.args],
            envVars: {
                ...worker.env,
                // after the config's env, so nothing there can rename the worker
                MY_TEAM_WORKER: identity,
                MY_TEAM_STATE_ROOT: team.state_root,
                OMC_TEAM_WORKER: identity, // OMC compat
                // a pane's shell has the tmux server's environment, not the one my-team runs in
                ...(process.env.MY_TEAM_STATE_ROOT_BASE?.trim() ? { MY_TEAM_STATE_ROOT_BASE: getStateRootBase() } : {}),
            },
        },
    };
}
