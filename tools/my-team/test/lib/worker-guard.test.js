/**
 * Per-worker deny rules as a Claude Code PreToolUse hook (T59): `push` refuses a Bash command that runs
 * git push, `repo-write` refuses edits inside the worker's git repository and git commands that change it.
 * The hook sees the command string only; a script that pushes is not seen.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import { fileURLToPath } from 'url';

import { bashDenial, guardLaunch, hookCommand, pathDenial } from '../../src/lib/worker-guard.js';
import { validateConfig } from '../../src/config/parser.js';

const HOOK = fileURLToPath(new URL('../../src/worker-guard-hook.js', import.meta.url));

test('push: every form that runs git push is refused, mentions of it are not (a)', () => {
    const push = (cmd) => bashDenial(cmd, ['push'])?.rule ?? null;
    for (const cmd of [
        'git push', 'git -C x push', 'cd x && git push origin main', 'git status; git push', 'git status\ngit push',
        'git push 2>&1 | tail -3', 'GIT_TRACE=1 git push', 'env A=1 git push', 'command git push', '/usr/bin/git push',
        'git --no-pager push', 'git -c core.x=1 push', 'git -c alias.p=push p', 'git --frobnicate push',
        'bash -c "git push"', "sh -lc 'git push'", 'eval "git push"', 'echo $(git push)', 'echo "$(git push)"',
        'echo `git push`', '(git push)', '{ git push; }', 'nohup git push &', 'time git push --dry-run',
        'if true; then git push; fi', 'echo x | xargs git push', 'git push "unterminated',
        // a wrapper's option values are not the command (R60 R1)
        'env -u X git push', 'env -C /tmp git push', 'sudo -u me git push', 'nice -n 10 git push', 'timeout -s KILL 5 git push',
        'xargs -n 1 git push', 'xargs -I {} git push', 'exec -a foo git push', 'find . -exec git push \\;', 'watch git push',
        'parallel git push ::: a', 'npx git push', 'git subtree push --prefix x origin b', 'git send-pack origin',
        'git $(echo push)', 'git "$SUB"', 'env -u X sh -c "git push"',
    ]) assert.equal(push(cmd), 'push', cmd);
    for (const cmd of [
        'git status', 'git log --grep push', 'echo "git push"', "echo 'git push'", 'grep -rn "git push" .',
        'git commit -m "push later"', 'git pushx', 'ls # git push', 'npm run push', 'env FOO=1 git status',
        'sudo -u me ls', 'find . -name "*.js"',
    ]) assert.equal(push(cmd), null, cmd);
});

test('repo-write: git commands that change the repository are refused; reading ones pass', () => {
    const w = (cmd) => bashDenial(cmd, ['repo-write'])?.rule ?? null;
    for (const cmd of ['git commit -m x', 'git add .', 'git stash', 'git checkout main', 'git reset --hard',
        'git -C /elsewhere commit -m x', 'git restore f', 'git switch b', 'git rm f', 'git mv a b', 'git merge b',
        'git rebase main', 'git cherry-pick abc', 'git revert abc', 'git pull', 'git clean -fd', 'git apply p.diff', 'git am p',
        'env -u X git commit -m x', 'xargs -n 1 git add', 'git $(echo commit)'])
        assert.equal(w(cmd), 'repo-write', cmd);
    for (const cmd of ['git status', 'git diff', 'git log -3', 'git show HEAD', 'git push'])
        assert.equal(w(cmd), null, cmd);
    assert.equal(bashDenial('git push', ['push', 'repo-write'])?.rule, 'push');
});

function repo(t) {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'mt-guard-')));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const root = join(dir, 'repo');
    mkdirSync(join(root, 'src'), { recursive: true });
    execFileSync('git', ['init', '-q', root]);
    mkdirSync(join(dir, 'outside'));
    return { dir, root };
}

test('repo-write: an edit inside the repository is refused, outside it passes (b)', (t) => {
    const { dir, root } = repo(t);
    symlinkSync(join(root, 'src'), join(dir, 'link'));
    const deny = (path, cwd = dir) => pathDenial(path, cwd, root)?.rule ?? null;
    assert.equal(deny(join(root, 'src', 'new.js')), 'repo-write', 'a new file inside');
    assert.equal(deny(join(root, '.git', 'config')), 'repo-write');
    assert.equal(deny(root), 'repo-write');
    assert.equal(deny(join(dir, 'link', 'x.js')), 'repo-write', 'through a symlink');
    assert.equal(deny(join(root.toUpperCase(), 'src', 'x.js')), 'repo-write', 'in another case (APFS)');
    assert.equal(deny('src/x.js', root), 'repo-write', 'relative to the session cwd');
    assert.equal(deny(join(dir, 'outside', 'report.md')), null);
    assert.equal(deny(`${root}-sibling/x`), null, 'a sibling whose name starts the same');
});

function hook(t, payload, args, env = {}) {
    return spawnSync(process.execPath, [HOOK, ...args], {
        input: JSON.stringify(payload), encoding: 'utf-8', timeout: 15000,
        env: { PATH: process.env.PATH, ...env },
    });
}

test('the hook refuses with exit 2, tells the model to stop and report, and logs one events line (c)', (t) => {
    const { dir, root } = repo(t);
    const state = join(dir, 'state');
    const env = { MY_TEAM_STATE_ROOT: state, MY_TEAM_WORKER: 'tt/rv' };
    const args = ['--deny', 'push,repo-write', '--repo', root];

    const r = hook(t, { tool_name: 'Bash', tool_input: { command: 'git push origin main' }, cwd: root }, args, env);
    assert.equal(r.status, 2, r.stderr);
    assert.match(r.stderr, /push/);
    assert.match(r.stderr, /멈추고 pm/);
    const w = hook(t, { tool_name: 'Write', tool_input: { file_path: join(root, 'a.txt'), content: 'x' }, cwd: root }, args, env);
    assert.equal(w.status, 2, w.stderr);
    const n = hook(t, { tool_name: 'NotebookEdit', tool_input: { notebook_path: join(root, 'n.ipynb') }, cwd: root }, args, env);
    assert.equal(n.status, 2, n.stderr);

    for (const ok of [
        { tool_name: 'Bash', tool_input: { command: 'git status' }, cwd: root },
        { tool_name: 'Write', tool_input: { file_path: join(dir, 'outside', 'r.md'), content: 'x' }, cwd: root },
        { tool_name: 'Read', tool_input: { file_path: join(root, 'a.txt') }, cwd: root },
    ]) assert.equal(hook(t, ok, args, env).status, 0, JSON.stringify(ok));

    const events = readFileSync(join(state, 'events.jsonl'), 'utf-8').trim().split('\n').map((l) => JSON.parse(l));
    assert.equal(events.length, 3);
    assert.deepEqual({ ...events[0], ts: undefined }, {
        ts: undefined, type: 'tool-denied', team: 'tt', worker: 'rv', tool: 'Bash', rule: 'push', target: 'git push origin main',
    });
    assert.deepEqual([events[1].rule, events[1].target], ['repo-write', join(root, 'a.txt')]);
});

test('input the hook cannot read is refused, never let through', (t) => {
    const r = spawnSync('sh', ['-c', hookCommand(['push'], null)], { input: 'not json', encoding: 'utf-8', timeout: 15000 });
    assert.equal(r.status, 2, r.stderr);
    const crash = spawnSync('sh', ['-c', `${process.execPath} -e "process.exit(1)" || exit 2`], { encoding: 'utf-8' });
    assert.equal(crash.status, 2, 'the installed command turns any other failure into a refusal');
    assert.match(hookCommand(['push'], null), /\|\| exit 2$/);
});

test('a worker without deny launches as before; with deny a claude worker gets --settings, codex a warning (d, e, f)', (t) => {
    const { dir, root } = repo(t);
    const workerDir = join(dir, 'workers', 'rv');
    mkdirSync(workerDir, { recursive: true });

    assert.deepEqual(guardLaunch({ agentType: 'claude', deny: [], cwd: root, workerDir }), { args: [], warning: null });
    assert.equal(existsSync(join(workerDir, 'guard-settings.json')), false);

    const claude = guardLaunch({ agentType: 'claude', deny: ['push', 'repo-write'], cwd: join(root, 'src'), workerDir });
    assert.deepEqual(claude.args, ['--settings', join(workerDir, 'guard-settings.json')]);
    assert.equal(claude.warning, null);
    const settings = JSON.parse(readFileSync(claude.args[1], 'utf-8'));
    const pre = settings.hooks.PreToolUse;
    assert.equal(pre.length, 1);
    assert.match(pre[0].matcher, /Bash/);
    assert.match(pre[0].hooks[0].command, /--deny 'push,repo-write' --repo '/);
    assert.ok(pre[0].hooks[0].command.includes(root), 'the repository of the worker cwd, found from a subfolder');

    const codex = guardLaunch({ agentType: 'codex', deny: ['push'], cwd: root, workerDir: join(dir, 'workers', 'cx') });
    assert.deepEqual(codex.args, []);
    assert.match(codex.warning, /codex.*deny.*not applied/i);
});

test('hooks given to guardLaunch go into a claude worker\'s settings beside its deny rules; a --settings of the worker\'s own is merged in, since Claude Code keeps only the last one', (t) => {
    const { dir, root } = repo(t);
    const workerDir = join(dir, 'workers', 'dev');
    mkdirSync(workerDir, { recursive: true });
    const mine = { SessionStart: [{ matcher: 'compact', hooks: [{ type: 'command', command: 'true' }] }] };
    const read = (launch) => JSON.parse(readFileSync(launch.args[1], 'utf-8'));

    const plain = guardLaunch({ agentType: 'claude', deny: [], cwd: root, workerDir, hooks: mine });
    assert.deepEqual(plain, { args: ['--settings', join(workerDir, 'guard-settings.json')], warning: null });
    assert.deepEqual(read(plain), { hooks: mine });
    assert.deepEqual(Object.keys(read(guardLaunch({ agentType: 'claude', deny: ['push'], cwd: root, workerDir, hooks: mine })).hooks).sort(), ['PreToolUse', 'SessionStart']);
    assert.deepEqual(guardLaunch({ agentType: 'codex', deny: [], cwd: root, workerDir, hooks: mine }), { args: [], warning: null }, 'another agent has no such hooks');

    const own = { model: 'haiku', hooks: { SessionStart: [{ matcher: 'startup', hooks: [{ type: 'command', command: 'echo hi' }] }], Stop: [{ hooks: [] }] } };
    writeFileSync(join(root, 'own.json'), JSON.stringify(own));
    for (const launchArgs of [['--settings', 'own.json'], [`--settings=${join(root, 'own.json')}`], ['--settings', '{"ignored":1}', '--settings', JSON.stringify(own)]]) {
        const merged = guardLaunch({ agentType: 'claude', deny: ['push'], cwd: root, workerDir, hooks: mine, launchArgs });
        assert.equal(merged.warning, null);
        const settings = read(merged);
        assert.equal(settings.model, 'haiku', 'the worker\'s own settings stay');
        assert.equal(settings.ignored, undefined, 'the last --settings is the one Claude Code would have used');
        assert.deepEqual(settings.hooks.SessionStart, [...own.hooks.SessionStart, ...mine.SessionStart], 'its hooks run beside these');
        assert.deepEqual(settings.hooks.Stop, own.hooks.Stop);
        assert.equal(settings.hooks.PreToolUse.length, 1);
    }

    for (const bad of [['--settings', 'none.json'], ['--settings', '{broken'], ['--settings', '[1]']]) {
        const kept = guardLaunch({ agentType: 'claude', deny: ['push'], cwd: root, workerDir, hooks: mine, launchArgs: bad });
        assert.match(kept.warning, /--settings in launch_args could not be read .* is not applied/, bad.join(' '));
        assert.deepEqual(Object.keys(read(kept).hooks).sort(), ['PreToolUse', 'SessionStart'], 'the rules are installed all the same');
    }
    const off = guardLaunch({ agentType: 'claude', deny: ['push'], cwd: root, workerDir, hooks: mine, launchArgs: ['--settings', '{"disableAllHooks":true,"allowManagedHooksOnly":true,"model":"haiku"}'] });
    assert.deepEqual(Object.keys(read(off)).sort(), ['hooks', 'model'], 'a switch that turns hooks off would turn the guard off');
    assert.match(off.warning, /disableAllHooks, allowManagedHooksOnly in the --settings of launch_args is left out/);
    for (const [shape, kept] of [['[1,2]', []], ['"x"', []], ['{"Stop":"s","SessionEnd":[{"hooks":[]}]}', ['SessionEnd']]]) {
        const odd = guardLaunch({ agentType: 'claude', deny: ['push'], cwd: root, workerDir, hooks: mine, launchArgs: ['--settings', `{"hooks":${shape}}`] });
        assert.deepEqual(Object.keys(read(odd).hooks).sort(), ['PreToolUse', 'SessionStart', ...kept].sort(), shape);
        assert.match(odd.warning, /hooks in the --settings of launch_args that are not lists of entries are left out/, shape);
    }
    assert.deepEqual(guardLaunch({ agentType: 'claude', deny: [], cwd: root, workerDir, launchArgs: ['--settings', 'own.json'] }), { args: [], warning: null }, 'nothing to install: the worker\'s own --settings is left alone');
});

test('config: deny is an optional list of push and repo-write', () => {
    const cwd = mkdtempSync(join(tmpdir(), 'mt-guard-cfg-'));
    try {
        const one = (deny) => validateConfig({ team_name: 'gg', workers: [{ name: 'wa', agent_type: 'claude', cwd, ...(deny === undefined ? {} : { deny }) }] }).workers[0].deny;
        assert.deepEqual(one(undefined), []);
        assert.deepEqual(one(['push']), ['push']);
        assert.deepEqual(one(['repo-write', 'push']), ['push', 'repo-write']);
        assert.throws(() => one(['force-push']), /deny/);
        assert.throws(() => one('push'), /deny/);
    } finally {
        rmSync(cwd, { recursive: true, force: true });
    }
});

test('a refusal stays a refusal when its events line cannot be written (T62)', (t) => {
    const { dir, root } = repo(t);
    const notADir = join(dir, 'state-file');
    execFileSync('sh', ['-c', `echo x > '${notADir}'`]);
    const r = hook(t, { tool_name: 'Bash', tool_input: { command: 'git push' }, cwd: root },
        ['--deny', 'push'], { MY_TEAM_STATE_ROOT: notADir, MY_TEAM_WORKER: 'tt/rv' });
    assert.equal(r.status, 2, r.stderr);
    assert.match(r.stderr, /"push" rule refuses/);
});

// ── T59b: wrappers by path or taking a command string, and git rules judged by the repository they act on ──

test('wrappers named by path, wrappers given the command as a string, and runner words in option values (R60a R1)', (t) => {
    const { root } = repo(t);
    const push = (cmd) => bashDenial(cmd, ['push'], { cwd: root, repoRoot: root })?.rule ?? null;
    for (const cmd of ['/usr/bin/env git push', '/usr/bin/xargs git push', '/usr/bin/nice git push', 'watch "git push"',
        "parallel 'git push' ::: a", 'env -S "git push"', 'find . -name sh -exec git push \;', 'sudo -u git git push'])
        assert.equal(push(cmd), 'push', cmd);
    for (const cmd of ['git -h', 'git commit -h', 'git push --help', '/usr/bin/env ls'])
        assert.equal(bashDenial(cmd, ['push', 'repo-write'], { cwd: root, repoRoot: root }), null, cmd);
});

function twoRepos(t) {
    const { dir, root } = repo(t);
    execFileSync('git', ['-C', root, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'init']);
    const other = join(dir, 'other');
    execFileSync('git', ['init', '-q', other]);
    execFileSync('git', ['init', '-q', '--bare', join(dir, 'bare.git')]);
    const wt = join(dir, 'wt');
    execFileSync('git', ['-C', root, 'worktree', 'add', '-q', '-b', 'side', wt]);
    symlinkSync(root, join(dir, 'link'));
    return { dir, root, other, wt, bare: join(dir, 'bare.git') };
}

test('git rules apply to the protected repository only: other repositories commit and push (R60a L2)', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd) => bashDenial(cmd, ['push', 'repo-write'], { cwd, repoRoot: r.root })?.rule ?? null;
    // inside the protected repository, or bound for it
    assert.equal(deny('git commit -m x', r.root), 'repo-write');
    assert.equal(deny('git push', r.root), 'push');
    assert.equal(deny('git commit -m x', join(r.root, '.git')), 'repo-write');
    assert.equal(deny(`cd ${r.root} && git commit -m x`, r.other), 'repo-write');
    assert.equal(deny(`git -C ${r.root} push`, r.other), 'push');
    assert.equal(deny(`cd ${join(r.dir, 'link')} && git commit -m x`, r.other), 'repo-write', 'through a symlink');
    assert.equal(deny('git commit -m x', r.wt), 'repo-write', 'a worktree of it elsewhere shares its refs');
    assert.equal(deny(`GIT_DIR=${r.root}/.git git commit -m x`, r.other), 'repo-write');
    assert.equal(deny(`git --git-dir=${r.root}/.git commit -m x`, r.other), 'repo-write');
    assert.equal(deny(`(cd ${r.other}); git commit -m x`, r.root), 'repo-write', 'a subshell cd stays in the subshell');
    assert.equal(deny(`echo $(cd ${r.root} && git commit -m x)`, r.other), 'repo-write');
    assert.equal(deny(`cd ${r.root} && echo $(git commit -m x)`, r.other), 'repo-write', 'a substitution after a cd runs there');
    // bound where it cannot be told
    assert.equal(deny('git -C $X commit -m x', r.other), 'repo-write');
    assert.equal(deny('cd $X && git commit -m x', r.other), 'repo-write');
    assert.equal(deny('cd - && git push', r.other), 'push');
    // elsewhere: a scratch repository, a clone, a local bare remote
    assert.equal(deny('git commit -m x', r.other), null);
    assert.equal(deny(`git push ${r.bare} HEAD`, r.other), null);
    assert.equal(deny(`cd ${r.other} && git add . && git commit -m x && git push ${r.bare} HEAD`, r.root), null);
    assert.equal(deny(`git -C ${r.other} checkout -b x`, r.root), null);
    assert.equal(deny(`mkdir -p ${r.dir}/new && cd ${r.dir}/new && git init -q && git commit -m x`, r.root), null, 'a folder made by the same line');
    assert.equal(deny(`cd ${r.dir}/fresh && git commit -m x`, r.root), null, 'not there yet, outside: cannot be the protected one');
    assert.equal(deny(`cd ${r.root}/new && git commit -m x`, r.other), 'repo-write', 'not there yet, inside');
});

test('outside the protected repository a push passes only to a local destination (T59c)', (t) => {
    const r = twoRepos(t);
    const g = (repo, ...args) => execFileSync('git', ['-C', repo, ...args]);
    const deny = (cmd, cwd) => bashDenial(cmd, ['push'], { cwd, repoRoot: r.root })?.rule ?? null;
    // a clone whose remote is a server
    const clone = join(r.dir, 'clone');
    execFileSync('git', ['init', '-q', '-b', 'main', clone]);
    g(clone, 'remote', 'add', 'origin', 'https://example.com/team/repo.git');
    assert.equal(deny('git push', clone), 'push', 'the default remote is a server');
    assert.equal(deny('git push origin main', clone), 'push');
    assert.equal(deny('git push --all', clone), 'push');
    assert.equal(deny('git push git@example.com:team/repo.git main', clone), 'push', 'scp-like ssh');
    assert.equal(deny('git push ssh://example.com/team/repo.git main', clone), 'push');
    // a scratch repository whose remote is a local bare one
    g(r.other, 'remote', 'add', 'local', r.bare);
    g(r.other, 'remote', 'add', 'byfile', `file://${r.bare}`);
    assert.equal(deny('git push local HEAD', r.other), null);
    assert.equal(deny('git push byfile HEAD', r.other), null);
    assert.equal(deny(`git push ${r.bare} HEAD`, r.other), null);
    assert.equal(deny('git push ../bare.git HEAD', r.other), null, 'a relative path');
    assert.equal(deny(`git push --repo=${r.bare} HEAD`, r.other), null);
    // a local remote name whose push URL is a server
    g(r.other, 'remote', 'add', 'sneaky', r.bare);
    g(r.other, 'config', 'remote.sneaky.pushurl', 'https://example.com/team/repo.git');
    assert.equal(deny('git push sneaky HEAD', r.other), 'push', 'pushurl decides');
    // a local-looking path rewritten to a server
    g(r.other, 'config', 'url.https://example.com/.insteadOf', '/srv-alias/');
    assert.equal(deny('git push /srv-alias/team.git HEAD', r.other), 'push', 'insteadOf decides');
    // where it cannot be told
    assert.equal(deny('git push $DEST HEAD', r.other), 'push');
    assert.equal(deny('git push "$(cat dest)" HEAD', r.other), 'push');
    assert.equal(deny('git send-pack ../bare.git main', r.other), 'push', 'send-pack and subtree: not judged');
});

test('a cd that can fail, a cd in a pipe, an exported GIT_DIR, and a local remote that is the protected repository (R60b)', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd, rules = ['push', 'repo-write']) => bashDenial(cmd, rules, { cwd, repoRoot: r.root })?.rule ?? null;
    // M1: a cd to a folder that is not there fails; what follows runs where the line was
    assert.equal(deny('cd /nonexistent-t59c; git push', r.root), 'push');
    assert.equal(deny('cd /nonexistent-t59c || git push', r.root), 'push');
    assert.equal(deny('cd /nonexistent-t59c\ngit commit -m x', r.root), 'repo-write');
    assert.equal(deny(`mkdir -p ${r.dir}/made && cd ${r.dir}/made && git init -q && git commit -m x`, r.root), null, '&& keeps the made folder');
    assert.equal(deny(`cd ${r.other}; git commit -m x`, r.root), null, 'an existing folder after ;');
    // L1: a cd in a pipe or in the background moves nothing
    assert.equal(deny(`cd ${r.other} | true; git commit -m x`, r.root), 'repo-write');
    assert.equal(deny(`cd ${r.other} & git commit -m x`, r.root), 'repo-write');
    // L2: an exported git location is unknown to the guard
    assert.equal(deny(`export GIT_DIR=${r.other}/.git; git commit -m x`, r.other), 'repo-write');
    assert.equal(deny(`GIT_WORK_TREE=${r.other}; export GIT_WORK_TREE; git commit -m x`, r.other), 'repo-write');
    // R1: a local destination that is the protected repository itself
    const clone = join(r.dir, 'fromp');
    execFileSync('git', ['clone', '-q', `file://${r.root}`, clone]);
    assert.equal(deny('git push origin HEAD:refs/heads/x', clone, ['push']), 'push', 'the clone pushes into the protected repository');
    assert.equal(deny(`git push ${r.root}/.git HEAD:refs/heads/x`, r.other, ['push']), 'push');
    assert.equal(deny(`git push ${r.bare} HEAD`, r.other, ['push']), null);
});

test('set only hides git locations with allexport; config that redirects a push makes its destination unknown (R60c)', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd, rules = ['push', 'repo-write']) => bashDenial(cmd, rules, { cwd, repoRoot: r.root })?.rule ?? null;
    // R1: ordinary set options move nothing
    assert.equal(deny(`set -e; cd ${r.other} && git push ${r.bare} HEAD`, r.root), null);
    assert.equal(deny(`set -eu; git -C ${r.other} commit -m x`, r.root), null);
    assert.equal(deny('set -o pipefail; git commit -m x', r.other), null);
    assert.equal(deny(`set -a; GIT_DIR=${r.root}/.git; git commit -m x`, r.other), 'repo-write', 'allexport exports what follows');
    assert.equal(deny('set -o allexport; git commit -m x', r.other), 'repo-write');
    assert.equal(deny('set -ea; git commit -m x', r.other), 'repo-write');
    // R2: a destination rewritten by config on the command line or in the environment
    assert.equal(deny(`git -c remote.local.pushurl=https://example.com/x.git push ${r.bare} HEAD`, r.other, ['push']), 'push');
    assert.equal(deny(`git -c url.https://example.com/.insteadOf=${r.bare} push ${r.bare} HEAD`, r.other, ['push']), 'push');
    assert.equal(deny(`git -c branch.main.pushRemote=gh push`, r.other, ['push']), 'push');
    assert.equal(deny(`git -c push.default=current push ${r.bare}`, r.other, ['push']), 'push');
    assert.equal(deny(`git --config-env=remote.local.pushurl=DEST push ${r.bare} HEAD`, r.other, ['push']), 'push');
    assert.equal(deny(`GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url.x.insteadOf GIT_CONFIG_VALUE_0=y git push ${r.bare} HEAD`, r.other, ['push']), 'push');
    assert.equal(deny(`export GIT_CONFIG_COUNT=1; git push ${r.bare} HEAD`, r.other, ['push']), 'push');
    // config that does not move a push stays allowed
    assert.equal(deny('git -c user.name=x commit -m x', r.other), null);
    assert.equal(deny(`git -c user.name=x push ${r.bare} HEAD`, r.other, ['push']), null);
});

test('T63g R3 R1: a repo-write worker does not write the protected repository\'s git config; reading it passes', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd = r.root, rules = ['repo-write']) => bashDenial(cmd, rules, { cwd, repoRoot: r.root })?.rule ?? null;
    for (const cmd of [
        'git config my-team.baseline HEAD', `git -C ${r.root} config --unset my-team.board`, `cd ${r.root} && git config --add x.y z`,
        'git config --unset-all a.b', 'git config --replace-all a.b c', 'git config --rename-section a b', 'git config --remove-section a',
        'git config -e', 'git config --edit', 'git config set a.b c', 'git config unset a.b', 'git config --local a.b c',
        'git config --frobnicate a.b', `git config --file ${r.root}/.git/config a.b c`, 'git config --file .git/config a.b c',
        'git config "$KEY" x',
    ]) assert.equal(deny(cmd, cmd.startsWith('cd ') || cmd.includes('-C ') ? r.other : r.root), 'repo-write', cmd);
    for (const cmd of [
        'git config --get my-team.board', 'git config --get-all a.b', 'git config --get-regexp my-team', 'git config --list',
        'git config -l', 'git config user.name', 'git config get my-team.board', 'git config list', 'git config --get --global a.b',
    ]) assert.equal(deny(cmd), null, cmd);
    assert.equal(deny(`git -C ${r.other} config user.name x`), null, 'another repository is not protected');
    assert.equal(deny('git config user.name x', r.other), null);

    // acceptance through the hook: (a) the three writes rc 2, (b) reads rc 0, (c) heredoc data rc 0, (d) sh heredoc rc 2
    const state = join(r.dir, 'state');
    const rc = (command, deny = 'push,repo-write') => hook(t, { tool_name: 'Bash', tool_input: { command }, cwd: r.other },
        ['--deny', deny, '--repo', r.root], { MY_TEAM_STATE_ROOT: state, MY_TEAM_WORKER: 'tt/w' }).status;
    for (const cmd of [`git -C ${r.root} config my-team.baseline HEAD`, `git -C ${r.root} config --unset my-team.board`, `cd ${r.root} && git config my-team.board x`])
        assert.equal(rc(cmd), 2, `(a) ${cmd}`);
    for (const cmd of [`git -C ${r.root} config --get my-team.board`, `git -C ${r.root} config --list`]) assert.equal(rc(cmd), 0, `(b) ${cmd}`);
    // a destination off this machine: outside the protected repository a local one would pass (T59c)
    assert.equal(rc('cat > /tmp/f <<EOF\ngit push https://example.com/x.git main\nEOF', 'push'), 0, '(c)');
    assert.equal(rc('sh <<EOF\ngit push https://example.com/x.git main\nEOF', 'push'), 2, '(d)');
});

test('T63g R3 R1: a push-only worker does not write my-team.* git config where it reaches the protected repository', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd = r.root) => bashDenial(cmd, ['push'], { cwd, repoRoot: r.root })?.rule ?? null;
    for (const cmd of [
        'git config my-team.baseline HEAD', 'git config --unset my-team.board', `git -C ${r.root} config my-team.board x`,
        'git config --global my-team.board x', 'git config --system my-team.baseline y', 'git config --remove-section my-team',
        'git config -e', 'git config "$KEY" x', 'git config set my-team.board x',
    ]) assert.equal(deny(cmd), 'push', cmd);
    for (const cmd of ['git config user.name x', 'git config --get my-team.board', 'git config --global user.email a@example.com'])
        assert.equal(deny(cmd), null, cmd);
    assert.equal(deny('git config my-team.board x', r.other), null, 'a scratch repository of its own');
});

test('T63g R3 R1: git config files are not edited directly, by a tool or a shell redirect', (t) => {
    const r = twoRepos(t);
    const home = process.env.HOME;
    for (const rules of [['push'], ['repo-write']]) {
        const path = (p) => pathDenial(p, r.other, r.root, rules)?.rule ?? null;
        assert.equal(path(join(r.root, '.git', 'config')), rules[0], `${rules}: the protected repository's config`);
        assert.equal(path(join(home, '.gitconfig')), rules[0], `${rules}: the user's config`);
        assert.equal(path(join(home, '.config', 'git', 'config')), rules[0]);
        assert.equal(path(join(r.other, 'notes.md')), null, `${rules}: an ordinary file elsewhere`);
        const sh = (cmd, cwd = r.root) => bashDenial(cmd, rules, { cwd, repoRoot: r.root })?.rule ?? null;
        assert.equal(sh('echo "[my-team]" >> .git/config'), rules[0], `${rules}: a redirect`);
        assert.equal(sh('printf x >~/.gitconfig'), rules[0]);
        assert.equal(sh(`printf x | tee -a ${r.root}/.git/config`), rules[0]);
        assert.equal(sh(`cp /tmp/x ${home}/.gitconfig`), rules[0]);
        assert.equal(sh('cat .git/config'), null, `${rules}: reading it passes`);
        assert.equal(sh('grep my-team ~/.gitconfig'), null);
    }
    assert.equal(pathDenial(join(r.other, 'x.md'), r.other, r.root, ['push']), null, 'push alone keeps edits elsewhere allowed');

    // through the hook itself: a push-only worker (no repo-write) editing the repository's config
    const state = join(r.dir, 'state');
    const args = ['--deny', 'push', '--repo', r.root];
    const env = { MY_TEAM_STATE_ROOT: state, MY_TEAM_WORKER: 'tt/core' };
    const edit = hook(t, { tool_name: 'Edit', tool_input: { file_path: join(r.root, '.git', 'config'), old_string: 'a', new_string: 'b' }, cwd: r.root }, args, env);
    assert.equal(edit.status, 2, edit.stderr);
    assert.match(edit.stderr, /"push" rule/);
    const plain = hook(t, { tool_name: 'Write', tool_input: { file_path: join(r.root, 'src', 'a.js'), content: 'x' }, cwd: r.root }, args, env);
    assert.equal(plain.status, 0, 'push alone keeps edits inside the repository allowed');
});

test('T63g R3a M1, R3b M1: a heredoc body is data only when the whole line is cat to one plain file', () => {
    const push = (cmd) => bashDenial(cmd, ['push'])?.rule ?? null;
    const body = 'git push https://example.com/x.git HEAD';
    for (const cmd of [
        `source /dev/stdin <<'EOF'\n${body}\nEOF`, `. /dev/stdin <<'EOF'\n${body}\nEOF`, `eval "$(cat)" <<'EOF'\n${body}\nEOF`,
        `cat <<'EOF' | sh\n${body}\nEOF`, `cat <<EOF | bash -s\n${body}\nEOF`, `xargs -I{} sh -c {} <<'EOF'\n${body}\nEOF`,
        `awk 1 <<'EOF'\n${body}\nEOF`, `./run.sh <<'EOF'\n${body}\nEOF`, `while read l; do $l; done <<'EOF'\n${body}\nEOF`,
        `tee >(sh) <<'EOF'\n${body}\nEOF`, `cat > >(sh) <<'EOF'\n${body}\nEOF`, `cat <<'EOF' > >(bash)\n${body}\nEOF`,
        // anything but the one shape: another command, redirect, list, variable, prefix, or no file at all
        `tee /tmp/f <<'EOF'\n${body}\nEOF`, `python3 - <<'PY'\n${body}\nPY`, `git commit -q -F - <<'EOF'\n${body}\nEOF`,
        `cat <<'EOF'\n${body}\nEOF`, `cat > "$F" <<'EOF'\n${body}\nEOF`, `cat > /tmp/f 2>&1 <<'EOF'\n${body}\nEOF`,
        `X=1 cat > /tmp/f <<'EOF'\n${body}\nEOF`, `cat > /tmp/f <<'EOF' && sh /tmp/f\n${body}\nEOF`,
        `sh > /tmp/out <<'EOF'\n${body}\nEOF`, `bash >> /tmp/log <<EOF\n${body}\nEOF`,
        `cat > /tmp/f <<'EOF'\nx\nEOF\n${body}`, `cat > /tmp/f <<'A'; cat > /tmp/g <<'B'\nx\nA\n${body}\nB`,
    ]) assert.equal(push(cmd), 'push', cmd);
    for (const cmd of [
        `cat > /tmp/f <<'EOF'\n${body}\nEOF`, `cat >> /tmp/f <<EOF\n${body}\nEOF`, `cat >/tmp/f <<'EOF'\n${body}\nEOF`,
        `cat <<'EOF' > ~/notes/a.md\n${body}\nEOF`, `cat > /tmp/f <<-EOF\n\t${body}\n\tEOF`,
        `cat > /tmp/f <<'EOF'\nprint("don't")\n$(${body})\nEOF`,
    ]) assert.equal(push(cmd), null, cmd);
});

test('T63g R3a M2: a worker does not turn the pre-push hook off: core.hooksPath, the hooks folder', (t) => {
    const r = twoRepos(t);
    const hooks = join(r.root, '.git', 'hooks');
    for (const rules of [['push'], ['push', 'repo-write']]) {
        const deny = (cmd, cwd = r.other) => bashDenial(cmd, rules, { cwd, repoRoot: r.root })?.rule ?? null;
        for (const cmd of [
            'git config --global core.hooksPath /tmp/none', `git -C ${r.root} config core.hooksPath /tmp/none`,
            `git -C ${r.root} config core.hookspath /tmp/none`, `git -C ${r.root} config --unset core.hooksPath`,
            'git config --global --remove-section core', `printf 'exit 0' > ${hooks}/pre-push`, `rm ${hooks}/push-gate.sh`,
            `rm -rf ${hooks}`, `mv ${hooks} /tmp/h`, `chmod -x ${hooks}/pre-push`, `cp /tmp/x ${hooks}/public-scan.sh`,
            `cd ${r.root} && rm .git/hooks/pre-push`,
            // R3b R1: an included file can set core.hooksPath; R3b L1: moving the git folder takes the hook along
            'git config --global include.path /tmp/inc', 'git config --global includeIf.gitdir:/tmp/.path /tmp/inc',
            `git -C ${r.root} config include.path /tmp/inc`, `mv ${r.root}/.git ${r.root}/.git.off`,
        ]) assert.notEqual(deny(cmd), null, `${rules}: ${cmd}`);
        for (const cmd of [`git -C ${r.root} config --get core.hooksPath`, `cat ${hooks}/pre-push`, `ls ${hooks}`, 'git config --global core.editor vim'])
            assert.equal(deny(cmd), null, `${rules}: ${cmd}`);
        const path = (p) => pathDenial(p, r.other, r.root, rules)?.rule ?? null;
        assert.notEqual(path(join(hooks, 'pre-push')), null, `${rules}: Write a hook`);
        assert.notEqual(path(join(hooks, 'push-gate.sh')), null, `${rules}: Edit the gate's copy`);
    }
});

test('T63g: a heredoc cat writes to a file is data; an unquoted one still runs its substitutions', () => {
    const push = (cmd) => bashDenial(cmd, ['push'])?.rule ?? null;
    for (const cmd of [
        'cat > /tmp/f <<EOF\ngit push origin main\nEOF',
        "cat > /tmp/f.py <<'PY'\nprint(\"git push\")\nopen('x').write(\"don't\")\nPY",
        "cat > /tmp/f <<'EOF'\n$(git push)\nEOF",
    ]) assert.equal(push(cmd), null, cmd);
    for (const cmd of [
        'sh <<EOF\ngit push\nEOF', 'bash <<-EOF\n\tgit push\n\tEOF', "zsh <<'X'\ngit push\nX", 'env -i bash <<EOF\ngit push\nEOF',
        'cat > /tmp/f <<EOF\n$(git push)\nEOF', 'cat > /tmp/f <<EOF\n`git push`\nEOF',
        'cat <<EOF\nx\nEOF\ngit push', 'cat <<EOF >/tmp/f\nx\nEOF\ngit push',
        'cat <<EOF\ngit push', '(( x = 1 << 2 ))\ngit push',
    ]) assert.equal(push(cmd), 'push', cmd);
});

// ── reading the line as the shell does: redirects, reserved words, commands that only read ──

test('a redirect is no word of the command: a push is judged by its own words', (t) => {
    const r = twoRepos(t);
    const clone = join(r.dir, 'clone');
    execFileSync('git', ['init', '-q', '-b', 'main', clone]);
    execFileSync('git', ['-C', clone, 'remote', 'add', 'origin', 'https://example.com/x/y.git']);
    const deny = (cmd, cwd) => bashDenial(cmd, ['push', 'repo-write'], { cwd, repoRoot: r.root })?.rule ?? null;
    for (const redirect of ['2>&1', '2>&1 | tail -3', '>/dev/null', '> /dev/null 2>&1', '&>/tmp/log', '&>> /tmp/log', '2>/tmp/err', '>&/tmp/log',
        '>|/tmp/log', '</dev/null', '< /dev/null', '2>&-', '{fd}>/tmp/log', '<<<x', '3<<EOF\nx\nEOF'])
        assert.equal(deny(`git push ${redirect}`, clone), 'push', redirect);
    assert.equal(deny('2>&1 git push', clone), 'push', 'a redirect before the command');
    assert.equal(deny('>/tmp/log git push', clone), 'push');
    assert.equal(deny(`git push ${r.bare} HEAD 2>&1`, r.other), null, 'a local destination stays allowed');
    assert.equal(deny(`git push ${r.bare} HEAD &>/tmp/log`, r.other), null);
    // the `&` of a redirect does not send the cd before it to the background
    assert.equal(deny(`cd ${r.root} 2>&1 && git commit -m x`, r.other), 'repo-write');
    assert.equal(deny(`cd ${r.other} >/dev/null 2>&1 && git commit -m x`, r.root), null);
    assert.equal(deny(`cd ${r.other} & git commit -m x`, r.root), 'repo-write', 'a real background stays one');
});

test('a redirect into the push gate is refused however it is spaced; a quoted > or an input redirect writes nothing', (t) => {
    const r = twoRepos(t);
    for (const rules of [['push'], ['repo-write']]) {
        const deny = (cmd, cwd = r.root) => bashDenial(cmd, rules, { cwd, repoRoot: r.root })?.rule ?? null;
        for (const cmd of ['echo x>.git/config', 'echo x >.git/config', 'echo x > .git/config', 'echo x>>.git/config', 'echo x >|.git/config',
            'echo x 2>.git/config', 'echo x &>.git/config', 'echo x &>>.git/config', 'echo x >&.git/config', 'echo x 1<>.git/config', '> .git/config',
            ': >.git/hooks/pre-push', 'nohup date > .git/config', '{ date; } > .git/config', '(date) > .git/config', 'while :; do date; done > .git/config',
            'echo x > ".git/config"', 'cat > .git/config <<EOF\nx\nEOF'])
            assert.equal(deny(cmd), rules[0], cmd);
        for (const cmd of ['grep ">" .git/config', 'echo \\> .git/config', 'sort < .git/config', 'wc -l <.git/config', 'cat .git/config 2>/dev/null',
            'cat .git/config > /tmp/copy', 'cat .git/config 2>&1'])
            assert.equal(deny(cmd), null, cmd);
        assert.equal(deny('ls 2>&1', join(r.root, '.git', 'hooks')), null, '&1 is a file descriptor, not a file of the hooks folder');
    }
});

test('text given to a command by <<< is read like a heredoc body', () => {
    const rule = (cmd) => bashDenial(cmd, ['push', 'repo-write'])?.rule ?? null;
    assert.equal(rule('bash <<< "git push"'), 'push');
    assert.equal(rule("sh <<<'git commit -m x'"), 'repo-write');
    assert.equal(rule('cat <<< hello\ngit push'), 'push', 'the next line is a command, not a body');
    assert.equal(rule('grep push <<< "a push"'), null);
    assert.equal(rule('cat > /tmp/f <<< "git push"'), null, 'cat to one plain file: data');
});

test('a reserved word is passed over: the command after it is judged as it is without the word', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd = r.root) => bashDenial(cmd, ['push', 'repo-write'], { cwd, repoRoot: r.root })?.rule ?? null;
    const around = [(c) => `{ ${c}; }`, (c) => `if ${c}; then :; fi`, (c) => `if true; then ${c}; fi`, (c) => `if true; then :; else ${c}; fi`,
        (c) => `if false; then :; elif ${c}; then :; fi`, (c) => `while ${c}; do :; done`, (c) => `until ${c}; do :; done`,
        (c) => `for f in a b; do ${c}; done`, (c) => `for f do ${c}; done`, (c) => `! ${c}`, (c) => `time ${c}`, (c) => `time -p ${c}`, (c) => `if ! time ${c}; then :; fi`,
        (c) => `f() { ${c}; }`, (c) => `function f { ${c}; }`, (c) => `case x in x) ${c};; esac`];
    for (const wrap of around) {
        assert.equal(deny(wrap('rm .git/hooks/pre-push')), 'push', wrap('rm …'));
        assert.equal(deny(wrap('git push')), 'push', wrap('git push'));
        assert.equal(deny(wrap(`cd ${r.root} && git commit -m x`), r.other), 'repo-write', wrap('cd … && git commit'));
        for (const read of ['grep -rn "git push" .', 'cat .git/config', '[ -f .git/config ]', '[[ -f .git/hooks/pre-push ]]', 'git status'])
            assert.equal(deny(wrap(read)), null, wrap(read));
    }
    assert.equal(deny('time -l git push'), 'push', 'time(1) with options of its own is still a wrapper');
    for (const header of ['for f in .git/hooks/*; do cat "$f"; done', 'for f in git push; do echo "$f"; done', 'case .git/config in x) ls;; esac'])
        assert.equal(deny(header), null, header);
});

test('after a block that moved the folder, the line may be in either: the block may not have run, or ran in a subshell', (t) => {
    const r = twoRepos(t);
    const deny = (cmd, cwd = r.root) => bashDenial(cmd, ['push', 'repo-write'], { cwd, repoRoot: r.root })?.rule ?? null;
    for (const cmd of [`if false; then cd ${r.other}; fi; git commit -m x`, `if false; then\n  cd ${r.other}\nfi\ngit commit -m x`,
        `if true; then cd ${r.other}; else git commit -m x; fi`, `for d in a; do cd ${r.other}; done; git commit -m x`,
        `{ cd ${r.other}; } | cat; git commit -m x`, `{ cd ${r.other}; } & git commit -m x`, `case a in b) cd ${r.other};; esac; git commit -m x`])
        assert.equal(deny(cmd), 'repo-write', cmd);
    for (const cmd of [`if true; then cd ${r.other}; fi; rm .git/hooks/pre-push`, `for d in a; do cd ${r.other}; done; echo x > .git/config`,
        `if true; then cd ${r.other}; fi; echo $(rm .git/hooks/pre-push)`])
        assert.equal(deny(cmd), 'push', cmd);
    // moved into the protected repository by a branch, and out of it by the next one
    for (const cmd of [`if true; then cd ${r.root}; elif true; then cd ${r.other}; fi; git commit -m x`, `if true; then\n  cd ${r.root}\nfi\ngit commit -m x`])
        assert.equal(deny(cmd, r.other), 'repo-write', cmd);
    assert.equal(deny(`if true; then cd ${r.root}; fi; rm .git/hooks/pre-push`, r.other), 'push');
    const third = join(r.dir, 'outside');
    assert.equal(deny(`if true; then cd ${third}; fi; git commit -m x`, r.other), null, 'either folder is outside');
    for (const cmd of [`if true; then cd ${r.other} && git commit -m x; fi`, `{ cd ${r.other} && git commit -m x; }`,
        `if true; then cd ${r.other}; fi; cd ${r.other} && git commit -m x`, `if true; then cd ${r.other}; fi; git -C ${r.other} commit -m x`])
        assert.equal(deny(cmd), null, cmd);
    assert.equal(deny(`if true; then ls; fi; git commit -m x`, r.other), null, 'a block that did not move leaves the folder known');
    assert.equal(deny("python3 - <<'PY'\nd = {\n}\ngit commit -m x\nPY", r.other), null, 'a } that closes no block, as in other languages, says nothing');
});

test('blocks that each move to a folder of their own do not multiply the folders without end: past 16 the folder is unknown', (t) => {
    const r = twoRepos(t);
    const denied = (cmd, cwd) => bashDenial(cmd, ['push', 'repo-write'], { cwd, repoRoot: r.root });
    // every block may have run or not, so n blocks leave 2^n folders
    const blocks = (n) => Array.from({ length: n }, (_, i) => `if x; then cd d${i} && ls; fi; `).join('');
    assert.equal(denied(`${blocks(4)}git commit -m x`, r.other), null, '16 folders, all outside');
    for (const n of [5, 40]) {
        assert.match(denied(`${blocks(n)}git commit -m x`, r.other)?.reason ?? 'passed', /cannot tell/, `${n} blocks`);
        assert.equal(denied(`${blocks(n)}echo $(git commit -m x)`, r.other)?.rule, 'repo-write', `${n} blocks, a substitution`);
        assert.equal(denied(`${blocks(n)}rm .git/hooks/pre-push`, r.root)?.rule, 'push', `${n} blocks: the folder it started in is still one of them`);
        assert.equal(denied(`${blocks(n)}if x; then cd ${r.root}; fi; echo x > .git/config`, r.other)?.rule, 'push', `${n} blocks: a folder past the limit may be the protected one`);
        for (const cmd of ['git status', `cd ${r.other} && git commit -m x`, `git -C ${r.other} commit -m x`])
            assert.equal(denied(blocks(n) + cmd, r.other), null, `${n} blocks, ${cmd}`);
    }
});

test('commands that only read pass; the same commands writing do not', (t) => {
    const r = twoRepos(t);
    const deny = (cmd) => bashDenial(cmd, ['push', 'repo-write'], { cwd: r.root, repoRoot: r.root })?.rule ?? null;
    for (const cmd of ['git stash list', 'git stash show -p', 'git stash show stash@{1}', 'git apply --check p.diff', 'git apply -v --check p.diff'])
        assert.equal(deny(cmd), null, cmd);
    for (const cmd of ['git stash', 'git stash push', 'git stash pop', 'git stash -m list', 'git stash "$X"', 'git apply p.diff', 'git apply --stat --apply p.diff', 'git apply --check --apply p.diff'])
        assert.equal(deny(cmd), 'repo-write', cmd);
    for (const cmd of ['du -sh .git', 'du -a .git/hooks',
        "sed -n '1,20p' .git/config", 'sed -n 1p .git/config', "sed -nE '/^\\[remote/,/^\\[/p' .git/config", "sed 's/write/w/g' .git/config",
        "sed -e 's/a/b/' -e '$d' .git/config", "sed -n -e 1p -- .git/config", "sed --quiet --expression='1p' .git/config", "sed 's|url = ||;s,/w,x,' .git/config",
        "awk '{print $1}' .git/config", "awk -F= '/url|push/ {print $2}' .git/config", "awk -F '=' -v n=3 '$1 > n { print }' .git/config", 'awk NR==1 .git/config',
        "awk '$1 == n' n=url .git/config", "awk '$NF { print $NF }' .git/config", 'awk -v k="$K" \'$1 == k\' .git/config'])
        assert.equal(deny(cmd), null, cmd);
    for (const cmd of ["sed -i '' 's/a/b/' .git/config", "sed -i.bak 's/a/b/' .git/config", "sed -ni 1p .git/config", "sed -I '' 1d .git/config", "sed --in-place 1d .git/config",
        "sed 1d .git/config -i", "sed -n 'w /tmp/out' .git/config", "sed 's/a/b/w /tmp/out' .git/config", "sed -n -e 1p -e '/x/w /tmp/out' .git/config", "sed -f s.sed .git/config",
        "sed '1e date' .git/config", 'sed -n "$(cat s.sed)" .git/config',
        "awk '{print > \"/tmp/out\"}' .git/config", "awk '{print \"a;\" >> \"/tmp/out\"}' .git/config", "awk '{print | \"sh\"}' .git/config", "awk 'BEGIN{system(\"date\")}' .git/config",
        "awk 'BEGIN{\"date\" | getline d}' .git/config", 'awk -i inplace 1 .git/config', 'awk -f p.awk .git/config', 'awk "$(cat p.awk)" .git/config',
        'awk "$P" .git/config', 'awk $P .git/config', 'awk "${P}" .git/config', 'awk "${P:-1}" .git/config', 'awk "$P$Q" .git/config', 'awk "$P $Q" .git/config',
        'awk -F= -- "$P" .git/config', 'sed "$S" .git/config'])
        assert.equal(deny(cmd), 'push', cmd);
});

test('a refusal says why it refuses, and how to write the command when the rule may not be broken at all', (t) => {
    const r = twoRepos(t);
    const args = ['--deny', 'push,repo-write', '--repo', r.root];
    const said = (command, cwd = r.other) => {
        const h = hook(t, { tool_name: 'Bash', tool_input: { command }, cwd }, args);
        assert.equal(h.status, 2, command);
        assert.match(h.stderr, /멈추고 pm/, command);
        return h.stderr;
    };
    // the rule is broken: nothing to rewrite
    for (const cmd of ['git commit -m x', 'git push']) {
        assert.match(said(cmd, r.root), /in the protected repository/, cmd);
        assert.doesNotMatch(said(cmd, r.root), /다시 실행/, cmd);
    }
    // the folder cannot be told: not "in the protected repository"
    for (const cmd of ['git -C $X commit -m x', 'cd "$X" && git commit -m x', 'cd - && git push', 'cd "$X" && git config user.name x', 'git config --file "$F" a.b c',
        `export GIT_DIR=${r.other}/.git; git commit -m x`]) {
        const text = said(cmd);
        assert.doesNotMatch(text, /the protected repository/, cmd);
        assert.match(text, /cannot tell/, cmd);
        assert.match(text, /글자로 적어 다시 실행/, cmd);
    }
    // a cd to a folder not there yet, without && after it: written out already, what it lacks is the &&
    const fresh = join(r.dir, 'fresh');
    for (const cmd of [`mkdir -p ${fresh}; cd ${fresh}; git init; git commit -m x`, `mkdir ${fresh}\ncd ${fresh}\ngit commit -m x`,
        `cd ${fresh} || exit; git commit -m x`, `cd ${fresh}; sh -c "git commit -m x"`, `cd ${fresh}; echo $(git commit -m x)`]) {
        const text = said(cmd);
        assert.match(text, /&&로 이어 다시 실행/, cmd);
        assert.doesNotMatch(text, /글자로 적어/, cmd);
    }
    assert.equal(bashDenial(`mkdir -p ${fresh} && cd ${fresh} && git init && git commit -m x`, ['push', 'repo-write'], { cwd: r.other, repoRoot: r.root }), null, 'written as it says, it passes');
    assert.match(said(`cd ${fresh}; cd "$X"; git commit -m x`), /글자로 적어 다시 실행/, 'the later cd is the one that cannot be told');
    // one of the folders the line may be in is the protected repository
    const either = said(`if true; then cd ${r.other}; fi; git commit -m x`, r.root);
    assert.match(either, /which of several folders.*글자로 적어 다시 실행/s);
    assert.match(said('git push "$DEST" HEAD'), /destination the guard cannot tell.*글자로 적어 다시 실행/s);
    assert.match(said('git "$SUB"'), /cannot read.*글자로 적/s);
    assert.match(said('git push "x'), /unclosed.*닫아/s);
    // a heredoc body read as commands, and the substitutions of one that is data
    const body = said("python3 - <<'PY'\ngit push\nPY", r.root);
    assert.match(body, /heredoc body/);
    assert.match(body, /Write 도구/);
    assert.match(said('cat > /tmp/f <<EOF\n$(git push)\nEOF', r.root), /substitution in a heredoc body.*<<'EOF'/s);
    // a command that is not known to only read
    assert.match(said('sort .git/config', r.root), /sort may write .*\.git\/config.*cat/s);
    assert.doesNotMatch(said('echo x > .git/config', r.root), /cat으로/);
    // no repository of its own: every git write counts, and it says so
    const none = hook(t, { tool_name: 'Bash', tool_input: { command: 'git commit -m x' }, cwd: r.dir }, ['--deny', 'repo-write']);
    assert.equal(none.status, 2);
    assert.doesNotMatch(none.stderr, /in the protected repository/);
});

test('the hook runs git only for a call whose verdict needs it', (t) => {
    const r = twoRepos(t);
    const bin = join(r.dir, 'bin'), log = join(r.dir, 'git.log');
    mkdirSync(bin);
    const real = execFileSync('sh', ['-c', 'command -v git'], { encoding: 'utf-8' }).trim();
    writeFileSync(join(bin, 'git'), `#!/bin/sh\necho "$@" >> '${log}'\nexec '${real}' "$@"\n`, { mode: 0o755 });
    const calls = (command, cwd = r.root) => {
        rmSync(log, { force: true });
        const h = hook(t, { tool_name: 'Bash', tool_input: { command }, cwd }, ['--deny', 'push,repo-write', '--repo', r.root], { PATH: `${bin}:${process.env.PATH}` });
        return { status: h.status, git: existsSync(log) ? readFileSync(log, 'utf-8').trim().split('\n').length : 0 };
    };
    for (const cmd of ['ls -la', 'git status', 'git log -3']) assert.deepEqual(calls(cmd), { status: 0, git: 0 }, cmd);
    assert.deepEqual(calls('git commit -m x'), { status: 2, git: 0 }, 'inside the protected folder: no question to ask git');
    assert.equal(calls('rm .git/hooks/pre-push .git/config').status, 2);
    assert.equal(calls('rm a b c').git, 1, 'asked once, not once a file');
    const line = [1, 2, 3].map((i) => `if x; then cd d${i} && git -C ${r.other} commit -m x; fi`).join('; ');
    assert.deepEqual(calls(line), { status: 0, git: 2 }, 'the two repositories, asked once each, not once a folder the line may be in');
});

test('the skill names only git commands repo-write refuses', () => {
    const skill = readFileSync(new URL('../../../../plugins/workflow/skills/my-team-config/SKILL.md', import.meta.url), 'utf-8');
    const list = /repo-write가 막는 git 명령: ([^.]+)\./.exec(skill)?.[1];
    assert.ok(list, 'the list is there');
    const named = [...list.matchAll(/`([^`]+)`/g)].map((m) => m[1]);
    assert.ok(named.includes('commit') && named.length > 10, named.join(' '));
    for (const sub of named) assert.equal(bashDenial(`git ${sub} x`, ['repo-write'])?.rule, 'repo-write', sub);
    for (const sub of ['branch -D x', 'remote set-url origin x', 'tag x', 'fetch']) assert.equal(bashDenial(`git ${sub}`, ['repo-write']), null, sub);
});
