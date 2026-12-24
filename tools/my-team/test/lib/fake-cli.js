/** Stands in for a worker's CLI in a pane. A program of its own, because my-team types nothing into a shell. */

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
