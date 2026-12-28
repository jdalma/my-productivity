/**
 * A process of its own (`node notice-after-trust.js <pane> <text>`), because the user may answer claude's trust question
 * long after the command that starts the worker has to be over. readPane's error ends it when the pane is gone.
 */

import { readPane, sendToWorker, waitForPaneReady } from './tmux-session.js';
import { isShell } from './tmux-utils.js';

const [paneId, text] = process.argv.slice(2);
while (!isShell((await readPane(paneId)).command)) {
    if (await waitForPaneReady(paneId)) {
        const { sent, typed } = await sendToWorker('', paneId, text);
        if (sent || typed) break;
    }
    await new Promise((r) => setTimeout(r, 1000));
}
