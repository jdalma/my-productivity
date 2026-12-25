/**
 * What the CLI prints reaches a reader that is slow to take it, whole, and the exit code is the command's. A child's
 * stdout holds only so much (on macOS 8192 bytes under Node 22, 65536 under Node 26), and the rest is lost if the
 * process ends before it is taken.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'child_process';
import { once } from 'events';
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { text } from 'stream/consumers';
import { fileURLToPath } from 'url';

const MY_TEAM = fileURLToPath(new URL('../../bin/my-team', import.meta.url));

function setup(t) {
    const base = mkdtempSync(join(tmpdir(), 'mt-output-'));
    t.after(() => rmSync(base, { recursive: true, force: true }));
    const env = { ...process.env, MY_TEAM_STATE_ROOT_BASE: base };
    for (const k of ['MY_TEAM_WORKER', 'OMC_TEAM_WORKER', 'MY_TEAM_STATE_ROOT', 'TMUX', 'TMUX_PANE']) delete env[k];
    return { base, env };
}

/** The same run with its output in files, which take every byte at once. */
function toFiles({ base, env }, args) {
    const paths = ['out', 'err'].map((f) => join(base, f));
    const fds = paths.map((p) => openSync(p, 'w'));
    const { status } = spawnSync(process.execPath, [MY_TEAM, ...args], { env, cwd: base, stdio: ['ignore', ...fds] });
    fds.forEach(closeSync);
    const [out, err] = paths.map((p) => readFileSync(p, 'utf-8'));
    return { status, out, err };
}

test('help, and a refusal, reach a reader that takes them late, to the last byte', async (t) => {
    const ctx = setup(t);
    const long = 'n'.repeat(100_000);   // more than any of them holds; the help is more than Node 22's
    const cases = [
        { args: ['api', '--help'], status: 0, big: ['out'] },
        { args: ['api', 'help'], status: 0, big: ['out'] },
        { args: ['api'], status: 1, big: ['err'] },
        { args: ['api', 'board-status', '--input', JSON.stringify({ team_name: 'none', [long]: 1 }), '--json'], status: 1, big: ['out', 'err'] },
        { args: [`--${long}`], status: 1, big: ['err'] },
    ];
    const children = cases.map(({ args }) => spawn(process.execPath, [MY_TEAM, ...args], { env: ctx.env, cwd: ctx.base, stdio: ['ignore', 'pipe', 'pipe'] }));
    // This process reads nothing while it is blocked, so each child fills its pipe and gets the time to end too early.
    // On a slower machine the test only sees less: it never fails for want of time.
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 1500);
    const got = await Promise.all(children.map(async (child) => {
        const [out, err, [status]] = await Promise.all([text(child.stdout), text(child.stderr), once(child, 'close')]);
        return { status, out, err };
    }));
    cases.forEach(({ args, status, big }, i) => {
        const name = args.join(' ').slice(0, 40);
        const whole = toFiles(ctx, args);
        for (const f of big) assert.ok(whole[f].length > 8192, `${name}: std${f} is more than it holds (${whole[f].length})`);
        assert.deepEqual([got[i].out.length, got[i].err.length], [whole.out.length, whole.err.length], name);
        assert.deepEqual(got[i], { ...whole, status }, name);
    });
});

test('a reader that leaves early changes neither the exit code nor what the other stream says', async (t) => {
    const ctx = setup(t);
    for (const args of [['api', '--help'], ['--version'], ['shutdown', '--team', 'none']]) {
        const whole = toFiles(ctx, args);
        for (const left of [['stdout'], ['stderr'], ['stdout', 'stderr']]) {
            const child = spawn(process.execPath, [MY_TEAM, ...args], { env: ctx.env, cwd: ctx.base, stdio: ['ignore', 'pipe', 'pipe'] });
            for (const name of left) child[name].destroy();
            const read = async (name) => (left.includes(name) ? null : text(child[name]));
            const [out, err, [status]] = await Promise.all([read('stdout'), read('stderr'), once(child, 'close')]);
            assert.deepEqual({ status, out: out ?? whole.out, err: err ?? whole.err }, whole, `${args.join(' ')}, ${left} closed`);
        }
    }
});

test('the exit code: 0 for help and the version, 1 for what is not known or refused', (t) => {
    const ctx = setup(t);
    for (const [status, ...args] of [
        [0, '--help'], [0, 'help'], [0, '--version'], [0, 'start', '--help'], [0, 'api', 'board-land', '--help'],
        [1], [1, '--nope'], [1, 'nope'], [1, 'api', 'nope'], [1, 'start', '--nope'], [1, 'shutdown'],
        [1, 'shutdown', '--team', 'none'], [1, 'api', 'board-status', '--input', '{"team_name":"none"}', '--json'],
    ]) assert.equal(toFiles(ctx, args).status, status, args.join(' '));
});
