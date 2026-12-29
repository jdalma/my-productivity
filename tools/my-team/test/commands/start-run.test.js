/**
 * A whole `my-team start` with the tmux side stubbed: what is on disk when, what a start that fails or is
 * interrupted leaves behind, two starts at once, and what --continue says about the last run.
 * Pane ids are ones no test server has: the calls start makes past the stubs find no pane.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';

import { runSolo } from '../../src/commands/solo.js';
import { runStart } from '../../src/commands/start.js';
import { ASKS_TRUST } from '../../src/lib/tmux-session.js';

const pane = (i) => `%${90001 + i}`;

function setup(t, { team = 'demo-team', workers = [{ name: 'pm' }, { name: 'dev' }], ...extra } = {}) {
    const base = realpathSync(mkdtempSync(join(tmpdir(), 'my-team-run-')));
    const stateRoot = join(base, team);
    const config = join(base, 'config.json');
    const full = workers.map((w) => ({ agent_type: 'claude', cwd: tmpdir(), ...w }));
    writeFileSync(config, JSON.stringify({ team_name: team, state_root: stateRoot, detached: true, workers: full, ...extra }));
    process.env.MY_TEAM_STATE_ROOT_BASE = base;
    const saved = { log: console.log, warn: console.warn, error: console.error };
    const out = [];
    for (const k of Object.keys(saved)) console[k] = (...a) => { out.push(a.join(' ')); };
    t.after(() => {
        Object.assign(console, saved);
        delete process.env.MY_TEAM_STATE_ROOT_BASE;
        delete process.env.MY_TEAM_STATE_ROOT;
        rmSync(base, { recursive: true, force: true });
    });
    const killed = [];
    const deps = {
        listPanes: async () => [],
        createTeamSession: async (name, specs) => ({
            sessionName: `my-team-${name}-abc1:0`, sessionMode: 'detached-session', leaderPaneId: '%90000',
            workerPanes: specs.map((w, i) => ({ name: w.name, paneId: pane(i) })),
        }),
        killTeamSession: async (session, paneIds) => { killed.push([session, paneIds]); },
        spawnWorkerInPane: async () => true,
        waitForPaneReady: async () => true,
        sendToWorker: async () => ({ sent: true }),
    };
    return { base, stateRoot, config, out, killed, deps };
}

const manifestOf = (stateRoot) => JSON.parse(readFileSync(join(stateRoot, 'manifest.json'), 'utf-8'));
const names = (dir) => readdirSync(dir).filter((n) => n !== 'config.json').sort();

/** A stopped run's state: its manifest with `workers`, and `unread` messages in dev's mailbox. */
function lastRun(stateRoot, { workers = ['pm', 'dev'], mail = {} } = {}) {
    mkdirSync(join(stateRoot, 'mailbox'), { recursive: true });
    writeFileSync(join(stateRoot, 'manifest.json'), JSON.stringify({
        team_name: 'demo-team', state_root: stateRoot, session_name: 'my-team-demo-team-old1:0', session_mode: 'detached-session',
        leader_pane: '%1', started_at: '2026-11-21T00:00:00.000Z', workers: workers.map((name, i) => ({ name, pane_id: `%${i + 2}` })),
    }));
    for (const [name, n] of Object.entries(mail)) {
        writeFileSync(join(stateRoot, 'mailbox', `${name}.json`), JSON.stringify({ schema_version: 3,
            inbox: Object.fromEntries(Array.from({ length: n }, (_, i) => [`m${i}`, { message_id: `m${i}`, body: 'x' }])), sent_pending: {},
        }));
    }
}

test('the manifest keeps what a restart needs of each worker: deny, extra_prompt, env and long_lived', async (t) => {
    const { config, stateRoot, deps } = setup(t, { workers: [
        { name: 'pm' },
        { name: 'dev', deny: ['repo-write', 'push'], extra_prompt: 'Read only.\nSecond line.', env: { A: '1' }, long_lived: true },
    ] });
    await runStart({ config }, deps);
    const [pm, dev] = manifestOf(stateRoot).workers;
    assert.deepEqual([dev.deny, dev.extra_prompt, dev.env, dev.long_lived], [['push', 'repo-write'], 'Read only.\nSecond line.', { A: '1' }, true]);
    assert.deepEqual([pm.deny, pm.extra_prompt, pm.env, pm.long_lived], [[], '', {}, false]);
});

test('the manifest keeps the purpose a solo session was opened for, and has none without one', async (t) => {
    const { stateRoot, deps } = setup(t);
    await runSolo([], { name: 'demo-team', purpose: 'Find out why\nsearch is slow' }, deps);
    assert.equal(manifestOf(stateRoot).purpose, 'Find out why\nsearch is slow');
    await runSolo([], { name: 'demo-team', continue: true, purpose: ' \n ' }, deps);
    assert.equal('purpose' in manifestOf(stateRoot), false);
});

test('the manifest names every worker before the first CLI is launched', async (t) => {
    const { config, stateRoot, deps } = setup(t);
    const seen = [];
    await runStart({ config }, { ...deps, spawnWorkerInPane: async () => { seen.push(manifestOf(stateRoot).workers.map((w) => [w.name, w.pane_id])); return true; } });
    assert.deepEqual(seen[0], [['pm', pane(0)], ['dev', pane(1)]]);
});

test('a start that stops while it launches a worker leaves a manifest that shutdown can use', async (t) => {
    const { config, stateRoot, deps } = setup(t);
    await assert.rejects(runStart({ config }, { ...deps, spawnWorkerInPane: async () => { throw new Error('lost server'); } }), /lost server/);
    assert.equal(manifestOf(stateRoot).session_name, 'my-team-demo-team-abc1:0');
});

test('a start whose panes cannot be made leaves the previous state where it was', async (t) => {
    const { base, config, stateRoot, deps } = setup(t);
    lastRun(stateRoot, { mail: { dev: 1 } });
    const before = readFileSync(join(stateRoot, 'manifest.json'), 'utf-8');
    await assert.rejects(runStart({ config }, { ...deps, createTeamSession: async () => { throw new Error('no space for new pane'); } }), /no space/);
    assert.deepEqual(names(base), ['demo-team'], 'nothing moved to .bak, no lock left');
    assert.equal(readFileSync(join(stateRoot, 'manifest.json'), 'utf-8'), before);
});

test('a start that cannot move the previous state aside closes the panes it made', async (t) => {
    const { config, stateRoot, killed, deps } = setup(t);
    lastRun(stateRoot);
    await assert.rejects(runStart({ config }, { ...deps, prepareStateRoot: async () => { throw new Error('EXDEV'); } }), /EXDEV/);
    assert.deepEqual(killed, [['my-team-demo-team-abc1:0', [pane(0), pane(1)]]]);
    assert.equal(manifestOf(stateRoot).session_name, 'my-team-demo-team-old1:0');
});

for (const signal of ['SIGINT', 'SIGTERM']) {
    test(`${signal} while the panes are made: they are closed, and the previous state and no lock are left`, async (t) => {
        const { base, config, stateRoot } = setup(t);
        lastRun(stateRoot);
        const start = JSON.stringify(new URL('../../src/commands/start.js', import.meta.url).href);
        const r = spawnSync(process.execPath, ['--input-type=module', '-e', `
            import { setTimeout as sleep } from 'node:timers/promises';
            const { runStart } = await import(${start});
            await runStart({ config: ${JSON.stringify(config)} }, {
                listPanes: async () => [],
                createTeamSession: async () => {
                    process.kill(process.pid, '${signal}');
                    await sleep(200);
                    return { sessionName: 's:0', sessionMode: 'detached-session', leaderPaneId: '%90000', workerPanes: [{ paneId: '%90001' }, { paneId: '%90002' }] };
                },
                killTeamSession: async (session) => { console.log('killed ' + session); },
                spawnWorkerInPane: async () => { console.log('launched'); return true; },
            }).catch((err) => { console.log(err.message); });
        `], { encoding: 'utf-8', timeout: 60_000 });
        assert.match(r.stdout, /killed s:0/, r.stderr);
        assert.match(r.stdout, new RegExp(`interrupted \\(${signal}\\)`));
        assert.doesNotMatch(r.stdout, /launched/);
        assert.deepEqual(names(base), ['demo-team']);
        assert.equal(manifestOf(stateRoot).session_name, 'my-team-demo-team-old1:0');
    });
}

test('two starts of one team at once: one runs, the other is refused as already running', async (t) => {
    const { base, config, deps } = setup(t);
    let sessions = 0;
    let panes = [];
    const slow = {
        ...deps,
        listPanes: async () => panes,
        createTeamSession: async (...a) => {
            sessions++;
            await new Promise((r) => setTimeout(r, 50));
            const s = await deps.createTeamSession(...a);
            panes = [{ session: s.sessionName.split(':')[0], paneId: pane(0), worker: 'pm' }];
            return s;
        },
    };
    const results = await Promise.allSettled([runStart({ config }, slow), runStart({ config }, slow)]);
    assert.deepEqual(results.map((r) => r.status).sort(), ['fulfilled', 'rejected']);
    // control-tower tells this refusal from a failure by these words (teamAlreadyRuns)
    assert.match(results.find((r) => r.status === 'rejected').reason.message, /is already running/);
    assert.equal(sessions, 1);
    assert.deepEqual(names(base), ['demo-team'], 'no lock left');
});

test('a lock left by a start that was killed does not stop the next one', async (t) => {
    const { base, config, deps } = setup(t);
    const { pid } = spawnSync(process.execPath, ['-e', '']);
    writeFileSync(join(base, 'demo-team.start.lock'), `${pid}:x`);
    await runStart({ config }, deps);
    assert.deepEqual(names(base), ['demo-team']);
});

test('--continue without a previous state says so, and names the newest backup that holds one', async (t) => {
    for (const empty of [false, true]) await t.test(empty ? 'an empty folder' : 'no folder', async (t) => {
        const { base, config, stateRoot, out, deps } = setup(t);
        for (const [stamp, manifest] of [['20261101-000000000', true], ['20261201-000000000', true], ['20261202-000000000', false]]) {
            mkdirSync(`${stateRoot}.${stamp}.bak`);
            if (manifest) writeFileSync(join(`${stateRoot}.${stamp}.bak`, 'manifest.json'), '{}');
        }
        mkdirSync(`${stateRoot}.bak`);
        writeFileSync(join(`${stateRoot}.bak`, 'manifest.json'), '{}');
        if (empty) mkdirSync(stateRoot);
        await runStart({ config, continue: true }, deps);
        const line = out.find((l) => l.includes('no previous state'));
        assert.ok(line?.includes(join(base, 'demo-team.20261201-000000000.bak')), out.join('\n'));
    });
});

test('--continue after new starts that were stopped halfway names the backup with the last used run', async (t) => {
    const { base, config, stateRoot, out, deps } = setup(t);
    lastRun(stateRoot);
    writeFileSync(join(stateRoot, 'events.jsonl'), '{}\n');
    const stopped = () => assert.rejects(runStart({ config }, { ...deps, spawnWorkerInPane: async () => { throw new Error('stopped'); } }), /stopped/);
    await stopped();
    const [backup] = names(base).filter((n) => n.endsWith('.bak'));
    await stopped();
    assert.equal(names(base).filter((n) => n.endsWith('.bak')).length, 2, 'the newer backup is of the first stopped start');
    out.length = 0;
    await runStart({ config, continue: true }, deps);
    assert.equal(out.filter((l) => l.includes(join(base, backup))).length, 1, out.join('\n'));

    // a run that was used is what --continue is for: its older backups are no news
    writeFileSync(join(stateRoot, 'events.jsonl'), '{}\n');
    out.length = 0;
    await runStart({ config, continue: true }, deps);
    assert.deepEqual(out.filter((l) => l.includes('.bak')), []);
});

test('--continue names the workers only the last run had, with their unread mail, in one line', async (t) => {
    const { config, stateRoot, out, deps } = setup(t);
    lastRun(stateRoot, { workers: ['pm', 'dev', 'added', 'other'], mail: { added: 2, dev: 1 } });
    await runStart({ config, continue: true }, deps);
    const lines = out.filter((l) => l.includes('added'));
    assert.equal(lines.length, 1, out.join('\n'));
    assert.match(lines[0], /added \(2 unread\), other \(0 unread\)/);
    assert.doesNotMatch(lines[0], /\bdev\b/);
});

test('--continue with the same workers, and a new start, name nobody', async (t) => {
    const { config, stateRoot, out, deps } = setup(t);
    lastRun(stateRoot);
    await runStart({ config, continue: true }, deps);
    lastRun(stateRoot, { workers: ['pm', 'dev', 'added'] });
    await runStart({ config }, deps);
    assert.deepEqual(out.filter((l) => l.includes('unread')), []);
});

test('a team starts while a team whose name goes on from its own runs; its own session still refuses it', async (t) => {
    const { config, deps } = setup(t, { team: 'shop' });
    const up = (session) => ({ ...deps, listPanes: async () => [{ session, paneId: '%1', worker: 'x1' }] });
    await assert.rejects(runStart({ config, dryRun: true }, up('my-team-shop-mpzgst8p')), /already running/);
    assert.equal((await runStart({ config, dryRun: true }, up('my-team-shop-payment-mpzgst8p'))).dryRun, true);
});

test('--dry-run shows each worker\'s deny rules', async (t) => {
    const { config, out, deps } = setup(t, { workers: [{ name: 'pm' }, { name: 'dev', deny: ['push'] }] });
    await runStart({ config, dryRun: true }, deps);
    const plan = JSON.parse(out.find((l) => l.startsWith('{')));
    assert.deepEqual(plan.workers.map((w) => w.deny), [[], ['push']]);
    assert.equal(existsSync(join(plan.state_root)), false);
});

test('a start names each worker whose claude asks whether to trust its folder, and the pane to answer in', async (t) => {
    const { config, out, deps } = setup(t);
    await runStart({ config }, { ...deps, sendToWorker: async (_s, id) => (id === pane(1) ? { sent: false, typed: false, refused: ASKS_TRUST } : { sent: true }) });
    const said = out.filter((l) => l.includes('trust'));
    assert.equal(said.length, 1);
    assert.match(said[0], new RegExp(`'dev'.*pane ${pane(1)}.*${tmpdir()}`));
    assert.doesNotMatch(out.join('\n'), /NOT delivered/, 'the notice comes by itself: nothing for the user to type');
});

test('a team started under MY_TEAM_STATE_ROOT_BASE: its workers are told that base', async (t) => {
    const { base, config, deps } = setup(t);
    const envs = [];
    await runStart({ config }, { ...deps, spawnWorkerInPane: async (_s, _p, launch) => { envs.push(launch.envVars); return true; } });
    assert.deepEqual(envs.map((e) => e.MY_TEAM_STATE_ROOT_BASE), [base, base]);
});
