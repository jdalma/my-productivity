/**
 * The notice `my-team start` types into each worker's pane (T66). A new team gets the full notice; a worker that
 * starts a new conversation under `--continue` is told to pick up the last run. A worker that resumes its conversation under `--continue` and
 * finds its AGENTS.md unchanged gets nothing, or one line about waiting mail; one whose AGENTS.md changed gets
 * one line naming the sections that changed. Panes on a tmux server of this file's own.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, utimesSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { continuesConversation, lastHandoff, sectionChanges, sendStartupNotices, startupNotice } from '../../src/lib/startup-notice.js';
import { ASKS_TRUST } from '../../src/lib/tmux-session.js';
import { tmuxExec } from '../../src/lib/tmux-utils.js';
import { fakeCli, submittedText, trustQuestion, waitForFakeCli } from './fake-cli.js';

if (process.env.MY_TEAM_TEST_TMUX) {
    const own = `${process.env.MY_TEAM_TEST_TMUX}-notice`;
    process.env.MY_TEAM_TEST_TMUX = own;
    // open to the end: a server whose last session closes exits, and a session made at that moment fails
    tmuxExec(['new-session', '-d', '-s', 'keep', 'exec cat'], { stdio: 'pipe' });
    test.after(() => {
        try { tmuxExec(['kill-server'], { stdio: 'pipe' }); } catch { /* none */ }
        rmSync(`/tmp/tmux-${process.getuid()}/${own}`, { force: true });
    });
}

const PATH = '/s/team/workers/core/AGENTS.md';
const OVERLAY = '# Team Worker Protocol\n\nintro\n\n## Identity\n- core\n\n## Rules\n- one\n';
const RESUMED = ['--dangerously-skip-permissions', '--resume', 'abc'];
const full = (s) => /^Team is live\. Follow \/s\/team\/workers\/core\/AGENTS\.md for the peer protocol/.test(s ?? '');
const notice = (over) => startupNotice({ overlayPath: PATH, keep: true, previous: OVERLAY, current: OVERLAY,
    agentType: 'claude', launchArgs: RESUMED, mail: { spool: 0, unread: 0 }, ...over });

test('(a) --continue, the same AGENTS.md, no mail, a resumed conversation: no notice', () => {
    assert.equal(notice({}), null);
});

test('(b) the same AGENTS.md with mail waiting: one line to read the mailbox', () => {
    const line = notice({ mail: { spool: 2, unread: 1 } });
    assert.match(line, /mailbox/);
    assert.match(line, /3 /);
    assert.doesNotMatch(line, /\n/);
    assert.equal(full(line), false);
});

test('(c) a changed AGENTS.md: one line naming the sections added, changed and removed', () => {
    const current = '# Team Worker Protocol\n\nintro\n\n## Identity\n- core\n\n## Rules\n- one\n- two\n\n## Team Board\n- board\n';
    const line = notice({ previous: OVERLAY.replace('## Identity\n- core\n\n', '## Identity\n- core\n\n## Broadcast caveat\n- x\n\n'), current });
    assert.match(line, /changed/i);
    assert.match(line, /added: Team Board/);
    assert.match(line, /changed: Rules/);
    assert.match(line, /removed: Broadcast caveat/);
    assert.match(line, new RegExp(PATH.replaceAll('/', '\\/')));
    assert.doesNotMatch(line, /\n/);
    assert.match(notice({ previous: OVERLAY, current, mail: { spool: 1, unread: 0 } }), /1 [^\n]*mailbox/, 'mail is mentioned too');
});

test('(d) no AGENTS.md before (a new worker, or no state): the full notice', () => {
    assert.equal(full(notice({ previous: null })), true);
});

test('(e) a start without --continue: the full notice', () => {
    assert.equal(full(notice({ keep: false })), true);
});

const recover = (s) => /^Team is live again in a new conversation\. Follow \/s\/team\/workers\/core\/AGENTS\.md for the peer protocol/.test(s ?? '');

test('(f) --continue and a new conversation: the protocol, then the last run picked up', () => {
    assert.equal(recover(notice({ launchArgs: ['--dangerously-skip-permissions'] })), true, 'claude without --resume');
    assert.equal(recover(notice({ agentType: 'codex', launchArgs: ['resume', 'abc'] })), true, 'codex: cannot tell, so a new conversation');
    assert.equal(recover(notice({ previous: OVERLAY + '\n## New\n', launchArgs: [] })), true, 'changed and not resumed: it reads it whole');
    const plain = notice({ launchArgs: [] });
    assert.match(plain, /mailbox-list/);
    assert.doesNotMatch(plain, /board-status|handoff/, 'no board, no handoff: only the mailbox');
    const both = notice({ launchArgs: [], board: true, handoff: '/h/team/2026-11-23-210000/workers/core.md' });
    assert.match(both, /board-status with "open":true; read \/h\/team\/2026-11-23-210000\/workers\/core\.md .*; run mailbox-list\.$/);
    assert.doesNotMatch(both, /\n/);
    assert.equal(full(notice({ launchArgs: [], handoff: `/${'h'.repeat(480)}.md` })), true, 'too long to send: the full notice');
});

test('lastHandoff: the worker file of the newest bundle made since the last run started, else its team.md', (t) => {
    const base = realpathSync(mkdtempSync(join(tmpdir(), 'mt-handoff-')));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const bundle = (name, at, files) => {
        const dir = join(base, 'team', name);
        mkdirSync(join(dir, 'workers'), { recursive: true });
        for (const f of files) writeFileSync(join(dir, f), 'x');
        utimesSync(dir, at, at);
        return dir;
    };
    const old = bundle('2026-11-01-200000', new Date('2026-11-01T11:00:00Z'), ['team.md', 'workers/core.md']);
    assert.equal(lastHandoff('team', 'core', '2026-11-02T00:00:00Z', base), null, 'the only bundle is older than the last run');
    assert.equal(lastHandoff('team', 'core', '2026-10-31T00:00:00Z', base), join(old, 'workers', 'core.md'));
    const now = bundle('2026-11-22-210000', new Date('2026-11-22T12:00:00Z'), ['team.md', 'workers/core.md']);
    assert.equal(lastHandoff('team', 'core', '2026-11-22T00:00:00Z', base), join(now, 'workers', 'core.md'), 'the newest bundle');
    assert.equal(lastHandoff('team', 'pm', '2026-11-22T00:00:00Z', base), join(now, 'team.md'), 'no file of its own: team.md');
    assert.equal(lastHandoff('team', 'core', null, base), null, 'no last run');
    assert.equal(lastHandoff('other', 'core', '2026-11-22T00:00:00Z', base), null, 'no bundle for the team');

    // the my-team-handoff skill writes under HOME, whatever MY_TEAM_STATE_ROOT_BASE is
    const saved = { HOME: process.env.HOME, base: process.env.MY_TEAM_STATE_ROOT_BASE };
    t.after(() => {
        process.env.HOME = saved.HOME;
        if (saved.base === undefined) delete process.env.MY_TEAM_STATE_ROOT_BASE; else process.env.MY_TEAM_STATE_ROOT_BASE = saved.base;
    });
    process.env.HOME = join(base, 'home');
    process.env.MY_TEAM_STATE_ROOT_BASE = join(base, 'elsewhere', 'sessions');
    const written = join(base, 'home', '.my-team', 'handoffs');
    mkdirSync(written, { recursive: true });
    renameSync(join(base, 'team'), join(written, 'team'));
    assert.equal(lastHandoff('team', 'core', '2026-11-22T00:00:00Z'), join(written, 'team', '2026-11-22-210000', 'workers', 'core.md'));
});

test('which launches carry a claude conversation over', () => {
    for (const args of [['--resume', 'x'], ['-r', 'x'], ['--resume=x'], ['--continue'], ['-c'], ['--dangerously-skip-permissions', '--resume', 'x']]) {
        assert.equal(continuesConversation('claude', args), true, args.join(' '));
    }
    for (const [type, args] of [['claude', []], ['claude', ['--session-id', 'u']], ['claude', ['--fork-session']], ['codex', ['--resume', 'x']], ['gemini', ['-c']]]) {
        assert.equal(continuesConversation(type, args), false, `${type} ${args.join(' ')}`);
    }
});

test('sectionChanges: by "## " section; a "###" belongs to its section; text before the first section is the top', () => {
    const a = '# T\ntop\n## A\na\n### A1\nx\n## B\nb\n';
    assert.deepEqual(sectionChanges(a, a), { added: [], changed: [], removed: [] });
    assert.deepEqual(sectionChanges(a, a.replace('x\n', 'y\n')), { added: [], changed: ['A'], removed: [] });
    assert.deepEqual(sectionChanges(a, a.replace('top', 'TOP')), { added: [], changed: ['(top)'], removed: [] });
    assert.deepEqual(sectionChanges(a, a.replace('## B\nb\n', '## C\nc\n')), { added: ['C'], changed: [], removed: ['B'] });
});

const typedLines = async (log) => (await submittedText(log)).split('\n').filter(Boolean);

test('sendStartupNotices types each notice into its pane and nothing into a pane whose notice is null', async (t) => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'mt-notice-')));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const session = `notice-${process.pid}`;
    tmuxExec(['new-session', '-d', '-s', session, fakeCli(join(dir, 'a'))], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', session], { stdio: 'pipe' }); } catch { /* gone */ } });
    const a = tmuxExec(['display-message', '-p', '-t', session, '#{pane_id}'], { stdio: 'pipe' }).trim();
    const b = tmuxExec(['split-window', '-d', '-P', '-F', '#{pane_id}', '-t', session, fakeCli(join(dir, 'b'))], { stdio: 'pipe' }).trim();
    waitForFakeCli([a, b]);
    const undelivered = await sendStartupNotices(session, [{ name: 'a', pane_id: a, notice: 'hello a' }, { name: 'b', pane_id: b, notice: null }]);
    assert.deepEqual(undelivered, []);
    assert.deepEqual(await typedLines(join(dir, 'a')), ['hello a']);
    assert.equal(existsSync(join(dir, 'b')), false, 'nothing typed where there is nothing to say');
});

test('a worker whose claude asks whether to trust the folder gets its notice after the user has answered, however late', { timeout: 120_000 }, async (t) => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'mt-trust-')));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const question = join(dir, 'question'), input = join(dir, 'input'), log = join(dir, 'typed'), session = `trust-${process.pid}`;
    writeFileSync(question, trustQuestion());
    const folderNamedLoading = '  ▝▝   ▝▝   /private/tmp/lazy-loading';
    writeFileSync(input, `${folderNamedLoading}\n\n${'─'.repeat(80)}\n❯ \n${'─'.repeat(80)}\n  ? for shortcuts`);
    const pane = tmuxExec(['new-session', '-d', '-P', '-F', '#{pane_id}', '-x', '100', '-y', '30', '-s', session, fakeCli(log, question, input)], { stdio: 'pipe' }).trim();
    t.after(() => { try { tmuxExec(['kill-session', '-t', session], { stdio: 'pipe' }); } catch { /* gone */ } });
    waitForFakeCli([pane]);
    while (!tmuxExec(['capture-pane', '-p', '-t', pane], { stdio: 'pipe' }).includes('enter to confirm')) await new Promise((r) => setTimeout(r, 50));

    const asked = Date.now();
    assert.deepEqual(await sendStartupNotices(session, [{ name: 'a', pane_id: pane, notice: 'hello a' }]), [{ name: 'a', refused: ASKS_TRUST }]);
    assert.ok(Date.now() - asked < 10_000, 'the start does not wait for the answer');
    await new Promise((r) => setTimeout(r, 3_000));
    assert.equal(existsSync(log), false, 'no key while the question is up: Enter would pick "No, exit"');

    tmuxExec(['send-keys', '-t', pane, 'Enter'], { stdio: 'pipe' });
    for (const deadline = Date.now() + 60_000; !readFileSync(log, { encoding: 'utf-8', flag: 'a+' }).includes('hello a') && Date.now() < deadline;) await new Promise((r) => setTimeout(r, 100));
    assert.match(readFileSync(log, 'utf-8'), /^\rhello a/);
});

test('sendStartupNotices types into every pane at once: a slow pane holds up no other, and the undelivered keep the team order', { timeout: 10_000 }, async () => {
    let started = 0;
    let release;
    const allStarted = new Promise((r) => { release = r; });
    const send = async (_session, pane) => {
        if (++started === 3) release();
        await allStarted;
        return pane === '%2' ? { sent: true } : { sent: false, refused: `${pane} is busy` };
    };
    const workers = ['a', 'b', 'c', 'd'].map((name, i) => ({ name, pane_id: `%${i + 1}`, notice: name === 'd' ? null : 'hi' }));
    assert.deepEqual(await sendStartupNotices('s', workers, send), [{ name: 'a', refused: '%1 is busy' }, { name: 'c', refused: '%3 is busy' }]);
});

test('(T66a, R2 L2) many changed sections still make one line within the send limit, and it reaches the pane', async (t) => {
    const many = (n, body) => Array.from({ length: n }, (_, i) => `## A rather long section title number ${i} for the overlay\n${body}\n`).join('');
    const line = notice({ previous: `# T\n${many(30, 'old')}`, current: `# T\n${many(30, 'new')}` });
    assert.ok(line.length <= 500, `${line.length} characters`);
    assert.match(line, /and \d+ more/);
    assert.doesNotMatch(line, /\n/);
    const longPath = startupNotice({ overlayPath: `/${'p'.repeat(480)}/AGENTS.md`, keep: true, previous: '## A\na\n', current: '## A\nb\n',
        agentType: 'claude', launchArgs: RESUMED, mail: { spool: 0, unread: 0 } });
    assert.ok(longPath.length <= 500 || longPath.startsWith('Team is live.'), 'when even one title does not fit: the full notice');

    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'mt-notice-long-')));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const session = `notice-long-${process.pid}`;
    const log = join(dir, 'typed');
    tmuxExec(['new-session', '-d', '-s', session, fakeCli(log)], { stdio: 'pipe' });
    t.after(() => { try { tmuxExec(['kill-session', '-t', session], { stdio: 'pipe' }); } catch { /* gone */ } });
    const pane = tmuxExec(['display-message', '-p', '-t', session, '#{pane_id}'], { stdio: 'pipe' }).trim();
    waitForFakeCli([pane]);
    assert.deepEqual(await sendStartupNotices(session, [{ name: 'core', pane_id: pane, notice: line }]), []);
    assert.deepEqual(await typedLines(log), [line]);
});
