/**
 * Adapted from oh-my-claude-sisyphus (MIT License)
 * https://github.com/Yeachan-Heo/oh-my-claudecode
 *
 * Source: dist/team/tmux-session.js
 * Modifications:
 *  - `createTeamSession(teamName, workers, cwd, options)` takes a `workers`
 *    array (each with `name` and `cwd`) instead of a single `workerCount`.
 *    Each worker pane is spawned with `tmux split-window -c <worker.cwd>`.
 *    This is the core change that lifts OMC's single-cwd constraint.
 *  - `sanitizeName` moved to `./team-name.js` (re-exported here for back-compat).
 *  - Pruned OMC-internal helpers we don't need (worktree assertions, etc.).
 */

import { spawn } from 'child_process';
import { existsSync } from 'fs';
import { join, basename, isAbsolute, win32 } from 'path';

import { validateTeamName, sanitizeName } from './team-name.js';
import { isShell, tmuxExecAsync } from './tmux-utils.js';
import { SHIM_DIR } from './tmux-guard.js';
import { listPanes } from './team-liveness.js';

export { sanitizeName };

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const TMUX_SESSION_PREFIX = 'my-team';

export function detectTeamMultiplexerContext(env = process.env) {
    if (env.TMUX) return 'tmux';
    if (env.CMUX_SURFACE_ID) return 'cmux';
    return 'none';
}

export function isUnixLikeOnWindows() {
    return process.platform === 'win32' && !!(process.env.MSYSTEM || process.env.MINGW_PREFIX);
}

/**
 * Apply a grid (tiled) layout to the team window. tmux auto-arranges panes
 * into roughly equal rows × cols (e.g. 4 panes → 2x2, 6 → 2x3 or 3x2).
 *
 * Also enables pane-border-status so each pane's title (set via
 * `select-pane -T <name>`) is shown on the top border line.
 */
export async function applyTeamLayout(teamTarget) {
    try {
        await tmuxExecAsync(['select-layout', '-t', teamTarget, 'tiled']);
    } catch { /* ignore */ }
    // Show pane titles on the top border of every pane in this window.
    try {
        await tmuxExecAsync(['set-window-option', '-t', teamTarget, 'pane-border-status', 'top']);
    } catch { /* ignore */ }
    // Render @worker_name (set per pane) when present, otherwise fall back to
    // pane_title (used for the host pane). Worker CLIs continuously emit OSC
    // title sequences that overwrite pane_title — `allow-rename off` only
    // protects window names, not pane titles, so we route worker labels
    // through a pane-scoped user option that the CLI cannot touch.
    try {
        await tmuxExecAsync([
            'set-window-option', '-t', teamTarget,
            'pane-border-format', ' #{?@worker_name,#{@worker_name},#{pane_title}} ',
        ]);
    } catch { /* ignore */ }
    // allow-rename / automatic-rename still useful to keep window name stable.
    try {
        await tmuxExecAsync(['set-window-option', '-t', teamTarget, 'allow-rename', 'off']);
    } catch { /* ignore */ }
    try {
        await tmuxExecAsync(['set-window-option', '-t', teamTarget, 'automatic-rename', 'off']);
    } catch { /* ignore */ }
}

const SUPPORTED_POSIX_SHELLS = new Set(['sh', 'bash', 'zsh', 'fish', 'ksh']);
export function getDefaultShell() {
    if (process.platform === 'win32' && !isUnixLikeOnWindows()) {
        return process.env.COMSPEC || 'cmd.exe';
    }
    const shell = process.env.SHELL || '/bin/bash';
    const name = basename(shell.replace(/\\/g, '/')).replace(/\.(exe|cmd|bat)$/i, '');
    if (!SUPPORTED_POSIX_SHELLS.has(name)) return '/bin/sh';
    return shell;
}

function shellEscape(value) {
    return `'${value.replace(/'/g, `'\"'\"'`)}'`;
}

function assertSafeEnvKey(key) {
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) {
        throw new Error(`Invalid environment key: "${key}"`);
    }
}

const DANGEROUS_LAUNCH_BINARY_CHARS = /[;&|`$()<>\n\r\t\0]/;
function isAbsoluteLaunchBinaryPath(value) {
    return isAbsolute(value) || win32.isAbsolute(value);
}

function assertSafeLaunchBinary(launchBinary) {
    if (launchBinary.trim().length === 0) {
        throw new Error('Invalid launchBinary: value cannot be empty');
    }
    if (launchBinary !== launchBinary.trim()) {
        throw new Error('Invalid launchBinary: value cannot have leading/trailing whitespace');
    }
    if (DANGEROUS_LAUNCH_BINARY_CHARS.test(launchBinary)) {
        throw new Error('Invalid launchBinary: contains dangerous shell metacharacters');
    }
    if (/\s/.test(launchBinary) && !isAbsoluteLaunchBinaryPath(launchBinary)) {
        throw new Error('Invalid launchBinary: paths with spaces must be absolute');
    }
}

/**
 * Build a safe shell command for spawning a worker CLI in a tmux pane.
 * env vars are escaped, login shell sources rc file, then `exec` worker.
 */
export function buildWorkerStartCommand(config) {
    const shell = getDefaultShell();
    const shouldSourceRc = process.env.MY_TEAM_NO_RC !== '1' && process.env.OMC_TEAM_NO_RC !== '1';

    if (!config.launchBinary) {
        throw new Error('Missing worker launch command. Provide launchBinary.');
    }
    assertSafeLaunchBinary(config.launchBinary);
    const launchWords = [config.launchBinary, ...(config.launchArgs ?? [])];

    const envAssignments = Object.entries(config.envVars ?? {}).map(([key, value]) => {
        assertSafeEnvKey(key);
        return `${key}=${shellEscape(value)}`;
    });

    const shellName = basename(shell.replace(/\\/g, '/')).replace(/\.(exe|cmd|bat)$/i, '');
    const isFish = shellName === 'fish';
    // the tmux shim first on PATH, after the rc file has had its say on PATH (T56)
    const execArgsCommand = isFish
        ? `set -gx PATH ${shellEscape(SHIM_DIR)} $PATH; exec $argv`
        : `PATH=${shellEscape(SHIM_DIR)}:"$PATH"; export PATH; exec "$@"`;

    let rcFile = '';
    if (process.env.HOME) {
        rcFile = isFish
            ? `${process.env.HOME}/.config/fish/config.fish`
            : `${process.env.HOME}/.${shellName}rc`;
    }

    let script;
    if (isFish) {
        script = shouldSourceRc && rcFile
            ? `test -f ${shellEscape(rcFile)}; and source ${shellEscape(rcFile)}; ${execArgsCommand}`
            : execArgsCommand;
    } else {
        script = shouldSourceRc && rcFile
            ? `[ -f ${shellEscape(rcFile)} ] && . ${shellEscape(rcFile)}; ${execArgsCommand}`
            : execArgsCommand;
    }
    const shellFlags = isFish ? ['-l', '-c'] : ['-lc'];

    return [
        shellEscape('env'),
        ...envAssignments,
        ...[shell, ...shellFlags, script, '--', ...launchWords].map(shellEscape),
    ].join(' ');
}

export function sessionName(teamName, workerName) {
    return `${TMUX_SESSION_PREFIX}-${sanitizeName(teamName)}-${sanitizeName(workerName)}`;
}

/**
 * A pane control-tower's grouped ct-<session> shows names ct-<session> as its #S, and that session goes when the
 * app detaches. A grouped `session:window` becomes its group's session (the one the others were grouped to), while
 * that session still holds `paneId`; grouped sessions share their windows and window indexes.
 */
async function groupSessionOf(sessionAndWindow, paneId) {
    const [session, window] = sessionAndWindow.split(':');
    let group;
    try {
        group = (await tmuxExecAsync(['display-message', '-p', '-t', paneId, '#{session_group}'])).stdout.trim();
    } catch {
        return sessionAndWindow;
    }
    if (!group || group === session) return sessionAndWindow;
    const panes = await listPanes();
    return panes.some((p) => p.paneId === paneId && p.session === group) ? `${group}:${window}` : sessionAndWindow;
}

/**
 * Create a tmux topology of a host pane + N worker panes.
 *
 * The host pane (kept in `leaderPaneId` for OMC manifest compatibility) is
 * NOT an orchestrator role — my-team is peer-to-peer. It is just the first
 * pane in the layout: either the user's own pane (in-place mode) or the
 * empty shell that runs `my-team monitor` (detached mode). No worker reports
 * to it and no code routes worker traffic through it.
 *
 * SIGNATURE CHANGE from OMC: instead of `(teamName, workerCount, cwd)` we take
 * `(teamName, workers, options)` where `workers: [{name, cwd}]`. Each worker
 * pane is launched at its own `cwd`, lifting OMC's single-cwd constraint.
 *
 * Returns { sessionName, leaderPaneId, workerPanes: [{name, paneId}], sessionMode }. When it fails, the session,
 * window or panes it had made by then are closed again: nothing names them yet, so no command could.
 */
export async function createTeamSession(teamName, workers, options = {}) {
    validateTeamName(teamName);
    const made = { sessionName: '', sessionMode: 'split-pane', workerPanes: [] };
    try {
        return await makePanes(teamName, workers, options, made);
    } catch (err) {
        await killTeamSession(made.sessionName, made.workerPanes.map((p) => p.paneId), null, made);
        throw err;
    }
}

/** createTeamSession's work; `made` holds what it has made so far, in the terms killTeamSession takes. */
async function makePanes(teamName, workers, options, made) {
    const multiplexerContext = detectTeamMultiplexerContext();
    // detached (T5): a session of its own even when called from inside tmux; it wins over newWindow
    const inTmux = multiplexerContext === 'tmux' && !options.detached;
    const useDedicatedWindow = Boolean(options.newWindow && inTmux);

    const envPaneIdRaw = (process.env.TMUX_PANE ?? '').trim();
    const envPaneId = /^%\d+$/.test(envPaneIdRaw) ? envPaneIdRaw : '';
    let sessionAndWindow = '';
    let leaderPaneId = envPaneId;
    let sessionMode = inTmux ? 'split-pane' : 'detached-session';

    // Detached fallback: create a new tmux session, leader cwd defaults to first worker's cwd or HOME.
    if (!inTmux) {
        const leaderCwd = options.leaderCwd || workers[0]?.cwd || process.env.HOME || '/';
        const detachedSessionName = `${TMUX_SESSION_PREFIX}-${sanitizeName(teamName)}-${Date.now().toString(36)}`;
        Object.assign(made, { sessionName: detachedSessionName, sessionMode: 'detached-session' });
        const detachedResult = await tmuxExecAsync([
            'new-session', '-d', '-P', '-F', '#S:0 #{pane_id}',
            '-s', detachedSessionName,
            '-c', leaderCwd,
        ], { stripTmux: true });
        const detachedLine = detachedResult.stdout.trim();
        const detachedMatch = detachedLine.match(/^(\S+)\s+(%\d+)$/);
        if (!detachedMatch) {
            throw new Error(`Failed to create detached tmux session: "${detachedLine}"`);
        }
        sessionAndWindow = detachedMatch[1];
        leaderPaneId = detachedMatch[2];
    }

    if (inTmux && envPaneId) {
        try {
            const targetedContextResult = await tmuxExecAsync([
                'display-message', '-p', '-t', envPaneId, '#S:#I',
            ]);
            sessionAndWindow = targetedContextResult.stdout.trim();
        } catch {
            sessionAndWindow = '';
            leaderPaneId = '';
        }
    }

    if (!sessionAndWindow || !leaderPaneId) {
        const contextResult = await tmuxExecAsync(['display-message', '-p', '#S:#I #{pane_id}']);
        const contextLine = contextResult.stdout.trim();
        const contextMatch = contextLine.match(/^(\S+)\s+(%\d+)$/);
        if (!contextMatch) {
            throw new Error(`Failed to resolve tmux context: "${contextLine}"`);
        }
        sessionAndWindow = contextMatch[1];
        leaderPaneId = contextMatch[2];
    }

    if (inTmux) sessionAndWindow = await groupSessionOf(sessionAndWindow, leaderPaneId);

    if (useDedicatedWindow) {
        const targetSession = sessionAndWindow.split(':')[0] ?? sessionAndWindow;
        const windowName = `mt-${sanitizeName(teamName)}`.slice(0, 32);
        const newWindowResult = await tmuxExecAsync([
            'new-window', '-d', '-P', '-F', '#S:#I #{pane_id}',
            '-t', targetSession,
            '-n', windowName,
            '-c', workers[0]?.cwd || process.env.HOME || '/',
        ]);
        const newWindowLine = newWindowResult.stdout.trim();
        const newWindowMatch = newWindowLine.match(/^(\S+)\s+(%\d+)$/);
        if (!newWindowMatch) {
            throw new Error(`Failed to create team tmux window: "${newWindowLine}"`);
        }
        sessionAndWindow = newWindowMatch[1];
        leaderPaneId = newWindowMatch[2];
        sessionMode = 'dedicated-window';
        Object.assign(made, { sessionName: sessionAndWindow, sessionMode });
    }

    const teamTarget = sessionAndWindow;
    const resolvedSessionName = teamTarget.split(':')[0];
    const { workerPanes } = made;

    if (!workers || workers.length === 0) {
        return { sessionName: teamTarget, leaderPaneId, workerPanes, sessionMode };
    }

    // === CORE CHANGE: per-worker cwd ===
    // Split direction alternates h/v so tiled layout has something to work with.
    // CRITICAL: re-tile after EVERY split, not just once at the end. A chain
    // split (each pane carved out of the previous one) halves the same lineage
    // each step — 24 rows → 12 → 6 → 3 → "no space for new pane" around the 7th
    // pane, even though the window has ample room for the final grid. Re-tiling
    // after each split lands the next split on a healthy grid cell instead of a
    // degenerate sliver, so e.g. 8 workers + host (9 panes) fit even at 80x24.
    for (let i = 0; i < workers.length; i++) {
        const w = workers[i];
        if (!w?.cwd) throw new Error(`Worker '${w?.name}' missing cwd`);
        const splitTarget = i === 0 ? leaderPaneId : workerPanes[i - 1].paneId;
        const splitType = i % 2 === 0 ? '-h' : '-v';
        const splitResult = await tmuxExecAsync([
            'split-window', splitType, '-t', splitTarget,
            '-d', '-P', '-F', '#{pane_id}',
            '-c', w.cwd,                              // ← PER-WORKER CWD (the whole point)
        ]);
        const paneId = splitResult.stdout.split('\n')[0]?.trim();
        if (paneId) {
            workerPanes.push({ name: w.name, paneId });
            // Re-tile immediately so the next split has a full-size cell to halve.
            try {
                await tmuxExecAsync(['select-layout', '-t', teamTarget, 'tiled']);
            } catch { /* ignore — applyTeamLayout below re-tiles as well */ }
            // Store worker name in a pane-scoped user option. pane-border-format
            // reads @worker_name, which the worker CLI cannot overwrite via OSC.
            try {
                await tmuxExecAsync(['set-option', '-p', '-t', paneId, '@worker_name', w.name]);
            } catch { /* ignore — title is cosmetic */ }
        }
    }

    // Also label the host pane so it's not blank in the grid. The tmux title
    // string is kept as "leader" for visual compatibility with existing
    // screenshots/docs; the role itself is just "user's host pane" (not an
    // orchestrator). See createTeamSession docstring.
    try {
        await tmuxExecAsync(['select-pane', '-t', leaderPaneId, '-T', 'leader']);
    } catch { /* ignore */ }

    await applyTeamLayout(teamTarget);
    try { await tmuxExecAsync(['set-option', '-t', resolvedSessionName, 'mouse', 'on']); } catch { /* ignore */ }
    if (sessionMode !== 'dedicated-window') {
        try { await tmuxExecAsync(['select-pane', '-t', leaderPaneId]); } catch { /* ignore */ }
    }
    await sleep(300);
    return { sessionName: teamTarget, leaderPaneId, workerPanes, sessionMode };
}

/**
 * Add ONE worker pane to an ALREADY-LIVE team session (mid-session add-worker).
 *
 * This is deliberately NOT `createTeamSession`: that function calls
 * `detectTeamMultiplexerContext()` which reads the CALLER's `env.TMUX`
 * (tmux-session.js ~line 197). The `add-worker` process runs outside the
 * team's tmux session, so reusing createTeamSession would spawn a second,
 * orphan session. Here we split directly off an existing worker pane whose
 * id we already hold from the manifest — no context detection needed.
 *
 * Splits a new pane anchored on `anchorPaneId` at `worker.cwd`, labels it via
 * the pane-scoped `@worker_name` option (the same option pane-border-format
 * reads), then re-tiles the whole team window so the new pane fits the grid.
 *
 * Returns { paneId } for the freshly created pane.
 */
export async function addWorkerPane(sessionName, anchorPaneId, worker, _options = {}) {
    if (!worker?.cwd) throw new Error(`Worker '${worker?.name}' missing cwd`);
    const splitResult = await tmuxExecAsync([
        'split-window', '-h', '-t', anchorPaneId,
        '-d', '-P', '-F', '#{pane_id}',
        '-c', worker.cwd,
    ]);
    const paneId = splitResult.stdout.split('\n')[0]?.trim();
    if (!paneId) {
        throw new Error(`tmux split-window did not return a pane id for worker '${worker.name}'`);
    }
    try {
        await tmuxExecAsync(['set-option', '-p', '-t', paneId, '@worker_name', worker.name]);
    } catch { /* ignore — title is cosmetic */ }
    await applyTeamLayout(sessionName);
    return { paneId };
}

/**
 * Spawn a worker CLI in a specific pane.
 */
export async function spawnWorkerInPane(_sessionName, paneId, config, opts = {}) {
    validateTeamName(config.teamName);
    const startCmd = buildWorkerStartCommand(config);
    // Let the pane's shell finish its rc files before typing: an rc question
    // ("[Y/n]") reads one key from the tty and would eat the command's first
    // character. If such a question is up, wait for the user to answer it.
    const capture = opts.capturePane ?? capturePaneAsync;
    const settled = await waitForPaneSettled(paneId, capture, opts);
    if (paneHasChoicePrompt(settled)) {
        console.warn(`[my-team] pane ${paneId} (worker '${config.workerName ?? '?'}') is waiting on a shell prompt: ${lastLine(settled)} — answer it in that pane; waiting before launching the worker...`);
        if (!await waitForChoicePromptClear(paneId, capture, opts)) {
            console.warn(`[my-team] worker '${config.workerName ?? '?'}' NOT launched: the prompt in pane ${paneId} was not answered. After answering it, run this in that pane:\n${startCmd}`);
            return false;
        }
    }
    const exec = opts.tmuxExec ?? tmuxExecAsync;
    await exec(['send-keys', '-t', paneId, '-l', startCmd]);
    await exec(['send-keys', '-t', paneId, 'Enter']);
    return true;
}

function lastLine(captured) {
    const lines = captured.split('\n').map((l) => l.trim()).filter(Boolean);
    return JSON.stringify((lines[lines.length - 1] ?? '').slice(0, 120));
}

// ponytail: "settled" = two identical non-empty captures in a row. A shell that
// paints a prompt and asks its rc question later than the settle window (e.g. an
// instant-prompt theme) can still race; the answer-prompt guard in sendToWorker
// is the backstop.
async function waitForPaneSettled(paneId, capture, opts = {}) {
    const timeoutMs = opts.settleTimeoutMs ?? 5000;
    const pollMs = opts.pollIntervalMs ?? 300;
    const deadline = Date.now() + timeoutMs;
    let prev = null;
    while (Date.now() < deadline) {
        const cur = await capture(paneId);
        if (cur.trim() !== '' && cur === prev) return cur;
        prev = cur;
        await sleep(pollMs);
    }
    return prev ?? '';
}

async function waitForChoicePromptClear(paneId, capture, opts = {}) {
    const envTimeout = Number.parseInt(process.env.MY_TEAM_SHELL_READY_TIMEOUT_MS ?? '', 10);
    const timeoutMs = opts.promptTimeoutMs ?? (Number.isFinite(envTimeout) && envTimeout > 0 ? envTimeout : 30_000);
    const pollMs = opts.pollIntervalMs ?? 300;
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        await sleep(pollMs);
        if (!paneHasChoicePrompt(await capture(paneId))) return true;
    }
    return false;
}

function normalizeTmuxCapture(value) {
    return value.replace(/\r/g, '').replace(/\s+/g, ' ').trim();
}

async function capturePaneAsync(paneId) {
    try {
        const result = await tmuxExecAsync(['capture-pane', '-t', paneId, '-p', '-S', '-80']);
        return result.stdout;
    } catch {
        return '';
    }
}

export const ASKS_TRUST = 'claude asks there whether to trust the folder';

/**
 * Claude Code's "Trust this folder?", or "Trust this repository?" in a subfolder or a worktree of one. Enter picks
 * "No, exit", where its cursor starts, and the answer is the user's; Codex's question (paneHasTrustPrompt) starts on Yes.
 */
function paneAsksTrust(captured) {
    const lines = captured.split('\n');
    const cursor = lines.findLastIndex((l) => /^\s*❯/u.test(l));
    return lines.slice(0, cursor).some((l) => /^\s*Trust this /.test(l)) && lines.slice(cursor).some((l) => /^\s*enter to confirm/i.test(l));
}

function paneHasTrustPrompt(captured) {
    const lines = captured.split('\n').map((l) => l.replace(/\r/g, '').trim()).filter((l) => l.length > 0);
    const tail = lines.slice(-12);
    return tail.some((l) => /Do you trust the contents of this directory\?/i.test(l)) &&
        tail.some((l) => /Yes,\s*continue|No,\s*quit|Press enter to continue/i.test(l));
}

/**
 * True when the worker CLI is showing a TOOL-PERMISSION modal — the numbered
 * "Do you want to … ? / ❯ 1. Yes / 2. … / 3. No" dialog Claude Code raises
 * before running a tool (edit/overwrite/run/fetch/…). This is NOT the
 * directory-trust prompt (see paneHasTrustPrompt) and NOT a normal input line.
 *
 * Why this matters for messaging: while this modal is up, the input line does
 * not accept text and a bare Enter SELECTS the highlighted option (e.g. "1.
 * Yes"). So sending a worker a message during a permission modal both loses the
 * message AND silently approves whatever the worker was asking about. sendTo
 * Worker must wait for the modal to clear instead of typing into it.
 *
 * Detection uses the version-stable invariants observed across Read/Edit/Write
 * permission modals: a "Do you want to …?" question line (Codex: "Would you
 * like to …?"), a "1. Yes" / "N. No" numbered menu with ❯ (Codex: ›) on any of
 * them, and the "Esc to cancel" footer. We require the menu plus
 * either the question or the footer so a stray "Do you want to" inside ordinary
 * transcript text cannot false-positive.
 */
export function paneHasPermissionPrompt(captured) {
    const lines = captured.split('\n').map((l) => l.replace(/\r/g, '').trim()).filter((l) => l.length > 0);
    const tail = lines.slice(-14);
    const hasNumberedYes = tail.some((l) => /^[❯›>]?\s*1\.\s*Yes\b/i.test(l));
    const hasNumberedNo = tail.some((l) => /^[❯›>]?\s*\d+\.\s*No\b/i.test(l));
    const hasMenu = hasNumberedYes && hasNumberedNo;
    if (!hasMenu) return false;
    const hasQuestion = tail.some((l) => /(Do you want|Would you like) to .+\?/i.test(l));
    const hasFooter = tail.some((l) => /Esc to cancel/i.test(l));
    return hasQuestion || hasFooter;
}

/**
 * True when the pane is waiting on a question that a stray keystroke would
 * ANSWER — broader than paneHasPermissionPrompt:
 *   - a shell y/n prompt on the last line ("[oh-my-zsh] Would you like to
 *     update? [Y/n]") — it reads ONE key, so typing the worker start command
 *     loses its first character and leaves the shell stuck at `quote>`;
 *   - a numbered menu ("› 1. Update now" / "  2. Skip") — a bare Enter picks
 *     the highlighted option (this is how a startup notice once ran a CLI
 *     self-update). It is up while the LAST marker on screen is on a numbered
 *     line: an answered menu has the input line's marker below it;
 *   - a Gemini CLI dialog (permission, question, menu): a frame in the place of
 *     the input line, so its lower border is the last line on screen.
 * The permission modal and the trust prompt also match; callers that handle
 * those specially must check them first.
 */
export function paneHasChoicePrompt(captured) {
    const lines = captured.split('\n').map((l) => l.replace(/\r/g, '').trim()).filter((l) => l.length > 0);
    const last = lines[lines.length - 1] ?? '';
    if (/[[(]\s*y\s*\/\s*n\s*[\])]\s*[:?]?\s*$/i.test(last)) return true;
    if (/^╰─+╯$/u.test(last)) return true;
    return /^[›❯]\s*\d+\.\s+\S/u.test(lines.findLast((l) => /^[›❯]/u.test(l)) ?? '');
}

function paneIsBootstrapping(captured) {
    const lines = captured.split('\n').map((l) => l.replace(/\r/g, '').trim()).filter((l) => l.length > 0);
    return lines.some((l) =>
        /\b(loading|initializing|starting up)\b/i.test(l) ||
        /\bmodel:\s*loading\b/i.test(l) ||
        /\bconnecting\s+to\b/i.test(l)
    );
}

export function paneHasActiveTask(captured) {
    const lines = captured.split('\n').map((l) => l.replace(/\r/g, '').trim()).filter((l) => l.length > 0);
    const tail = lines.slice(-40);
    if (tail.some((l) => /\b\d+\s+background terminal running\b/i.test(l))) return true;
    if (tail.some((l) => /esc to interrupt/i.test(l))) return true;
    if (tail.some((l) => /\bbackground terminal running\b/i.test(l))) return true;
    return false;
}

/** What Gemini CLI shows in its empty input line, in gray: unlike a dim suggestion, no attribute tells it from typed text. */
const GEMINI_PLACEHOLDER = 'Type your message or @path/to/file';

export function paneLooksReady(captured) {
    const content = captured.trimEnd();
    if (content === '') return false;
    const lines = content.split('\n').map((l) => l.replace(/\r/g, '').trimEnd()).filter((l) => l.trim() !== '');
    if (lines.length === 0) return false;
    if (paneIsBootstrapping(content)) return false;
    const lastLine = lines[lines.length - 1];
    if (/^\s*[›>❯]\s*/u.test(lastLine)) return true;
    if (lines.some((l) => l.trim().replace(/^[>*]\s+/, '') === GEMINI_PLACEHOLDER)) return true;
    return lines.some((l) => /^\s*›\s*/u.test(l)) || lines.some((l) => /^\s*❯\s*/u.test(l));
}

export async function waitForPaneReady(paneId, opts = {}) {
    const envTimeout = Number.parseInt(process.env.MY_TEAM_SHELL_READY_TIMEOUT_MS ?? '', 10);
    const timeoutMs = Number.isFinite(opts.timeoutMs) && (opts.timeoutMs ?? 0) > 0
        ? Number(opts.timeoutMs)
        : (Number.isFinite(envTimeout) && envTimeout > 0 ? envTimeout : 30_000);
    const pollIntervalMs = Number.isFinite(opts.pollIntervalMs) && (opts.pollIntervalMs ?? 0) > 0
        ? Number(opts.pollIntervalMs) : 250;
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        const { command = '', text: captured = '' } = await readPane(paneId).catch(() => ({}));
        // A permission modal ("❯ 1. Yes") starts with ❯, so paneLooksReady
        // mistakes it for an idle prompt. Treat it as not-ready: messaging into
        // it would lose the text and the Enter would select an option.
        // A shell's own prompt can be ❯ too, and it shows until the CLI is up.
        if (!isShell(command) && paneLooksReady(captured) && !paneHasActiveTask(captured) && !paneHasChoicePrompt(captured)) return true;
        await sleep(pollIntervalMs);
    }
    console.warn(`[tmux-session] waitForPaneReady: pane ${paneId} timed out after ${timeoutMs}ms`);
    return false;
}

function paneTailContainsLiteralLine(captured, text) {
    return normalizeTmuxCapture(captured).includes(normalizeTmuxCapture(text));
}

/**
 * What the CLI's input line holds, as {text, scrolled}, or null when the screen shows none.
 *
 * The input line is the LAST prompt-marker line on screen (❯ / › / >, or the !
 * of shell mode, right under the input box's border and kept in the answer)
 * plus the rows beneath it, the wrapped or further lines of what is being
 * typed: up to the box's lower border (─/═/▀), or without a box to an empty row.
 * Transcript echoes above the final prompt are ignored. The rows are found in
 * `screen` and read from `kept`, the same rows with some characters left out.
 *
 * `scrolled`: the box shows only a part of the text, its first rows are scrolled
 * out. Claude Code then shows no marker and writes `↑ 5 more` into the upper
 * border; Codex keeps the marker and ends that row with a ↑.
 */
export function inputLine(screen, kept = screen) {
    const rowsOf = (text) => text.replace(/\r/g, '').split('\n').map((l) => l.replace(/\s+$/u, ''));
    const rows = rowsOf(screen), keptRows = rowsOf(kept);
    const marker = /^\s*[›>❯]\s?/u;
    const filled = (i) => /^\s*▄{3}/u.test(rows[i - 1] ?? ''); // Gemini CLI: its marker is * in YOLO mode, ! in shell mode
    const boxed = (i) => /^\s*─{3}/u.test(rows[i - 1] ?? '') || filled(i);
    const cut = (i) => /^\s*─{3} ↑ \d+ more ─/u.test(rows[i - 1] ?? '');
    const at = rows.findLastIndex((row, i) => marker.test(row) || (/^!(\s|$)/.test(row) && boxed(i)) || (/^\s*[!*](\s|$)/.test(row) && filled(i)) || cut(i));
    if (at === -1) return null;
    const arrow = /(?<=\S\s*)↑$/u; // alone in the line it is what the user typed
    const region = [keptRows[at].replace(filled(at) ? /^\s*[>*]\s?/ : marker, '').replace(arrow, '')];
    for (let i = at + 1; i < rows.length; i++) {
        if (rows[i] === '' ? !boxed(at) : /^[\s─═▀-]+$/u.test(rows[i])) break;
        region.push(keptRows[i]);
    }
    const text = normalizeTmuxCapture(region.join(' '));
    return { text: text === GEMINI_PLACEHOLDER ? '' : text, scrolled: cut(at) || arrow.test(rows[at]) };
}

const unspaced = (text) => text.normalize('NFC').replace(/\s/g, '');

/**
 * True if `message` is still sitting UNSENT in the worker's input line.
 *
 * Why not paneTailContainsLiteralLine: once a message is submitted, the worker
 * CLI echoes it into the transcript (e.g. "❯ <message>" scrollback, or the
 * agent quoting it back). A whole-screen substring match then reports the
 * message as "still there" forever — so sendToWorker reports a failure on a
 * delivery that actually succeeded and keeps firing pointless Enters.
 *
 * Compared without whitespace: a CLI also wraps inside a word, at a `/` or `-`
 * of a path, and the screen does not tell that from a space.
 */
export function messageStillInInputLine(captured, message) {
    const line = inputLine(captured);
    // No prompt marker visible (e.g. a modal/transcript fills the tail);
    // fall back to the legacy whole-screen check rather than guess.
    if (line === null) return paneTailContainsLiteralLine(captured, message);
    const shown = unspaced(line.text), sent = unspaced(message);
    return shown.includes(sent) || (line.scrolled && shown !== '' && sent.includes(shown));
}

const lastTriggers = /(?:\s*new-message:[\w-]+)*\s*$/;

/** True if nothing in the input line is the user's: only `message`, message triggers other senders of ours typed, or both. */
export function holdsOnly(line, message) {
    const sent = unspaced(message), text = line.text.normalize('NFC');
    const whole = new RegExp([...sent].map((c) => c.replace(/\W/, '\\$&')).join('\\s*'), 'g');
    const besideTriggers = (s) => unspaced(s.replace(lastTriggers, ''));
    const rest = besideTriggers(text);
    return text !== '' && (rest === '' || besideTriggers(text.replace(whole, ' ')) === '' || (line.scrolled && sent.endsWith(rest)));
}

/**
 * A `capture-pane -e` screen as plain text: `text` is all of it, `bright` leaves out the dim characters. Claude Code
 * and Codex show a suggestion in the empty input line, and only its dimness tells it from what the user typed.
 */
function readScreen(captured) {
    let dim = false, text = '', bright = '';
    // colors and attributes (SGR), hyperlinks (OSC 8) and charset shifts: all that tmux writes besides the characters
    for (const part of captured.split(/(\x1b\[[\d;:]*m|\x1b\]8;.*?(?:\x1b\\|\x07)|[\x0e\x0f])/)) {
        const sgr = /^\x1b\[([\d;:]*)m$/.exec(part);
        if (sgr) dim = dimAfter(dim, sgr[1].split(';'));
        else if (!/^[\x1b\x0e\x0f]/.test(part)) {
            text += part;
            bright += dim ? part.replace(/[^\n]/g, '') : part;
        }
    }
    return { text, bright };
}

function dimAfter(dim, codes) {
    for (let i = 0; i < codes.length; i++) {
        if (['38', '48', '58'].includes(codes[i])) i += codes[i + 1] === '2' ? 4 : 2; // a color's numbers are no attributes
        else if (codes[i] === '2') dim = true;
        else if (['', '0', '22'].includes(codes[i])) dim = false;
    }
    return dim;
}

/** How long one line waits, in all, for the user to finish in the pane: control-tower ends a board-answer, notices included, after 30 s. */
const PANE_WAIT_MS = 20_000;

export async function readPane(paneId) {
    const { stdout } = await tmuxExecAsync([
        'display-message', '-p', '-t', paneId, '#{pane_in_mode}|#{pane_pid}|#{pane_current_command}', ';',
        'capture-pane', '-e', '-p', '-t', paneId, '-S', '-80',
    ]);
    const end = stdout.indexOf('\n');
    const [inMode, pid, command] = stdout.slice(0, end).split('|');
    return { scrolledBack: inMode !== '0', pid, command, ...readScreen(stdout.slice(end + 1)) };
}

/** Why keys must not go into the pane now, or null. `ownText`: the text in the input line is ours. */
export function blockerOf({ scrolledBack, text, bright }, ownText) {
    if (scrolledBack) return 'the user has scrolled back in it (copy-mode)';
    if (paneHasTrustPrompt(text)) return null;
    if (paneAsksTrust(text)) return ASKS_TRUST;
    if (paneHasPermissionPrompt(text)) return 'a permission prompt waits for an answer';
    if (paneHasChoicePrompt(text)) return 'a question or menu waits for an answer';
    // a trigger of ours whose Enter was held back by a prompt is no draft: it is submitted with the next line
    if (!ownText && inputLine(text, bright)?.text.replace(/^new-message:\S+$/, '')) return 'its input line holds unsent text';
    return null;
}

/**
 * The pane once keys may go into it, or, at `deadline`, with the `blocker` that is still there. No key is sent
 * meanwhile: the answer, the draft and the place scrolled to are the user's. A pane with only a shell, or
 * with claude's trust question, is not waited for.
 */
async function waitForFreePane(paneId, deadline, ownText = false) {
    for (;;) {
        const pane = await readPane(paneId);
        if (isShell(pane.command)) return { ...pane, blocker: `only a shell (${pane.command}) runs in it` };
        const blocker = blockerOf(pane, ownText);
        if (!blocker || blocker === ASKS_TRUST || Date.now() >= deadline) return { ...pane, blocker };
        await sleep(300);
    }
}

function submitLater(paneId, text, ...typed) {
    spawn(process.execPath, [join(import.meta.dirname, 'notice-after-trust.js'), paneId, text, ...typed], { detached: true, stdio: 'ignore' }).unref();
}

/**
 * Send a short trigger message to a worker pane via tmux send-keys, once nothing of the user's is open in the pane
 * (waitForFreePane). Never throws. Returns {sent: true}, or {sent: false, refused, typed}: `refused` says why, and
 * `typed` whether the text is in the input line all the same (say, a prompt came up before its Enter). With
 * `afterTrust`, a text refused for claude's trust question is sent once the user has trusted the folder. `sent` is also
 * the answer for a CLI that has not shown the text yet: it may be stalled, and submitLater goes on without the caller.
 * Message must be <= 500 chars.
 *
 * The cap is 500 (was 200) because a worker's join/startup notice embeds the
 * absolute path to its AGENTS.md overlay, and that path scales with team name
 * (<=50) + worker name (unbounded by WORKER_NAME_PATTERN) + an arbitrary
 * --state-root. The worst realistic notice is ~400 chars; 500 leaves margin
 * while staying short enough for a single safe tmux send-keys -l injection.
 */
export async function sendToWorker(_sessionName, paneId, message, { waitMs = PANE_WAIT_MS, afterTrust = false } = {}) {
    if (message.length > 500) return { sent: false, typed: false, refused: `the text has ${message.length} characters, over the limit of 500` };
    const deadline = Date.now() + waitMs;
    let typed = false;
    const refuse = (refused) => ({ sent: false, typed, refused });
    try {
        const sendKey = async (key) => {
            await tmuxExecAsync(['send-keys', '-t', paneId, key]);
        };
        const before = await waitForFreePane(paneId, deadline);
        if (before.blocker === ASKS_TRUST && afterTrust) submitLater(paneId, message);
        if (before.blocker) return refuse(before.blocker);
        const paneBusy = paneHasActiveTask(before.text);
        if (paneHasTrustPrompt(before.text)) {
            await sendKey('C-m'); await sleep(120); await sendKey('C-m'); await sleep(200);
        }

        await tmuxExecAsync(['send-keys', '-t', paneId, '-l', '--', message]);
        typed = true;
        await sleep(150);

        let shown = false;
        for (let round = 0; round < 7; round++) {
            await sleep(100);
            // The worker may have raised a permission modal between rounds (e.g.
            // it started acting on the text we just typed). Sending Enter now
            // would pick a modal option, not submit our line — wait it out.
            const { blocker, text: screen } = await waitForFreePane(paneId, deadline, true);
            shown ||= messageStillInInputLine(screen, message);
            if (blocker) return refuse(`${blocker}; the text is in the input line, not submitted`);
            if (round === 0 && paneBusy) {
                await sendKey('Tab'); await sleep(80); await sendKey('C-m');
            } else {
                await sendKey('C-m'); await sleep(200); await sendKey('C-m');
            }
            await sleep(140);
            const { text } = await readPane(paneId);
            if (!messageStillInInputLine(text, message)) {
                if (!shown) submitLater(paneId, message, 'typed');
                return { sent: true };
            }
            shown = true;
            await sleep(140);
        }
        return refuse('Enter did not submit the text; it is still in the input line');
    } catch (err) {
        return refuse(`tmux: ${(err.stderr || err.message).trim().split('\n').at(-1)}`);
    }
}

export function isTmuxPaneNotFoundError(error) {
    const err = error;
    const text = [err?.stderr, err?.stdout, err?.message]
        .filter((p) => typeof p === 'string').join('\n').toLowerCase();
    return /can't find pane|can't find window|can't find session|no such pane|pane not found|unknown pane/.test(text);
}

/**
 * Kill worker panes immediately. Never kills the leader. (The old
 * sentinel + grace wait is gone: no worker ever acknowledged it.)
 */
export async function killWorkerPanes(opts) {
    const { paneIds, leaderPaneId } = opts;
    for (const paneId of paneIds) {
        if (paneId === leaderPaneId) continue;
        try { await tmuxExecAsync(['kill-pane', '-t', paneId]); } catch { /* gone */ }
    }
}

/**
 * Kill the team session entirely (for detached-session/dedicated-window),
 * or kill worker panes only (for split-pane), preserving the user's host
 * pane. The host pane is not an orchestrator — it is the pane the user ran
 * `my-team start` from and continues to type in after shutdown.
 */
export async function killTeamSession(sessionName, workerPaneIds, leaderPaneId, options = {}) {
    const sessionMode = options.sessionMode
        ?? (sessionName.includes(':') ? 'split-pane' : 'detached-session');
    if (sessionMode === 'split-pane') {
        if (!workerPaneIds?.length) return;
        for (const id of workerPaneIds) {
            if (id === leaderPaneId) continue;
            try { await tmuxExecAsync(['kill-pane', '-t', id]); } catch { /* gone */ }
        }
        return;
    }
    if (sessionMode === 'dedicated-window') {
        try { await tmuxExecAsync(['kill-window', '-t', sessionName]); } catch { /* gone */ }
        return;
    }
    const sessionTarget = sessionName.split(':')[0] ?? sessionName;
    if (process.env.MY_TEAM_ALLOW_KILL_CURRENT_SESSION !== '1' && process.env.TMUX) {
        try {
            // from a pane a grouped session (control-tower's ct-<session>) shares, #S is the grouped one
            const current = await tmuxExecAsync(['display-message', '-p', '#{session_group}|#S']);
            if (current.stdout.trim().split('|').includes(sessionTarget)) return;
        } catch { /* best effort */ }
    }
    // `=`: a bare name also matches a longer one that starts with it. A grouped session shares the windows, and would
    // keep the workers in them running.
    const targets = new Set([`=${sessionTarget}`]);
    try {
        const { stdout } = await tmuxExecAsync(['list-sessions', '-F', '#{session_group}|#{session_name}']);
        for (const line of stdout.split('\n')) if (line.startsWith(`${sessionTarget}|`)) targets.add(`=${line.slice(sessionTarget.length + 1)}`);
    } catch { /* no server */ }
    for (const target of targets) {
        try { await tmuxExecAsync(['kill-session', '-t', target]); } catch { /* gone */ }
    }
}

export { existsSync };
