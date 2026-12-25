/**
 * A worker's own git worktree: made for it by add-worker, deleted after it by remove-worker when that is asked for.
 */

import { execFileSync } from 'child_process';
import { realpathSync } from 'fs';
import { appendFile, mkdir, readFile } from 'fs/promises';
import { basename, dirname, join, resolve } from 'path';

import { shellQuote } from './worker-guard.js';

function git(cwd, args) {
    return execFileSync('git', ['-C', cwd, ...args], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
}

/**
 * Create `<repo-root>/.worktrees/<name>` on `branch` (created if missing).
 * The dir is added to .git/info/exclude (local, untracked) so the main
 * checkout's `git status` stays clean. Returns { path, repo, remove }: repo is the
 * repository's folder name, and remove() undoes the creation, for a later step that fails.
 */
export async function createWorktree(repoCwd, name, branch) {
    let root;
    try {
        root = git(repoCwd, ['rev-parse', '--show-toplevel']);
    } catch {
        throw new Error(`--worktree requires --cwd inside a git repository; ${repoCwd} is not a git repository.`);
    }
    const path = join(root, '.worktrees', name);
    let branchExists = true;
    try { git(root, ['rev-parse', '--verify', '--quiet', `refs/heads/${branch}`]); } catch { branchExists = false; }
    // Apart from `worktree add -b`: that leaves the branch when the worktree fails, and does not tell whether it made it.
    if (!branchExists) git(root, ['branch', '--', branch]);
    // -d, not -D: a branch that got a commit meanwhile stays
    const deleteBranch = () => { if (!branchExists) git(root, ['branch', '-d', '--', branch]); };
    try {
        git(root, ['worktree', 'add', path, branch]);
    } catch (err) {
        try { deleteBranch(); } catch { /* the worktree's error is the one to tell */ }
        throw err;
    }
    const remove = () => {
        git(root, ['worktree', 'remove', '--force', path]);
        deleteBranch();
    };
    try {
        const exclude = resolve(root, git(root, ['rev-parse', '--git-common-dir']), 'info', 'exclude');
        await mkdir(dirname(exclude), { recursive: true });
        const current = await readFile(exclude, 'utf-8').catch(() => '');
        if (!/^\.worktrees\/$/m.test(current)) await appendFile(exclude, `${current.endsWith('\n') || !current ? '' : '\n'}.worktrees/\n`);
    } catch (err) {
        remove();
        throw err;
    }
    return { path, repo: basename(root.replace(/\/\.worktrees\/[^/]+$/, '')), remove };
}

/** The repository's default branch, on the remote as last fetched and here. */
const DEFAULT_BRANCHES = ['remotes/origin/HEAD', 'remotes/origin/main', 'remotes/origin/master', 'heads/main', 'heads/master'].map((ref) => `refs/${ref}`);

/** The worktrees of the repository `cwd` is in, the main checkout first: {worktree, HEAD, branch?} each. */
function listWorktrees(cwd) {
    return git(cwd, ['worktree', 'list', '--porcelain']).split('\n\n')
        .map((entry) => Object.fromEntries(entry.split('\n').map((line) => line.split(/ (.*)/s))));
}

function whyKeep(main, added, tree) {
    if (!tree.branch) return 'it is not on a branch, so its commits may be nowhere else';
    // my-team keeps .worktrees/ out of git status, so neither the check below nor git's own sees what is in there
    const inner = added.find((w) => w.worktree.startsWith(`${tree.worktree}/`));
    if (inner) return `another worktree is inside it: ${inner.worktree}`;
    // git's own check follows status.showUntrackedFiles, which can hide a new file
    if (git(tree.worktree, ['status', '--porcelain', '--untracked-files=normal', '--ignore-submodules=none'])) return 'it has uncommitted changes or files git does not track';
    // for-each-ref takes a name as a prefix too: refs/heads/main also gives refs/heads/main/x
    const containing = git(main.worktree, ['for-each-ref', '--contains', tree.HEAD, '--format=%(refname)', ...DEFAULT_BRANCHES]).split('\n');
    if (!containing.some((ref) => DEFAULT_BRANCHES.includes(ref))) {
        return `'${tree.branch.replace('refs/heads/', '')}' is not merged into the default branch as this repository knows it (a squash merge, or one not fetched yet, looks the same)`;
    }
    return null;
}

/**
 * Deletes the worktree at `path` if its branch is merged and it has nothing uncommitted; when either is not so or cannot
 * be told, or `inUse` gives a reason of the caller's, it stays. The branch always stays; files git ignores go with the
 * folder. Returns the line that says what happened, and why.
 */
export function removeMergedWorktree(path, inUse = null) {
    let main;
    let added = [];
    let tree;
    try {
        const real = realpathSync(path);
        [main, ...added] = listWorktrees(real);
        tree = added.find((w) => w.worktree === real);
    } catch { /* no folder, or no repository */ }
    if (!tree) return `Folder kept: ${path} is not a worktree added to a git repository.`;
    let why = inUse;
    try {
        why ??= whyKeep(main, added, tree);
        if (!why) git(main.worktree, ['worktree', 'remove', tree.worktree]);
    } catch (err) {
        why = `git: ${err.stderr?.trim() || err.message}`;
    }
    if (!why) return `Removed its worktree ${tree.worktree}; the branch ${tree.branch.replace('refs/heads/', '')} stays.`;
    return `Worktree kept: ${why}. Once that is settled, delete it with: git -C ${shellQuote(main.worktree)} worktree remove ${shellQuote(tree.worktree)}`;
}
