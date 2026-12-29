/**
 * The board section of the AGENTS.md overlay (T63g; docs/board.md, Turning it on): only a board team's workers get
 * it; a team without a board gets the overlay it had before, to the byte.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import { generateGuide, generateWorkerOverlay } from '../../src/lib/worker-bootstrap.js';

const roster = [
    { name: 'pm', agentType: 'claude', role: 'PM', teamRole: 'orchestrator' },
    { name: 'dev', agentType: 'claude', role: 'dev', teamRole: 'worker' },
];
const agentsMd = (workerName, workerRole, extra = {}) => generateWorkerOverlay({
    teamName: 'demo', workerName, agentType: 'claude', workerRole, teamRoster: workerRole ? roster : [],
    bootstrapInstructions: 'brief', instructionStateRoot: '/s/demo', ...extra,
});
// the rules a worker reads: its AGENTS.md, then each guide a line of it sends the worker to (`my-team api guide`)
const overlay = (workerName, workerRole, extra = {}) => {
    const text = agentsMd(workerName, workerRole, extra);
    const topics = [...text.matchAll(/`my-team api guide --topic (\w+)`/g)].map((m) => m[1]);
    return [text, ...topics.map((topic) => generateGuide(topic, { teamName: 'demo', workerRole, solo: Boolean(extra.solo) }))].join('\n\n');
};

test('a team without a board: no board section, and board: null renders the same overlay', () => {
    for (const [w, role] of [['pm', 'orchestrator'], ['dev', 'worker'], ['solo', null]]) {
        const plain = agentsMd(w, role);
        assert.equal(agentsMd(w, role, { board: null }), plain);
        assert.doesNotMatch(plain, /board-|Team Board/);
    }
});

test('a worker of a board team: inbox on a board notice (kind board), take, land instead of a status message, act on changes at once', () => {
    const text = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(text, /## Team Board/);
    assert.match(text, /A message of kind `board` is a notice[^\n]*board-inbox/);
    assert.match(text, /board-take/);
    assert.match(text, /board-land/);
    assert.match(text, /not in a message body|never in a message body/i);
    assert.match(text, /changes[^\n]*without waiting/i);
    assert.match(text, /send-message/, 'questions and decisions still go by message');
    assert.match(text, /board-review-queue[\s\S]*board-verdict/, 'any worker may be a task\'s reviewer');
    assert.match(text, /code, severity and a repro command/);
    // B9 (T55): the reviewer's procedure is read when reviewing, in the my-team skill
    assert.match(text, /Before you judge a landing, read "Reviewing a landing" in the `my-team` skill[^\n]*`review-copy`[^\n]*never in a working tree/);
    // T63 (R57 L2, D#34): a reviewer that cannot load skills finds the skill file in the plugin cache
    assert.match(text, /~\/\.claude\/plugins\/cache\/my-claude-plugin\/workflow\/<commit>\/skills\/my-team\/SKILL\.md[^\n]*`\.orphaned_at`/);
    assert.doesNotMatch(text, /mktemp|git archive/);
    assert.doesNotMatch(text, /board-add/, 'adding tasks is pm\'s');
    // T43 (D15, D16): how to run a command is said once; team_name and the worker come from MY_TEAM_WORKER
    assert.match(text, /Run a command as `my-team api <command> --input '<json>' --json`[^\n]*Leave team_name and yourself[^\n]*MY_TEAM_WORKER gives them[^\n]*--help` lists every field/);
    assert.doesNotMatch(text, /"team_name\\?":\\?"demo/, 'no command repeats the team');
    assert.match(text, /without "since"/, 'R71 R3: a lost cursor');
    // R71 R1: the reviewer's rules after a verdict
    // A4 (T55): what the board tells whom is said once, for every role
    assert.match(text, /\nThe board tells whom it concerns: a land the reviewer[^\n]*a verdict the assignee and pm\. Do not relay review requests or fix requests, nor send a message about a verdict\./);
    assert.match(text, /assigned to you or that you landed[^\n]*send-message/);
    // C11 (T55): the refusal says how to settle an open must finding (service.test.js)
    assert.doesNotMatch(text, /open must finding/);
    assert.match(text, /left_out[^\n]*next_verdict/);
    assert.match(text, /"reopen"/);
    // R71a L1, L2
    assert.match(text, /incomplete[^\n]*send-message[^\n]*missing/);
    assert.match(text, /`hold`[^\n]*cannot verify[^\n]*not `changes`/);
});

test('T71: a worker of a board team starts a task assigned to it at once, without waiting for the user or pm', () => {
    const text = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(text, /A task assigned to you is your signal to start[^\n]*board-take[^\n]*without waiting for the user or pm/);
});

test('every --input example is one single-quoted JSON a shell passes as is (R71 L1, T43)', () => {
    for (const [w, role] of [['pm', 'orchestrator'], ['dev', 'worker']]) {
        const text = overlay(w, role, { board: { store: 'sqlite' } });
        const inputs = [...text.matchAll(/--input '([^'\n]*)'/g)].map((m) => m[1]);
        assert.ok(inputs.length >= 5, 'the mailbox and send-message examples');
        // '<json>' and '…' stand for an input, they are not one
        for (const input of inputs) if (input !== '<json>' && input !== '…') assert.doesNotThrow(() => JSON.parse(input), input);
        assert.doesNotMatch(text, /--input "/, 'no double-quoted input to escape');
        assert.doesNotMatch(text, /\\"없음\\"/);
    }
});

test('an orchestrator of a board team: tasks through board-add, no relaying, decisions as announcements, recovery from board-status', () => {
    const text = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    for (const re of [/board-add/, /ticket[^\n]*constraints[^\n]*base[^\n]*reviewer/, /없음/, /Do not relay review requests or fix requests/,
        /board-announce/, /board-finding[^\n]*backlog/, /board-status/]) {
        assert.match(text, re);
    }
    // C10 (T55): board-add and board-land refuse a task its assignee would judge, and say how (service.test.js)
    assert.doesNotMatch(text, /never the same worker/);
    assert.equal(text.match(/Do not relay review requests/g).length, 1, 'A4: once');
});

test('a board team hands out, reports and follows work on the board: no line of the role or of the add-worker recipe sends it by message', () => {
    const board = { board: { store: 'sqlite' } };
    const pm = overlay('pm', 'orchestrator', board), dev = overlay('dev', 'worker', board), peer = overlay('solo', null, board);
    const byMessage = [/reply to this message when done/, /one final report/, /hand it a ticket via send-message/, /final report lands in your/, /status file or/, /progress goes to your status file/, /final report to the worker that spawned you/];
    for (const text of [pm, dev, peer]) for (const re of byMessage) assert.doesNotMatch(text, re);
    // without a board every one of those lines is still there, in the overlay of the role that carries it
    const plain = overlay('pm', 'orchestrator') + overlay('dev', 'worker');
    for (const re of byMessage) assert.match(plain, re);
    assert.doesNotMatch(plain, /board-assign them to the successor/);

    assert.match(pm, /Delegate in ticket form[^\n]*put on the board as one task[^\n]*One task = one deliverable/);
    assert.match(pm, /at most a question when it is blocked; the rest reaches you on the board/);
    assert.match(pm, /Delegate in ticket form: a ticket file \(what it holds: Spawn protocol, Rules\)/, 'A1: the ticket file is described in the Spawn protocol');
    assert.equal(pm.match(/expected deliverable/g).length, 1, 'A1: once');
    assert.match(dev, /Message your orchestrator ONLY when you need a decision[^\n]*tells you to tell or ask pm something[^\n]*Do not message when a task is done: board-land records it[^\n]*at the verdict[^\n]*board-progress/);
    assert.match(dev, /in the report you land \(the `report` of board-land\)/);
    assert.match(pm, /Then put its work on the board as a task assigned to it \(board-add, or board-assign to move one\)/);
    assert.match(peer, /Then put its work on the board as a task assigned to it/, 'a team without roles: every worker is pm');
    assert.match(dev, /Then ask pm to put its work on the board as a task assigned to it/);
    for (const text of [pm, dev, peer]) {
        assert.match(text, /add-worker ends the peer's brief with who spawned it and when to message you: leave that out of `--extra-prompt`/);
        assert.doesNotMatch(text, /Spawned by/, 'add-worker writes that line, not the worker');
        assert.match(text, /The ticket = a file[^\n]*given as the task's `ticket`/);
        assert.match(text, /Do not ask the peer for progress; read the task's progress on the board/);
        assert.match(text, /Closeout[^\n]*land your tasks with board-land first and wait for their verdicts[^\n]*Once they are approved[^\n]*names your tasks on the board and their verdicts[^\n]*Never remove yourself/);
    }
    // T42 B8: a worker asks pm to move its tasks; pm, and every worker of a team without roles, moves them itself
    assert.match(dev, /Succession[^\n]*ask pm to board-assign them to the successor before it removes you/);
    for (const text of [pm, peer]) assert.match(text, /Succession[^\n]*board-assign them to the successor yourself before it removes you/);
});

test('T100: pm is told to read in_hand before assigning and what the load warning means; a worker is not', () => {
    const pm = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    assert.match(pm, /`workers\[\]\.in_hand` in `board-status` with `"open":true`/, 'the whole board is too long to read');
    assert.match(pm, /`warning`[^\n]*board-add or board-assign[^\n]*went through anyway/);
    assert.match(pm, /no other worker who has taken a task is free[^\n]*decide whether the task can run in parallel[^\n]*names a worker with no task yet[^\n]*board-assign[^\n]*only when there is no such worker[^\n]*If it cannot, leave it/);
    assert.doesNotMatch(overlay('dev', 'worker', { board: { store: 'sqlite' } }), /in_hand|loaded worker/);
});

test('T115: a worker puts a decision only the user can make on the board with a decision brief; pm records the answer', () => {
    const dev = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(dev, /board-wait[^\n]*question[^\n]*context[^\n]*options[^\n]*pros[^\n]*cons[^\n]*recommendation[^\n]*impact[^\n]*refs/);
    assert.match(dev, /decide from it alone/);
    assert.doesNotMatch(dev, /board-answer/);
    const pm = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    assert.match(pm, /board-answer[^\n]*chosen[^\n]*기타/);
});

test('T146: every decision for the user goes on the board first, tied to the task it serves; pm records answers and decisions already made', () => {
    for (const [name, role] of [['dev', 'worker'], ['pm', 'orchestrator']]) {
        const text = overlay(name, role, { board: { store: 'sqlite' } });
        assert.match(text, /Every decision you ask the user goes on the board BEFORE you ask it in your pane, one board entry per decision/);
        assert.match(text, /several are queued, put them all on the board now, even if you ask the user one at a time/);
        assert.match(text, /Tie a decision to the task it serves[^\n]*not on the board yet[^\n]*goes on the board first, without an assignee/);
        assert.match(text, /cannot go on without the answer: put it in waiting[^\n]*board-wait/);
        assert.match(text, /can go on, or it has several decisions open[^\n]*board-ask[^\n]*tasks/);
        assert.match(text, /Only a decision that serves no task at all goes on with `board-ask` and no `tasks`/);
        assert.match(text, /stopped until the user runs or checks something waits the same way[^\n]*`board-wait`[^\n]*what the user must do[^\n]*options like `\[\{"label":"done","pros":\["what it frees"\],"cons":\["the user's work or risk"\]\},\{"label":"go another way"[^\n]*recommending the one you advise/);
        assert.match(text, /Right before you write a question with choices in your pane, the first time or again[^\n]*`decisions\.open`[^\n]*your task's `waiting`[^\n]*not on the board, put it there first/);
    }
    const pm = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    assert.equal(pm.match(/not on the board yet/g).length, 1, 'pm reads the worker rule; T229 dropped its copy');
    assert.match(pm, /`decisions\.open`[^\n]*record it at once[^\n]*board-answer[^\n]*D#…[^\n]*철회/);
    assert.match(pm, /made without being asked[^\n]*board-ask[^\n]*answered/);
    assert.match(pm, /`board-announce` is for notices to the team\. It is not where a user decision is recorded/);
    assert.doesNotMatch(pm, /Record user decisions with[^\n]*board-announce/);
});

test('T203: a worker corrects an open decision it asked, and pm any, with board-decision-edit instead of asking again', () => {
    const dev = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(dev, /open decision you asked[^\n]*correct that entry instead of asking a new one[^\n]*board-decision-edit[^\n]*D#… or the waiting task[^\n]*pm is told/);
    assert.doesNotMatch(dev, /instead of withdrawing it/);
    const pm = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    assert.match(pm, /Correct any open decision[^\n]*the same way \(board-decision-edit, As a worker\), instead of withdrawing it and asking again[^\n]*An answered decision is not edited/);
    assert.equal(pm.match(/`board-decision-edit` \(/g).length, 1, 'A5: the command and its fields once');
});

test('T127: a worker leaves progress by the ticket\'s item numbers; pm writes numbered items and reads progress', () => {
    const dev = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(dev, /board-progress[^\n]*item[^\n]*note[^\n]*done/);
    assert.match(dev, /types in this pane about a task goes on the board[^\n]*board-note[^\n]*new conversation that knows only the board/);
    assert.match(dev, /finish one of the ticket's numbered items[^\n]*30 minutes[^\n]*stuck/);
    assert.match(dev, /sentences a person can follow, not only a commit hash or a path/);
    assert.doesNotMatch(dev, /numbered list in its What section/);
    const pm = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    assert.match(pm, /numbered list in its What section[^\n]*read its progress on the board/);
});

test('a team that declares no roles: every worker gets the orchestrator part too (everyone is pm there)', () => {
    const text = overlay('solo', null, { board: { store: 'sqlite' } });
    assert.match(text, /board-add/);
    assert.match(text, /board-take/);
});

test('T158: a worker lands a document task without a commit, a reviewer judges it without one, pm marks and edits tasks', () => {
    const dev = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(dev, /document task[^\n]*lands the same way without `commit`[^\n]*ask pm to mark it/);
    assert.match(dev, /document task's landing has no commit[^\n]*leave `verified_commit` out/);
    assert.match(dev, /document task's landing has no commit[^\n]*Reopen some of its citations[^\n]*`rerun\.cmd` says which, `result` how many matched[^\n]*"8 of 8 citations match" or "0 opened"/);
    assert.doesNotMatch(dev, /board-edit/);
    const pm = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    assert.match(pm, /"deliverable":"document"[^\n]*instead of cancelled/);
    assert.match(pm, /board-edit, never in board\.db[^\n]*`board-edit` \(id, constraints\)[^\n]*until it has landed a commit/);
    assert.match(pm, /deliverable changes only while the task is new, ready, doing or changes/);
});

test('T159: every worker is told not to run another my-team version on a running board, and how to try it on a copy', () => {
    for (const role of ['worker', 'orchestrator']) {
        const text = overlay('dev', role, { board: { store: 'sqlite' } });
        assert.match(text, /Never run a my-team of another version[^\n]*running team's board[^\n]*MY_TEAM_STATE_ROOT_BASE[^\n]*AND change `state_root`[^\n]*and `session_name`/);
        // T63 (R57 L1): the copy's session_name names no tmux session, the words of compose.js's refusal
        assert.match(text, /`session_name` to one no tmux session has/);
        // A6, D17 (T55): a migrating write is refused while the team runs (read-no-migrate.test.js); said once
        assert.equal(text.match(/running team's board/g).length, 1);
    }
});

test('pm of a board team: goal files with an order section, ready_now from goal-order with the team filled in', () => {
    const text = overlay('pm', 'orchestrator', { board: { store: 'sqlite' } });
    // D18, C14 (T55): goal-order prints a goal file and lists the line forms; board-add says what a task with no parent needs
    assert.match(text, /goal file `~\/\.my-team\/docs\/demo\/goals\/G<n>-<slug>\.md` \(`goal-order` with `"template":true` prints one\) whose `## 순서` names every task, then add the tasks with `"goal":"G<n>"`/);
    assert.match(text, /no order among them go on one line `- T1, T2`: never invent an order/);
    assert.match(text, /`"single":true` instead of goal/);
    assert.doesNotMatch(text, /board-add refuses it/);
    assert.match(text, /read `ready_now`[^\n]*`goal-order`/);
    assert.match(text, /`cycle` or `errors`[^\n]*`cancelled`[^\n]*rewrite its `## 순서` section/);
    assert.doesNotMatch(text, /<team>/, 'the team name is filled in, not left as a placeholder');
    assert.doesNotMatch(overlay('dev', 'worker', { board: { store: 'sqlite' } }), /goal-order/, 'pm guidance only');
});

test('T226: every render forbids creating tmux panes or sessions; a board team\'s mailbox says how to read reply_to and kind', () => {
    const board = { store: 'sqlite' };
    const renders = {
        'orchestrator+board': overlay('pm', 'orchestrator', { board }),
        'worker+board': overlay('dev', 'worker', { board }),
        'solo dev': overlay('pm', 'orchestrator', { board, solo: true }),
    };
    for (const [w, role] of [['pm', 'orchestrator'], ['dev', 'worker'], ['solo', null]]) renders[`${w} no board`] = overlay(w, role);
    for (const [name, text] of Object.entries(renders)) {
        assert.match(text, /Never create tmux panes or sessions, not even with a tmux the shim does not cover/, name);
    }
    for (const name of ['orchestrator+board', 'worker+board', 'solo dev']) {
        const mailbox = renders[name].split('### Mailbox: questions and notices only')[1].split('## Rules')[0];
        assert.match(mailbox, /"direction: out" is a message you sent, "in" one you received/, name);
        assert.match(mailbox, /no hit, say so\s+in this pane/, name);
        assert.match(mailbox, /Answer a question, closeout or team-handoff with kind `answer` and `reply_to`/, name);
        assert.match(mailbox, /`blocked` \(a task you cannot go on with:\s+`task`, `need`, and the `board_error` a refused board command prints\)/, name);
        assert.doesNotMatch(renders[name], /expects_reply|\[board\]|\[closeout\]/, name);
    }
});

test('T55: a land names its unchecked parts and the check as data; the reviewer procedure lives in the my-team skill', () => {
    const dev = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    const check = '\\{cmd, result, counts \\{pass, fail, skip\\}, failures \\[\\.\\.\\], excused \\[\\{name, why\\}\\]\\}';
    assert.match(dev, new RegExp(`\`board-land\` \\(id, commit: full hash, check ${check}, focus \\[\\.\\.\\], closes \\[\\.\\.\\], report, unverified \\[\\.\\.\\]\\)`));
    assert.match(dev, /the fields in parentheses are its input \(`\[\.\.\]`: a list\)/);
    assert.match(dev, new RegExp(`\`board-verdict\` \\([^)]*rerun ${check}`));
    const skill = readFileSync(new URL('../../../../plugins/workflow/skills/my-team/SKILL.md', import.meta.url), 'utf-8');
    const section = skill.split('### Reviewing a landing')[1]?.split('\n## ')[0] ?? '';
    for (const re of [/sub-agent를 동시에/, /직접 돌린다/, /review-copy/, /working tree에서는 돌리지 않는다/, /`excused`/, /board 사본/, /brief에 그대로/]) assert.match(section, re);
});

test('the whole suite runs in one place: a worker and a reviewer run the related tests, pm says where the whole runs, and a solo team is told none of it', () => {
    const board = { board: { store: 'sqlite' } };
    const dev = overlay('dev', 'worker', board), pm = overlay('pm', 'orchestrator', board);
    for (const text of [dev, pm, overlay('solo', null, board)]) {
        assert.match(text, /\n- `check` runs the related tests: those of the files you changed and of the code that uses them\.[^\n]*whole suite when it ends within 1-2 minutes[^\n]*`unverified` says that you did not run it[^\n]*expensive to undo \(DB migration, deploy script\) are yours to run[^\n]*the ticket or an announcement gives comes first/);
        assert.match(text, /\n- `rerun` runs the related tests of the landing[^\n]*whether the assignee chose too few for `check`[^\n]*once before your approve when the ticket or an announcement gives it to you/);
        assert.match(text, /\n- When the review ends, remove the containers and stop the processes it started/);
    }
    assert.match(pm, /\n- A whole suite that takes longer than 1-2 minutes runs in one place[^\n]*\(1\) the CI[^\n]*pull request; \(2\) whoever merges[^\n]*merged state; \(3\) the reviewer, once before its approve\.[^\n]*`board-announce`[^\n]*goes back to the assignee[^\n]*`"parent":"<that task>"`/);
    assert.match(pm, /\n- Everyone else runs the related tests[^\n]*a ticket's 확인 방법 names the whole suite only when it ends within 1-2 minutes[^\n]*`repeated_failures`[^\n]*as listed, in `check\.cmd`/);
    assert.doesNotMatch(dev, /runs in one place/, 'where the whole runs is pm\'s to say');
    for (const text of [overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('dev', 'worker', { ...board, solo: true })]) {
        assert.doesNotMatch(text, /related tests|whole suite/);
    }
    for (const name of ['my-team', 'my-team-config']) {
        const skill = readFileSync(new URL(`../../../../plugins/workflow/skills/${name}/SKILL.md`, import.meta.url), 'utf-8');
        assert.match(skill, /범위[^\n]*제출이 고친 파일의 테스트와 그 파일을 쓰는 쪽의 테스트[^\n]*담당이[^\n]*고른 범위가 좁지 않은지[^\n]*전체 테스트는 1~2분[^\n]*승인하기 전에 한 번[^\n]*다르게 적으면 그것을 따른다/, name);
        assert.match(skill, /리뷰가 끝나면 그 리뷰에 띄운 컨테이너와 프로세스를 지운다/, name);
    }
});

test('pm says which approved tasks go into one pull request and why, and waits for the user only where it may not push', () => {
    const board = { board: { store: 'sqlite' } };
    const line = /never ask again\.[^\n]*\n- Before a pull request is opened, choose which approved tasks go into it together, and why\. When you may push,[^\n]*in this pane and go on without waiting; when you may not, propose it to the user with `board-ask`[^\n]*A group the user sets comes first\./;
    for (const text of [overlay('pm', 'orchestrator', board), overlay('solo', null, board)]) assert.match(text, line);
    for (const text of [overlay('dev', 'worker', board), overlay('pm', 'orchestrator', { ...board, solo: true })]) assert.doesNotMatch(text, /Before a pull request is opened/);
});

test('E21 (T55, D#25): in a board team a blocked task waits on the board; status.json blocked is for a block no task explains', () => {
    const dev = overlay('dev', 'worker', { board: { store: 'sqlite' } });
    assert.match(dev, /## Liveness[\s\S]*A task you cannot go on with waits on the board \(board-wait\)[\s\S]*only for a block no task explains/);
    assert.match(overlay('dev', 'worker'), /When blocked, write \{"state": "blocked"/, 'a team without a board keeps its one channel');
});

test('T46, T47 (R44 L1, R46 S1): every overlay says how to write a quote inside a single-quoted --input, by closing and reopening the quote only', () => {
    const board = { board: { store: 'sqlite' } };
    for (const text of [overlay('pm', 'orchestrator', board), overlay('dev', 'worker', board), overlay('solo', null, board),
        overlay('pm', 'orchestrator'), overlay('dev', 'worker'), overlay('solo', null)]) {
        assert.match(text, /--input '[^\n]*single-quoted[^\n]*as `'\\''`\./);
        assert.doesNotMatch(text, /\\u0027/, 'R46 S1: an escape a tool layer may turn into a quote');
    }
});

test('pm asks the user only what is expensive to undo or what the ticket leaves to the user, and marks the answers it decided itself', () => {
    const board = { board: { store: 'sqlite' } };
    const pm = overlay('pm', 'orchestrator', board), solo = overlay('pm', 'orchestrator', { ...board, solo: true }), peer = overlay('solo', null, board);
    for (const text of [pm, solo, peer]) {
        assert.match(text, /Ask the user only a decision about work that is expensive to undo[^\n]*or one its ticket leaves to the user\. Decide every other one yourself/);
        assert.match(text, /start its `answer` with `\[pm 위임\]`[^\n]*a worker asked[^\n]*board-answer[^\n]*your own[^\n]*board-ask[^\n]*`answered`/);
        assert.match(text, /Never write that mark on an answer the user gave/);
    }
    assert.match(pm, /expensive to undo \(the approval list in Delegation discipline\)/);
    assert.equal(pm.match(/a DB migration/g).length, 1, 'the four kinds of work are listed once');
    for (const text of [solo, peer]) assert.match(text, /expensive to undo \(a DB migration, an external interface contract, a data deletion or backfill, a change to a shared canonical document\)/);

    const dev = overlay('dev', 'worker', board);
    assert.match(dev, /pm records the answer[^\n]*starts with `\[pm 위임\]`[^\n]*pm decided itself/);
    assert.doesNotMatch(dev, /Ask the user only a decision|board-answer/);
});

test('pm settles with a preset worker what a read-only lookup can settle, without asking the user, and says so in its pane', () => {
    const board = { board: { store: 'sqlite' } };
    for (const text of [overlay('pm', 'orchestrator', board), overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)]) {
        assert.match(text, /Before you write that something is unknown, assumed \(추정\) or to be tested after release[^\n]*check whether a read-only lookup settles it[^\n]*add the preset worker that can[^\n]*without asking the user[^\n]*say in this pane which preset you added and why\. Leave it unknown only when no preset covers it, and say so\.\n- Ask the user only/);
    }
    assert.doesNotMatch(overlay('dev', 'worker', board), /preset worker/);
});

test('a ticket, a report and a review report go where doc-path says: no worker chooses the folder', () => {
    const board = { board: { store: 'sqlite' } };
    for (const text of [overlay('pm', 'orchestrator', board), overlay('dev', 'worker', board), overlay('solo', null, board), overlay('pm', 'orchestrator', { ...board, solo: true })]) {
        assert.match(text, /A ticket, report or review report goes where `doc-path` says \(kind: ticket\|report\|review, task; a ticket's slug\): give the board that path\. Other kinds: analysis, closeout, notes/);
        assert.equal(text.match(/`doc-path`/g).length, 1, 'once');
        assert.doesNotMatch(text, /yours to choose/);
    }
    assert.match(overlay('dev', 'worker', board), /A landing may suggest a review report path \(`review_report_path`\): `report` left out takes it/);
});

test('a document task\'s citations are reopened before it lands; pm turns a repeated failure into a task, a goal\'s must findings into team knowledge, a fix of approved work into a derived task', () => {
    const board = { board: { store: 'sqlite' } };
    const dev = overlay('dev', 'worker', board);
    assert.match(dev, /document task \(its row says[^\n]*Before you land it, reopen the file:line it cites and write in `check` how many you opened and how many matched/);
    assert.doesNotMatch(dev, /repeated_failures|"parent"/);
    for (const pm of [overlay('pm', 'orchestrator', board), overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)]) {
        assert.match(pm, /`repeated_failures` in board-status[^\n]*add a task that fixes it/);
        assert.match(pm, /When a goal ends, collect its must findings into a Team Knowledge document[^\n]*no such document: skip this/);
        assert.match(pm, /`board-add`[^\n]*A task that fixes a defect of approved work: `"parent":"<that task>"` instead of goal/);
    }
});

test('pm is told its own questions go on the board before its pane and a landed report\'s open questions at once', () => {
    const board = { board: { store: 'sqlite' } };
    const pmPart = (text) => text.slice(text.indexOf('\nAs pm:'));
    for (const pm of [overlay('pm', 'orchestrator', board), overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)]) {
        const part = pmPart(pm);
        assert.match(part, /The decision rules in "As a worker" apply to the decisions you ask yourself[^\n]*on the board BEFORE you ask it in your pane/);
        assert.match(part, /A report a worker landed[^\n]*open questions or a section of decisions for the user[^\n]*`board-ask`[^\n]*when you read the land[^\n]*`board-decision-edit`[^\n]*not after the approve/);
    }
    assert.doesNotMatch(overlay('dev', 'worker', board), /apply to the decisions you ask yourself/);
});

test('T159: every board worker reads first in Team Board that the board rules come before the user\'s general instructions, and those before a skill\'s defaults', () => {
    const board = { board: { store: 'sqlite' } };
    const all = [overlay('dev', 'worker', board), overlay('dev', 'worker', { ...board, solo: true }), overlay('pm', 'orchestrator', board),
        overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)];
    for (const text of all) {
        const first = text.slice(text.indexOf('## Team Board\n')).split('\n')[1];
        assert.match(first, /board rules come before the user's general instructions[^\n]*numbered list[^\n]*before a skill's defaults[^\n]*on the board first[^\n]*its id and its options/);
        assert.equal(text.match(/general instructions/g).length, 1, 'said once, not again in the pm part');
    }
    assert.doesNotMatch(overlay('dev', 'worker'), /general instructions/, 'no board, no board rules to put first');
});

test('every board worker is told the format of a report, a ticket and a decision, and the six sentence rules of what it writes for the board', () => {
    for (const [name, role, extra] of [['dev', 'worker', {}], ['pm', 'orchestrator', {}], ['pm', 'orchestrator', { solo: true }], ['solo', null, {}]]) {
        const text = overlay(name, role, { board: { store: 'sqlite' }, ...extra });
        assert.match(text, /Write a report, a ticket and a decision in the format `doc-format` prints \(kind: report\|document\|ticket\|decision; document: a document task's report\)[^\n]*read it first[^\n]*through 자세히[^\n]*leave out a section you have nothing for, never invent one/);
        assert.match(text, /What you write for the board \(those, a verdict, a finding, a progress note\) is in the user's language and keeps six rules: \(1\) one point a sentence; \(2\) never drop the subject or the object; \(3\) active voice, no double negative; \(4\) one term, one meaning; \(5\) steps as a numbered list, numbers and paths exact; \(6\) never cite a task, decision or finding by id alone: say what it is, the id in brackets at the end/);
        assert.equal(text.match(/`doc-format`/g).length, 1, 'once');
    }
    assert.doesNotMatch(overlay('dev', 'worker'), /doc-format|six rules/);
});

test('AGENTS.md keeps a line that says when to read the reviewer\'s and pm\'s guide, not the guides themselves', () => {
    const board = { board: { store: 'sqlite' } };
    const reviewLine = /\nAs a reviewer \(the board names you on a task; board-inbox lists your review requests\): before you judge a landing, read `my-team api guide --topic review`[^\n]*read it again for each review\./;
    const pmLine = /\nAs pm: when your session starts \(before your first action\), before you add, assign, edit or cancel a task, record a decision or settle a finding, read `my-team api guide --topic pm`, and again after a context compaction\./;
    const cases = [['dev', 'worker', {}, true, false], ['pm', 'orchestrator', {}, true, true], ['pm', 'orchestrator', { solo: true }, false, true],
        ['dev', 'worker', { solo: true }, true, false], ['solo', null, {}, true, true]];
    for (const [name, role, extra, review, pm] of cases) {
        const text = agentsMd(name, role, { ...board, ...extra });
        assert.equal(reviewLine.test(text), review, `${name} ${role} ${JSON.stringify(extra)}: review line`);
        assert.equal(pmLine.test(text), pm, `${name} ${role} ${JSON.stringify(extra)}: pm line`);
        assert.doesNotMatch(text, /board-verdict|board-review-queue|board-answer|goal-order|in_hand/, 'the guides carry those');
    }
});

test('T166: pm is told how a new announcement retires earlier ones by its head', () => {
    const board = { board: { store: 'sqlite' } };
    for (const pm of [overlay('pm', 'orchestrator', board), overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)]) {
        assert.match(pm, /`board-announce`[^\n]*\[접힘 <n>, …: <commit>\][^\n]*\[대체 <n>, …\][^\n]*hidden_announcements/);
    }
    assert.doesNotMatch(overlay('dev', 'worker', board), /\[접힘/);
});

test('T173: pm is told an answer the user recorded in the app is not recorded again', () => {
    const board = { board: { store: 'sqlite' } };
    for (const pm of [overlay('pm', 'orchestrator', board), overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)]) {
        assert.match(pm, /answered_by` `user`[^\n]*the user recorded it[^\n]*do not record it again/);
    }
});

const pmGuides = () => {
    const board = { board: { store: 'sqlite' } };
    return [overlay('pm', 'orchestrator', board), overlay('pm', 'orchestrator', { ...board, solo: true }), overlay('solo', null, board)];
};

test('pm is told what to do with each field that names stopped work', () => {
    for (const pm of pmGuides()) {
        assert.match(pm, /`assignee_gone`[^\n]*board-assign/);
        assert.match(pm, /`reviewer_gone`[^\n]*another reviewer[^\n]*board-assign/);
        assert.match(pm, /`stale_doing`[^\n]*`open_decisions`/);
        assert.match(pm, /`stale_counts`[^\n]*`old_open_decisions`[^\n]*`old_open_findings`[^\n]*`backlog_findings`/);
    }
    assert.doesNotMatch(overlay('dev', 'worker', { board: { store: 'sqlite' } }), /reviewer_gone/);
});

test('pm asks once, at the team\'s start, whether it pushes approved branches and opens their PRs, and announces the answer', () => {
    for (const pm of pmGuides()) {
        assert.match(pm, /push approved branches and open their pull requests[^\n]*once[^\n]*`board-ask`[^\n]*`board-announce`[^\n]*never ask again/);
        assert.match(pm, /reason to hold a branch back[^\n]*`board-note`/, 'a push it holds back says why on the board');
        assert.match(pm, /A merge, a change to main and a production deploy are asked each time/);
    }
});

test('pm is given examples of what it decides itself: how to verify and measure, not who works or how the code is built', () => {
    for (const pm of pmGuides()) {
        assert.match(pm, /Decide every other one yourself[^\n]*how to test, whether to test once more, what to measure first, which criterion to judge by/);
    }
});
