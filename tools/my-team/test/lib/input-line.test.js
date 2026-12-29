/**
 * Unit tests for messageStillInInputLine and holdsOnly — the submit-detection used by
 * sendToWorker to decide whether a message is still unsent in the worker's
 * input line vs. already submitted (and merely echoed into the transcript).
 *
 * The old check (whole-screen substring) reported a delivered message as
 * "still there" because the worker CLI echoes the submitted line into
 * scrollback. These fixtures are real `tmux capture-pane` shapes from Claude
 * Code v2.1.x covering both states.
 */

import test from 'node:test';
import assert from 'node:assert/strict';

import { holdsOnly, inputLine, messageStillInInputLine } from '../../src/lib/tmux-session.js';

const MSG = 'E2E_PROBE_MESSAGE_조사해줘';

// Message still typed into the input line, NOT yet submitted.
const UNSENT = `
  지시를 입력해 주시거나, 팀 동료가 메일박스로 작업을 위임하면 처리하겠습니다.

────────────────────────────────────────────────────────────────────────────
❯ ${MSG}
────────────────────────────────────────────────────────────────────────────
  [OMC#4.13.7]
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents
`;

// Message submitted: it now appears as a transcript echo (❯ scrollback + the
// agent quoting it) while the LIVE input line at the bottom is empty.
const SENT_ECHO = `
❯ target.txt 파일 내용을 CHANGED 로 덮어써줘. 설명 없이 바로.
❯ ${MSG}
⏺ ${MSG}라는 문자열을 조사하라는 요청으로 이해했습니다. 코드베이스에서 찾아보겠습니다.

────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  [OMC#4.13.7]
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents
`;

// A long message wrapped across two rows in the input line (still unsent).
const UNSENT_WRAPPED = `
────────────────────────────────────────────────────────────────────────────
❯ Team is live. Follow /tmp/AGENTS.md for the peer protocol; wait for user
  input in this pane or peer messages in your mailbox.
────────────────────────────────────────────────────────────────────────────
  [OMC#4.13.7]
`;

test('detects a message still unsent in the input line', () => {
    assert.equal(messageStillInInputLine(UNSENT, MSG), true);
});

test('does not count a submitted message echoed into the transcript', () => {
    // The live input line is empty; the message only survives as scrollback.
    assert.equal(messageStillInInputLine(SENT_ECHO, MSG), false);
});

test('detects an unsent message wrapped across input-line rows', () => {
    const wrapped = 'wait for user input in this pane or peer messages in your mailbox';
    assert.equal(messageStillInInputLine(UNSENT_WRAPPED, wrapped), true);
});

const NOTICE = 'Team is live again in a new conversation. Follow /Users/example/.my-team/sessions/my-team/workers/dev-tower-7/AGENTS.md for the peer protocol, then pick up the last run before anything new: run board-status with "open":true; read /Users/example/.my-team/handoffs/my-team/2026-12-25-1200/workers/dev-tower-7.md (the last handoff; the board and git win over it); run mailbox-list.';
const border = '─'.repeat(58);
// what Claude Code 2.1.358 and Codex 0.174.0 show of NOTICE, typed and not submitted
const NOTICE_SCREENS = {
    'Claude Code, 80 columns: a path is cut at a slash': `⏺ Done.

${'─'.repeat(80)}
❯ Team is live again in a new conversation. Follow
  /Users/example/.my-team/sessions/my-team/workers/dev-tower-7/AGENTS.md for
  the peer protocol, then pick up the last run before anything new: run
  board-status with "open":true; read /Users/example/.my-team/handoffs/my-team
  /2026-12-25-1200/workers/dev-tower-7.md (the last handoff; the board and git
  win over it); run mailbox-list.
${'─'.repeat(80)}
  ⏵⏵ auto mode on (shift+tab to cycle)
`,
    'Codex, 58 columns: words are cut at a hyphen': `${border}
› Team is live again in a new conversation. Follow /
  Users/example/.my-team/sessions/my-team/workers/dev-
  tower-7/AGENTS.md for the peer protocol, then pick up
  the last run before anything new: run board-status with
  "open":true; read /Users/example/.my-team/handoffs/my-
  team/2026-12-25-1200/workers/dev-tower-7.md (the last
  handoff; the board and git win over it); run mailbox-
  list.
${border}
`,
    'Claude Code, 58x15: the first rows and the marker are scrolled out': `❯ an earlier message
⏺ Done.

─── ↑ 5 more ${'─'.repeat(45)}
  s/my-team/2026-12-25-1200/workers/dev-tower-7.md (the
  last handoff; the board and git win over it); run
  mailbox-list.
${border}
  ⏵⏵ auto mode on (shift+tab to cycle)
`,
    'Codex, 60x12: the first rows are scrolled out': `${'─'.repeat(60)}
› AGENTS.md for the peer protocol, then pick up the last   ↑
  run before anything new: run board-status with
  "open":true; read /Users/example/.my-team/handoffs/my-
  team/2026-12-25-1200/workers/dev-tower-7.md (the last
  handoff; the board and git win over it); run mailbox-
  list.
${'─'.repeat(60)}
`,
    'Codex, 66x12: the arrow follows a row that fills the box': `${'─'.repeat(66)}
› Users/example/.my-team/sessions/my-team/workers/dev-tower-7/AGENTS.md↑
  for the peer protocol, then pick up the last run before anything
  new: run board-status with "open":true; read /Users/example/.my-
  team/handoffs/my-team/2026-12-25-1200/workers/dev-tower-7.md (the
  last handoff; the board and git win over it); run mailbox-list.
${'─'.repeat(66)}
`,
};

test('detects an unsent notice wrapped inside a word, or with its first rows scrolled out of the input box', () => {
    const missed = Object.entries(NOTICE_SCREENS).filter(([, screen]) => !messageStillInInputLine(screen, NOTICE)).map(([name]) => name);
    assert.deepEqual(missed, []);
});

test('does not take what the user is writing for the notice', () => {
    const echo = `❯ ${NOTICE.slice(0, 50)}\n  ${NOTICE.slice(50)}\n⏺ Done.\n\n`;
    const drafts = {
        'words that are also in the notice': `${echo}${border}\n❯ run mailbox-list.\n${border}\n`,
        'a long draft in Claude Code': `${echo}─── ↑ 6 more ${'─'.repeat(45)}\n  login page again: the button jumps when the error\n  shows up, and I would like it to stay where it is\n  while the text below it grows.\n${border}\n`,
        'a long draft in Codex': `${echo}${border}\n› when the error shows up, and I would like it to stay   ↑\n  where it is while the text below it grows.\n${border}\n`,
        'nothing': `${echo}${border}\n❯ \n${border}\n`,
    };
    const taken = Object.entries(drafts).filter(([, screen]) => messageStillInInputLine(screen, NOTICE)).map(([name]) => name);
    assert.deepEqual(taken, []);
});

test('tells an unsent notice from one the user has added to or cut', () => {
    const only = (screen, message = NOTICE) => holdsOnly(inputLine(screen), message);
    assert.deepEqual(Object.entries(NOTICE_SCREENS).filter(([, screen]) => !only(screen)).map(([name]) => name), []);
    const changed = Object.values(NOTICE_SCREENS).flatMap((screen) => [screen.replace('list.\n', 'list. And look at\n'), screen.replace('list.\n', 'li\n')]);
    assert.deepEqual(changed.filter((screen) => only(screen)), []);
    assert.ok(!only(`${border}\n❯ \n${border}\n`));
});

test('takes message triggers beside the notice for ours, and no other text', () => {
    const line = (text, scrolled = false) => ({ text, scrolled });
    const ours = [
        line(`${NOTICE} new-message:pm`), line(`new-message:pm${NOTICE}`), line(`${NOTICE}new-message:pm new-message:dev-2`),
        line(`new-message:rv ${NOTICE} new-message:pm`), line(`${NOTICE.slice(40)} new-message:pm`, true),
    ];
    const drafts = [
        line(`${NOTICE} new-message:pm look at`), line(`new-message:pm look at ${NOTICE}`), line(`${NOTICE} look at new-message:pm`),
        line(`${NOTICE.slice(40)} new-message:pm`), line(`look at new-message:pm`, true), line(''),
    ];
    assert.deepEqual(ours.filter((l) => !holdsOnly(l, NOTICE)), []);
    assert.deepEqual(drafts.filter((l) => holdsOnly(l, NOTICE)), []);
    assert.ok(holdsOnly(line('new-message:pm-2 new-message:pm'), 'new-message:pm'));
    assert.ok(!holdsOnly(line('new-message:pm look at new-message:rv'), 'new-message:pm'));
});

test('knows a Korean path in the input line, which Claude Code shows composed', () => {
    const typed = 'Follow /tmp/느린-검색/AGENTS.md'.normalize('NFD');
    const screen = `${border}\n❯ ${typed.normalize('NFC')}\n${border}\n`;
    assert.ok(holdsOnly(inputLine(screen), typed));
    assert.ok(messageStillInInputLine(screen, typed));
});
