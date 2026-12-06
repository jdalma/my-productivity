/**
 * `my-team api doc-format` [pure] — the format a report, a ticket or a decision is written in (src/formats/<kind>.md),
 * so every team's workers write the same sections in the same order. It reads no team: the format is my-team's own.
 *
 * Input:  { kind }   report (a task that lands commits) | document (a document task's report) | ticket | decision
 * Output: { ok, kind, format } format is the Markdown text of the format.
 */

import { readFileSync } from 'fs';

import { BoardError } from '../../board/core/rules.js';

const KINDS = ['report', 'document', 'ticket', 'decision'];

export function runApiDocFormat(input = {}) {
    if (!KINDS.includes(input.kind)) throw new BoardError('invalid', `kind is one of ${KINDS.join(', ')}`);
    return { ok: true, kind: input.kind, format: readFileSync(new URL(`../../formats/${input.kind}.md`, import.meta.url), 'utf-8') };
}
