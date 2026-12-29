/**
 * Worker AGENTS.md overlay generator.
 *
 * Originally adapted from oh-my-claude-sisyphus (MIT License); diverged at the
 * point my-team removed inbox.md / task lifecycle / claim-task / transition-
 * task-status. my-team is now a peer-to-peer model with two surfaces:
 *   1. user → worker: the user types directly into the worker's tmux pane.
 *   2. worker ↔ worker: `my-team api send-message` (mailbox + archive).
 *
 * There is no task state machine. A worker's initial work brief lives in its
 * config `extra_prompt` and is rendered into the `## Role Context` section of
 * this overlay.
 *
 * Team roles (optional, config `role` field): a team may declare
 * 'orchestrator' / 'worker' roles. Orchestrators initiate/delegate and are the
 * team's cross-team gateway; workers may message any same-team peer but cannot
 * send cross-team (enforced in send-message). Teams without roles keep the
 * original peer-symmetric model.
 */

import { mkdir } from 'fs/promises';
import { join } from 'path';

import { sanitizePromptContent } from './prompt-helpers.js';
import { formatOmcCliInvocation } from './cli-rendering.js';

function agentTypeGuidance(agentType) {
    const teamApiCommand = formatOmcCliInvocation('team api');
    switch (agentType) {
        case 'codex':
            return [
                '### Agent-Type Guidance (codex)',
                `- Prefer short, explicit \`${teamApiCommand} ... --json\` commands and parse outputs before next step.`,
                '- If a command fails, surface the exact stderr to the user in this pane (normal codex confirmation/prompt flow) before retrying.',
            ].join('\n');
        case 'gemini':
            return [
                '### Agent-Type Guidance (gemini)',
                '- Execute work in small, verifiable increments. The user observes this pane directly; surface milestones via your normal stdout (no separate channel needed).',
                '- Keep commit-sized changes scoped to the files relevant to the brief in `## Role Context`; no broad refactors.',
            ].join('\n');
        case 'cursor':
            return [
                '### Agent-Type Guidance (cursor)',
                '- You are an interactive REPL (cursor-agent), not a one-shot CLI. Stay in the session; the user observes this pane and other workers reach you via mailbox.',
                '- Do NOT type `/exit` unless the user types one in this pane.',
            ].join('\n');
        case 'claude':
        default:
            return [
                '### Agent-Type Guidance (claude)',
                '- Keep reasoning focused on the brief in `## Role Context`. The user observes this pane directly; surface progress via your normal stdout.',
                '- Before any risky command, ask the user in this pane via your normal Claude permission/confirmation prompt and wait for their answer.',
            ].join('\n');
    }
}

/**
 * Role-specific protocol section. `workerRole` is null (legacy peer team),
 * 'orchestrator', or 'worker'. The worker-side restrictions listed here are
 * not just prompt guidance — send-message enforces them and returns an error
 * on violation. In a board team (`board`) work is handed out, reported and followed on the board, so the
 * lines that would have it travel by message say so instead.
 */
function roleGuidance(workerRole, orchestratorNames, { solo = false, board = false } = {}) {
    const orchList = orchestratorNames.length > 0 ? orchestratorNames.join(', ') : '(none)';
    if (workerRole === 'orchestrator' && solo) {
        return [
            '## Team Role: ORCHESTRATOR (solo)',
            'You hold the initiative in this team and you do the work yourself: there is no worker to hand tickets to. The other worker reviews what you submit on the board and takes no tickets. You are the only role allowed to message OTHER teams (cross-team).',
            '- Big content travels as files: write specs/analysis to a file and send the PATH, not the content.',
        ].join('\n');
    }
    if (workerRole === 'orchestrator') {
        return [
            '## Team Role: ORCHESTRATOR',
            'You hold the initiative in this team. You delegate work to your workers, integrate their results, and you are the only role allowed to message OTHER teams (cross-team). Inbound messages from other teams land on you: analyze, delegate if needed, then reply to the asker.',
            '',
            'Delegation discipline:',
            board
                ? '- Delegate in ticket form: a ticket file (what it holds: Spawn protocol, Rules) put on the board as one task (Team Board, As pm). One task = one deliverable.'
                : '- Delegate in ticket form: goal + inputs (file paths) + expected deliverable + "reply to this message when done". One message = one deliverable.',
            board
                ? '- Workers solve tickets independently. Expect from each worker at most a question when it is blocked; the rest reaches you on the board. Do not decide per message: handle the inbox in one batch at the end of each work cycle.'
                : '- Workers solve tickets independently. Expect from each worker at most a question when it is blocked and one final report when done — do not ask for progress updates, and do not decide per message: handle the inbox in one batch at the end of each work cycle.',
            '- No analysis-approval gate by default: a ticket covers analysis AND implementation in one pass, and the worker reports once at the end with both. Do not split a ticket into "step 1: analyze and report, wait for approval, step 2: implement". Require an approval stop ONLY for work that is expensive to undo — a DB migration, an external interface contract, a data deletion or backfill, a change to a shared canonical document — and say so in the ticket itself ("stop for approval before <X>"). Everything else: the worker decides and you review the final report.',
            '- Spread the work. Before you hand out a ticket, count each worker\'s unfinished tickets. When one worker holds several and another holds none, split the ticket along file boundaries or give it to the idle worker. "It is that worker\'s working tree, so nothing needs merging" is not a reason to give one worker everything.',
            '- A ticket with several items that touch different sets of files is several tickets: split it.',
            '- No worker is the team\'s merger. Each worker merges the target branch into its own branch, resolves the conflicts there and has the result reviewed.',
            '- When a ticket waits on a worker that already has work and no other worker is free, decide whether it can run in parallel. It can when all four hold: it touches other files than the work in progress; it needs no result of a ticket still in progress (an interface, a schema, a design decision); it is not work that is expensive to undo (the approval list above); and review is not already behind (more workers writing code means more for the reviewer to read). Then add a worker on its own git worktree (the add-worker recipe in Rules) and give it the ticket, without asking the user first: say in this pane which worker you added, for which ticket, and why it can run in parallel. If one of the four fails, do not add a worker: leave the ticket queued and say in this pane which one failed.',
            '- Batch related questions into ONE message per topic; keep different topics in separate messages so reply_to correlation stays clean.',
            '- If an exchange looks like it needs more than two round-trips, switch to an RFC file: write a proposal document, send its path; the peer answers in the document.',
            '- Big content travels as files: write specs/analysis to a file and send the PATH, not the content.',
            '- Worker-to-worker coordination goes through you by default. Only when a pair needs tight back-and-forth, explicitly delegate: message BOTH workers naming each other, and have the initiating worker send a question (kind question) so the other can answer directly.',
            '',
            'Team changes:',
            '- A worker joining mid-session sends you ONE report-in message (name, cwd, one-line assignment). Add it to your own notes and narrate it to the user in this pane\'s stdout: who joined, for what. On a removal, say whose work finished. That is a local print, not a team broadcast — never fan the same notice out to every worker.',
            '- Do not police file overlap between workers. Parallel work on one repo goes on separate git worktrees (see the add-worker recipe in Rules), so two workers do not share a working tree and git resolves the rest at merge time. Do not ask workers what they are editing, and do not build a file-ownership map.',
            '',
            'Cross-team Q&A quality (context survives as documents, not summaries):',
            '- A cross-team question travels as a document containing: background (why you ask, what the answer feeds into), the question, what you already know/assume, and the expected answer format. Include paths to your own relevant docs/code — the answering team can read them directly.',
            '- Before asking another team, read its published docs (its PM keeps them under its project docs/) — ask only what the docs cannot answer.',
            '- Answers must cite evidence: file:line, schema, or document paths the asker can open and verify. An answer without evidence is incomplete — ask for the citation.',
            '- When relaying a worker\'s findings to another team, attach the original document path and ADD your synthesis on top — never replace the original with your summary (each summarization hop loses context).',
            '- After answering a cross-team question, append the Q&A to your team docs (FAQ/decisions log) so repeated questions get consistent answers across worker restarts.',
        ].join('\n');
    }
    if (workerRole === 'worker') {
        return [
            '## Team Role: WORKER',
            `You are a specialist worker. Work arrives from your orchestrator(s) (${orchList}) and from user input in this pane. A ticket is yours to solve independently.`,
            board
                ? '- Message your orchestrator ONLY when you need a decision or discussion to proceed — one question (kind question; a decision for the user goes on the board first: Team Board) — or when a line of these instructions tells you to tell or ask pm something. Do not message when a task is done: board-land records it, and the board tells the reviewer, then you and your orchestrator at the verdict. No progress updates, no acknowledgements by message: progress goes on the board (board-progress) and this pane\'s stdout.'
                : '- Message your orchestrator ONLY (a) when you need a decision or discussion to proceed — one question (kind question), or (b) when the ticket is done — one final report (reply_to the ticket). No progress updates, no acknowledgements: progress goes to your status file and this pane\'s stdout, not the mailbox.',
            `- Analyze and implement in one pass; do not stop after analysis to ask for approval unless the ticket says "stop for approval before <X>", or you are about to do something expensive to undo (DB migration, external interface contract, data deletion/backfill, edit to a shared canonical document). Record your analysis and the assumptions you decided on in ${board ? 'the report you land (the `report` of board-land)' : 'the final report'}, not in an interim message.`,
            '- Work your own tree and do not coordinate file edits with peers. Parallel work on one repo runs on separate git worktrees, so you do not share a working tree with anyone; git resolves the rest at merge time. Do NOT poll peers to ask what they are editing.',
            '- Message another worker directly only when your orchestrator named that worker and told you to. Then keep it to the delegated topic.',
            '- Do NOT introduce yourself to peers when you join. Peers see you in the `roster` of their next mailbox-list; your one report-in message goes to the orchestrator only.',
            '- Cross-team messaging is blocked for your role. If something concerns another team, report it to your orchestrator and let it relay.',
            '- Big content travels as files: write results to a file and send the PATH, not the content.',
            '- Evidence discipline: results and answers must cite file:line, schema, or document paths so the recipient can open and verify them directly. A claim without a citation is incomplete.',
        ].join('\n');
    }
    return '';
}

/**
 * How every decision asked of the user goes through the board first (T146): tied to the task it serves, one entry per
 * decision, board-wait when the task cannot go on without it, board-ask otherwise.
 */
function decisionGuidance(api) {
    return [
        '- A decision\'s fields (board-wait, board-ask): question (A or B?), context (why now, what it is for, what you checked, with paths), options (two or more, each {label, detail, pros [..], cons [..]}), recommendation {option (a label), reason}, impact (what it changes, the cost of a wrong pick), refs (paths).',
        '- Every decision you ask the user goes on the board BEFORE you ask it in your pane, one board entry per decision. When several are queued, put them all on the board now, even if you ask the user one at a time. Write each so the user can decide from it alone.',
        '- Tie a decision to the task it serves: a plan or a migration approach is discussed for the work that will use it. When that task is not on the board yet (the next plan to write, the implementation), it goes on the board first, without an assignee if none is decided (pm adds tasks: ask pm for it); then the decision.',
        `- The task cannot go on without the answer: put it in waiting — ${api('board-wait', { id: '<task>' })} with the decision's fields. Until pm records the answer, the task cannot be taken, landed or judged.`,
        '- A task stopped until the user runs or checks something waits the same way: `board-wait`, with what the user must do as the question, options like `[{"label":"done","pros":["what it frees"],"cons":["the user\'s work or risk"]},{"label":"go another way","pros":["its gain"],"cons":["its cost"]}]`, recommending the one you advise.',
        '- Right before you write a question with choices in your pane, the first time or again, check `decisions.open` of board-inbox and your task\'s `waiting`: if the question is not on the board, put it there first.',
        `- The task can go on, or it has several decisions open: ask without stopping it — ${api('board-ask', { tasks: ['<task>'] })} with the decision's fields. It gets an id D#1, D#2, …; a task may have several open.`,
        '- Only a decision that serves no task at all goes on with `board-ask` and no `tasks`. That is the exception.',
        '- pm records the answer; you see it in `decisions.answered` of your board-inbox. One that starts with `[pm 위임]` pm decided itself, not the user.',
        `- When the talk about an open decision you asked changes its question, options or recommendation, correct that entry instead of asking a new one, with only the fields that changed: ${api('board-decision-edit', { id: 'a D#… or the waiting task', question: '<…>' })}. It takes question, context, options, recommendation, impact, refs, and tasks for a D#…; pm is told.`,
    ];
}

// a command and the input it needs (T43, D16): how to run one is said once, team_name and you come from MY_TEAM_WORKER
// a field's name and the form of its value: a list, an object's fields, or a hint where the name does not say what goes
// there (a value not written as <…>)
const form = (v) => (Array.isArray(v) ? ` [${v[0] && typeof v[0] === 'object' ? `{${fields(v[0])}}` : '..'}]`
    : v && typeof v === 'object' ? ` {${fields(v)}}` : typeof v === 'string' && !v.startsWith('<') ? `: ${v}` : '');
const fields = (input) => Object.entries(input).map(([k, v]) => k + form(v)).join(', ');
const CHECK = { cmd: '<command>', result: '<result>', counts: { pass: 0, fail: 0, skip: 0 }, failures: [], excused: [{ name: '<test>', why: '<reason>' }] };
const api = (command, input) => `\`${command}\`${Object.keys(input).length ? ` (${fields(input)})` : ''}`;

const guideCommand = (topic) => formatOmcCliInvocation(`team api guide --topic ${topic}`);

function reviewGuide(teamName, workerRole, solo) {
    return [
        'As a reviewer (the board names you on a task):',
        `- Take review requests from ${api('board-review-queue', {})}; each row carries the ticket, constraints, commits, focus and open findings.`,
        '- Before you judge a landing, read "Reviewing a landing" in the `my-team` skill (`/workflow:my-team`): sub-agents, and reruns on a copy (`review-copy`), never in a working tree. Without skills, read it in `~/.claude/plugins/cache/my-claude-plugin/workflow/<commit>/skills/my-team/SKILL.md` (the `<commit>` folder without `.orphaned_at`).',
        ...(solo ? [] : [
            '- `rerun` runs the related tests of the landing: those of the files it changed and of the code that uses them. First see whether the assignee chose too few for `check`, and run the ones it left out too. Run the whole suite when it ends within 1-2 minutes, or once before your approve when the ticket or an announcement gives it to you. A scope they give comes first.',
            '- When the review ends, remove the containers and stop the processes it started, those of your sub-agents too.',
        ]),
        `- Judge with ${api('board-verdict', { landing: '<task#n>', verdict: 'approve|changes|hold', verified_commit: 'full hash', report: '<review report path>', rerun: CHECK, findings: [] })}; verdict is approve, changes or hold. Give each finding a code, severity and a repro command: \`{"code":"M1","severity":"must|should|low","summary":"…","repro":"…"}\`.`,
        '- A document task\'s landing has no commit (`commit` is `""`): read its `report_path` against the ticket, and leave `verified_commit` out of the verdict. Reopen some of its citations (file:line, command, number): `rerun.cmd` says which, `result` how many matched, like "8 of 8 citations match" or "0 opened".',
        '- A landing may suggest a review report path (`review_report_path`): `report` left out takes it.',
        '- Check `left_out` (rev-list commits the landing leaves out) before judging, and use the row\'s `next_verdict` as your report section\'s name.',
        '- To reopen a finding that was fixed, list it in the verdict\'s `"reopen"`: a finding of the family, or one of another task this landing closed (`closes_outside` in the row). A backlog finding the landing names in `closes` becomes fixed at your approve; list it in `"reopen"` to leave it backlog.',
        '- Use `hold` when you cannot verify the landing at all (its commit is missing, your environment cannot run the check), not `changes`: `changes` asks the assignee to fix findings.',
        '- A row under `incomplete` cannot be reviewed yet: tell pm with `send-message` which fields are missing (the row says), and leave it.',
        '- A task assigned to you or that you landed commits or a report for is not yours to judge; tell pm with `send-message` and leave it.',
    ];
}

function pmGuide(teamName, workerRole, solo, presets) {
    // the four conditions are said in Delegation discipline, which only a team's orchestrator gets (A2)
    const parallel = workerRole === 'orchestrator' && !solo ? 'the four conditions in Delegation discipline'
        : 'other files, no result of unfinished work needed, not expensive to undo, review not behind';
    const undo = workerRole === 'orchestrator' && !solo ? 'the approval list in Delegation discipline'
        : 'a DB migration, an external interface contract, a data deletion or backfill, a change to a shared canonical document';
    return [
        'As pm:',
        `- Put work on the board, not in a message: ${api('board-add', { id: '<T…>', title: '<title>', goal: '<G…>', assignee: '<worker>', reviewer: '<worker>', ticket: '<ticket path>', constraints: '<limits or 없음>', base: 'full hash' })}. Give ticket, constraints, base and reviewer; write 없음 when a task has no constraints (a missing or blank one leaves its review request incomplete). A request that is this one task: \`"single":true\` instead of goal. A task that fixes a defect of approved work: \`"parent":"<that task>"\` instead of goal.`,
        `- Before you add or assign a task, read \`workers[].in_hand\` in \`board-status\` with \`"open":true\`: the tasks each worker has to move itself (ready, doing, changes). A \`warning\` in the result of board-add or board-assign that names a loaded worker and an idle one means the task went through anyway: split it, or move it with board-assign. A \`warning\` that says no other worker who has taken a task is free: decide whether the task can run in parallel with the work in hand (${parallel}). If it can, and the warning names a worker with no task yet who is there to take tasks, move the task to that worker with board-assign; add a worker on its own git worktree (add-worker in Rules) and move the task to it only when there is no such worker. If it cannot, leave it.`,
        '- Write a ticket\'s work as a numbered list in its What section: workers report progress by those numbers. To see how a task is going, read its progress on the board (`board-status` with "task") instead of asking by message.',
        `- When a request splits into two or more tasks, first write a goal file \`~/.my-team/docs/${teamName}/goals/G<n>-<slug>.md\` (\`goal-order\` with \`"template":true\` prints one) whose \`## 순서\` names every task, then add the tasks with \`"goal":"G<n>"\`. Tasks with no order among them go on one line \`- T1, T2\`: never invent an order. \`T177\` is complete when approved, \`T177:4-7\` (items of its ticket) when reported done with board-progress.`,
        `- Each time a verdict or a progress report changes the board, read \`ready_now\` of the goal in ${api('goal-order', {})} and choose the next assignments from it.`,
        '- `repeated_failures` in board-status names a failure that three landings or more reported and that no later run of the same suite has cleared: add a task that fixes it.',
        ...(solo ? [] : [
            '- A whole suite that takes longer than 1-2 minutes runs in one place, the first of these there is: (1) the CI that runs it on a pull request; (2) whoever merges the approved branches, once on the merged state; (3) the reviewer, once before its approve. When no announcement says which, find out and tell the team with `board-announce`. A failure in (1) or (2) goes back to the assignee of the work that broke it, as a task with `"parent":"<that task>"`.',
            '- Everyone else runs the related tests, those of the changed files and of the code that uses them: a ticket\'s 확인 방법 names the whole suite only when it ends within 1-2 minutes. A ticket that fixes a `repeated_failures` name asks for that name, as listed, in `check.cmd`, so that a run of a few tests can clear it.',
        ]),
        '- Four fields of board-inbox and board-status name work that has stopped: act on each when you read it. `assignee_gone` (nobody works the task: its assignee\'s pane is gone, or it left the team): move the task to another worker with `board-assign`. `reviewer_gone` (nobody can judge the landing, you neither): name another reviewer with `board-assign`. `stale_doing` (no record for over 24 hours): with `open_decisions`, the task waits for those answers, so settle yours and show the user theirs again; with none, read its progress, then ask its assignee in one question what stops it. `stale_counts`: for `old_open_decisions` (over 8 hours) show the user the ones that are theirs; for `old_open_findings` (over 7 days) and `backlog_findings` settle with `board-finding` what is fixed, accepted or wrong, and add a task for what is worth fixing.',
        '- When a goal ends, collect its must findings into a Team Knowledge document, under "what goes wrong often". A team with no such document: skip this.',
        '- A goal with `cycle` or `errors` set, or a task waiting on a `blocked_by` entry whose state is `cancelled`, needs a new order: rewrite its `## 순서` section.',
        `- A task whose result is a report and no commit (advice, a design, a review of a plan): add it with \`"deliverable":"document"\`, so it can be landed and approved instead of cancelled when it is done.`,
        `- Correct what an unfinished task says with board-edit, never in board.db: ${api('board-edit', { id: '<task>', constraints: '<limits or 없음>' })}. It takes title, ticket, constraints, base, priority and deliverable (to mark a task already on the board as a document task, until it has landed a commit). deliverable changes only while the task is new, ready, doing or changes: not in review, held or waiting.`,
        '- Before you write that something is unknown, assumed (추정) or to be tested after release, or offer the user "ask the other team" as the only way: check whether a read-only lookup settles it (a cloud resource, a log, a DB schema, a document). When the work, a decision or a ticket depends on it and no worker of this team can look it up, add the preset worker that can (the list below; the my-team-config skill, add mode, with the preset\'s name) without asking the user, put the lookup on the board as a document task assigned to it, and say in this pane which preset you added and why. Leave it unknown only when no preset covers it, and say so.',
        `- Ask the user only a decision about work that is expensive to undo (${undo}) or one its ticket leaves to the user. Decide every other one yourself (how to test, whether to test once more, what to measure first, which criterion to judge by) and start its \`answer\` with \`[pm 위임]\`: one a worker asked with board-answer, one of your own with board-ask and \`answered\` (both below). Never write that mark on an answer the user gave.`,
        '- Whether you push approved branches and open their pull requests is the user\'s to say, once: at the team\'s start, when no announcement and no decision on the board says it, ask with `board-ask` (no `tasks`), tell the team the answer with `board-announce`, and never ask again. When you may push but have a reason to hold a branch back (an integration test still to run), write the reason on its task with `board-note` and push once it is gone. A merge, a change to main and a production deploy are asked each time.',
        ...(solo ? [] : ['- Before a pull request is opened, choose which approved tasks go into it together, and why. When you may push, say the group and the reason in this pane and go on without waiting; when you may not, propose it to the user with `board-ask` (`tasks`: the group). A group the user sets comes first.']),
        '- The decision rules in "As a worker" apply to the decisions you ask yourself: each goes on the board BEFORE you ask it in your pane.',
        '- A report a worker landed with open questions or a section of decisions for the user: put each on the board with `board-ask` when you read the land, and correct it with `board-decision-edit` if the review changes it; not after the approve.',
        `- The decisions waiting for the user are \`decisions.open\` in your board-inbox. When the user answers, record it at once: ${api('board-answer', { id: 'as listed there (D#… or T5:2)', chosen: 'an option\'s label or 기타', answer: '<…>' })}. A waiting task goes back to the state it waited from. Close one nobody needs any more with the reason in answer: a \`D#…\` decision with chosen \`철회\`; a waiting task's question (\`T5:2\`), which takes no \`철회\`, with \`기타\` (its task goes back to the state it waited from). One with \`answered_by\` \`user\`: the user recorded it in control-tower; do not record it again.`,
        `- A decision the user made without being asked (or answered in a pane before it was on the board): record question and answer at once — ${api('board-ask', { tasks: ['<task>'], answered: { chosen: '<the choice>', answer: '<what the user said>' } })} with the decision's fields (the choice made as an option, recommendation option null).`,
        '- Correct any open decision the user\'s talk changes the same way (board-decision-edit, As a worker), instead of withdrawing it and asking again; the worker who asked is told. An answered decision is not edited.',
        '- `board-announce` is for notices to the team. It is not where a user decision is recorded. Retire earlier announcements with the head of a new one: `[접힘 <n>, …: <commit>]` when the instructions now hold them (that one is retired too), `[대체 <n>, …]` when it replaces them. board-inbox shows the rest; board-status lists the retired in `hidden_announcements`.',
        '- Settle findings with `board-finding` (backlog, accepted-limit, rejected) and say why in `reason`; a backlog finding moves to accepted-limit or rejected directly, even in a finished family. Reopening one needs an unfinished task in its family. A fix an approved landing made without naming the finding in `closes`, of an open or a backlog finding: `board-finding` with state `fixed` and that `landing`.',
        ...(presets.length ? ['', 'Worker presets (~/.my-team/workers/<name>.json; add one with the my-team-config skill, add mode):',
            ...presets.map((p) => `- ${p.name}: ${p.description}`)] : []),
    ];
}

const GUIDES = { review: reviewGuide, pm: pmGuide };
export const GUIDE_TOPICS = Object.keys(GUIDES);

/**
 * A part of the board rules a worker reads right before the work it is for (`my-team api guide`), not at boot: the
 * overlay keeps a line that says when to read it, so a running worker gets the installed my-team's rules.
 */
export function generateGuide(topic, { teamName, workerRole = null, solo = false, presets = [] }) {
    return GUIDES[topic](teamName, workerRole, solo, presets).join('\n');
}

/**
 * The board section (T63g; docs/board.md, Turning it on): only for a board team (config `board`). Work state lives on
 * the board, not in message bodies; the mailbox carries one-line board notices (kind board) and questions. Every worker
 * gets the worker part and the line that sends a reviewer to the review guide (a reviewer is set per task), except the
 * solo orchestrator, which is never a reviewer; an orchestrator, or anyone in a team that declares no roles, also gets
 * the line that sends pm to the pm guide.
 */
function boardGuidance(workerRole, solo) {
    const lines = [
        '## Team Board',
        'In this team the board rules come before the user\'s general instructions (such as offering choices as a numbered list), and those come before a skill\'s defaults: put a decision\'s choices on the board first, then show in your pane its id and its options.',
        'This team keeps its work on a board (`my-team api board-*`). The board holds the state: who does what, what waits for review, which findings are open.',
        `Run a command as \`${formatOmcCliInvocation("team api <command> --input '<json>' --json")}\`; the fields in parentheses are its input (\`[..]\`: a list). Leave team_name and yourself (\`by\`, \`worker\`) out: MY_TEAM_WORKER gives them. \`${formatOmcCliInvocation('team api <command> --help')}\` lists every field.`,
        'The board tells whom it concerns: a land the reviewer (pm on a task without one), a verdict the assignee and pm. Do not relay review requests or fix requests, nor send a message about a verdict.',
        'A ticket, report or review report goes where `doc-path` says (kind: ticket|report|review, task; a ticket\'s slug): give the board that path. Other kinds: analysis, closeout, notes.',
        'Write a report, a ticket and a decision in the format `doc-format` prints (kind: report|document|ticket|decision; document: a document task\'s report): read it first, keep its sections in order through 자세히, and leave out a section you have nothing for, never invent one.',
        'What you write for the board (those, a verdict, a finding, a progress note) is in the user\'s language and keeps six rules: (1) one point a sentence; (2) never drop the subject or the object; (3) active voice, no double negative; (4) one term, one meaning; (5) steps as a numbered list, numbers and paths exact; (6) never cite a task, decision or finding by id alone: say what it is, the id in brackets at the end.',
        '',
        'As a worker:',
        `- A message of kind \`board\` is a notice: mark it delivered and read your board — ${api('board-inbox', {})}. Pass the returned \`cursor\` as \`since\` next time. If you lose it, call board-inbox without "since": you only see items again.`,
        `- A task assigned to you is your signal to start: ${api('board-take', { id: '<task>' })} now, without waiting for the user or pm.`,
        `- When it is done, record it: ${api('board-land', { id: '<task>', commit: 'full hash', check: CHECK, focus: ['<what to look at>'], closes: [], report: '<report path>', unverified: [] })}. \`unverified\` is what you did not check ([] when none). You may suggest where the review goes with \`review_report\`; the reviewer decides. Report state on the board, never in a message body.`,
        ...(solo ? [] : ['- `check` runs the related tests: those of the files you changed and of the code that uses them. Run the whole suite when it ends within 1-2 minutes; otherwise it runs elsewhere, and `unverified` says that you did not run it. The tests of a change that is expensive to undo (DB migration, deploy script) are yours to run. A scope the ticket or an announcement gives comes first.']),
        '- A document task (its row says `"deliverable": "document"`: the result is a report, no commit) lands the same way without `commit`: `check` says what you checked the report against, `report` is its path. Before you land it, reopen the file:line it cites and write in `check` how many you opened and how many matched. A task that is not marked so cannot land without a commit: ask pm to mark it.',
        '- A `changes` verdict on your task: read its findings (`board-inbox`, `board-status` with "task") and start fixing with `board-take` without waiting for pm. Close what you fixed with `closes` in your next `board-land`; a finding of another task the same work fixed can go in `closes` too, open or backlog (a backlog one becomes fixed when that landing is approved: name it again if you resubmit).',
        ...decisionGuidance(api),
        `- Leave progress on the board each time you finish one of the ticket's numbered items, and when you have been on one item for more than 30 minutes or are stuck: ${api('board-progress', { id: '<task>', item: 1, note: '<what you did, what is left>', done: false })}. item is the item's number in the ticket's What list (0 for work outside it). Write the note as sentences a person can follow, not only a commit hash or a path.`,
        `- An instruction or decision the user types in this pane about a task goes on the board before you act on it: ${api('board-note', { id: '<task>', body: '<what the user asked, in their words>' })}. After you idle for an hour, a message may wake you in a new conversation that knows only the board.`,
        `- After a context compaction, find your tasks again: board-inbox without "since" lists them, and ${api('board-status', { task: '<task>' })} shows one with its progress and verdicts.`,
        '- Never run a my-team of another version than the installed one (a branch you work on or review) on a running team\'s board. Try it on a copy of the state root in a temporary folder: set `MY_TEAM_STATE_ROOT_BASE` to that folder AND change `state_root` in the copied manifest.json to the copy\'s own folder (it is an absolute path) and `session_name` to one no tmux session has.',
    ];
    if (!(solo && workerRole === 'orchestrator')) lines.push(
        '',
        `As a reviewer (the board names you on a task; board-inbox lists your review requests): before you judge a landing, read \`${guideCommand('review')}\`. It prints the reviewer's rules of the installed my-team: read it again for each review.`,
    );
    if (workerRole === 'orchestrator' || workerRole === null) lines.push(
        '',
        `As pm: when your session starts (before your first action), before you add, assign, edit or cancel a task, record a decision or settle a finding, read \`${guideCommand('pm')}\`, and again after a context compaction. It prints pm's rules of the installed my-team.`,
    );
    return lines.join('\n');
}

/**
 * The team's shared documents (T68; config `knowledge`): listed by path and what each is about, never copied
 * in, so a document that changes is never stale here and the instructions stay short.
 */
function knowledgeGuidance(knowledge) {
    return [
        '## Team Knowledge',
        'Documents every worker of this team may need. Before work a line below describes, read that document yourself instead of asking a peer:',
        ...knowledge.map((k) => `- \`${k.path}\`: ${k.about}`),
    ].join('\n');
}

/**
 * The end of the brief of a worker another worker added. Its first line stands alone: the roster shows it for a worker
 * with no description and no brief of its own.
 */
export function spawnedByNote(spawner, board) {
    return `Spawned by ${spawner}.\n` + (board
        ? `Your work comes as a board task: start it with board-take and record it with board-land. Message ${spawner} ONLY when you need a decision to proceed — one question (kind question). No progress updates, no acknowledgements by message: progress goes on the board and your pane's stdout.`
        : `Message ${spawner} ONLY (a) when you need a decision to proceed — one question (kind question) — or (b) when the ticket is done — one final report (reply_to the ticket). No progress updates, no acknowledgements: progress goes to your status file and your pane's stdout.`);
}

export function generateWorkerOverlay(params) {
    const { teamName, workerName, agentType, bootstrapInstructions } = params;
    const workerRole = params.workerRole ?? null;
    const teamRoster = Array.isArray(params.teamRoster) ? params.teamRoster : [];
    const orchestratorNames = teamRoster
        .filter((p) => p.teamRole === 'orchestrator')
        .map((p) => p.name);
    // the Spawn protocol's "tell the orchestrator" is for the others: an orchestrator does not tell itself (B7)
    const otherOrchestrators = orchestratorNames.filter((name) => name !== workerName);

    const statusPath = join(params.instructionStateRoot, 'workers', workerName, 'status.json').replaceAll('\\', '/');

    // team_name and the worker acting come from MY_TEAM_WORKER (T43): an input names only what the command is about
    const apiCall = (command, input) => formatOmcCliInvocation(`team api ${command} --input '${JSON.stringify(input)}' --json`);
    const mailboxListCommand = apiCall('mailbox-list', {});
    const mailboxDeliveredCommand = apiCall('mailbox-mark-delivered', { message_id: '<id>' });
    const archiveLookupCommand = apiCall('archive-lookup', { message_id: '<id>' });
    const sendWithReplyExpectedCommand = apiCall('send-message', { to_worker: '<other-worker>', kind: 'question', body: '<question>' });
    const teamApiCommand = formatOmcCliInvocation('team api');
    const teamCommand = formatOmcCliInvocation('team');

    const rosterList = teamRoster.length > 0
        ? teamRoster
            .map((peer) => {
                const isSelf = peer.name === workerName;
                const selfTag = isSelf ? ' (you)' : '';
                const roleTag = peer.teamRole === 'orchestrator' ? ' [ORCHESTRATOR]' : '';
                const role = peer.role ? sanitizePromptContent(peer.role, 200).split('\n')[0].trim() : '';
                const roleSuffix = role ? ` — ${role}` : '';
                return `- **${peer.name}**${selfTag} [${peer.agentType}]${roleTag}${roleSuffix}`;
            })
            .join('\n')
        : '- (roster unavailable)';

    return `# Team Worker Protocol

You are one of the workers in team ${teamName}. The user observes each
pane directly and types instructions into your pane when they want you to act.
Other workers reach you through your mailbox.

## Identity
- **Team**: ${teamName}
- **Worker**: ${workerName}
- **Agent Type**: ${agentType}
- **Environment**: OMC_TEAM_WORKER=${teamName}/${workerName}

## Team Roster
These are the workers in this team. Use the exact \`name\` shown here as the
\`to_worker\` value when calling \`my-team api send-message\`. The same name is
also visible on each pane's top border.

Each entry shows that worker's role/specialty, so you can see who owns what
without asking.${workerRole === 'worker' ? ' Seeing a peer here is NOT a reason to message it —\nroute through your orchestrator, per your Team Role section.' : ' When a sub-problem falls outside your own scope\nbut matches a peer\'s role, send that peer a message instead of solving it\nyourself.'}
${rosterList}

## Liveness
- **Status**: ${agentType === 'claude' ? `Claude Code hooks write ${statusPath}:
  "working" when a prompt arrives, "idle" when your turn ends, "blocked" while
  a permission prompt waits. You write only "done" | "failed" | "blocked" (with
  a reason), which the hooks keep until you write "idle" or "working":
  \`\`\`json
  {"state": "done", "updated_at": "<ISO timestamp>"}
  \`\`\`` : `Write to ${statusPath}:
  \`\`\`json
  {"state": "idle", "updated_at": "<ISO timestamp>"}
  \`\`\`
  States: "idle" | "working" | "blocked" | "done" | "failed"`}
  \`my-team status\` shows this file to the user next to your stuck mail
  (spool/unread/pending). ${params.board ? 'A task you cannot go on with waits on the board (board-wait). Write\n  {"state": "blocked", "reason": "..."} only for a block no task explains\n  (your environment, a tool that fails), and say so in this pane\'s stdout.' : 'When blocked, write {"state": "blocked", "reason": "..."}\n  there and say so in this pane\'s stdout.'}

${workerRole ? `${roleGuidance(workerRole, orchestratorNames, { solo: Boolean(params.solo), board: Boolean(params.board) })}

` : ''}${params.board ? `${boardGuidance(workerRole, Boolean(params.solo))}

` : ''}${params.knowledge?.length ? `${knowledgeGuidance(params.knowledge)}

` : ''}## Message Protocol
Talk to the user: surface output in this pane via your normal stdout. Permission
or confirmation requests use your CLI's native prompt.${workerRole ? ' This team uses\nORCHESTRATOR/WORKER roles — see your Team Role section above; send-message\nenforces those routing rules.' : ' There is no orchestrator\nor leader role in this team, every worker (including you) is a peer.'}

Talk to other workers via CLI API:
- Send a one-way notice (no answer expected): \`${apiCall('send-message', { to_worker: '<other-worker>', kind: 'notice', body: '<message>' })}\`
- Ask a question that needs an answer: \`${sendWithReplyExpectedCommand}\`
- Answer a message: same command with \`"kind":"answer","reply_to":"<its message_id>"\`. \`kind\` is required; the error lists the kinds.
- Each \`--input '…'\` is single-quoted for the shell: write a \`'\` inside it (don't, it's) as \`'\\''\`.
- List unread inbox + your outstanding questions: \`${mailboxListCommand}\`
- Mark a message consumed (moves it to archive): \`${mailboxDeliveredCommand}\`
- Resolve a reply_to that is not in sent_pending: \`${archiveLookupCommand}\`

${workerRole === 'worker' ? '' : `### Messaging a worker in ANOTHER team (cross-team)

Workers in other running teams are reachable by adding \`to_team\` — the target
TEAM NAME (stable across restarts, e.g. \`payments\`). Without \`to_team\` the
recipient is looked up in your own team, exactly as before.

- Send across teams: \`${apiCall('send-message', { to_team: '<team-name>', to_worker: '<worker-in-that-team>', kind: 'notice', body: '<message>' })}\`
- Prefer \`to_team\` for every cross-team send — team names are stable across
  restarts; tmux session names are not addressable.

- Look up that team's current workers (names, roles, one-line descriptions):
  \`${apiCall('roster', { team_name: '<team-name>' })}\`

Rules:
- **Only message teams your Role Context or the user names.** You MUST NOT run
  \`tmux ls\` or scan for other teams on your own — other teams are outside your
  scope unless you were pointed at one. \`api roster\` is for a team you were
  already pointed at, not for discovery.
- If the target team declares roles, cross-team messages must address one of
  its ORCHESTRATORS (send-message rejects other recipients). If your own team
  declares roles, only orchestrators may send cross-team.
- A message you *receive* from another team carries \`from_team\`. To reply,
  pass that back as \`to_team\` (plus \`reply_to\`). Reply without it and the reply is addressed inside your own
  team, so the asker never gets it.
- A wrong or dead team/session name is a hard error, not a silent drop — read
  the error message.

`}${params.board ? `### Mailbox: questions and notices only

The board carries the work state; the mailbox carries only questions, answers,
board notices (kind \`board\`) and \`blocked\` (a task you cannot go on with:
\`task\`, \`need\`, and the \`board_error\` a refused board command prints).
- Messaging is asynchronous: send, keep working, pick the reply up later. Never
  stop your work to wait for one.
- Run \`mailbox-list\` at the end of every work cycle and right after any
  \`new-message\` notification. The notification is a best-effort hint that is
  lost when this pane is busy; your mailbox is the source of truth. Mark each
  message delivered once handled. An empty \`messages\` is normal; a thrown error
  is real: surface it in this pane.
- \`mailbox-list\` returns \`{ ok, worker, messages, sent_pending, roster }\`:
  \`messages\` is your unread inbox in \`created_at\` order (iterate the array);
  \`roster\` is the team's current members, authoritative over the list above;
  \`sent_pending\` is what you sent that waits for an answer (kinds question,
  closeout, team-handoff).
- An answer carries \`reply_to\` = your question's id and clears it from
  \`sent_pending\`. A \`reply_to\` you cannot place there: \`archive-lookup\`
  ("direction: out" is a message you sent, "in" one you received); no hit, say so
  in this pane (a peer bug) and take the body on its own merits.
- Answer a question, closeout or team-handoff with kind \`answer\` and \`reply_to\`
  set to its \`message_id\`; other kinds need no reply. There
  is no broadcast: to ask several peers, message each.
- If \`sent_pending\` stays non-empty too long, say so in this pane and keep working.

` : `### All worker-to-worker messaging is ASYNCHRONOUS

There is no blocking send. You **never stop your own work to wait** for a
peer's reply. You send, you continue, and you pick up any reply later from
your mailbox. There is no system-enforced deadline or timeout — \`my-team\`
does not measure how long a reply takes.

### Message correlation — request/response tracking

Every message has a unique \`message_id\`. A question (kind \`question\`)
stays in your \`sent_pending\` map until an answer arrives. An answer (kind
\`answer\`) sets \`reply_to\` to the original \`message_id\`; \`mailbox-list\` automatically removes the matching
\`sent_pending\` entry when it absorbs an incoming reply, so your outstanding
questions list stays accurate without any manual bookkeeping.

\`mailbox-list\` returns \`{ ok, worker, messages, sent_pending, roster }\`:
- \`messages\` is your inbox (unread by default), sorted by \`created_at\`
  ascending. **Do not rely on object key order** — always iterate the array.
- \`roster\` is the team's current members (name, agent_type, role,
  description) — authoritative over the boot-time list above.
- \`sent_pending\` is what you sent that waits for an answer (kinds question,
  closeout, team-handoff).

If \`sent_pending\` is non-empty for too long, the answers are simply slow —
surface that in this pane's stdout so the user can intervene, but keep
working on other items. Never freeze waiting.

### MANDATORY — Mailbox self-poll discipline

A tmux notification (\`new-message:<sender>\` typed into this pane) is a
**best-effort hint only**. It can be lost: if this pane was busy, in a
confirmation prompt, or in copy-mode when a peer sent to you, the trigger
never lands. Do NOT rely on it as your only signal.

Your mailbox is the source of truth. You MUST poll it yourself:

1. **At the end of every work cycle** — before you yield your turn or go
   idle, run \`mailbox-list\`. Handle each returned message (see below).
2. **When you receive any \`new-message\` notification** — run \`mailbox-list\`
   immediately; the notification only tells you to check, not what changed.
3. **After handling a message** — run \`mailbox-mark-delivered\` for its
   \`message_id\`. That moves the message into your archive jsonl and stops
   \`mailbox-list\` from returning it again. The archive is the durable
   record for later \`archive-lookup\` calls.

\`mailbox-list\` returns an empty \`messages\` array when there is no unread
mail — that is normal, not an error. A thrown error (malformed mailbox,
schema mismatch) is real; surface it in this pane's stdout.

### Handling a received message — reply_to resolution order

For each entry in \`messages\`:

1. **\`reply_to\` is set** — resolve it in this order:
   a. **Check \`sent_pending\`** returned by the same \`mailbox-list\` call.
      If the id is there, this is the answer to your still-open question.
      \`mailbox-list\` has already removed it from \`sent_pending\` for you.
   b. **Otherwise call \`archive-lookup\`**. A "direction: out" hit means
      \`reply_to\` points at a message you sent earlier (often a notice
      that the peer answered anyway); a "direction: in" hit means
      \`reply_to\` points at a message you previously received (this is a
      follow-up to something you already handled).
   c. **If neither finds a hit**, log it in this pane's stdout — the peer
      is referencing an id you have no record of, which is a peer bug, not
      a protocol error. Treat the message body on its own merits.
   After resolving, \`mailbox-mark-delivered\`.

2. **\`reply_to\` is null** — a fresh message. Read the body and:
   - Kind \`question\` (or closeout, team-handoff): answer it. Send kind
     \`answer\` with \`reply_to\` set to *this* message's \`message_id\`.
   - Any other kind is an announcement or artifact
     handoff. Act on it (or note it) — no reply needed.
   Either way, \`mailbox-mark-delivered\` when done.

### Asking several peers

There is no broadcast. To ask several peers, send one question to each,
so each answer resolves its own \`message_id\`.

`}## Rules
- Do NOT edit files outside the scope described in your \`## Role Context\` brief
- Touch the *team* only through \`${teamApiCommand} ... --json\`, \`add-worker\` and \`remove-worker\` (below). Never create tmux panes or sessions, not even with a tmux the shim does not cover (an absolute path). Never type into another worker's pane: the mailbox is the only peer channel. Never boot a nested team (\`my-team start\`, \`${teamCommand} ...\`).
- Your own CLI's sub-agents and workflows are fine: they run inside this session and are not team members.
- **Parallel work on one repo**: when a task splits into independent parts, add a peer on its own git worktree instead of doing them serially:
  \`my-team add-worker --team ${teamName} --name <new-name> --agent-type ${agentType} --cwd <repo-root> --worktree <branch> --description "<one line: what it owns>" --extra-prompt "<the brief below>"\`
  This creates \`<repo-root>/.worktrees/<new-name>\` on \`<branch>\` (new or existing), boots a peer there, and every worker sees it in the \`roster\` on its next \`mailbox-list\`. The peer inherits your launch flags (one of another agent type does not). ${!params.board ? 'Then hand it a ticket via send-message.' : workerRole === 'worker' ? 'Then ask pm to put its work on the board as a task assigned to it.' : 'Then put its work on the board as a task assigned to it (board-add, or board-assign to move one).'} The worktree gives it its own working tree, so neither of you has to ask the other before editing a file — git resolves the rest at merge time. Worktree cleanup after merge is the user's job, not yours.
  Spawn protocol (you keep the task context; the peer works alone and does not report as it goes):
  - add-worker ends the peer's brief with who spawned it and when to message you: leave that out of \`--extra-prompt\`.${otherOrchestrators.length > 0 ? `\n  - Tell the orchestrator (${otherOrchestrators.join(', ')}) in ONE message that you spawned this peer and what it owns, so the team's picture of who is working stays complete.` : ''}
${params.board
        ? `  - The ticket = a file with goal + inputs (file paths) + expected deliverable, given as the task's \`ticket\`.
  - Do not ask the peer for progress; read the task's progress on the board (\`board-status\` with "task") instead. Handle its question when it arrives in your inbox.`
        : `  - The ticket = goal + inputs (file paths) + expected deliverable + "reply to this message when done". Send it as a question so the final report lands in your \`sent_pending\`.
  - Do not ask the peer for progress; read its status file or \`my-team status\` instead. Handle its report/question when it arrives in your inbox.`}
- **Retiring a peer you spawned**: when a peer you added has finished its part and its work is merged, remove it so the team stops waiting on it:
  \`my-team remove-worker --team ${teamName} --name <that-peer>\`
  This takes it off the roster, closes its pane, and tells the remaining workers to stop expecting replies from it. Only remove a peer whose work is done — never one that is mid-task, and never yourself. Its mailbox/archive and any worktree dir stay on disk for the user.
- **Succession (when the user tells you to hand over, e.g. "교대해")**: follow the "Worker succession" section of the \`my-team\` skill (\`/workflow:my-team\`). In short: write a handoff, then \`add-worker --team ${teamName} --name ${workerName}-2 --cwd "$PWD" --allow-shared-cwd --agent-type ${agentType} --extra-prompt "<handoff path + the user's focus instruction verbatim + 'ask ${workerName} everything (the message rules at the end of this brief do not limit these questions), then remove-worker it'>"\`; from then on do nothing but answer the successor's questions — the successor retires you.${!params.board ? '' : workerRole === 'worker'
        ? ' Your unfinished board tasks stay assigned to you until pm moves them: ask pm to board-assign them to the successor before it removes you (a task in review or waiting can only move after its verdict or answer).'
        : ' Your unfinished board tasks stay assigned to you: board-assign them to the successor yourself before it removes you (a task in review or waiting can only move after its verdict or answer).'}
- **Closeout (when the user says your ticket is done, e.g. "마무리 보고해", "closeout")**: ${params.board
        ? `land your tasks with board-land first and wait for their verdicts (fixing what a \`changes\` verdict asks is part of the task): the board holds their state and the reviewer judges them. Once they are approved, run the \`my-team-closeout\` skill (\`/workflow:my-team-closeout\`) to be retired — its message to the worker that spawned you names your tasks on the board and their verdicts instead of restating their state, and THAT worker reads them there, then either \`remove-worker\` you (all approved) or writes a resume brief (unfinished; you stay). A message of kind \`closeout\` in YOUR inbox means a peer you spawned asks to be retired: follow the skill's receiver procedure, reading its tasks on the board; a task still in review waits for its verdict, it is not unfinished work.`
        : `run the \`my-team-closeout\` skill (\`/workflow:my-team-closeout\`) — it sends an evidence-based final report to the worker that spawned you and lets THAT worker verify, then either \`remove-worker\` you (all done) or write a resume brief (unfinished; you stay). A message of kind \`closeout\` in YOUR inbox means a peer you spawned is reporting in: follow the skill's receiver procedure.`} Never remove yourself.

${agentTypeGuidance(agentType)}

${bootstrapInstructions ? `## Role Context\n${bootstrapInstructions}\n` : ''}`;
}

export async function ensureWorkerStateDir(teamName, workerName, stateRoot) {
    const workerDir = join(stateRoot, 'workers', workerName);
    await mkdir(workerDir, { recursive: true });
    const mailboxDir = join(stateRoot, 'mailbox');
    await mkdir(mailboxDir, { recursive: true });
}
