import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { sendToWorker } from '../../src/lib/tmux-session.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';
import { fakeCli, trustQuestion, waitForFakeCli } from './fake-cli.js';

if (process.env.MY_TEAM_TEST_TMUX) {
    const own = `${process.env.MY_TEAM_TEST_TMUX}-after`;
    process.env.MY_TEAM_TEST_TMUX = own;
    test.after(() => {
        endServer();
        rmSync(`/tmp/tmux-${process.getuid()}/${own}`, { force: true });
    });
}
const dir = realpathSync(mkdtempSync(join(tmpdir(), 'mt-after-')));
test.after(() => rmSync(dir, { recursive: true, force: true }));

const NOTICE = 'Team is live. Follow /tmp/AGENTS.md for the peer protocol; wait for user input in this pane.';
const tmux = (...args) => tmuxExec(args, { stdio: 'pipe' });
const endServer = () => { try { tmux('kill-server'); } catch { /* none runs */ } };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const read = (file) => (existsSync(file) ? readFileSync(file, 'utf-8') : '');
const screen = (pane) => tmux('capture-pane', '-p', '-J', '-t', pane);
async function until(what, holds) {
    for (const deadline = Date.now() + 60_000; !holds(); await sleep(50)) assert.ok(Date.now() < deadline, `not within 60 s: ${what}`);
}

function open(name, command) {
    const pane = tmux('new-session', '-d', '-P', '-F', '#{pane_id}', '-x', '200', '-y', '20', '-s', name, command).trim();
    waitForFakeCli([pane]);
    return pane;
}

function inputBox(name, beforeReady) {
    const log = join(dir, `${name}.log`), ready = join(dir, `${name}.ready`);
    return { log, ready, pane: open(name, `exec '${process.execPath}' '${join(import.meta.dirname, 'input-box-main.js')}' '${log}' '${ready}' '${beforeReady}'`) };
}

function waitingProcess(t, pane, ...args) {
    const child = spawn(process.execPath, [join(import.meta.dirname, '../../src/lib/notice-after-trust.js'), pane, ...(args.length ? args : [NOTICE])], { stdio: 'ignore' });
    t.after(() => child.kill('SIGKILL'));
    let over = false;
    child.on('exit', () => { over = true; });
    return { ended: () => over, signal: (name) => child.kill(name) };
}

test('the notice is submitted once claude takes keys, and the process ends', { timeout: 120_000 }, async (t) => {
    await Promise.all(['ignores Enter', 'reads nothing'].map(async (mode) => {
        const { log, ready, pane } = inputBox(mode.split(' ')[0], mode);
        const waiting = waitingProcess(t, pane);
        if (mode === 'ignores Enter') await until('the notice is typed', () => screen(pane).includes(NOTICE));
        await sleep(12_000);
        assert.equal(waiting.ended(), false, `${mode}: ended with the notice not submitted`);
        writeFileSync(ready, '');
        await until(`${mode}: the notice is submitted`, () => read(log) !== '');
        await until(`${mode}: the process ends`, waiting.ended);
        assert.equal(read(log), `${NOTICE}\n`);
    }));
});

test('a notice the user has changed in the input line gets no key any more', { timeout: 120_000 }, async (t) => {
    const { log, ready, pane } = inputBox('edited', 'ignores Enter');
    const waiting = waitingProcess(t, pane);
    await until('the notice is typed', () => screen(pane).includes(NOTICE));
    tmux('send-keys', '-t', pane, '-l', ' And look at');
    await until('the change is on screen', () => screen(pane).includes(`${NOTICE} And look at`));
    await sleep(2_000); // an Enter decided on before the change may still be on its way
    writeFileSync(ready, '');
    await until('the process ends', waiting.ended);
    assert.equal(read(log), '');
    assert.ok(screen(pane).includes(`${NOTICE} And look at`));
});

test('what is sent while the CLI reads nothing is submitted once it reads again', { timeout: 120_000 }, async () => {
    const sent = { notice: [NOTICE], both: [NOTICE, 'new-message:pm'], triggers: ['new-message:pm', 'new-message:rv', 'new-message:pm-2'] };
    await Promise.all(Object.entries(sent).map(async ([name, lines]) => {
        const { log, ready, pane } = inputBox(`sent-${name}`, 'reads nothing');
        for (const line of lines) assert.deepEqual(await sendToWorker('', pane, line), { sent: true }, name);
        writeFileSync(ready, '');
        await until(`${name}: submitted`, () => read(log) !== '');
        assert.deepEqual(read(log).split('\n').filter(Boolean), lines, name);
    }));
});

test('what the user typed while the CLI read nothing gets no Enter', { timeout: 120_000 }, async () => {
    await Promise.all([['new-message:pm', 'new-message:rv'], [NOTICE, 'new-message:pm']].map(async ([first, last], i) => {
        const { log, ready, pane } = inputBox(`draft-${i}`, 'reads nothing');
        await sendToWorker('', pane, first);
        tmux('send-keys', '-t', pane, '-l', 'look at');
        await sendToWorker('', pane, last);
        writeFileSync(ready, '');
        await until('the line is on screen', () => screen(pane).includes('look at'));
        await sleep(4_000);
        assert.equal(read(log), '');
    }));
});

test('a trigger in the same input line is submitted with the notice', { timeout: 120_000 }, async (t) => {
    const before = inputBox('trigger-before', 'takes keys'), after = inputBox('trigger-after', 'reads nothing');
    tmux('send-keys', '-t', before.pane, '-l', 'new-message:pm');
    await until('the trigger is on screen', () => screen(before.pane).includes('new-message:pm'));
    for (const { pane } of [before, after]) waitingProcess(t, pane);
    await until('the notice is typed', () => screen(before.pane).includes(NOTICE));
    await sleep(2_000); // the other pane shows nothing of its notice
    await sendToWorker('', after.pane, 'new-message:pm');
    for (const { ready } of [before, after]) writeFileSync(ready, '');
    for (const { log } of [before, after]) await until('submitted', () => read(log) !== '');
    assert.equal(read(before.log), `new-message:pm${NOTICE}\n`);
    assert.deepEqual(read(after.log).split('\n').filter(Boolean), [`${NOTICE}new-message:pm`]);
});

test('the process that checks on a sent line ends once the CLI has taken the line', { timeout: 120_000 }, async (t) => {
    const { ready, pane } = inputBox('taken', 'takes keys');
    const waiting = waitingProcess(t, pane, 'new-message:pm', 'typed');
    await sleep(7_000);
    assert.equal(waiting.ended(), false, 'ended while the screen had not changed');
    writeFileSync(ready, '');
    tmux('send-keys', '-t', pane, 'x');
    await until('the key is on screen', () => screen(pane).includes('❯ x'));
    tmux('send-keys', '-t', pane, 'C-m');
    await until('the process ends', waiting.ended);
});

test('a pane with the same id in a new tmux server gets nothing', { timeout: 120_000 }, async (t) => {
    endServer();
    const question = join(dir, 'question');
    writeFileSync(question, trustQuestion());
    const old = open('old', fakeCli(join(dir, 'old.log'), question));
    await until('the question is up', () => screen(old).includes('enter to confirm'));
    const waiting = waitingProcess(t, old);
    await sleep(2_000);
    waiting.signal('SIGSTOP'); // or it ends on finding no server, before the new one has the pane
    endServer();
    await until('the server is gone', () => { try { tmux('list-sessions'); return false; } catch { return true; } });
    const { pane } = inputBox('new', 'ignores Enter');
    assert.equal(pane, old);
    assert.equal(waiting.ended(), false);
    waiting.signal('SIGCONT');
    await until('the process ends', waiting.ended);
    assert.doesNotMatch(screen(pane), /Team is live/);
});
