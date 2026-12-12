/**
 * Board rules as data (T63c; docs/board.md, States): states, who may do what, and how ids are made.
 * service.js reads these tables; a rule changes here, not in a branch of a command.
 */

export class BoardError extends Error {
    /** code: invalid, not-found, forbidden, invalid-transition, conflict, stale-landing */
    constructor(code, message) {
        super(message);
        this.name = 'BoardError';
        this.code = code;
    }
}

export const fail = (code, message) => { throw new BoardError(code, message); };

export const TERMINAL = ['done', 'cancelled'];
export const SEVERITIES = ['must', 'should', 'low'];
export const VERDICTS = { approve: 'done', changes: 'changes', hold: 'held' };
export const SETTLED = ['backlog', 'accepted-limit', 'rejected'];
/** The recorder of an answer the user gave outside any worker (control-tower, the user's shell): board-answer only. */
export const USER = 'user';
/** How an answer starts when pm made the decision itself rather than the user. */
export const DELEGATED = '[pm 위임]';
/** The findings a landing may fix: backlog waits for a fix (T198); accepted-limit and rejected say there is none to make. */
export const FIXABLE = ['open', 'backlog'];
/** What a task hands in for review (T158): commits, or for a document task a report alone. A task row keeps `document` or null. */
export const DELIVERABLES = ['commits', 'document'];
export const isDocument = (task) => task.deliverable === 'document';

/**
 * Task transitions: command → the states it may start from and the state it leaves. `assign` has
 * three forms, told apart by its input (see service.assign).
 */
export const TASK_MOVES = {
    take: { from: ['ready', 'changes'], to: 'doing' },
    land: { from: ['doing'], to: 'review' },
    resubmit: { from: ['review'], to: 'review' },
    verdict: { from: ['review'], to: null },
    reassign: { from: ['new', 'ready', 'doing', 'changes', 'held'], to: 'ready' },
    rereview: { from: ['held'], to: 'review' },
    reviewer: { from: ['new', 'ready', 'doing', 'changes', 'review'], to: null },
    cancel: { from: ['new', 'ready', 'doing', 'review', 'changes', 'held', 'waiting'], to: 'cancelled' },
    // the user's decision (T115): in from any unfinished state, out to the state it came from
    wait: { from: ['new', 'ready', 'doing', 'changes', 'held', 'review'], to: 'waiting' },
    answer: { from: ['waiting'], to: null },
    // what the task says, corrected (T158): any unfinished state, which stays
    edit: { from: ['new', 'ready', 'doing', 'review', 'changes', 'held', 'waiting'], to: null },
    'decision-edit': { from: ['waiting'], to: null },
};

const WAITS_ON = { new: 'pm', ready: 'assignee', doing: 'assignee', changes: 'assignee', review: 'reviewer', held: 'pm' };
export const IN_HAND = Object.keys(WAITS_ON).filter((state) => WAITS_ON[state] === 'assignee');
const LOADED_FROM = 2;

/**
 * The line board-add and board-assign give pm when work piles up on `assignee`, or null. The board cannot tell
 * who is there to take tasks, so a worker counts as free only once it has been a task's assignee; one that has
 * been neither an assignee nor a task's reviewer, and is no pm, is named as possibly free.
 */
export function loadWarning(tasks, roster, assignee) {
    const inHand = (name) => tasks.filter((t) => t.assignee === name && IN_HAND.includes(t.state)).length;
    const n = inHand(assignee);
    if (n < LOADED_FROM) return null;
    const hasHadTask = (name) => tasks.some((t) => t.assignee === name);
    const others = roster.filter((w) => w.name !== assignee);
    const idle = others.map((w) => w.name).filter((name) => hasHadTask(name) && inHand(name) === 0);
    if (!idle.length) {
        const pms = pmsOf(roster);
        const unused = others.filter((w) => !pms.includes(w.name) && !hasHadTask(w.name) && !tasks.some((t) => t.reviewer === w.name)).map((w) => w.name);
        const where = unused.length
            ? `give it to ${unused.join(' or ')} (no task yet) if that worker is there to take tasks, or add a worker for it`
            : 'add a worker for it';
        return `${assignee} now has ${n} tasks in hand (ready, doing or changes) and no other worker who has taken a task is free: if this task can run in parallel with the work in hand, ${where}; if not, leave it queued`;
    }
    return `${assignee} now has ${n} tasks in hand (ready, doing or changes) while ${idle.join(', ')} ${idle.length > 1 ? 'have' : 'has'} none: split the task or give it to ${idle.length > 1 ? 'one of them' : idle[0]}`;
}

/**
 * Bounds for warnings, from the boards of 6 teams (87 briefs): question p95 is 120 characters (max 139), context
 * p95 is about 1000 (median 207, max 2988). A team's askers held 1 open decision at most, except the three that
 * put 4, 8 and 13 on the board at once and waited hours for an answer: more than 3 open is a pile.
 */
export const QUESTION_MAX = 120;
export const CONTEXT_MAX = 1000;
export const OPEN_DECISIONS_MAX = 3;

/** The lines board-ask and board-wait give when a brief is long or its asker has many open decisions: `open` counts this one. */
export function briefWarnings({ question, context }, asker, open) {
    const out = [];
    const q = [...question].length, c = [...context].length;
    if (q > QUESTION_MAX) out.push(`question is ${q} chars (over ${QUESTION_MAX}): the user decides faster from a one-line question`);
    if (c > CONTEXT_MAX) out.push(`context is ${c} chars (over ${CONTEXT_MAX}): keep what the decision needs and point to a file for the rest`);
    if (open > OPEN_DECISIONS_MAX) out.push(`${asker} now has ${open} open decisions, more than ${OPEN_DECISIONS_MAX}: decisions asked together tend to wait unanswered; keep them all on the board, and when raising them with the user lead with the one that blocks work and present them one at a time`);
    return out;
}

/** The folder of each kind of team document under ~/.my-team/docs/<team>/ (doc-path gives the full path). */
export const DOC_DIRS = { ticket: 'tickets', report: 'reports', review: 'reviews', analysis: 'analysis', closeout: 'closeouts', notes: 'notes' };

// the folders a path of each kind may be in (the first is where doc-path puts it); a document task's report is an analysis
const PATH_KINDS = { ticket: ['ticket', ['tickets']], report: ['report', ['reports', 'analysis']], review: ['review report', ['reviews']] };

/**
 * The line for a ticket, report or review report path (`kind`) that is text, not absolute, not a file, or outside
 * the folder of its kind under `docs` (the team's documents folder; not judged when unknown), or null.
 */
export function pathWarning(kind, path, exists, docs) {
    if (typeof path !== 'string') return null; // the store rejects it with its own error
    const [label, dirs] = PATH_KINDS[kind];
    const ask = `doc-path (kind ${kind}) gives the path`;
    if (!path.startsWith('/')) {
        return /\s/.test(path) ? `${label} is text, not a path: write it to a file and give that file's full path; ${ask}`
            : `${label} ${path} is not an absolute path: keep documents in ~/.my-team/docs/<team>/ and give the full path; ${ask}`;
    }
    if (!exists(path)) return `${label} ${path} does not exist: write the file there, or correct the path`;
    if (docs && !dirs.some((d) => path.startsWith(`${docs}/${d}/`))) {
        return `${label} ${path} is outside ${docs}/${dirs[0]}/: ${ask}, unless the document belongs in a repository's docs/`;
    }
    return null;
}

export function move(name, task) {
    const m = TASK_MOVES[name];
    if (!m.from.includes(task.state)) {
        fail('invalid-transition', `${task.id} is ${task.state}; ${name} needs ${m.from.join(' or ')}`);
    }
    return m.to ?? task.state;
}

/** Finding transitions through board-finding: [from states, to states, who]. */
export const FINDING_MOVES = [
    { from: ['open', 'fixed'], to: SETTLED, who: 'pm' },
    // a backlog finding of a finished family, judged a limit or already fixed off the board
    { from: ['backlog'], to: ['accepted-limit', 'rejected'], who: 'pm' },
    // a fix an approved landing made, recorded after the fact (T87): board-finding with `landing`
    { from: FIXABLE, to: ['fixed'], who: 'pm' },
    { from: SETTLED, to: ['open'], who: 'pm' },
    { from: ['fixed'], to: ['open'], who: 'reviewer' },
];

/**
 * The pm of a team: its orchestrators. A team that declares no roles is peer-symmetric, so every worker is
 * pm (the send-message rule for such teams).
 */
export function pmsOf(roster) {
    const declares = roster.some((w) => w.role === 'orchestrator' || w.role === 'worker');
    return roster.filter((w) => !declares || w.role === 'orchestrator').map((w) => w.name);
}

export const TASK_ID = /^[A-Za-z][A-Za-z0-9._-]{0,31}$/;
export const COMMIT = /^[0-9a-f]{40}$/;
export const FINDING_CODE = /^[A-Za-z0-9]{1,16}$/;

/** '' → a, a → b, z → aa, az → ba: the suffix after the one given (bijective base 26). */
export function nextLetters(s) {
    const chars = [...s];
    let i = chars.length - 1;
    while (i >= 0 && chars[i] === 'z') { chars[i] = 'a'; i--; }
    if (i < 0) return 'a' + chars.join('');
    chars[i] = String.fromCharCode(chars[i].charCodeAt(0) + 1);
    return chars.join('');
}

const lettersAfter = (id, base) => (id.startsWith(base) && /^[a-z]*$/.test(id.slice(base.length)) ? id.slice(base.length) : null);

/** Orders suffixes as nextLetters makes them: shorter first, then alphabetical. */
const bySuffix = (a, b) => a.length - b.length || (a < b ? -1 : a > b ? 1 : 0);

/** The next root id `<prefix><n>`, n one past the largest number in use. */
export function nextNumbered(prefix, ids) {
    const re = new RegExp(`^${prefix}(\\d+)[a-z]*$`);
    const top = ids.reduce((max, id) => Math.max(max, Number(re.exec(id)?.[1] ?? 0)), 0);
    return `${prefix}${top + 1}`;
}

/** The next derived id of `base`: base + the suffix after the largest one in use. */
export function nextDerived(base, ids) {
    const used = ids.map((id) => lettersAfter(id, base)).filter((x) => x !== null && x !== '').sort(bySuffix);
    return base + nextLetters(used.at(-1) ?? '');
}

/** R<n>[letters] split into its numbered base. */
export const verdictBase = (id) => /^R\d+/.exec(id)?.[0] ?? null;

/** The id the next verdict on a family takes: the next R<n> for its first, R<n>a, R<n>b … after. */
export function nextVerdictId(allIds, familyIds) {
    const base = familyIds.length ? verdictBase(familyIds[0]) : null;
    return base ? nextDerived(base, allIds) : nextNumbered('R', allIds);
}
