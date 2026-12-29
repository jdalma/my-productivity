/**
 * `my-team start` — boot a multi-project worker team.
 *
 * Implements AC-1 through AC-7 + AC-28 + AC-29.
 *
 * Flow:
 *  1. Resolve config (file or inline)
 *  2. Validate all workers (cwd exists, CLI on PATH, name pattern)
 *  3. Set MY_TEAM_STATE_ROOT so state-paths uses our absolute root
 *  4. Lock out another start of the team, and reject if it is already running (AC-28)
 *  5. Create tmux topology with per-worker cwd
 *  6. Ready the state root, and persist the manifest for status/shutdown to find
 *  7. For each worker: ensure state dir, write AGENTS.md overlay, spawn its CLI
 *  8. Wait for ready, then send a short startup notice into each pane
 */

import { execFileSync } from 'child_process';
import { mkdir, readFile, rm, rename } from 'fs/promises';
import { existsSync, readdirSync } from 'fs';
import { homedir } from 'os';
import { basename, dirname, join, normalize, sep } from 'path';

import { loadConfig, autoDiscoverConfig, missingKnowledge, parseInlineWorkerSpec, validateConfig } from '../config/parser.js';
import { getStateRootBase } from '../lib/state-root.js';
import {
    ASKS_TRUST, createTeamSession, killTeamSession, sendToWorker, spawnWorkerInPane, waitForPaneReady,
    isUnixLikeOnWindows, sanitizeName,
} from '../lib/tmux-session.js';
import { tmuxExecAsync } from '../lib/tmux-utils.js';
import { atomicWriteJson } from '../lib/fs-utils.js';
import { eventsLogPath } from '../lib/events.js';
import { tryPidLock } from '../lib/pid-lock.js';
import { AGENT_CLI, manifestEntry, overlayPathOf, prepareWorker, rosterEntry } from '../lib/worker-launch.js';
import { shellQuote } from '../lib/worker-guard.js';
import { listPanes, runningByManifest } from '../lib/team-liveness.js';
import { lastHandoff, sendStartupNotices, startupNotice, trustLine } from '../lib/startup-notice.js';
import { mailAndState } from './status.js';
import { decisionsOf } from '../board/core/queries.js';
import { TERMINAL } from '../board/core/rules.js';
import { migrateBoardFile, openBoardFileReadonly } from '../board/compose.js';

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
 * The newest backup of `stateRoot` that holds a run (its manifest), or null. One that was used (it has events) comes
 * before a newer one that was not. A plain `<stateRoot>.bak`, which has no time, counts as the oldest.
 */
function newestBackup(stateRoot) {
    const dir = dirname(stateRoot), name = basename(stateRoot);
    if (!existsSync(dir)) return null;
    const stamp = (n) => n.slice(name.length + 1, -'.bak'.length);
    const used = (n) => existsSync(eventsLogPath(join(dir, n)));
    const newest = readdirSync(dir)
        .filter((n) => n.startsWith(`${name}.`) && n.endsWith('.bak') && existsSync(join(dir, n, 'manifest.json')))
        .sort((a, b) => used(b) - used(a) || (stamp(a) < stamp(b) ? 1 : -1))[0];
    return newest ? join(dir, newest) : null;
}

/**
 * Readies `stateRoot` for a run. A new team (`keep` false) never inherits a
 * previous run's mail, work files or events: an existing state_root moves to
 * <state_root>.<timestamp>.bak first, and the start stops if it cannot. `keep` (--continue)
 * uses it as it is, or starts a new team when it holds no run. When there is no run, or one that was never used (a new
 * start stopped halfway, after it had moved the state), it says which backup to go back to.
 */
export async function prepareStateRoot(stateRoot, { keep }) {
    if (keep) {
        const ran = existsSync(join(stateRoot, 'manifest.json'));
        const backup = ran && existsSync(eventsLogPath(stateRoot)) ? null : newestBackup(stateRoot);
        if (!ran || backup) {
            console.log(`[my-team] --continue: ${ran ? `the last run at ${stateRoot} has no message and no board change.` : `no previous state at ${stateRoot}; starting a new team.`}`
                + (backup ? ` An earlier run is in ${backup}. To continue from it, shut this team down, put that folder in place of ${stateRoot}, and start again.` : ''));
        }
        if (existsSync(join(stateRoot, 'board.db'))) {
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

/**
 * Refuses a team that runs already. The session name finds a detached team; the manifest finds one in split-pane or
 * window mode, which lives in the user's own session. What follows the name in a session's is a start time with no
 * hyphen, so `shop` is not taken for the running `shop-payment`.
 */
async function refuseRunning(config, panes) {
    const live = await panes();
    const ownSession = new RegExp(`^my-team-${sanitizeName(config.team_name)}-[^-]+$`);
    if (live.some((p) => ownSession.test(p.session)) || await runningByManifest(config.state_root, () => live)) {
        throw new Error(
            `Team '${config.team_name}' is already running. Use 'my-team shutdown --team ${config.team_name}' first.`
        );
    }
}

/**
 * Makes the team's panes, readies its state_root and writes its manifest, in that order: a tmux that fails leaves
 * the previous state in place, and from the manifest on `my-team shutdown` can close what a start that stops leaves.
 * Whatever stops it before that closes the panes again; a Ctrl-C (or the app's timeout) waits here to be handled so.
 * Returns {session, manifest, previous}, previous being the last run's manifest under --continue, else null.
 */
async function makeTeam(config, { keep, purpose, createTeamSession: create, killTeamSession: kill, prepareStateRoot: prepare }) {
    let interrupted = null;
    const hold = (signal) => { interrupted ??= signal; };
    const stopIfInterrupted = () => {
        if (interrupted) throw new Error(`the start of '${config.team_name}' was interrupted (${interrupted}); its panes are closed`);
    };
    const signals = ['SIGINT', 'SIGTERM', 'SIGHUP'];
    for (const s of signals) process.on(s, hold);
    let session = null;
    try {
        session = await create(config.team_name, config.workers.map((w) => ({ name: w.name, cwd: w.cwd })), {
            newWindow: config.new_window,
            detached: config.detached,
        });
        if (session.workerPanes.length !== config.workers.length) {
            throw new Error(`tmux returned ${session.workerPanes.length} pane(s) for ${config.workers.length} workers`);
        }
        stopIfInterrupted();
        const manifestPath = join(config.state_root, 'manifest.json');
        const previous = keep ? await readFile(manifestPath, 'utf-8').then(JSON.parse).catch(() => null) : null;
        await prepare(config.state_root, { keep });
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
            ...(purpose?.trim() ? { purpose } : {}),
            workers: config.workers.map((w, i) => manifestEntry(config, w, session.workerPanes[i].paneId)),
        };
        atomicWriteJson(manifestPath, manifest);
        stopIfInterrupted();
        console.log(`[my-team] Manifest: ${manifestPath}`);
        return { session, manifest, previous };
    } catch (err) {
        if (session) {
            await kill(session.sessionName, session.workerPanes.map((p) => p.paneId), session.leaderPaneId, { sessionMode: session.sessionMode });
        }
        throw err;
    } finally {
        for (const s of signals) process.off(s, hold);
    }
}

/** One line about the workers the last run had and this config does not: the user may have meant them to come back. */
async function warnLeftOut(config, previous) {
    const named = new Set(config.workers.map((w) => w.name));
    const leftOut = (previous?.workers ?? []).filter((w) => !named.has(w.name));
    if (!leftOut.length) return;
    const list = await Promise.all(leftOut.map(async ({ name }) => {
        const { spool, unread } = await mailAndState(config.team_name, name);
        return `${name} (${spool + unread} unread)`;
    }));
    console.warn(`[my-team] --continue: the last run also had ${list.join(', ')}. The config does not name them, so they are not started; my-team add-worker brings one back.`);
}

export async function runStart(opts, deps = {}) {
    const {
        listPanes: panes = listPanes,
        createTeamSession: _createTeamSession = createTeamSession,
        killTeamSession: _killTeamSession = killTeamSession,
        prepareStateRoot: _prepareStateRoot = prepareStateRoot,
        spawnWorkerInPane: _spawnWorkerInPane = spawnWorkerInPane,
        waitForPaneReady: _waitForPaneReady = waitForPaneReady,
        sendToWorker: _sendToWorker = sendToWorker,
    } = deps;
    const callerCwd = process.cwd();
    const config = resolveConfig(opts, callerCwd);

    // AC-29: agent CLI existence
    validateAgentCLIs(config);

    // State root setup: env var so OMC-borrowed modules find our root
    process.env.MY_TEAM_STATE_ROOT = config.state_root;

    if (opts.dryRun) {
        await refuseRunning(config, panes);
        console.log('# my-team start --dry-run');
        console.log(JSON.stringify({
            team_name: config.team_name,
            state_root: config.state_root,
            board: config.board,
            detached: config.detached,
            new_window: config.new_window,
            workers: config.workers.map((w) => ({
                name: w.name, cwd: w.cwd, agent_type: w.agent_type, role: w.role, long_lived: w.long_lived, launch_args: w.launch_args,
                deny: w.deny,
                has_extra_prompt: Boolean(w.extra_prompt && w.extra_prompt.trim()),
            })),
        }, null, 2));
        return { dryRun: true, config };
    }

    for (const path of missingKnowledge(config.knowledge)) {
        console.warn(`[my-team] knowledge document ${path} is not there; workers will be told of it anyway (T68)`);
    }

    // Two starts at once (a terminal and Control Tower) would both find nothing running. Once the manifest is
    // written the check itself finds the team, so the lock is held no longer than that.
    const lockPath = join(getStateRootBase(), `${config.team_name}.start.lock`);
    const lock = tryPidLock(lockPath);
    if (!lock.release) {
        // Control Tower reads "is already running" as a team that is up, not as a failed start
        throw new Error(`Team '${config.team_name}' is already running: another start of it (pid ${lock.heldBy}) is not done yet. If there is none, delete ${lockPath}.`);
    }
    let team;
    try {
        await refuseRunning(config, panes);
        console.log(`[my-team] Creating tmux topology for team '${config.team_name}' with ${config.workers.length} worker(s)...`);
        team = await makeTeam(config, {
            keep: Boolean(opts.continue), purpose: opts.purpose,
            createTeamSession: _createTeamSession, killTeamSession: _killTeamSession, prepareStateRoot: _prepareStateRoot,
        });
    } finally {
        lock.release();
    }
    const { session, manifest, previous } = team;
    // when the last run started: a handoff made since then is that run's, and a worker in a new conversation reads it
    const lastStart = previous?.started_at ?? null;
    console.log(`[my-team] Session: ${session.sessionName} (mode: ${session.sessionMode})`);
    console.log(`[my-team] Host pane (monitor): ${session.leaderPaneId}`);
    await warnLeftOut(config, previous);

    // For each worker: state dir, task file, AGENTS.md overlay, initial inbox, spawn CLI
    const overlays = new Map();   // per worker: its AGENTS.md before this start and now (T66)
    // The names here are the same strings used as to_worker in send-message and as
    // pane titles, so workers can call each other by what they see on screen.
    const teamRoster = config.workers.map(rosterEntry);

    for (const [i, w] of config.workers.entries()) {
        const { paneId } = session.workerPanes[i];

        const overlayPath = overlayPathOf(config, w.name);
        // under --continue, the one the worker read last time: its startup notice depends on what changed (T66)
        const previousOverlay = opts.continue ? await readFile(overlayPath, 'utf-8').catch(() => null) : null;
        const { overlay, launch } = await prepareWorker(config, w, teamRoster);
        overlays.set(w.name, { previous: previousOverlay, current: overlay });

        const agentBin = launch.launchBinary;
        const launchArgs = w.launch_args;

        // Warn on known dangerous flags but do not block — caller owns the risk.
        const dangerousFlags = launchArgs.filter((a) => /^--dangerously-/.test(a));
        if (dangerousFlags.length > 0) {
            process.stderr.write(
                `[my-team] worker '${w.name}' launching ${agentBin} with dangerous flag(s): ${dangerousFlags.join(' ')}\n`
            );
        }

        const launched = await _spawnWorkerInPane(session.sessionName, paneId, launch);
        const argsHint = launchArgs.length > 0 ? ` args=[${launchArgs.join(' ')}]` : '';
        if (launched === false) {
            console.warn(`[my-team] worker '${w.name}' pane ${paneId} created but CLI NOT launched (see warning above)`);
        } else {
            console.log(`[my-team] Spawned worker '${w.name}' in pane ${paneId} (cwd: ${w.cwd}, cli: ${agentBin}${argsHint})`);
        }
    }

    // Wait for all panes ready (best effort), then send startup triggers
    console.log('[my-team] Waiting for workers to be ready...');
    await Promise.all(
        manifest.workers.map((w) => _waitForPaneReady(w.pane_id, { timeoutMs: 30000 }))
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
    for (const { name, refused } of await sendStartupNotices(session.sessionName, notices, _sendToWorker)) {
        if (refused === ASKS_TRUST) {
            console.warn(trustLine(manifest.workers.find((w) => w.name === name)));
            continue;
        }
        const { pane_id, notice } = notices.find((n) => n.name === name);
        console.warn(`[my-team] startup notice NOT delivered to '${name}' (pane ${pane_id}): ${refused}. Check that pane, then type: ${notice}`);
    }
    console.log('[my-team] Team is live.');

    // In detached mode the host pane is just an empty shell that no one is
    // typing in — auto-start `my-team monitor` there so the user sees
    // worker-to-worker traffic the moment they attach. The host pane is not
    // an orchestrator; it is purely the user's observation surface.
    //
    // In in-place mode the host pane is the user's own pane (they ran
    // `my-team start` from there). Auto-running monitor would lock their
    // keyboard input, so we only print a tip.
    if (session.sessionMode === 'detached-session') {
        // the pane's shell may not have the MY_TEAM_STATE_ROOT_BASE this start ran with
        const monitor = `my-team monitor ${config.team_name} --state-root ${shellQuote(config.state_root)}`;
        try {
            await tmuxExecAsync(['send-keys', '-t', session.leaderPaneId, monitor, 'Enter']);
            console.log(`[my-team] Auto-started '${monitor}' in host pane`);
        } catch (err) {
            console.warn(`[my-team] Could not auto-start monitor: ${err.message}`);
        }
    } else {
        console.log(`[my-team] Tip: run 'my-team monitor ${config.team_name}' in the host pane to watch worker traffic`);
    }

    return { dryRun: false, manifest };
}
