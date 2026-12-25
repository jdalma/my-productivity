/**
 * The field names each board and document command takes in --input (docs/board.md, Input names). A name that is not
 * here is refused with the names that are, so a misspelt one is never dropped without a word. The values are checked
 * where they are used.
 *
 * null: a field taken by its name only. An object: the names inside the field are checked too, in each item of a list.
 */

import { BoardError } from '../../board/core/rules.js';
import { EDITS } from '../../board/core/service.js';

const names = (...list) => Object.fromEntries(list.map((name) => [name, null]));

const CHECK = { ...names('cmd', 'result'), counts: names('pass', 'fail', 'skip'), failures: null, excused: names('name', 'why') };
const BRIEF = {
    ...names('question', 'context'), options: names('label', 'detail', 'pros', 'cons'), recommendation: names('option', 'reason'),
    ...names('impact', 'refs'),
};

const WRITES = {
    add: names('title', 'id', 'parent', 'goal', 'single', 'ticket', 'assignee', 'reviewer', 'priority', 'base', 'constraints', 'deliverable'),
    edit: names('id', ...Object.keys(EDITS)),
    assign: names('id', 'assignee', 'reviewer'),
    take: names('id'),
    note: names('body', 'id', 'to'),
    land: { ...names('id', 'commit'), check: CHECK, ...names('focus', 'closes', 'report', 'unverified', 'review_report', 'base', 'commits', 'deployed') },
    verdict: {
        ...names('landing', 'verdict', 'verified_commit', 'report'), rerun: CHECK, findings: names('code', 'severity', 'summary', 'repro'),
        ...names('reopen', 'side_notes'),
    },
    finding: names('id', 'state', 'landing', 'reason'),
    cancel: names('id', 'findings', 'reason'),
    announce: names('body'),
    wait: { id: null, ...BRIEF },
    answer: names('id', 'chosen', 'answer'),
    ask: { ...BRIEF, tasks: null, answered: names('chosen', 'answer') },
    'decision-edit': { id: null, ...BRIEF, tasks: null },
    progress: names('id', 'item', 'note', 'done'),
};

export const INPUT_FIELDS = {
    ...Object.fromEntries(Object.entries(WRITES).map(([name, fields]) => [`board-${name}`, { ...fields, by: null }])),
    // a board read says who asks in `worker`, whether or not its answer depends on it
    'board-status': names('task', 'open', 'worker'),
    'board-inbox': { since: names('board', 'note', 'announcement', 'decision'), worker: null },
    'board-review-queue': names('worker'),
    'board-pushable': names('commit', 'upstream', 'remote', 'repo', 'baseline', 'worker'),
    'goal-order': names('goal', 'template'),
    'review-copy': names('commit', 'repo', 'install'),
    'doc-list': names('skip'),
    'doc-path': names('kind', 'task', 'slug'),
    'doc-format': names('kind'),
};

const isObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

function check(where, fields, value) {
    const unknown = Object.keys(value).filter((name) => !Object.hasOwn(fields, name));
    if (unknown.length) throw new BoardError('invalid', `${where} does not take ${unknown.join(', ')}; it takes ${Object.keys(fields).join(', ')}`);
    for (const [name, inner] of Object.entries(fields)) {
        if (inner) for (const v of [value[name]].flat()) if (isObject(v)) check(`${where} ${name}`, inner, v);
    }
}

/** The input of `command` as it came, or `invalid` for a name the command does not take. */
export function checkInput(command, input) {
    if (!isObject(input)) throw new BoardError('invalid', '--input must be a JSON object');
    check(command, { ...INPUT_FIELDS[command], team_name: null }, input);
    return input;
}
