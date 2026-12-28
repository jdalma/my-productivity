/**
 * `my-team` CLI entry point.
 *
 * Subcommands (user-facing):
 *   start, solo, status, shutdown, monitor, add-worker, remove-worker
 *
 * api subcommands (called by worker LLMs from AGENTS.md):
 *   api send-message, api mailbox-list, api mailbox-mark-delivered,
 *   api archive-lookup, api roster
 *   api board-status, api board-inbox, api board-review-queue (the team's board, T63)
 *   api goal-order (each goal's task order from its goal file and the board)
 *   api review-copy (a commit's files in a temporary folder, for a reviewer's rerun)
 *   api doc-path (where a team document of a kind goes)
 *   api doc-format (the format a report, a ticket or a decision is written in)
 *   api guide (a part of the board rules, read right before the work it is for)
 *   api doc-list (a team's documents and the board entries that point at each)
 *   api board-add, -assign, -take, -note, -land, -verdict, -finding, -cancel, -announce, -wait, -answer, -ask, -decision-edit, -progress, board-pushable
 */

import { Command, CommanderError } from 'commander';
import { existsSync, readFileSync } from 'fs';
import { fileURLToPath } from 'url';
import { dirname, join } from 'path';

import { runStart } from './commands/start.js';
import { runSolo } from './commands/solo.js';
import { runStatus } from './commands/status.js';
import { runShutdown } from './commands/shutdown.js';
import { runMonitor } from './commands/monitor.js';
import { runAddWorker } from './commands/add-worker.js';
import { runRemoveWorker } from './commands/remove-worker.js';

import { runApiSendMessage } from './commands/api/send-message.js';
import { runApiMailboxList } from './commands/api/mailbox-list.js';
import { runApiMailboxMarkDelivered } from './commands/api/mailbox-mark-delivered.js';
import { runApiArchiveLookup } from './commands/api/archive-lookup.js';
import { runApiRoster } from './commands/api/roster.js';
import { runApiBoardStatus } from './commands/api/board-status.js';
import { runApiBoardInbox } from './commands/api/board-inbox.js';
import { runApiBoardReviewQueue } from './commands/api/board-review-queue.js';
import { runApiBoardWrite } from './commands/api/board-write.js';
import { runApiBoardPushable } from './commands/api/board-pushable.js';
import { runApiDocList } from './commands/api/doc-list.js';
import { runApiDocFormat } from './commands/api/doc-format.js';
import { runApiDocPath } from './commands/api/doc-path.js';
import { runApiGuide } from './commands/api/guide.js';
import { runApiGoalOrder } from './commands/api/goal-order.js';
import { runApiReviewCopy } from './commands/api/review-copy.js';
import { checkInput } from './commands/api/input-fields.js';
import { loadManifest, rosterOf } from './commands/_manifest.js';
import { pmsOf } from './board/core/rules.js';

const __dirname = dirname(fileURLToPath(import.meta.url));

function readVersion() {
    try {
        const pkg = JSON.parse(readFileSync(join(__dirname, '..', 'package.json'), 'utf-8'));
        // a deployed copy names its commit (scripts/deploy.sh); a repo checkout has no COMMIT file
        const commit = existsSync(join(__dirname, '..', 'COMMIT'))
            ? readFileSync(join(__dirname, '..', 'COMMIT'), 'utf-8').trim().slice(0, 12) : 'working tree';
        return `${pkg.version} (${commit})`;
    } catch {
        return '0.0.0';
    }
}

function parseApiInput(opts) {
    if (!opts.input) {
        throw new Error('--input <json> is required for api subcommands');
    }
    let input;
    try {
        input = JSON.parse(opts.input);
    } catch (err) {
        throw new Error(`--input is not valid JSON: ${err.message}`);
    }
    // a worker process names its own team by MY_TEAM_WORKER (T43): team_name may be left out; each command still
    // refuses a team_name that is not that team, and the user's shell (no variable) still has to give it
    const pinned = process.env.MY_TEAM_WORKER;
    if (pinned && input && typeof input === 'object' && input.team_name === undefined) {
        input.team_name = pinned.slice(0, pinned.indexOf('/'));
    }
    return input;
}

/**
 * A board command's run: its result as JSON, or, on an error, a stderr line "<code>: <message>" and exit 1;
 * with --json the error is also {ok:false, code, message} on stdout so the app can branch on the code
 * (docs/board.md, Commands).
 */
/**
 * The send-message input of a blocked message for a board refusal (T54): its task when the input named one,
 * the refusal as board_error. Printed on stderr beside the error, so the worker copies the code and message
 * instead of retyping them in a message body.
 */
function blockedExample(opts, code, message) {
    let task = '<task>';
    try { task = JSON.parse(opts.input)?.id ?? task; } catch { /* the error was the input itself */ }
    const example = { to_worker: '<orchestrator>', kind: 'blocked', task: String(task), need: '<what would let it go on>',
        board_error: { code, message }, body: '<one line>' };
    return JSON.stringify(example).replaceAll("'", "'\\''");
}

// only a worker's refused write may stop its task: a read, and pm's own command, print no example (T56, R52 L2)
function refusedWorker() {
    const pinned = process.env.MY_TEAM_WORKER ?? '';
    const slash = pinned.indexOf('/');
    if (slash < 0) return false;
    try { return !pmsOf(rosterOf(loadManifest(pinned.slice(0, slash)))).includes(pinned.slice(slash + 1)); } catch { return false; }
}

// the guide a refusal of these commands points at: the rules it applies are there
const GUIDE_OF = {
    'board-review-queue': 'review', 'board-verdict': 'review',
    'board-add': 'pm', 'board-edit': 'pm', 'board-assign': 'pm', 'board-cancel': 'pm', 'board-announce': 'pm',
    'board-answer': 'pm', 'board-finding': 'pm', 'goal-order': 'pm',
};

// a board refusal of what the rules forbid; not-found, conflict and a bad --input (error) are not about the rules
const RULE_REFUSALS = ['forbidden', 'invalid', 'invalid-transition', 'stale-landing'];

// the user's shell has no MY_TEAM_WORKER, so the guide it is pointed at needs --team
function teamOf(opts) {
    try { return JSON.parse(opts.input)?.team_name ?? '<team>'; } catch { return '<team>'; }
}

async function boardRun(opts, fn, mutating, name) {
    try {
        const result = await fn(parseApiInput(opts));
        emit(result, opts.json);
        // the JSON result carries `warnings`; without --json each is also a stderr line (docs/board.md, Warnings)
        if (!opts.json) for (const w of result?.warnings ?? []) console.error(`[my-team] warning: ${w}`);
    } catch (err) {
        const code = typeof err?.code === 'string' && !err.code.startsWith('ERR_') ? err.code : 'error';
        // only a rule's refusal points at the rules, and pm's rules do not help a worker refused a pm command
        const rule = RULE_REFUSALS.includes(code) && !(GUIDE_OF[name] === 'pm' && refusedWorker());
        const topic = rule ? GUIDE_OF[name] : undefined;
        const guide = topic && `my-team api guide --topic ${topic}${process.env.MY_TEAM_WORKER ? '' : ` --team ${teamOf(opts)}`}`;
        if (opts.json) console.log(JSON.stringify({ ok: false, code, message: err.message, ...(guide ? { guide } : {}) }));
        console.error(`[my-team] error: ${code}: ${err.message}`);
        if (guide) console.error(`[my-team] the rules of this command: ${guide}`);
        if (mutating && refusedWorker()) console.error(`[my-team] if this stops your task, tell your orchestrator: my-team api send-message --input '${blockedExample(opts, code, err.message)}' --json`);
        await exitAfterOutput(1);
    }
}

/** process.exit drops what the reader of a pipe has not taken yet: end only when all of it is out. */
async function exitAfterOutput(code) {
    await Promise.all([process.stdout, process.stderr].map((stream) => new Promise((done) => {
        stream.on('error', () => {});   // a reader that has left is no error of the command
        stream.write('', done);
    })));
    process.exit(code);
}

function emit(result, jsonOutput) {
    if (jsonOutput) {
        console.log(JSON.stringify(result, null, 2));
    } else if (result !== undefined) {
        console.log(typeof result === 'string' ? result : JSON.stringify(result, null, 2));
    }
}

async function main() {
    const program = new Command();
    program
        .name('my-team')
        .description('Multi-project tmux worker orchestration with per-worker cwd.')
        .version(readVersion())
        // before the subcommands, which copy it: commander would end the process itself, with its help half written
        .exitOverride();

    // start
    program
        .command('start')
        .description('Boot a team from config or inline workers')
        .option('--config <path>', 'config file path (JSON)')
        .option('--name <name>', 'team name (for inline mode)')
        .option('--worker <spec>', 'inline worker: name:agent_type:cwd', (v, prev) => {
            prev = prev || [];
            prev.push(v);
            return prev;
        })
        .option('--new-window', 'create new tmux window instead of splitting current')
        .option('--detached', 'force detached tmux session')
        .option('--dry-run', 'show plan without spawning')
        .option('--continue', "keep the team's previous state (mail, work files, events) instead of starting a new team")
        .action(async (opts) => {
            await runStart(opts);
        });

    // solo
    program
        .command('solo')
        .description('Boot a board team of dev (you talk to it) and reviewer in the current folder, without a config file')
        .argument('[claude-args...]', 'after --: arguments for both claude workers, e.g. -- --dangerously-skip-permissions')
        .option('--name <name>', 'team name (default: solo-<folder name>)')
        .option('--purpose <text>', 'what the session is for: dev looks into it, says what it understood and waits for your first instruction')
        .option('--new-window', 'create new tmux window instead of splitting current')
        .option('--detached', 'force detached tmux session')
        .option('--dry-run', 'show plan without spawning')
        .option('--continue', "keep the team's previous state (mail, work files, events) instead of starting a new team")
        .action(async (claudeArgs, opts) => {
            await runSolo(claudeArgs, opts);
        });

    // status
    program
        .command('status')
        .description('Show team state, workers, tasks')
        .option('--team <name>', 'team name (required unless --all)')
        .option('--state-root <path>', 'override state root')
        .option('--json', 'JSON output')
        .option('--all', 'every team under the state base (requires --json)')
        .action(async (opts) => {
            await runStatus(opts);
        });

    // shutdown
    program
        .command('shutdown')
        .description('Terminate a team')
        .requiredOption('--team <name>', 'team name')
        .option('--state-root <path>', 'override state root')
        .action(async (opts) => {
            await runShutdown(opts);
        });

    // monitor
    program
        .command('monitor <team-name>')
        .description('Tail worker-to-worker message log in real-time (Ctrl+C to exit)')
        .option('--state-root <path>', 'override state root')
        .action(async (teamName, opts) => {
            await runMonitor(teamName, opts);
        });

    // add-worker
    program
        .command('add-worker')
        .description('Add one worker to a running team mid-session')
        .requiredOption('--team <name>', 'team name')
        .requiredOption('--name <name>', 'worker name')
        .requiredOption('--agent-type <type>', 'agent type (claude|codex|gemini|cursor)')
        .requiredOption('--cwd <path>', 'worker working directory')
        .option('--role <role>', "team role: orchestrator|worker. In a role-declaring team, omitting this defaults to 'worker'")
        .option('--description <text>', 'one-liner peers see in the roster (what to ask this worker for)')
        .option('--extra-prompt <text>', "the worker's own work brief (purpose, goal, first task); rendered into its AGENTS.md ## Role Context, same as config extra_prompt")
        .option('--worktree <branch>', 'create <repo>/.worktrees/<name> on this branch (from the git repo at --cwd) and boot the worker there — parallel work on one repo')
        .option('--allow-shared-cwd', 'permit --cwd that an existing worker already uses. Refused by default: two workers in one working tree overwrite each other silently (same branch, so git reports no conflict). Prefer --worktree.')
        .option('--launch-arg <arg>', 'extra CLI arg for the worker (repeatable; e.g. --launch-arg --dangerously-skip-permissions). Without a permission-bypass flag the worker runs supervised and stalls on its first permission prompt until you answer it in its pane.', (v, prev) => {
            prev = prev || [];
            prev.push(v);
            return prev;
        })
        .option('--long-lived', "keep this worker's conversation however long it idles; without it a role-worker idle for over an hour wakes in a new conversation")
        .option('--deny <rules>', 'comma-separated rules a claude worker\'s hook keeps: push, repo-write (not inherited by peers)')
        .option('--state-root <path>', 'override state root')
        .action(async (opts) => {
            // commander stores repeated --launch-arg under opts.launchArg; add-worker reads opts.launchArgs
            await runAddWorker({ ...opts, launchArgs: opts.launchArg });
        });

    // remove-worker
    program
        .command('remove-worker')
        .description('Remove one worker from a running team mid-session (inverse of add-worker)')
        .requiredOption('--team <name>', 'team name')
        .requiredOption('--name <name>', 'worker name')
        .option('--remove-worktree', "also delete the worker's git worktree, if its branch is merged and it has no uncommitted or untracked files (files git ignores go with it; the branch stays). Otherwise it is kept, and the reason is printed")
        .option('--state-root <path>', 'override state root')
        .action(async (opts) => {
            await runRemoveWorker(opts);
        });

    // api ... (peer messaging only)
    const api = program.command('api').description('Internal API used by worker LLMs for peer messaging. Each command\'s --help names its --input fields: required ones, then after ";" optional ones. In a worker process MY_TEAM_WORKER gives team_name and the worker it acts as (worker, from_worker, by): leave them out');

    api.command('send-message')
        .description('[mutating] Send a peer message — drops a spool file, appends sender archive, records sent_pending. Add "to_team":"<team name>" to reach a worker in another running team. kind: question (waits for an answer) | answer (reply_to required) | blocked (task, need; board_error {code, message} when a board refusal is why) | notice | closeout | team-handoff | team-takeover. Input: to_worker, kind, body; reply_to, task, need, board_error, to_team')
        .requiredOption('--input <json>', 'JSON payload')
        .option('--json', 'JSON output')
        .action(async (opts) => emit(await runApiSendMessage(parseApiInput(opts)), opts.json));

    api.command('mailbox-list')
        .description('[mutating] List unread inbox — absorbs the incoming-spool into the mailbox first (this absorption is the polling side effect: skip the poll and new messages are never absorbed). Optional input: unread_only')
        .requiredOption('--input <json>', 'JSON payload')
        .option('--json', 'JSON output')
        .action(async (opts) => emit(await runApiMailboxList(parseApiInput(opts)), opts.json));

    api.command('mailbox-mark-delivered')
        .description('[mutating] Mark an inbox entry consumed — moves it to the archive jsonl and removes it from the inbox. Input: message_id')
        .requiredOption('--input <json>', 'JSON payload')
        .option('--json', 'JSON output')
        .action((opts) => emit(runApiMailboxMarkDelivered(parseApiInput(opts)), opts.json));

    api.command('archive-lookup')
        .description('[pure] Look up an archived message by id — read-only, no side effects. Input: message_id')
        .requiredOption('--input <json>', 'JSON payload')
        .option('--json', 'JSON output')
        .action((opts) => emit(runApiArchiveLookup(parseApiInput(opts)), opts.json));

    api.command('roster')
        .description('[pure] Current workers of a team (name, agent_type, role, description) — the registry other teams address by team name')
        .requiredOption('--input <json>', 'JSON payload: {"team_name":"<team>"}')
        .option('--json', 'JSON output')
        .action(async (opts) => emit(await runApiRoster(parseApiInput(opts)), opts.json));

    const board = (name, description, fn, mutating = false) => api.command(name)
        .description(description)
        .requiredOption('--input <json>', 'JSON payload')
        .option('--json', 'JSON output (errors too: {ok:false, code, message})')
        .action((opts) => boardRun(opts, (input) => fn(checkInput(name, input)), mutating, name));
    board('board-status', '[pure] The team board: every task, each worker\'s load, open findings, recent changes; with "task", that task\'s family. Optional input: task, open', runApiBoardStatus);
    board('board-inbox', '[pure] Your unfinished tasks, your review requests, notes to you and announcements after "since" (pass back "cursor"). Optional input: since', runApiBoardInbox);
    const WRITES = {
        add: 'Add a task (pm): title; id, parent, ticket, assignee, reviewer, priority, base, constraints, deliverable (document: a task that lands a report and no commit)',
        edit: 'Correct what an unfinished task says (pm): id; title, ticket, constraints, base, priority, deliverable (commits|document, until a commit was landed)',
        assign: '(Re)assign (pm): id with assignee → ready; a held task without one → review again; reviewer alone changes the reviewer',
        take: 'Start your task (ready or changes → doing): id',
        note: 'A note: body; id, to (workers told)',
        land: 'Ask for review of your work: id, commit, check {cmd,result; counts {pass,fail,skip}, failures, excused [{name,why}]}, focus, report, unverified (what you did not check; [] when none); closes, review_report, base (default: the task\'s base or its family\'s last approved commit, whichever is nearer to commit), commits, deployed. A document task: no commit, base or commits. An excused name covers the failure of that name, or every failure of that file, when the failure\'s name starts with one (\'a.test.js\' covers \'test/a.test.js: case\')',
        verdict: 'Judge a review request: landing, verdict (approve|changes|hold), verified_commit (none for a document task\'s landing), report, rerun {cmd,result; counts {pass,fail,skip}, failures, excused [{name,why}]}; findings, reopen. An excused name covers the failure of that name, or every failure of that file, when the failure\'s name starts with one (\'a.test.js\' covers \'test/a.test.js: case\')',
        finding: 'Settle, reopen or record the fix of a finding: id, state; landing (an approved one, with state fixed), reason (why; board-status with task shows it)',
        cancel: 'Cancel a task (pm): id; findings (backlog|accepted-limit|rejected) for its unsettled ones',
        announce: 'Tell the whole team (pm): body',
        wait: 'Wait for the user\'s decision (pm or the assignee): id, question, context, options [{label, detail, pros, cons}, two or more], recommendation {option (a label or null), reason}, impact; refs',
        answer: 'Record the user\'s decision (pm; the user with by "user", from no worker\'s process): id (a decision D#…, a waiting task T5, or its question T5:2, refused when T5 waits on another one by now), chosen (an option\'s label or 기타; 철회 closes a decision no longer needed), answer; a task goes back to the state it waited from',
        ask: 'Ask the user a decision that stops no task (anyone): question, context, options, recommendation, impact; refs, tasks (the tasks it serves). pm records one already made with answered {chosen, answer}',
        'decision-edit': 'Correct an open decision (pm or the worker who asked): id (a decision D#…, a waiting task T5, or its question T5:2), and what changed of question, context, options, recommendation, impact, refs; tasks (a D#… only)',
        progress: 'Say where your task is (the assignee, doing or changes): id, item (the ticket\'s numbered item, 0 for work outside them), note, done',
    };
    for (const [name, description] of Object.entries(WRITES)) board(`board-${name}`, `[mutating] ${description}`, runApiBoardWrite(name), true);
    board('board-pushable', '[pure] Whether every outgoing commit has an approved review on the board or is within the baseline: commit, upstream (or remote, for a new branch); repo, baseline', runApiBoardPushable);
    board('goal-order', '[pure] Each goal\'s task order: waves from the `## 순서` section of ~/.my-team/docs/<team>/goals/G<n>-*.md with board state, ready_now, cycle. Optional input: goal; template:true prints a new goal file instead', runApiGoalOrder);
    board('board-review-queue', '[pure] The review requests you judge, each with what the review needs (ticket, commits, focus, findings)', runApiBoardReviewQueue);
    board('review-copy', '[mutating] A copy of a commit\'s files in a new temporary folder, for a rerun away from every working tree; it has no .git. Input: commit; repo (default: the current folder\'s), install (true: npm ci in every folder with a package-lock.json, or a list of those folders)', runApiReviewCopy);
    board('doc-list', '[pure] The files under ~/.my-team/docs/<team>/, each with the board entries (ticket, report, review report, decision refs) that point at it; unreferenced: none does. Optional input: skip (folders directly under it to leave out)', runApiDocList);
    board('doc-path', '[mutating] Where a team document goes, under ~/.my-team/docs/<team>/; makes the folder, not the file. Input: kind (ticket: task, slug | report: task | review: task | analysis: slug | closeout: slug | notes: slug optional)', runApiDocPath, true);

    api.command('guide')
        .description(`[pure] A part of the board rules, read right before the work it is for: review (before you judge a landing) | pm (before pm's board commands). Prints the installed my-team's text`)
        .requiredOption('--topic <topic>', 'review | pm')
        .option('--team <name>', 'team name (a worker process: MY_TEAM_WORKER gives it)')
        .option('--json', 'JSON output: {ok, topic, guide, warnings?}')
        .action((opts) => boardRun({ ...opts, input: JSON.stringify({ topic: opts.topic, ...(opts.team ? { team_name: opts.team } : {}) }) },
            (input) => {
                const result = runApiGuide(input);
                if (opts.json) return result;
                for (const w of result.warnings ?? []) console.error(`[my-team] warning: ${w}`);
                return result.guide;
            }));

    board('doc-format', '[pure] The format a document is written in, as Markdown: its sections in order. Input: kind (report: a task that lands commits | document: a document task\'s report | ticket | decision)', runApiDocFormat);

    try {
        await program.parseAsync(process.argv);
    } catch (err) {
        // commander has printed its own (help, version, a usage error)
        if (!(err instanceof CommanderError)) console.error(`[my-team] error: ${err.message}`);
        await exitAfterOutput(err instanceof CommanderError ? err.exitCode : 1);
    }
}

main();
