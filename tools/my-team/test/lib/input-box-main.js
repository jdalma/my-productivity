// Claude Code 2.1.358 takes an Enter that reaches it in one read with a long text for a line break; this one does at any length.
import { appendFileSync, existsSync } from 'node:fs';

const [log, readyFile, beforeReady] = process.argv.slice(2);
const border = '─'.repeat(80);
let text = '';
const draw = () => process.stdout.write(`\x1b[2J\x1b[H${border}\r\n❯ ${text.replaceAll('\n', '\r\n  ')}\r\n${border}\r\n  ? for shortcuts`);
process.stdin.setRawMode(true);
draw();
while (beforeReady === 'reads nothing' && !existsSync(readyFile)) await new Promise((r) => setTimeout(r, 50));
process.stdin.on('data', (typed) => {
    if (String(typed) !== '\r') text += String(typed).replaceAll('\r', '\n');
    else if (text && existsSync(readyFile)) {
        appendFileSync(log, `${text}\n`);
        text = '';
    }
    draw();
});
