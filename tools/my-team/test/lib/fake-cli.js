/** Stands in for a worker's CLI in a pane. A program of its own, because my-team types nothing into a shell. */

import { existsSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';

import { tmuxExec } from '../../src/lib/tmux-utils.js';

const MAIN = join(import.meta.dirname, 'fake-cli-main.js');
const ownTmux = (...args) => tmuxExec(args, { stdio: 'pipe' });

/** The tmux command of a pane that records what is typed in `log`, showing the file `screen` when given. */
export const fakeCli = (log, screen = '') => `exec '${process.execPath}' '${MAIN}' '${log}' '${screen}'`;

/** Blocks until each pane runs the program and no longer the shell that starts it. */
export function waitForFakeCli(paneIds, tmux = ownTmux) {
    const deadline = Date.now() + 60_000;
    const started = (rows) => paneIds.every((id) => rows.includes(`${id} ${basename(process.execPath)}`));
    while (!started(tmux('list-panes', '-a', '-F', '#{pane_id} #{pane_current_command}').split('\n'))) {
        if (Date.now() > deadline) throw new Error(`a pane of ${paneIds.join(', ')} did not start the fake CLI`);
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
}

/**
 * What the program recorded in `log`, once an Enter is in it. sendToWorker answers `sent` as soon as it does not find
 * the text in the input line. A screen that wraps the text, or shows no typing, hides it from the start, so the program
 * may not have read it yet.
 */
export async function submittedText(log) {
    for (const deadline = Date.now() + 60_000; ;) {
        const typed = existsSync(log) ? readFileSync(log, 'utf-8') : '';
        if (/[\r\n]/.test(typed) || Date.now() > deadline) return typed;
        await new Promise((r) => setTimeout(r, 50));
    }
}
