/**
 * `my-team api doc-path` [mutating: makes the folder] — where a team document of a kind goes, so every worker
 * writes a kind to the same folder under ~/.my-team/docs/<team>/ (the folder sits next to the sessions folder, so
 * MY_TEAM_STATE_ROOT_BASE moves it too). The team needs no manifest: a session outside a team uses it too.
 *
 * Input:  { team_name, kind, task?, slug? }
 *   ticket   task, slug   tickets/<task>-<slug>.md
 *   report   task         reports/<task>-<k>.md          k: one more than the largest number a file of the task has
 *   review   task         reviews/<task>-review-<k>.md   k: the same
 *   analysis slug         analysis/<date>-<slug>.md      date: today, local
 *   closeout slug         closeouts/<date>-<slug>.md     slug: <worker>-DONE or <worker>-RESUME
 *   notes    slug?        notes/<slug>.md, or the folder notes/ without a slug
 * Output: { ok, kind, path } path is absolute. The folder is made; the file is the caller's to write, so a second
 * call before it is written gives the same path.
 */

import { existsSync, mkdirSync, readdirSync } from 'fs';
import { dirname, join } from 'path';

import { refuseOutsider } from '../../board/compose.js';
import { BoardError, DOC_DIRS, TASK_ID } from '../../board/core/rules.js';
import { getDocsDir } from '../../lib/state-root.js';
import { validateTeamName } from '../../lib/team-name.js';

const invalid = (message) => { throw new BoardError('invalid', message); };
const numbered = (stem) => ({ task }, dir) => {
    const re = new RegExp(`^${task.replaceAll('.', '\\.')}-${stem}(\\d+)\\.md$`);
    const used = existsSync(dir) ? readdirSync(dir).map((f) => Number(re.exec(f)?.[1] ?? 0)) : [];
    return `${task}-${stem}${Math.max(0, ...used) + 1}.md`;
};
const dated = ({ slug }) => {
    const d = new Date();
    const two = (n) => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())}-${slug}.md`;
};
const KINDS = {
    ticket: { needs: ['task', 'slug'], file: ({ task, slug }) => `${task}-${slug}.md` },
    report: { needs: ['task'], file: numbered('') },
    review: { needs: ['task'], file: numbered('review-') },
    analysis: { needs: ['slug'], file: dated },
    closeout: { needs: ['slug'], file: dated },
    notes: { needs: [], file: ({ slug }) => (slug ? `${slug}.md` : '') },
};
// what a part of a file name may be: the caller's text never names another folder
const PARTS = {
    task: [TASK_ID, `a task id (T12): ${TASK_ID}`],
    slug: [/^[^\s/\\.][^\s/\\]*$/, 'a file name part: no space or slash, no leading dot'],
};

export function runApiDocPath(input = {}, env = process.env) {
    if (!input.team_name) invalid('team_name is required');
    try { validateTeamName(input.team_name); } catch (err) { invalid(err.message); }
    refuseOutsider(env, input.team_name);
    const kind = Object.hasOwn(KINDS, input.kind) ? KINDS[input.kind] : invalid(`kind is one of ${Object.keys(KINDS).join(', ')}`);
    for (const [name, [re, what]] of Object.entries(PARTS)) {
        if (input[name] == null && kind.needs.includes(name)) invalid(`${name} is required for kind ${input.kind}`);
        if (input[name] != null && !(typeof input[name] === 'string' && re.test(input[name]))) invalid(`${name} is ${what}`);
    }
    const dir = join(getDocsDir(input.team_name), DOC_DIRS[input.kind]);
    const path = join(dir, kind.file(input, dir));
    mkdirSync(input.kind === 'notes' && !input.slug ? path : dirname(path), { recursive: true });
    return { ok: true, kind: input.kind, path };
}
