import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { statusHooks } from '../../src/lib/status-hook.js';

function withFile(fn) {
    const dir = mkdtempSync(join(tmpdir(), 'status-hook-'));
    try { return fn(join(dir, 'status.json')); } finally { rmSync(dir, { recursive: true, force: true }); }
}

function fire(file, event, input = {}) {
    const [entry] = statusHooks(file)[event];
    const run = spawnSync('sh', ['-c', entry.hooks[0].command], { input: JSON.stringify({ hook_event_name: event, ...input }), encoding: 'utf-8' });
    assert.equal(run.status, 0, run.stderr);
    assert.equal(run.stdout, '', 'a UserPromptSubmit hook\'s stdout would go into the worker\'s context');
}

const read = (file) => JSON.parse(readFileSync(file, 'utf-8'));

test('a prompt writes working, the end of the turn idle, a permission prompt blocked with its message', () => withFile((file) => {
    fire(file, 'UserPromptSubmit', { prompt: 'new-message:pm' });
    assert.equal(read(file).state, 'working');
    fire(file, 'Notification', { notification_type: 'permission_prompt', message: 'Claude needs your permission to use Bash' });
    assert.deepEqual({ ...read(file), updated_at: undefined }, { state: 'blocked', reason: 'Claude needs your permission to use Bash', by: 'hook', updated_at: undefined });
    fire(file, 'Stop');
    const idle = read(file);
    assert.deepEqual([idle.state, idle.reason, idle.by], ['idle', undefined, 'hook'], 'the hook\'s own blocked is cleared');
    assert.ok(!Number.isNaN(Date.parse(idle.updated_at)), idle.updated_at);
}));

test('a turn ended by an API error is blocked with the error text; one ended by Esc is idle', () => withFile((file) => {
    fire(file, 'UserPromptSubmit');
    fire(file, 'StopFailure', { error: 'rate_limit', last_assistant_message: 'API Error: Rate limit reached' });
    assert.deepEqual([read(file).state, read(file).reason, read(file).turn_error], ['blocked', 'API Error: Rate limit reached', true]);
    fire(file, 'UserPromptSubmit');
    assert.deepEqual([read(file).state, read(file).turn_error], ['working', undefined], 'the next turn clears it');
    fire(file, 'StopFailure', { error: 'server_error' });
    assert.equal(read(file).reason, 'server_error');
    fire(file, 'Interrupt', { source: 'user', reason: 'stop' });
    assert.equal(read(file).state, 'idle');
}));

test('a subagent ended by an API error leaves the working worker\'s state', () => withFile((file) => {
    fire(file, 'UserPromptSubmit');
    fire(file, 'StopFailure', { agent_id: 'a1', agent_type: 'general-purpose', error: 'unknown', last_assistant_message: 'API Error: 400' });
    assert.equal(read(file).state, 'working');
    fire(file, 'Notification', { agent_id: 'a1', notification_type: 'permission_prompt', message: 'Claude needs your permission to use Bash' });
    assert.equal(read(file).state, 'blocked', 'its permission prompt waits on the user all the same');
}));

test('the Notification hook is only for prompts that wait on the user, not the idle reminder of every wait', () => {
    const [{ matcher }] = statusHooks('/s/status.json').Notification;
    const types = matcher.split('|');
    assert.ok(types.includes('permission_prompt'));
    assert.ok(!types.includes('idle_prompt'));
});

test('done, failed and a blocked the worker wrote stay until the worker writes over them', () => withFile((file) => {
    for (const mine of [{ state: 'done' }, { state: 'failed', reason: 'tests' }, { state: 'blocked', reason: 'no network' }]) {
        writeFileSync(file, JSON.stringify(mine));
        fire(file, 'UserPromptSubmit');
        fire(file, 'Notification', { notification_type: 'permission_prompt', message: 'x' });
        fire(file, 'Stop');
        assert.deepEqual(read(file), mine);
    }
    writeFileSync(file, JSON.stringify({ state: 'idle' }));
    fire(file, 'UserPromptSubmit');
    assert.equal(read(file).state, 'working', 'idle and working are the hooks\' to replace');
}));

test('a broken file is replaced; a file that cannot be written never fails the turn', () => withFile((file) => {
    writeFileSync(file, '{not json');
    fire(file, 'Stop');
    assert.equal(read(file).state, 'idle');
    fire(join(file, 'no-such-dir', 'status.json'), 'Stop');
}));
