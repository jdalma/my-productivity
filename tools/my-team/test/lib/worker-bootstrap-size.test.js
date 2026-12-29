/**
 * Size bound on the rendered AGENTS.md overlay (E7): every worker reads it at boot and again after every context
 * compaction, so each byte here is paid per worker per compaction. Rendered with an empty extra_prompt, so the
 * bound is on what my-team itself adds.
 */

import test from 'node:test';
import assert from 'node:assert/strict';

import { generateWorkerOverlay } from '../../src/lib/worker-bootstrap.js';

const roster = [
    { name: 'pm', agentType: 'claude', role: 'PM hub', teamRole: 'orchestrator' },
    { name: 'dev', agentType: 'claude', role: 'backend dev', teamRole: 'worker' },
    { name: 'qa', agentType: 'claude', role: 'tests', teamRole: 'worker' },
];
const board = { store: 'sqlite' };
const render = (workerName, workerRole, extra = {}) => Buffer.byteLength(generateWorkerOverlay({
    teamName: 'demo', workerName, agentType: 'claude', workerRole, bootstrapInstructions: '',
    instructionStateRoot: '/Users/someone/.my-team/sessions/demo', teamRoster: workerRole ? roster : [], ...extra,
}));

// [rendered bytes bound, render]. Measured 2026-11-21 before E7: 14.8K, 29.5K, 16.9K, 26.3K, 20.2K, 35.0K, 30.3K, 26.3K.
// orchestrator+board stays near 30K: the board's worker, reviewer and pm rules are each pinned by a test of their own.
// T221/T222 added the goal declaration to board-add (orchestrator+board 30,070, solo dev 22,019), so both bounds rose by 500.
// T229 cut four sentences that repeated another (peer+board 24,973 -> 24,299) and raised peer+board by 400, so the next
// rule fits with 1,000 bytes to spare: what is left there says one thing once.
// T43 wrote each command as its name and input fields, without team_name and escaped JSON, and the decision fields once
// (pm+board 29,607 -> 27,645, dev+board 19,610 -> 18,581): each bound is now the next 500 above its size with 150 to spare.
// T55 moved what a tool now says or refuses out of the text, the reviewer's procedure into the my-team skill, and said
// repeated rules once (pm+board 27,872 -> 25,391, dev+board 18,780 -> 17,250): each bound went down by what its render lost.
// T63 named the copy's session_name rule and the skill file path for a CLI without skills (pm+board 25,591, solo dev
// 19,054): both bounds rose to keep about 150 to spare.
// T71 made an assigned task the signal to start, without waiting for the user (dev+board 17,508): worker+board and
// solo reviewer rose to keep about 150 to spare.
// The rule on which decisions pm asks the user and how it marks the ones it decided itself is one line of the pm part
// (peer+board 21,142, orchestrator+board 26,091, solo dev 19,628): those three bounds rose to keep about 150 to spare.
// Where a ticket, a report and a review report go (doc-path) is one line every board overlay carries (peer+board 21,289,
// worker+board and solo reviewer 17,723, orchestrator+board 26,238, solo dev 19,808): the five bounds rose to keep about 150 to spare.
// A task that waits for the user to run or check something goes to waiting, and a question with choices is checked
// against the board before it is written in the pane: two lines every board overlay carries (peer+board 21,834,
// worker+board and solo reviewer 18,268, orchestrator+board 26,783, solo dev 20,198): the five bounds rose to keep about 150 to spare.
// The options of a wait on the user became JSON that board-wait takes, inside the bounds (solo dev 20,348). Then a
// document task's citations reopened before it lands (one sentence of the worker part) and three pm rules (a repeated
// failure, a goal's must findings, a fix of approved work) came in (peer+board 22,452, worker+board and solo reviewer
// 18,531, orchestrator+board 27,401, solo dev 20,816): the five bounds rose to keep about 150 to spare.
// The format of a report, a ticket and a decision (doc-format) and the six sentence rules of what goes on the board are
// two lines every board overlay carries, so a team needs no copy of them in its config (peer+board 23,142, worker+board
// and solo reviewer 19,221, orchestrator+board 28,091, solo dev 21,506): the five bounds rose to keep about 150 to spare.
// pm's own questions go on the board before its pane, a landed report's open questions go on it when the land is read, and
// the board comes before the user's general instructions: three lines of the pm part (peer+board 23,785,
// orchestrator+board 28,734, solo dev 22,149): those three bounds rose to keep about 150 to spare.
// That last line left the pm part for the head of Team Board, so every board overlay carries it, with a skill's defaults
// after the user's instructions (peer+board 23,938, worker+board and solo reviewer 19,475, orchestrator+board 28,887,
// solo dev 22,302): the five bounds rose to keep about 150 to spare.
// pm is told how a new announcement retires earlier ones by its head: one sentence of the pm part (peer+board 24,217,
// orchestrator+board 29,166, solo dev 22,581): those three bounds rose to keep about 150 to spare.
// The reviewer's and pm's rules moved to `my-team api guide`, read right before that work; the board part keeps a line
// that says when (peer+board 17,073, worker+board and solo reviewer 17,597, orchestrator+board 22,142, solo dev 17,315):
// the five bounds went down to keep about 150 to spare.
// A user's instruction typed in a worker's pane goes on the board with board-note: one line every board overlay
// carries (peer+board 17,308, worker+board and solo reviewer 17,832, orchestrator+board 22,377, solo dev 17,550):
// the five bounds rose to keep about 150 to spare.
// Which tests a check runs is one line of the worker part of every board overlay but a solo team's (peer+board 17,896,
// worker+board 18,422, orchestrator+board 22,969): those three bounds rose to keep about 150 to spare.
const COMBOS = {
    peer: [12_029, () => render('solo', null)],
    'peer+board': [18_046, () => render('solo', null, { board })],
    worker: [13_029, () => render('dev', 'worker')],
    'worker+board': [18_572, () => render('dev', 'worker', { board })],
    orchestrator: [17_529, () => render('pm', 'orchestrator')],
    'orchestrator+board': [23_119, () => render('pm', 'orchestrator', { board })],
    'solo dev': [17_884, () => render('pm', 'orchestrator', { board, solo: true })],
    'solo reviewer': [18_166, () => render('dev', 'worker', { board, solo: true })],
};

test('E7: the overlay of each role and board combination stays under its size bound', () => {
    for (const [name, [bound, size]] of Object.entries(COMBOS)) assert.ok(size() <= bound, `${name}: ${size()} bytes > ${bound}`);
});

test('E7: each overlay keeps only the sections its worker can act on', () => {
    const text = (workerName, workerRole, extra = {}) => generateWorkerOverlay({
        teamName: 'demo', workerName, agentType: 'claude', workerRole, bootstrapInstructions: '',
        instructionStateRoot: '/s/demo', teamRoster: roster, ...extra,
    });
    assert.doesNotMatch(text('dev', 'worker'), /to_team/, 'a role-team worker can neither send nor receive cross-team');
    assert.match(text('pm', 'orchestrator'), /to_team/);
    assert.doesNotMatch(text('pm', 'orchestrator', { board, solo: true }), /As a reviewer/, 'the solo dev is never a task\'s reviewer');
    assert.match(text('pm', 'orchestrator', { board }), /As a reviewer/);
    const boardDev = text('dev', 'worker', { board });
    assert.match(boardDev, /### Mailbox: questions and notices only[\s\S]*best-effort hint[\s\S]*archive-lookup/);
    assert.doesNotMatch(boardDev, /reply_to resolution order/);
    assert.match(text('dev', 'worker'), /reply_to resolution order/, 'a team without a board keeps the full protocol');
    assert.match(text('dev', 'worker'), /Before any risky command, ask the user in this pane/, 'the claude guidance keeps its risky-command rule');
    for (const t of [text('dev', 'worker'), boardDev]) assert.match(t, /Never type into another worker's pane/);
});
