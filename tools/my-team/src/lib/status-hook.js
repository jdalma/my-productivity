import { fileURLToPath } from 'url';

import { shellQuote } from './worker-guard.js';

const HOOK = fileURLToPath(new URL('../worker-status-hook.js', import.meta.url));

// idle_prompt is left out: it fires 60 seconds into every ordinary wait for the next prompt
export const WAITING_NOTIFICATIONS = 'permission_prompt|elicitation_dialog|elicitation_url_dialog';

// `|| true`: an exit 2 from a Stop or UserPromptSubmit hook would hold the turn
export function statusHooks(statusPath) {
    const entry = (state) => ({
        hooks: [{ type: 'command', command: ['node', shellQuote(HOOK), '--file', shellQuote(statusPath), '--state', state].join(' ') + ' || true' }],
    });
    return {
        UserPromptSubmit: [entry('working')],
        Stop: [entry('idle')],
        Notification: [{ matcher: WAITING_NOTIFICATIONS, ...entry('blocked') }],
    };
}

export function statusToWrite(current, state, reason, now) {
    if (current?.state === 'done' || current?.state === 'failed') return null;
    if (current?.state === 'blocked' && current.by !== 'hook') return null;
    return { state, ...(reason ? { reason } : {}), updated_at: now, by: 'hook' };
}
