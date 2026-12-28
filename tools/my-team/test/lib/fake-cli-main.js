// The program fake-cli.js runs in a pane. With a screen file it shows that screen and records every byte typed;
// without one it records each line and erases its echo, as a CLI clears its input line on submit. (Clearing the
// whole screen would push the line into tmux's history, where the submit check still finds it.)
import { appendFileSync, readFileSync } from 'node:fs';

const [log, screen, screenAfterEnter] = process.argv.slice(2);
const show = (file) => process.stdout.write(readFileSync(file, 'utf-8').replace(/\n/g, '\r\n'));
let answered = !screenAfterEnter;
if (screen) {
    process.stdin.setRawMode(true);
    show(screen);
}
process.stdin.on('data', (typed) => {
    appendFileSync(log, typed);
    if (!screen) process.stdout.write('\x1b[1A\x1b[2K');
    if (!answered && typed.includes('\r')) {
        answered = true;
        process.stdout.write('\x1b[2J\x1b[H');
        show(screenAfterEnter);
    }
});
