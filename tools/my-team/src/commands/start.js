/**
 * `my-team start` — boot a multi-project worker team.
 *
 * Implements AC-1 through AC-7 + AC-28 + AC-29.
 *
 * Flow:
 *  1. Resolve config (file or inline)
 *  2. Validate all workers (cwd exists, CLI on PATH, name pattern)
 *  3. Reject if team with same name already running (AC-28)
 *  4. Set MY_TEAM_STATE_ROOT so state-paths uses our absolute root
 *  5. Create tmux topology with per-worker cwd
 *  6. For each worker: ensure state dir, write AGENTS.md overlay
 *  7. Spawn worker CLI in each pane, wait for ready
 *  8. Send a short startup notice into each pane
 *  9. Persist manifest for status/shutdown to find
 */

import { execFileSync } from 'child_process';
import { mkdir, readFile, writeFile, rm, rename } from 'fs/promises';
import { existsSync } from 'fs';
import { homedir } from 'os';
import { join, normalize, sep } from 'path';

import { loadConfig, autoDiscoverConfig, missingKnowledge, parseInlineWorkerSpec, validateConfig } from '../config/parser.js';
import { setStateRoot } from '../lib/state-root.js';
import {
    createTeamSession, spawnWorkerInPane, waitForPaneReady,
    isUnixLikeOnWindows, sanitizeName,
} from '../lib/tmux-session.js';
import { tmuxShell, tmuxExecAsync } from '../lib/tmux-utils.js';
import {
    generateWorkerOverlay, ensureWorkerStateDir,
} from '../lib/worker-bootstrap.js';
import { atomicWriteJson } from '../lib/fs-utils.js';
import { guardLaunch } from '../lib/worker-guard.js';
import { protocolReloadHook } from '../lib/protocol-reload.js';
import { statusHooks } from '../lib/status-hook.js';
import { listPanes, runningByManifest } from '../lib/team-liveness.js';
import { lastHandoff, sendStartupNotices, startupNotice } from '../lib/startup-notice.js';
import { mailAndState } from './status.js';
import { decisionsOf } from '../board/core/queries.js';
import { TERMINAL } from '../board/core/rules.js';
import { migrateBoardFile, openBoardFileReadonly } from '../board/compose.js';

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

/**
 * Guard against moving a dangerous path aside. A team's state_root is expected
 * to be a leaf session directory (e.g. ~/.my-team/sessions/<team>), several
 * levels deep and never the home dir or filesystem root.
 *
 * Returns true when `stateRoot` is safe to move aside wholesale.
 */
export function isSafeToWipe(stateRoot) {
    if (!stateRoot || typeof stateRoot !== 'string') return false;
    const norm = normalize(stateRoot).replace(/[/\\]+$/, '');
    if (!norm) return false;

    const home = normalize(homedir());
    if (norm === home) return false;
    if (norm === '/' || /^[A-Za-z]:\\?$/.test(norm)) return false; // posix root / windows drive root

    // Require at least 3 path segments below root so we never nuke a top-level
    // dir. ~/.my-team/sessions/<team> is 5+ on macOS; this is a conservative floor.
    const segments = norm.split(sep).filter(Boolean);
    if (segments.length < 3) return false;

    return true;
}

/** Where `stateRoot` is backed up now: `<stateRoot>.<yyyymmdd-hhmmssmmm>.bak`; still ends in `.bak`, which status skips. */
export function backupPathFor(stateRoot) {
    const stamp = new Date().toISOString().replace(/[-:.]/g, '').replace('T', '-').replace('Z', '');
    let path = `${stateRoot}.${stamp}.bak`;
    for (let n = 2; existsSync(path); n++) path = `${stateRoot}.${stamp}-${n}.bak`;
    return path;
}

/**
 * Back up `stateRoot` to `<stateRoot>.<timestamp>.bak`, leaving it gone from its original location. The
 * timestamp keeps every earlier backup: a second restart no longer replaces the first one's board.
 *
 * The user chose to always keep a backup, so if the atomic rename fails (e.g.
 * EXDEV across filesystems) we do NOT delete the state — we preserve it and
 * report the failure. Failure mode is "state kept, overlap persists, user
 * warned", never "state destroyed without a backup".
 *
 * Returns { backedUpTo } on success, or { backedUpTo: null, error } on failure.
 */
export async function backupAndRemoveStateRoot(stateRoot, bakPath = backupPathFor(stateRoot)) {
    try {
        await rename(stateRoot, bakPath);
        return { backedUpTo: bakPath };
    } catch (err) {
        return { backedUpTo: null, error: err };
    }
}

/**
 * What a board.db under `stateRoot` still holds that a restart moves aside: open and backlog findings,
 * tasks not done or cancelled, open decisions. Read only (the store opens readonly, so no migration and no
 * write lock). Null when there is no board.db; a line saying so when it cannot be read.
 */
export async function unfinishedBoardSummary(stateRoot) {
    const file = join(stateRoot, 'board.db');
    if (!existsSync(file)) return null;
    let store;
    try {
        store = await openBoardFileReadonly(file);
        const findings = await store.list('finding', { state: ['open', 'backlog'] });
        const tasks = (await store.list('task', {})).filter((t) => !TERMINAL.includes(t.state));
        const log = await store.logSince(0, Number.MAX_SAFE_INTEGER);
        const decisions = decisionsOf(log, tasks, await store.list('decision', {})).filter((d) => d.state === 'open');
        const n = (state) => findings.filter((f) => f.state === state).length;
        return `board.db: open finding ${n('open')}, backlog finding ${n('backlog')}, unfinished task ${tasks.length}, open decision ${decisions.length}`;
    } catch (err) {
        return `board.db could not be read (${err.message})`;
    } finally {
        await store?.close();
    }
}

/**
 * Readies `stateRoot` for a run. A new team (`keep` false) never inherits a
 * previous run's mail, work files or events: an existing state_root moves to
 * <state_root>.<timestamp>.bak first, and the start stops if it cannot. `keep` (--continue)
 * uses it as it is, or starts a new team when there is none.
 */
export async function prepareStateRoot(stateRoot, { keep }) {
    if (keep) {
        if (!existsSync(stateRoot)) {
            console.log(`[my-team] --continue: no previous state at ${stateRoot}; starting a new team.`);
        } else if (existsSync(join(stateRoot, 'board.db'))) {
            // the team is down here (runStart's running guard): the one time its board may move to this schema (T50)
            await migrateBoardFile(join(stateRoot, 'board.db')).catch((err) => {
                console.warn(`[my-team] --continue: the board was not migrated (${err.message}); its board commands may fail.`);
            });
        }
    } else if (existsSync(stateRoot)) {
        if (!isSafeToWipe(stateRoot)) {
            throw new Error(`state_root ${stateRoot} looks unsafe to move aside. Clear it manually, or pass --continue to keep it.`);
        }
        const bakPath = backupPathFor(stateRoot);
        const summary = await unfinishedBoardSummary(stateRoot);
        if (summary) console.error(`[my-team] ${summary}. Moving the previous state to ${bakPath} (--continue keeps it in place).`);
        const { backedUpTo, error } = await backupAndRemoveStateRoot(stateRoot, bakPath);
        if (!backedUpTo) {
            throw new Error(`Could not move the previous state ${stateRoot} to a .bak (${error?.message}); it is kept. Clear it manually, or pass --continue to keep it.`);
        }
        console.log(`[my-team] New team: the previous state moved to ${backedUpTo}.`);
    }
    await mkdir(stateRoot, { recursive: true });
}

export function commandExists(cmd) {
    try {
        const lookup = process.platform === 'win32' ? 'where' : 'which';
        execFileSync(lookup, [cmd], { stdio: 'ignore' });
        return true;
    } catch {
        return false;
    }
}

/** Check no tmux session conflicts with this team name (AC-28). */
function isTeamAlreadyRunning(teamName) {
    try {
        const output = tmuxShell("list-sessions -F '#{session_name}'", {
            timeout: 5000, stdio: ['pipe', 'pipe', 'pipe'],
        });
        const prefix = `my-team-${sanitizeName(teamName)}-`;
        return output.trim().split('\n').some((s) => s.startsWith(prefix));
    } catch {
        return false; // no tmux server yet
    }
}

/**
 * Resolve config from CLI args.
 *  Priority:
 *    1. --config <path>
 *    2. auto-discover ./my-team.json or ./team.json in callerCwd
 *    3. inline --worker (--name + --worker name:agent:cwd ...)
 *  --detached / --new-window turn their mode on over whatever the config says (T5).
 */
export function resolveConfig(opts, callerCwd) {
    const config = configFrom(opts, callerCwd);
    if (opts.detached) config.detached = true;
    if (opts.newWindow) config.new_window = true;
    return config;
}

function configFrom(opts, callerCwd) {
    // a config another command built (solo)
    if (opts.teamConfig) return validateConfig(opts.teamConfig);
    // Inline mode: --name + at least one --worker
    if (Array.isArray(opts.worker) && opts.worker.length > 0) {
        if (!opts.name) {
            throw new Error('--name is required when using inline --worker flags');
        }
        const workers = opts.worker.map((spec) => parseInlineWorkerSpec(spec));
        return validateConfig({ team_name: opts.name, workers });
    }
    // File mode
    let configPath = opts.config;
    if (!configPath) {
        configPath = autoDiscoverConfig(callerCwd);
        if (!configPath) {
            throw new Error(
                'No config file. Pass --config <path>, or place my-team.json / team.json in current directory, or use inline --worker.'
            );
        }
    }
    return loadConfig(configPath);
}

/**
 * Validate that every worker's agent CLI is on PATH (AC-29).
 */
export function validateAgentCLIs(config) {
    for (const w of config.workers) {
        const info = AGENT_CLI[w.agent_type];
        if (!info) throw new Error(`Unknown agent_type for worker '${w.name}': ${w.agent_type}`);
        if (!commandExists(info.bin)) {
            throw new Error(
                `Worker '${w.name}' requires '${info.bin}', but command not found. Install: ${info.hint}`
            );
        }
    }
}

export async function runStart(opts, { listPanes: panes = listPanes } = {}) {
    const callerCwd = process.cwd();
    const config = resolveConfig(opts, callerCwd);

    // AC-29: agent CLI existence
    validateAgentCLIs(config);

    // AC-28: refuse if already running. The session name finds a detached team; the manifest
    // finds one in split-pane or window mode, which lives in the user's own session.
    if (isTeamAlreadyRunning(config.team_name) || await runningByManifest(config.state_root, panes)) {
        throw new Error(
            `Team '${config.team_name}' is already running. Use 'my-team shutdown --team ${config.team_name}' first.`
        );
    }

    // State root setup: env var so OMC-borrowed modules find our root
    process.env.MY_TEAM_STATE_ROOT = config.state_root;
    setStateRoot(config.state_root);

    if (opts.dryRun) {
        console.log('# my-team start --dry-run');
        console.log(JSON.stringify({
            team_name: config.team_name,
            state_root: config.state_root,
            board: config.board,
            detached: config.detached,
            new_window: config.new_window,
            workers: config.workers.map((w) => ({
                name: w.name, cwd: w.cwd, agent_type: w.agent_type, role: w.role, long_lived: w.long_lived, launch_args: w.launch_args,
                has_extra_prompt: Boolean(w.extra_prompt && w.extra_prompt.trim()),
            })),
        }, null, 2));
        return { dryRun: true, config };
    }

    for (const path of missingKnowledge(config.knowledge)) {
        console.warn(`[my-team] knowledge document ${path} is not there; workers will be told of it anyway (T68)`);
    }

    await prepareStateRoot(config.state_root, { keep: Boolean(opts.continue) });
    // when the last run started: a handoff made since then is that run's, and a worker in a new conversation reads it
    const lastStart = opts.continue
        ? await readFile(join(config.state_root, 'manifest.json'), 'utf-8').then((t) => JSON.parse(t).started_at).catch(() => null)
        : null;

    // Build worker specs (name + cwd) for createTeamSession
    const workerSpecs = config.workers.map((w) => ({ name: w.name, cwd: w.cwd }));

    console.log(`[my-team] Creating tmux topology for team '${config.team_name}' with ${workerSpecs.length} worker(s)...`);

    const session = await createTeamSession(config.team_name, workerSpecs, {
        newWindow: config.new_window,
        detached: config.detached,
    });
    console.log(`[my-team] Session: ${session.sessionName} (mode: ${session.sessionMode})`);
    console.log(`[my-team] Host pane (monitor): ${session.leaderPaneId}`);

    // For each worker: state dir, task file, AGENTS.md overlay, initial inbox, spawn CLI
    const overlays = new Map();   // per worker: its AGENTS.md before this start and now (T66)
    const manifest = {
        team_name: config.team_name,
        state_root: config.state_root,
        session_name: session.sessionName,
        session_mode: session.sessionMode,
        leader_pane: session.leaderPaneId,
        started_at: new Date().toISOString(),
        ...(config.group ? { group: config.group } : {}),
        ...(config.board ? { board: config.board } : {}),
        ...(config.knowledge ? { knowledge: config.knowledge } : {}),
        // always written: a manifest without it is of a start that did not record it, and `api guide` cannot tell that team's kind
        solo: Boolean(config.solo),
        workers: [],
    };

    // Build roster once so every worker's AGENTS.md can list its peers by name.
    // Names here are the same strings used as to_worker in send-message and as
    // pane titles, so workers can call each other by what they see on screen.
    // `role` prefers the worker's `description` (a one-liner written for peers)
    // and falls back to `extra_prompt` (the worker's own instructions) so
    // configs predating the `description` field still surface something.
    const teamRoster = config.workers.map((peer) => ({
        name: peer.name,
        agentType: peer.agent_type,
        role: peer.description || peer.extra_prompt || '',
        teamRole: peer.role ?? null,
    }));

    for (let i = 0; i < config.workers.length; i++) {
        const w = config.workers[i];
        const pane = session.workerPanes[i];
        if (!pane) {
            throw new Error(`tmux did not return a pane for worker '${w.name}'`);
        }

        // 1. state directory
        await ensureWorkerStateDir(config.team_name, w.name, config.state_root);
        const workerDir = join(config.state_root, 'workers', w.name);
        await mkdir(workerDir, { recursive: true });

        // 2. AGENTS.md overlay (per worker)
        const overlay = generateWorkerOverlay({
            teamName: config.team_name,
            workerName: w.name,
            agentType: w.agent_type,
            workerRole: w.role ?? null,
            bootstrapInstructions: w.extra_prompt,
            instructionStateRoot: config.state_root,
            cwd: w.cwd,
            teamRoster,
            board: config.board,
            knowledge: config.knowledge,
            solo: config.solo,
        });
        const overlayPath = join(workerDir, 'AGENTS.md');
        // under --continue, the one the worker read last time: its startup notice depends on what changed (T66)
        const previousOverlay = opts.continue ? await readFile(overlayPath, 'utf-8').catch(() => null) : null;
        await writeFile(overlayPath, overlay, 'utf-8');
        overlays.set(w.name, { previous: previousOverlay, current: overlay });

        // 5. spawn CLI in pane
        const agentBin = AGENT_CLI[w.agent_type].bin;
        const launchArgs = Array.isArray(w.launch_args) ? w.launch_args : [];

        // Warn on known dangerous flags but do not block — caller owns the risk.
        const dangerousFlags = launchArgs.filter((a) => /^--dangerously-/.test(a));
        if (dangerousFlags.length > 0) {
            process.stderr.write(
                `[my-team] worker '${w.name}' launching ${agentBin} with dangerous flag(s): ${dangerousFlags.join(' ')}\n`
            );
        }

        // deny rules, the protocol reload after a compaction and the status.json writes: hooks passed with
        // --settings, kept out of the manifest's launch_args (T59)
        const guard = guardLaunch({
            agentType: w.agent_type, deny: w.deny, cwd: w.cwd, workerDir, launchArgs,
            hooks: { SessionStart: [protocolReloadHook(overlayPath, overlay)], ...statusHooks(join(workerDir, 'status.json')) },
        });
        if (guard.warning) console.warn(`[my-team] worker '${w.name}': ${guard.warning}`);

        const startConfig = {
            teamName: config.team_name,
            workerName: w.name,
            launchBinary: agentBin,
            launchArgs: [...launchArgs, ...guard.args],
            envVars: {
                ...(w.env || {}),
                // after the config's env, so nothing there can rename the worker (T58)
                MY_TEAM_WORKER: `${config.team_name}/${w.name}`,
                MY_TEAM_STATE_ROOT: config.state_root,
                OMC_TEAM_WORKER: `${config.team_name}/${w.name}`, // OMC compat
            },
        };
        const launched = await spawnWorkerInPane(session.sessionName, pane.paneId, startConfig);
        const argsHint = launchArgs.length > 0 ? ` args=[${launchArgs.join(' ')}]` : '';
        if (launched === false) {
            console.warn(`[my-team] worker '${w.name}' pane ${pane.paneId} created but CLI NOT launched (see warning above)`);
        } else {
            console.log(`[my-team] Spawned worker '${w.name}' in pane ${pane.paneId} (cwd: ${w.cwd}, cli: ${agentBin}${argsHint})`);
        }

        manifest.workers.push({
            name: w.name,
            pane_id: pane.paneId,
            cwd: w.cwd,
            agent_type: w.agent_type,
            // Persisted so send-message can enforce role routing per call.
            role: w.role ?? null,
            // Persisted so a message to this worker can tell whether to wake it in a new conversation.
            long_lived: w.long_lived === true,
            // Persisted so the roster served by mailbox-list / api roster and
            // add-worker's overlay carry the same one-liner peers saw at boot.
            description: (w.description || w.extra_prompt || '').split('\n')[0].trim(),
            // Persisted so a worker-initiated add-worker can inherit them.
            launch_args: stripSessionArgs(launchArgs, w.agent_type),
            overlay_path: overlayPath,
        });
    }

    // Wait for all panes ready (best effort), then send startup triggers
    console.log('[my-team] Waiting for workers to be ready...');
    await Promise.all(
        manifest.workers.map((w) => waitForPaneReady(w.pane_id, { timeoutMs: 30000 }))
    );

    // Re-assert @worker_name after workers are ready. The createTeamSession
    // call already set it, but a re-apply here is cheap insurance against
    // any race where a worker CLI restart could clear pane-scoped options.
    for (const w of manifest.workers) {
        try {
            await tmuxExecAsync(['set-option', '-p', '-t', w.pane_id, '@worker_name', w.name]);
        } catch { /* ignore — title is cosmetic */ }
    }

    // Startup notice: tell each worker to read its AGENTS.md and wait for the
    // user (in this pane) or peer messages (via mailbox). A worker that resumes
    // its conversation under --continue already holds its instructions: it is
    // told only what changed, or about waiting mail, or nothing (T66).
    const notices = [];
    for (const w of manifest.workers) {
        const cfg = config.workers.find((c) => c.name === w.name);
        const { previous, current } = overlays.get(w.name);
        const notice = startupNotice({
            overlayPath: `${config.state_root}/workers/${w.name}/AGENTS.md`, keep: Boolean(opts.continue), previous, current,
            agentType: w.agent_type, launchArgs: cfg?.launch_args ?? [], mail: await mailAndState(config.team_name, w.name),
            board: Boolean(config.board), handoff: lastHandoff(config.team_name, w.name, lastStart),
        });
        if (notice === null) console.log(`[my-team] '${w.name}' resumes with the same AGENTS.md and no mail: no startup notice.`);
        notices.push({ name: w.name, pane_id: w.pane_id, notice });
    }
    for (const name of await sendStartupNotices(session.sessionName, notices)) {
        const { pane_id, notice } = notices.find((n) => n.name === name);
        console.warn(`[my-team] startup notice NOT delivered to '${name}' (pane ${pane_id}). Check that pane, then type: ${notice}`);
    }
    console.log('[my-team] Startup notices sent. Team is live.');

    // In detached mode the host pane is just an empty shell that no one is
    // typing in — auto-start `my-team monitor` there so the user sees
    // worker-to-worker traffic the moment they attach. The host pane is not
    // an orchestrator; it is purely the user's observation surface.
    //
    // In in-place mode the host pane is the user's own pane (they ran
    // `my-team start` from there). Auto-running monitor would lock their
    // keyboard input, so we only print a tip.
    if (session.sessionMode === 'detached-session') {
        try {
            await tmuxExecAsync([
                'send-keys', '-t', session.leaderPaneId,
                `my-team monitor ${config.team_name}`, 'Enter',
            ]);
            console.log(`[my-team] Auto-started 'my-team monitor ${config.team_name}' in host pane`);
        } catch (err) {
            console.warn(`[my-team] Could not auto-start monitor: ${err.message}`);
        }
    } else {
        console.log(`[my-team] Tip: run 'my-team monitor ${config.team_name}' in the host pane to watch worker traffic`);
    }

    // Persist manifest for status/shutdown
    const manifestPath = join(config.state_root, 'manifest.json');
    atomicWriteJson(manifestPath, manifest);
    console.log(`[my-team] Manifest: ${manifestPath}`);

    return { dryRun: false, manifest };
}
