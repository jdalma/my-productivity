/**
 * sendToWorker touches nothing the user has open in a worker's pane: text not yet sent, a prompt or menu, a
 * scrolled-back screen. It waits for it to go away, and past the wait types nothing and says why.
 *
 * Each pane is a program that shows a screen and records every byte typed into it. The screens with escape codes
 * are `capture-pane -e` output of Claude Code 2.1.358, Codex 0.174.0 and Gemini CLI 0.74.1, cut to the input line and
 * its surroundings.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { sendToWorker, waitForPaneReady } from '../../src/lib/tmux-session.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';
import { fakeCli, submittedText, trustQuestion, waitForFakeCli } from './fake-cli.js';

// a server of this file's own: no other test file can close its panes or type into them
if (process.env.MY_TEAM_TEST_TMUX) {
    const own = `${process.env.MY_TEAM_TEST_TMUX}-safe`;
    process.env.MY_TEAM_TEST_TMUX = own;
    // open to the end: a server whose last session closes exits, and a session made at that moment fails
    tmuxExec(['new-session', '-d', '-s', 'keep', 'exec cat'], { stdio: 'pipe' });
    test.after(() => {
        try { tmuxExec(['kill-server'], { stdio: 'pipe' }); } catch { /* none left */ }
        rmSync(`/tmp/tmux-${process.getuid()}/${own}`, { force: true });
    });
}

const TRIGGER = 'new-message:pm';
const line = '─'.repeat(80);
const claude = (...input) => `⏺ Done.\n\n\x1b[38;5;244m${line}\n${input.join('\n')}\n\x1b[38;5;244m${line}\n  \x1b[38;5;220m⏵⏵ auto mode on\x1b[39m \x1b[38;5;248m(shift+tab to cycle)\x1b[39m`;
const claudeShell = (input) => `⏺ Done.\n\n\x1b[38;5;211m${line}\n${input}\n\x1b[38;5;211m${line}\n\x1b[39m\x1b[38;5;211m  ! for shell mode\x1b[39m`;
const codex = (input) => `\x1b[38;2;128;128;128m${line}\n\x1b[1m\x1b[39m›\x1b[0m ${input}\n\x1b[38;2;128;128;128m${line}\n\x1b[39m  \x1b[1m?\x1b[0m for shortcuts`;
const gemini = (input, mark = '>') => `\x1b[38;2;95;95;95m${'▄'.repeat(80)}\n\x1b[39m\x1b[48;2;95;95;95m \x1b[38;2;215;175;255m${mark} ${input}\x1b[39m\n\x1b[38;2;95;95;95m\x1b[49m${'▀'.repeat(80)}\n\x1b[39m \x1b[38;2;175;175;175mworkspace (/directory)\x1b[39m\n ~/work`;
const GEMINI_EMPTY = '\x1b[7m\x1b[39m \x1b[0m\x1b[38;2;175;175;175m\x1b[48;2;95;95;95m Type your message or @path/to/file';
// the dialog takes the input line's place, so the last > on screen is the message it came from
const geminiDialog = (asked, rows = ['? Shell  my-team api roster --help 2>&1', 'Allow execution of [Shell]?', '', '\x1b[38;2;215;255;215m● 1. Allow once\x1b[39m', '  2. Allow for this session', '  3. No, suggest changes (esc)']) =>
    `${'▄'.repeat(80)}\n > ${asked}\n${'▀'.repeat(80)}\n╭${'─'.repeat(78)}╮\n${rows.map((r) => `│ ${r}`).join('\n')}\n╰${'─'.repeat(78)}╯`;
const PERMISSION = ` Read file\n\n  Read(/tmp/AGENTS.md)\n\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, allow reading from tmp/ during this session\n   3. No\n\n Esc to cancel · Tab to amend`;
const MODEL_MENU = `  \x1b[1mSelect model\x1b[0m\n\n   \x1b[38;5;153m \x1b[38;5;248m1.  \x1b[38;5;114mDefault (recommended) ✔\x1b[39m\n  \x1b[38;5;153m❯\x1b[38;5;248m 2.  \x1b[38;5;153mOpus 5.6\x1b[39m\n\x1b[38;5;248m    3.  \x1b[39mFable 5.2\n\n  \x1b[38;5;248m↑/↓ to navigate · enter to save · esc to cancel\x1b[39m`;

const dir = realpathSync(mkdtempSync(join(tmpdir(), 'mt-safe-')));
test.after(() => rmSync(dir, { recursive: true, force: true }));

/** Panes showing `screens` ({name: screen}), as {name: {id, typed(), submitted()}}, once each shows its last line. */
async function panes(t, screens) {
    const made = Object.entries(screens).map(([name, screen], i) => {
        const file = join(dir, `${name}.screen`), log = join(dir, `${name}.typed`), session = `safe-${process.pid}-${name.replace(/\W/g, '_')}-${i}`;
        writeFileSync(file, screen);
        const id = tmuxExec(['new-session', '-d', '-P', '-F', '#{pane_id}', '-x', '100', '-y', '30', '-s', session, fakeCli(log, file)], { stdio: 'pipe' }).trim();
        t.after(() => { try { tmuxExec(['kill-session', '-t', session], { stdio: 'pipe' }); } catch { /* gone */ } });
        return [name, { id, screen, typed: () => (existsSync(log) ? readFileSync(log, 'utf-8') : ''), submitted: () => submittedText(log) }];
    });
    waitForFakeCli(made.map(([, p]) => p.id));
    for (const [, p] of made) {
        const last = p.screen.split('\n').at(-1).replace(/\x1b\[[\d;]*m/g, '').trim();
        while (!tmuxExec(['capture-pane', '-p', '-t', p.id], { stdio: 'pipe' }).includes(last)) await new Promise((r) => setTimeout(r, 50));
    }
    return Object.fromEntries(made);
}

test('a permission prompt gets no key at all: an Enter would approve what the worker asked', { timeout: 180_000 }, async (t) => {
    const { permission } = await panes(t, { permission: PERMISSION });
    await sendToWorker('', permission.id, TRIGGER, { waitMs: 500 });
    assert.equal(permission.typed(), '');
});

test('nothing is typed where the user is writing or choosing, and the result says why', { timeout: 180_000 }, async (t) => {
    const unsent = /unsent text/, prompt = /waits for an answer/, trust = /whether to trust the folder/;
    const cases = {
        'a draft': [claude('\x1b[39m❯ hello draft 쓰던 글'), unsent],
        'a draft of two lines': [claude('\x1b[39m❯ first', '  second'), unsent],
        'a draft below two empty lines': [claude('\x1b[39m❯ ', '', '  third'), unsent],
        'a shell command being written': [claudeShell('! \x1b[39mls'), unsent],
        'shell mode, still empty': [claudeShell('! \x1b[2m\x1b[39mTry "edit app.js to…"\x1b[0m'), unsent],
        'a Codex draft': [codex('hello draft'), unsent],
        'a draft that is only an arrow': [codex('↑'), unsent],
        'a Gemini draft': [gemini('\x1b[39mhello draft\x1b[7m \x1b[0m'), unsent],
        'a Gemini draft below two empty lines': [gemini('\x1b[39m\n\n   third'), unsent],
        'a Gemini draft in YOLO mode': [`${geminiDialog('new-message:rv', ['✓ Shell'])}\n${gemini('\x1b[39mhello draft', '*')}`, unsent],
        'a Gemini shell command being written': [`${geminiDialog('new-message:rv', ['✓ Shell'])}\n${gemini('\x1b[39mls', '!')}`, unsent],
        'a Gemini permission dialog': [geminiDialog('run it'), prompt],
        'a Gemini permission dialog raised by an earlier trigger': [geminiDialog('new-message:rv'), prompt],
        'a Gemini question that takes text': [geminiDialog('new-message:rv', ['Which port?', '> Enter your response']), prompt],
        'a Gemini question with an unnumbered choice': [geminiDialog('new-message:rv', ['Review your answers', '● Done']), prompt],
        'a long draft, its first rows scrolled out of the box': [`⏺ Done.\n\n\x1b[38;5;244m─── \x1b[38;5;248m↑ 6 more \x1b[38;5;244m${'─'.repeat(67)}\n  \x1b[39mshows up, and I would like it to stay where it is\n  while the text below it grows.\n\x1b[38;5;244m${line}\n  \x1b[38;5;220m⏵⏵ auto mode on\x1b[39m`, unsent],
        'a permission prompt': [PERMISSION, prompt],
        'a permission prompt, cursor on No': [PERMISSION.replace('❯ 1.', '  1.').replace('  3.', '❯ 3.'), prompt],
        'a menu, cursor on the second option': [MODEL_MENU, prompt],
        'the trust question': [trustQuestion(), trust],
        'the trust question in a narrow pane': [trustQuestion({ width: 40 }), trust],
        'the trust question, cursor on Yes': [trustQuestion({ cursorOnYes: true }), trust],
        'the trust question about a repository': [trustQuestion({ what: 'repository' }), trust],
        'the trust question about a repository, cursor on Yes': [trustQuestion({ what: 'repository', cursorOnYes: true }), trust],
        'the trust question about a repository and the home folder, wrapped': [trustQuestion({ what: 'repository and your\n home folder', cursorOnYes: true, width: 40 }), trust],
        'a Codex menu, cursor on the second option': ['  Update available\n\n  1. Update now\n› 2. Skip\n  3. Skip until next version\n\n  Press enter to continue', prompt],
    };
    const shown = await panes(t, Object.fromEntries(Object.entries(cases).map(([name, [screen]]) => [name, screen])));
    const results = await Promise.all(Object.entries(shown).map(async ([name, p]) => [name, await sendToWorker('', p.id, TRIGGER, { waitMs: 500 }), p.typed()]));
    assert.deepEqual(results.filter(([, , typed]) => typed).map(([name, , typed]) => [name, typed]), [], 'panes that were typed into');
    for (const [name, r] of results) {
        assert.equal(r.sent, false, name);
        assert.match(r.refused, cases[name][1], name);
    }
});

test('Codex\'s trust question, whose cursor starts on Yes, is answered with Enter before the text', { timeout: 180_000 }, async (t) => {
    const { codexTrust } = await panes(t, { codexTrust: '  Do you trust the contents of this directory?\n\n› 1. Yes, continue\n  2. No, quit\n\n  Press enter to continue' });
    assert.deepEqual(await sendToWorker('', codexTrust.id, TRIGGER, { waitMs: 500 }), { sent: true });
    assert.match(await codexTrust.submitted(), /^\r/);
});

test('an empty input line takes the text, whatever the CLI suggests in it; so does one that holds only an earlier trigger', { timeout: 180_000 }, async (t) => {
    const shown = await panes(t, {
        'nothing': claude('\x1b[39m❯ '),
        'a suggestion': claude('\x1b[39m❯ \x1b[2mTry "edit app.js to…"\x1b[0m'),
        'a Codex suggestion': codex('\x1b[2mAsk Codex to do anything\x1b[0m'),
        'a Gemini suggestion': gemini(GEMINI_EMPTY),
        'a Gemini suggestion in YOLO mode': gemini(GEMINI_EMPTY, '*'),
        'a Gemini dialog quoted above': `${geminiDialog('run it')}\n${claude('\x1b[39m❯ ')}`,
        'an earlier trigger': claude('\x1b[39m❯ new-message:rv'),
        'a Gemini dialog left on screen above': `${geminiDialog('run it')}\n${gemini(GEMINI_EMPTY)}`,
        'the trust question quoted above': `${trustQuestion()}\n${claude('\x1b[39m❯ ')}`,
        'a menu answered above': `${MODEL_MENU}\n${claude('\x1b[39m❯ ')}`,
    });
    const results = await Promise.all(Object.entries(shown).map(async ([name, p]) => [name, await sendToWorker('', p.id, TRIGGER, { waitMs: 500 }), await p.submitted()]));
    for (const [name, r, typed] of results) {
        assert.deepEqual(r, { sent: true }, name);
        assert.match(typed, /^new-message:pm\r/, name);
    }
});

test('a notice wider than the pane that Enter does not submit is reported as not sent', { timeout: 180_000 }, async (t) => {
    const session = `safe-${process.pid}-deaf`;
    const id = tmuxExec(['new-session', '-d', '-P', '-F', '#{pane_id}', '-x', '60', '-y', '30', '-s', session, "printf '❯ '; exec cat > /dev/null"], { stdio: 'pipe' }).trim();
    t.after(() => { try { tmuxExec(['kill-session', '-t', session], { stdio: 'pipe' }); } catch { /* gone */ } });
    while (!tmuxExec(['list-panes', '-t', id, '-F', '#{pane_current_command}'], { stdio: 'pipe' }).includes('cat')) await new Promise((r) => setTimeout(r, 50));
    const notice = 'Team is live. Follow /Users/example/.my-team/sessions/my-team/workers/dev-tower-7/AGENTS.md for the peer protocol.';
    const { sent, typed, refused } = await sendToWorker('', id, notice);
    assert.deepEqual({ sent, typed }, { sent: false, typed: true });
    assert.match(refused, /Enter did not submit/);
});

test('a scrolled-back pane keeps its place: nothing is typed until the user leaves it', { timeout: 180_000 }, async (t) => {
    const { stays, leaves } = await panes(t, { stays: claude('\x1b[39m❯ '), leaves: claude('\x1b[39m❯ ') });
    for (const p of [stays, leaves]) tmuxExec(['copy-mode', '-t', p.id], { stdio: 'pipe' });
    const [refused, sent] = await Promise.all([
        sendToWorker('', stays.id, TRIGGER, { waitMs: 500 }),
        sendToWorker('', leaves.id, TRIGGER, { waitMs: 20_000 }),
        new Promise((r) => setTimeout(r, 1_000)).then(() => {
            assert.equal(leaves.typed(), '');
            tmuxExec(['send-keys', '-t', leaves.id, '-X', 'cancel'], { stdio: 'pipe' });
        }),
    ]);
    assert.equal(refused.sent, false);
    assert.match(refused.refused, /scrolled back/);
    assert.equal(stays.typed(), '');
    assert.equal(tmuxExec(['display-message', '-p', '-t', stays.id, '#{pane_in_mode}'], { stdio: 'pipe' }).trim(), '1', 'still scrolled back');
    assert.deepEqual(sent, { sent: true });
    assert.match(await leaves.submitted(), /^new-message:pm\r/);
});

test('a worker still starting under a shell whose prompt is ❯ is not ready; once its CLI runs, its first notice gets in', { timeout: 180_000 }, async (t) => {
    const log = join(dir, 'starting.typed'), screen = join(dir, 'starting.screen'), script = join(dir, 'starting.sh'), go = join(dir, 'go');
    writeFileSync(screen, claude('\x1b[39m❯ '));
    writeFileSync(script, `until [ -e '${go}' ]; do sleep 0.1; done; ${fakeCli(log, screen)}\n`);
    const id = tmuxExec(['new-session', '-d', '-P', '-F', '#{pane_id}', '-x', '100', '-y', '30', '-s', 'starting', "exec env PS1='❯ ' /bin/sh"], { stdio: 'pipe' }).trim();
    t.after(() => { try { tmuxExec(['kill-session', '-t', 'starting'], { stdio: 'pipe' }); } catch { /* gone */ } });
    while (!tmuxExec(['capture-pane', '-p', '-t', id], { stdio: 'pipe' }).includes('❯')) await new Promise((r) => setTimeout(r, 50));
    tmuxExec(['send-keys', '-t', id, `sh '${script}'`, 'Enter'], { stdio: 'pipe' });

    let answered = false;
    const ready = waitForPaneReady(id, { timeoutMs: 60_000 }).then((r) => { answered = true; return r; });
    await new Promise((r) => setTimeout(r, 3_000));
    assert.equal(answered, false, 'the shell\'s own prompt is no input line');
    writeFileSync(go, '');
    assert.equal(await ready, true);
    assert.deepEqual(await sendToWorker('', id, 'Read AGENTS.md'), { sent: true });
    assert.match(await submittedText(log), /^Read AGENTS\.md\r/);
});

test('an empty Gemini input line is ready for the first notice', { timeout: 180_000 }, async (t) => {
    const { empty } = await panes(t, { empty: gemini(GEMINI_EMPTY) });
    assert.equal(await waitForPaneReady(empty.id, { timeoutMs: 2_000 }), true);
});
