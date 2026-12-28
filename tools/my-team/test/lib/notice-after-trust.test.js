import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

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

function waitingProcess(t, pane) {
    const child = spawn(process.execPath, [join(import.meta.dirname, '../../src/lib/notice-after-trust.js'), pane, NOTICE], { stdio: 'ignore' });
    t.after(() => child.kill());
    let over = false;
    child.on('exit', () => { over = true; });
    return { ended: () => over };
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

test('a pane with the same id in a new tmux server gets nothing', { timeout: 120_000 }, async (t) => {
    endServer();
    const question = join(dir, 'question');
    writeFileSync(question, trustQuestion());
    const old = open('old', fakeCli(join(dir, 'old.log'), question));
    await until('the question is up', () => screen(old).includes('enter to confirm'));
    const waiting = waitingProcess(t, old);
    await sleep(2_000);
    endServer();
    await until('the server is gone', () => { try { tmux('list-sessions'); return false; } catch { return true; } });
    const { pane } = inputBox('new', 'ignores Enter');
    assert.equal(pane, old);
    await until('the process ends', waiting.ended);
    assert.doesNotMatch(screen(pane), /Team is live/);
});
