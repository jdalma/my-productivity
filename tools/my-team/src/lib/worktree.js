/**
 * A worker's own git worktree, made for it by add-worker.
 */

import { execFileSync } from 'child_process';
import { appendFile, mkdir, readFile } from 'fs/promises';
import { basename, dirname, join, resolve } from 'path';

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
