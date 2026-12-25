/** `my-team api board-status` — the whole board, or one task's family (T63d; docs/board.md, Commands). */

import { paneStates, refuseOutsider, withBoard } from '../../board/compose.js';
import { status } from '../../board/core/queries.js';
import { BoardError } from '../../board/core/rules.js';

export function runApiBoardStatus(input = {}, env = process.env) {
    refuseOutsider(env, input.team_name);
    if (input.open !== undefined && typeof input.open !== 'boolean') throw new BoardError('invalid', 'open must be true or false');
    return withBoard(input.team_name, async ({ store, roster, manifest }) => ({
        ok: true,
        ...(await status(store, roster, { task: input.task, open: input.open, pane: input.task ? {} : await paneStates(manifest) })),
    }));
}
