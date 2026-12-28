/**
 * A process of its own (`node notice-after-trust.js <pane> <text>`), because the user may answer claude's trust question
 * long after the command that starts the worker has to be over. readPane's error ends it when the pane is gone.
 *
 * A claude that has just started may take keys only seconds later, and shows nothing of the text until then. An Enter
 * that reaches it in one read with the text submits nothing, so Enter is pressed only once the input line shows the text,
 * and while it shows nothing else: a text the user has changed is the user's.
 */

import { blockerOf, holdsOnly, inputLine, readPane } from './tmux-session.js';
import { isShell, tmuxExecAsync } from './tmux-utils.js';

const [paneId, text] = process.argv.slice(2);
const sendKeys = (...keys) => tmuxExecAsync(['send-keys', '-t', paneId, ...keys]);

const { pid } = await readPane(paneId); // a new tmux server gives the same pane id to another pane
let typed = false, leaveAt = Infinity;
for (; ; await new Promise((r) => setTimeout(r, 500))) {
    const pane = await readPane(paneId);
    if (pane.pid !== pid || isShell(pane.command)) break;
    const line = inputLine(pane.text, pane.bright);
    if (!line || blockerOf(pane, typed)) continue;
    if (!typed) {
        await sendKeys('-l', '--', text);
        typed = true;
    } else if (holdsOnly(line, text)) {
        await sendKeys('C-m');
        leaveAt = Date.now() + 5_000;
    } else if (Date.now() > leaveAt) break;
    else if (line.text) leaveAt = Math.min(leaveAt, Date.now() + 5_000);
}
