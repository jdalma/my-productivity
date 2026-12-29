/**
 * A process of its own (`node notice-after-trust.js <pane> <text> [typed]`), because the user may answer claude's trust
 * question long after the command that starts the worker has to be over. With `typed` the caller has typed the text and
 * its Enter, and has not seen the text in the input line. readPane's error ends the process when the pane is gone.
 *
 * A claude that has just started, or is stalled, may take keys only seconds later, and shows nothing of the text until
 * then. An Enter that reaches it in one read with a long text submits nothing, so Enter is pressed only while the input
 * line shows text and none of it is the user's: a text the user has changed is the user's.
 */

import { blockerOf, holdsOnly, inputLine, readPane } from './tmux-session.js';
import { isShell, tmuxExecAsync } from './tmux-utils.js';

const [paneId, text, typedBefore] = process.argv.slice(2);
const sendKeys = (...keys) => tmuxExecAsync(['send-keys', '-t', paneId, ...keys]);

const { pid, text: before } = await readPane(paneId); // a new tmux server gives the same pane id to another pane
const giveUpAt = typedBefore ? Date.now() + 10 * 60_000 : Infinity; // if the CLI took the text before `before` was read, the screen may never change again
let typed = Boolean(typedBefore), leaveAt = Infinity;
for (; ; await new Promise((r) => setTimeout(r, 500))) {
    const pane = await readPane(paneId);
    if (pane.pid !== pid || isShell(pane.command) || Date.now() > giveUpAt) break;
    const line = inputLine(pane.text, pane.bright);
    if (!line || blockerOf(pane, typed)) continue;
    if (!typed) {
        await sendKeys('-l', '--', text);
        typed = true;
    } else if (holdsOnly(line, text)) {
        await sendKeys('C-m');
        leaveAt = Date.now() + 5_000;
    } else if (Date.now() > leaveAt) break;
    else if (line.text || (typedBefore && pane.text !== before)) leaveAt = Math.min(leaveAt, Date.now() + 5_000);
}
