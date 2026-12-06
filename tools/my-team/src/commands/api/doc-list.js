/**
 * `my-team api doc-list` [pure] — the files under ~/.my-team/docs/<team>/, each with the board entries whose path
 * fields point at it, so a document nothing points at shows.
 *
 * Input:  { team_name, skip? } skip: names of folders directly under the documents folder to leave out (a folder of
 *                               experiments with its build output)
 * Output: { ok, root, board, unreferenced: <count>, files: [ { path, refs: [ { field, task } | { field: "decision", decision } ],
 *           unreferenced } ] } by path. field: ticket (a task's ticket), report and review_report (a landing's),
 *           review (a verdict's report), decision (a decision's refs, without their :line or #anchor).
 * board false: the team has no manifest or no board, and every file is unreferenced.
 * Only an absolute path counts as a path: a report that is text, or a relative path, points at no file here.
 * A file or folder whose name starts with a dot is left out (.DS_Store, a build folder). Goal files are matched by goal-order, not by a path field,
 * so they are unreferenced here.
 */

import { existsSync, readdirSync, realpathSync } from 'fs';
import { join } from 'path';

import { refuseOutsider, withBoard } from '../../board/compose.js';
import { BoardError } from '../../board/core/rules.js';
import { getDocsDir } from '../../lib/state-root.js';

/** Every { path, field, task | decision } the board holds. */
async function boardRefs({ store }) {
    const landings = await store.list('landing', {});
    const taskOf = new Map(landings.map((l) => [l.id, l.task_id]));
    return [
        ...(await store.list('task', {})).map((t) => ({ path: t.ticket_path, field: 'ticket', task: t.id })),
        ...landings.flatMap((l) => [
            { path: l.report_path, field: 'report', task: l.task_id },
            { path: l.review_report_path, field: 'review_report', task: l.task_id },
        ]),
        ...(await store.list('verdict', {})).map((v) => ({ path: v.report_path, field: 'review', task: taskOf.get(v.landing_id) })),
        ...(await store.list('decision', {})).flatMap((d) => (d.brief.refs ?? []).map((r) => ({ path: String(r).split(/[#:]/)[0], field: 'decision', decision: d.id }))),
    ];
}

const real = (path) => (existsSync(path) ? realpathSync(path) : path);

export async function runApiDocList(input = {}, env = process.env) {
    refuseOutsider(env, input.team_name);
    const skip = input.skip ?? [];
    if (!Array.isArray(skip)) throw new BoardError('invalid', 'skip is a list of folder names');
    let refs = null;
    try {
        refs = await withBoard(input.team_name, boardRefs);
    } catch (err) {
        if (err.code !== 'board-unavailable' && err.code !== 'not-found') throw err;
    }
    const byPath = new Map();
    for (const { path, ...ref } of refs ?? []) {
        if (typeof path !== 'string' || !path.startsWith('/')) continue;
        const key = real(path);
        const seen = byPath.get(key) ?? byPath.set(key, []).get(key);
        if (!seen.some((r) => JSON.stringify(r) === JSON.stringify(ref))) seen.push(ref);
    }
    const root = real(getDocsDir(input.team_name));
    const names = existsSync(root) ? readdirSync(root, { recursive: true, withFileTypes: true }) : [];
    const files = names.filter((e) => e.isFile()).map((e) => join(e.parentPath, e.name))
        .filter((path) => !path.slice(root.length).includes('/.') && !skip.includes(path.slice(root.length + 1).split('/')[0])).sort()
        .map((path) => ({ path, refs: byPath.get(path) ?? [], unreferenced: !byPath.has(path) }));
    return { ok: true, root, board: refs !== null, unreferenced: files.filter((f) => f.unreferenced).length, files };
}
