import { readFileSync } from 'fs';

import { atomicWriteJson } from './lib/fs-utils.js';
import { statusToWrite } from './lib/status-hook.js';

function option(name) {
    const k = process.argv.indexOf(name);
    return k >= 0 ? process.argv[k + 1] : undefined;
}

const file = option('--file');
const state = option('--state');
let input = {};
try { input = JSON.parse(readFileSync(0, 'utf-8')); } catch {}
let current = null;
try { current = JSON.parse(readFileSync(file, 'utf-8')); } catch {}

// prints nothing: a UserPromptSubmit hook's stdout would go into the worker's context
const reason = state === 'blocked' ? input.message ?? input.last_assistant_message ?? input.error : null;
const failed = input.hook_event_name === 'StopFailure';
const next = statusToWrite(current, state, reason, new Date().toISOString(), failed);
// an agent_id: a subagent failed, and the worker's own turn goes on
if (next && !(failed && input.agent_id)) {
    try { atomicWriteJson(file, next); } catch {}
}
