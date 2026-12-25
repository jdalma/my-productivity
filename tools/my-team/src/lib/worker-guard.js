/**
 * Per-worker deny rules, kept by a Claude Code PreToolUse hook (T59). A rule is a device, not a sentence in
 * AGENTS.md: the hook runs before every Bash, Edit, Write and NotebookEdit call, also with permission checks
 * skipped, and exit 2 stops the call.
 *
 * - `push`: a Bash command that runs `git push`, in any of the shell forms below.
 * - `repo-write`: an edit inside the git repository of the worker's cwd, a git subcommand of GIT_WRITES, or a
 *   `git config` write. Others that change a repository too (`git branch -D`, `git remote set-url`) pass.
 * - Both: the push gate stays on (T63g). No `git config` write of my-team.* or core.hooksPath reaching the
 *   repository, and no direct edit of a git config file it reads or of its hooks folder.
 *
 * The hook reads the command string. What a script, an alias or a Makefile runs is not seen: this guards
 * against mistakes, not intent. A form it cannot read is refused. A heredoc body (or `<<<` text) is judged as commands
 * unless the whole line is `cat > file <<EOF` (or `>>`); an unquoted one's substitutions still run and are
 * read.
 */

import { execFileSync } from 'child_process';
import { existsSync, readFileSync, writeFileSync } from 'fs';
import { homedir } from 'os';
import { basename, isAbsolute, join, resolve, sep } from 'path';
import { fileURLToPath } from 'url';

import { pathKey } from './tmux-guard.js';

export const DENY_RULES = ['push', 'repo-write'];

const HOOK = fileURLToPath(new URL('../worker-guard-hook.js', import.meta.url));

/** Words that run a command given later on the line (after options of their own, some taking values). */
const WRAPPERS = new Set(['command', 'builtin', 'exec', 'nohup', 'time', 'sudo', 'env', 'nice', 'xargs', 'timeout',
    'find', 'watch', 'parallel', 'npx']);
/**
 * The shell's reserved words (bash(1), Reserved Words) with how many words after each are its own (a loop's
 * variable, a function's name): a command starts after those. `in` is followed by a list, no command.
 */
const KEYWORDS = new Map([...['if', 'then', 'elif', 'else', 'fi', 'while', 'until', 'do', 'done', 'esac', '{', '}', '!', 'time', 'coproc'].map((w) => [w, 0]),
    ...['for', 'select', 'case', 'function'].map((w) => [w, 1]), ['in', Infinity]]);
const BLOCK_STARTS = new Set(['if', 'while', 'until', 'for', 'select', 'case', '{']);
const BLOCK_ENDS = new Set(['fi', 'done', 'esac', '}']);
const SHELLS = new Set(['sh', 'bash', 'zsh', 'dash', 'ksh']);
/** The commands the rules look into. */
const RUNNERS = new Set(['git', 'eval', ...SHELLS]);

/** git's own options before the subcommand (git(1)); a value follows those in GIT_WITH_ARG. */
const GIT_FLAGS = new Set(['-h', '-p', '-P', '--paginate', '--no-pager', '--bare', '--no-replace-objects', '--literal-pathspecs',
    '--glob-pathspecs', '--noglob-pathspecs', '--icase-pathspecs', '--no-optional-locks', '--no-lazy-fetch', '--no-advice',
    '--html-path', '--man-path', '--info-path', '--version', '--help']);
const GIT_WITH_ARG = new Set(['-C', '-c', '--git-dir', '--work-tree', '--namespace', '--exec-path', '--config-env', '--super-prefix']);

/** Subcommands that change a repository's files, index, refs or stash. */
const GIT_WRITES = new Set(['commit', 'add', 'stash', 'checkout', 'reset', 'restore', 'switch', 'rm', 'mv', 'merge',
    'rebase', 'cherry-pick', 'revert', 'pull', 'am', 'apply', 'clean', 'commit-tree', 'update-ref', 'update-index']);

/** Whether `git <sub> <rest>` changes the repository: a subcommand of GIT_WRITES, unless these arguments only read. */
function gitWrites(sub, rest) {
    if (sub === 'stash') return !['list', 'show'].includes(rest[0]);
    // --apply turns applying on again (git-apply(1))
    if (sub === 'apply') return !rest.includes('--check') || rest.includes('--apply');
    return GIT_WRITES.has(sub);
}

/** What to tell a worker whose command was refused for how it is written, not for what it does. */
const FIX = {
    folder: '폴더를 변수, $(…), cd -, export한 GIT_DIR, set -a 없이 글자로 적어 다시 실행하라(예: git -C /절대/경로 …).',
    cd: 'cd할 폴더가 아직 없다. cd가 실패하면 뒤의 명령이 원래 폴더에서 돌므로, `cd <폴더> && …`처럼 cd 뒤를 &&로 이어 다시 실행하라.',
    literal: '변수나 $(…) 대신 값을 글자로 적어 다시 실행하라.',
    git: 'git의 하위 명령과 옵션을 변수 없이 글자로 적고, -c alias와 모르는 옵션을 빼고 다시 실행하라.',
    close: '따옴표, 괄호, heredoc을 닫아 다시 실행하라.',
    heredoc: 'heredoc 본문이 파일에 쓸 글이면 Write 도구로 쓰거나, 명령 전체를 `cat > <파일> <<\'EOF\'` 하나로 적어라.',
    quote: '본문의 $(…)와 백틱이 글자 그대로여야 하면 구분자를 <<\'EOF\'처럼 따옴표로 감싸라.',
    read: '읽기만 하려면 cat으로 읽어 넘겨라(cat <파일> | …).',
};

/**
 * A command line as the shell splits it: simple commands (lists of words, quotes removed; `.redirects` holds
 * the redirects of each, as `{ op, target }`) and the command substitutions found anywhere, which run too.
 * `ok` is false when a quote or a substitution is not closed.
 */
/** Marks in a lexed line: a subshell's start and end (its `cd` stays inside), and where a substitution stood in a word. */
const OPEN = ['\u0000('], CLOSE = ['\u0000)'];
const SUBST = '\u0001';
/** A redirect's operator, its file descriptor left out; zsh's `>!` and `>>|` too. Not `<<` (a heredoc) nor `<(`, `>(`. */
const REDIRECT = /(?:(?:&>>?|>>?&?)[|!]?|<<<|<>|<&|<(?!<))(?!\()/y;

/**
 * The command substitutions in heredoc text, which run even when the text is data (an unquoted delimiter):
 * `$(…)` and backticks, quotes being plain text there. `ok` is false when one is not closed.
 */
function substitutionsIn(text) {
    const subs = [];
    let ok = true;
    for (let i = 0; i < text.length; i++) {
        if (text[i] === '\\') { i++; continue; }
        if (text[i] === '$' && text[i + 1] === '(') {
            let depth = 1, j = i + 2;
            for (; j < text.length && depth; j++) { if (text[j] === '(') depth++; else if (text[j] === ')') depth--; }
            if (depth) { ok = false; subs.push(text.slice(i + 2)); break; }
            subs.push(text.slice(i + 2, j - 1));
            i = j - 1;
        } else if (text[i] === '`') {
            const j = text.indexOf('`', i + 1);
            if (j < 0) { ok = false; subs.push(text.slice(i + 1)); break; }
            subs.push(text.slice(i + 1, j));
            i = j;
        }
    }
    return { subs, ok };
}

function lex(src) {
    const cmds = [], subs = [], heredocs = [];
    const command = () => Object.assign([], { redirects: [] });
    let words = command(), word = null, i = 0, ok = true;
    // the operator whose target is the next word
    let redirect = null;
    // heredocs opened on this line: their bodies start after its newline (T63g)
    let pending = [];
    /** From the start of a line, each pending heredoc's body up to its delimiter line; none found: unreadable. */
    const bodies = () => {
        for (const h of pending) {
            const lines = [];
            let found = false;
            while (i < src.length) {
                const nl = src.indexOf('\n', i);
                const end = nl < 0 ? src.length : nl;
                const line = h.strip ? src.slice(i, end).replace(/^\t+/, '') : src.slice(i, end);
                i = nl < 0 ? src.length : nl + 1;
                if (line === h.delim) { found = true; break; }
                lines.push(line);
            }
            if (!found) ok = false;
            heredocs.push({ body: lines.join('\n'), quoted: h.quoted, words: h.words });
        }
        pending = [];
    };
    /** After `<<` or `<<-`: the delimiter word; quoted in any part, the body is not expanded. */
    const heredoc = () => {
        i += 2;
        const strip = src[i] === '-';
        if (strip) i++;
        while (src[i] === ' ' || src[i] === '\t') i++;
        let delim = '', quoted = false;
        while (i < src.length && !/[\s;&|()<>]/.test(src[i])) {
            const d = src[i];
            if (d === "'" || d === '"') {
                const j = src.indexOf(d, i + 1);
                if (j < 0) { ok = false; i = src.length; break; }
                delim += src.slice(i + 1, j);
                quoted = true;
                i = j + 1;
            } else if (d === '\\') { delim += src[i + 1] ?? ''; quoted = true; i += 2; } else { delim += d; i++; }
        }
        if (delim) pending.push({ delim, quoted, strip, words }); else ok = false;
    };
    const endWord = () => {
        if (word === null) return;
        if (redirect === null) words.push(word);
        else if (redirect === '<<<') heredocs.push({ body: word, quoted: true });
        else words.redirects.push({ op: redirect, target: word });
        word = redirect = null;
    };
    /** Before a `<` or `>`: a file descriptor written against it (`2>`, `{fd}>`) is part of the redirect, no word. */
    const dropDescriptor = () => {
        if (word !== null && /^(\d+|\{\w+\})$/.test(word) && src.slice(i - word.length, i) === word) word = null;
        endWord();
    };
    // each simple command keeps the operator that ended it (`.sep`): what follows a cd depends on it
    const endCmd = (sep = null) => {
        endWord();
        redirect = null;
        if (words.length || words.redirects.length) { words.sep = sep; cmds.push(words); }
        words = command();
    };
    const add = (s) => { word = (word ?? '') + s; };
    /** From after `$(` (or `<(`), the text up to its `)`, quotes and nesting followed. */
    const balanced = () => {
        let depth = 1, j = i, q = null;
        for (; j < src.length; j++) {
            const c = src[j];
            if (q) { if (c === '\\' && q === '"') j++; else if (c === q) q = null; continue; }
            if (c === "'" || c === '"') q = c;
            else if (c === '\\') j++;
            else if (c === '(') depth++;
            else if (c === ')' && --depth === 0) break;
        }
        if (j >= src.length) { ok = false; subs.push(src.slice(i)); i = src.length; return; }
        subs.push(src.slice(i, j));
        i = j + 1;
    };
    const backtick = () => {
        const j = src.indexOf('`', i);
        if (j < 0) { ok = false; subs.push(src.slice(i)); i = src.length; return; }
        subs.push(src.slice(i, j));
        i = j + 1;
    };
    while (i < src.length) {
        const c = src[i];
        REDIRECT.lastIndex = i;
        const op = REDIRECT.exec(src)?.[0];
        if (c === ' ' || c === '\t') { endWord(); i++; }
        else if (op) { if (c === '&') endWord(); else dropDescriptor(); redirect = op; i += op.length; }
        else if (c === '(' || c === ')') { endCmd(); cmds.push(c === '(' ? OPEN : CLOSE); i++; }
        else if ((c === '&' || c === '|') && src[i + 1] === c) { endCmd(c + c); i += 2; }
        else if (c === '\n') { endCmd(c); i++; if (pending.length) bodies(); }
        else if (c === ';' || c === '&' || c === '|') { endCmd(c); i++; }
        else if (c === '<' && src[i + 1] === '<') { dropDescriptor(); heredoc(); }
        else if (c === '#' && word === null) { while (i < src.length && src[i] !== '\n') i++; }
        else if (c === '\\') { if (src[i + 1] !== '\n') add(src[i + 1] ?? ''); i += 2; }
        else if (c === "'") {
            const j = src.indexOf("'", i + 1);
            if (j < 0) { ok = false; add(src.slice(i + 1)); i = src.length; } else { add(src.slice(i + 1, j)); i = j + 1; }
        } else if (c === '"') {
            i++;
            let s = '';
            for (;;) {
                if (i >= src.length) { ok = false; break; }
                const d = src[i];
                if (d === '"') { i++; break; }
                if (d === '\\') { s += src[i + 1] ?? ''; i += 2; } else if (d === '$' && src[i + 1] === '(') { i += 2; balanced(); s += SUBST; }
                else if (d === '`') { i++; backtick(); s += SUBST; } else { s += d; i++; }
            }
            add(s);
        } else if ((c === '$' || c === '<' || c === '>') && src[i + 1] === '(') { i += 2; balanced(); add(SUBST); }
        else if (c === '`') { i++; backtick(); add(SUBST); }
        else { add(c); i++; }
    }
    endCmd();
    // a heredoc whose line never ended: its body cannot be told from what follows
    if (pending.length) ok = false;
    return { cmds, subs, heredocs, ok };
}

/**
 * Whether a whole command line is the one shape whose heredoc body is data (T63g, pm note after R3b): `cat`,
 * one `>` or `>>` to a plain file path, one heredoc, nothing else. A pipe, a list, any substitution, another
 * redirect, or a command after the body: the body is judged as commands.
 */
function heredocToFile(cmds) {
    // a substitution or a second heredoc command shows up as a target that is not plain, or as a second command
    if (cmds.length !== 1) return false;
    const [{ length, 0: name, redirects }] = cmds;
    return length === 1 && name === 'cat' && redirects.length === 1 && ['>', '>>'].includes(redirects[0].op)
        && /^[\w./~+@%,:-]+$/.test(redirects[0].target);
}

/** A word whose value is known only when the line runs: a variable, a substitution, or nothing. */
function unknownWord(w) {
    return w === '' || w.includes('$') || w.includes(SUBST);
}

/** A simple command's leading reserved words, and its words after them. */
function pastKeywords(words) {
    const keywords = [];
    let k = 0;
    while (KEYWORDS.has(words[k])) {
        const word = words[k];
        // with an option other than -p it is time(1), a wrapper
        if (word === 'time' && words[k + 1]?.startsWith('-') && words[k + 1] !== '-p') break;
        keywords.push(word);
        k += 1 + KEYWORDS.get(word);
        if (word === 'time' && words[k] === '-p') k++;
    }
    return { keywords, words: words.slice(k) };
}

const ASSIGNMENT = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/s;

/**
 * The commands a list of words runs, past assignments and wrappers: `{ name, args, env }` (env: the
 * assignments before it) or `{ text }` (a command given to a wrapper as one string). A wrapper's options
 * may take values (`env -u X`, `nice -n 10`, `find -name sh`) that no table here could list for every
 * tool: after a wrapper, every word naming git, a shell or eval starts a command (R60 R1, R60a R1), and a
 * word with a space before the first of them (`watch "git push"`, `env -S "…"`) is read as a command line.
 */
function commandsOf(words, env = {}) {
    let k = 0;
    const vars = { ...env };
    for (; k < words.length; k++) {
        const m = ASSIGNMENT.exec(words[k]);
        if (!m) break;
        vars[m[1]] = m[2];
    }
    if (k >= words.length) return [];
    const name = basename(words[k]);
    if (!WRAPPERS.has(name)) return [{ name, args: words.slice(k + 1), env: vars }];
    const out = [];
    let first = -1;
    for (let j = k + 1; j < words.length; j++) {
        if (RUNNERS.has(basename(words[j]))) {
            if (first < 0) first = j;
            const between = Object.fromEntries(words.slice(k + 1, j).map((w) => ASSIGNMENT.exec(w)).filter(Boolean).map((m) => [m[1], m[2]]));
            out.push(...commandsOf(words.slice(j), { ...vars, ...between }));
        }
    }
    for (const w of words.slice(k + 1, first < 0 ? words.length : first)) if (/\s/.test(w)) out.push({ text: w });
    return out;
}

function expandHome(p) {
    return p === '~' ? homedir() : p.startsWith('~/') ? join(homedir(), p.slice(2)) : p;
}

/** The folder after `cd`/`pushd` with `args` from `dir`; null when it cannot be told. */
function cdTarget(args, dir) {
    const rest = args.filter((a) => a !== '-L' && a !== '-P' && a !== '--');
    if (rest.length === 0) return homedir();
    const to = rest[0];
    if (to === '-' || unknownWord(to) || (to.startsWith('~') && !to.startsWith('~/') && to !== '~')) return null;
    if (dir === null && !isAbsolute(expandHome(to))) return null;
    return resolve(dir ?? '/', expandHome(to));
}

/**
 * What a git command line does: `sub` (null: none; undefined: cannot be told — an unknown option, a -c alias,
 * a subcommand or an option value from a variable), the folders it acts on (`-C` from `dir`, `--git-dir`,
 * `--work-tree`, GIT_DIR, GIT_WORK_TREE; null entries where unknown) and whether it only asks for help.
 */
function gitCall(args, env, dir) {
    let cdir = dir;
    const extra = [], config = [];
    const at = (v) => (cdir === null && !isAbsolute(expandHome(v)) ? null : resolve(cdir ?? '/', expandHome(v)));
    for (const key of ['GIT_DIR', 'GIT_WORK_TREE']) if (env[key] !== undefined) extra.push(unknownWord(env[key]) ? null : at(env[key]));
    for (let k = 0; k < args.length; k++) {
        const a = args[k];
        if (unknownWord(a)) return { sub: undefined };
        if (!a.startsWith('-')) {
            const rest = args.slice(k + 1);
            return { sub: a, rest, targets: [cdir, ...extra], config, help: rest.includes('-h') || rest.includes('--help') };
        }
        if (GIT_FLAGS.has(a)) continue;
        const name = a.split('=')[0];
        if (!GIT_WITH_ARG.has(name)) return { sub: undefined };
        const value = a.includes('=') ? a.slice(a.indexOf('=') + 1) : args[++k];
        if (value === undefined) return { sub: undefined };
        // a folder from a variable leaves the target unknown, not the subcommand
        const folder = unknownWord(value) ? null : at(value);
        if (name === '-C') { cdir = folder; continue; }
        if (name === '--git-dir' || name === '--work-tree') { extra.push(folder); continue; }
        if (name === '-c' || name === '--config-env') config.push(value.split('=')[0].toLowerCase());
        if (unknownWord(value) || (name === '-c' && /^alias\./i.test(value))) return { sub: undefined };
    }
    return { sub: null, targets: [] };
}

/** The repository the rules protect. git is asked for a folder's common folder when a rule first needs it, once a folder. */
function repositoryAt(root) {
    if (!root) return null;
    const asked = new Map();
    const commonOf = (dir) => {
        if (!asked.has(dir)) asked.set(dir, gitCommonDir(dir));
        return asked.get(dir);
    };
    return { root, commonOf, get common() { return commonOf(root); } };
}

function gitCommonDir(dir) {
    try {
        return pathKey(execFileSync('git', ['-C', dir, 'rev-parse', '--path-format=absolute', '--git-common-dir'],
            { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'ignore'] }).trim());
    } catch { return null; }
}

/** The URLs a push to `repo` from `dir` goes to: a remote's push URLs, or `repo` itself; insteadOf applied. */
function pushUrls(dir, repo) {
    const git = (...args) => execFileSync('git', ['-C', dir, ...args], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    try { return git('remote', 'get-url', '--push', '--all', repo).split('\n').filter(Boolean); } catch { /* not a remote name */ }
    try { return [git('ls-remote', '--get-url', repo)]; } catch { return []; }
}

/** The remote a bare `git push` in `dir` uses, as git chooses it (git-push(1), git-config(1)). */
function defaultPushRemote(dir) {
    const get = (key) => { try { return execFileSync('git', ['-C', dir, 'config', '--get', key], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); } catch { return ''; } };
    let branch = '';
    try { branch = execFileSync('git', ['-C', dir, 'symbolic-ref', '--short', '-q', 'HEAD'], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); } catch { /* detached */ }
    return (branch && get(`branch.${branch}.pushRemote`)) || get('remote.pushDefault') || (branch && get(`branch.${branch}.remote`)) || 'origin';
}

/** A URL's local path (relative ones from `dir`), or null for a server: `scheme://` other than file, or scp-like `host:path`. */
function localPath(url, dir) {
    if (/^file:\/\//i.test(url)) return url.slice('file://'.length);
    if (/^[a-z][a-z0-9+.-]*:\/\//i.test(url) || /^[^/]*:/.test(url)) return null;
    return resolve(dir, url);
}

/**
 * Whether `git push <args>` from `dir` goes only to local repositories other than the protected one (T59c,
 * R60b R1): the point of `push` is that nothing leaves for a server, and a clone's push to one leaves just the
 * same; a local clone of the protected repository pushing back into it changes it just the same.
 */
function pushStaysLocal(args, dir, protectedRepo) {
    let repo = null;
    const positional = [];
    for (let k = 0; k < args.length; k++) {
        const a = args[k];
        if (unknownWord(a)) return false;
        if (a === '--') { positional.push(...args.slice(k + 1)); break; }
        if (a.startsWith('--repo=')) { repo = a.slice('--repo='.length); continue; }
        if (['--repo', '-o', '--push-option', '--receive-pack', '--exec'].includes(a)) {
            const value = args[++k];
            if (value === undefined || unknownWord(value)) return false;
            if (a === '--repo') repo = value;
            continue;
        }
        if (!a.startsWith('-')) positional.push(a);
    }
    const urls = pushUrls(dir, positional[0] ?? repo ?? defaultPushRemote(dir));
    if (urls.length === 0) return false;
    return urls.every((url) => {
        const path = localPath(url, dir);
        return path !== null && !touchesProtected([path], protectedRepo);
    });
}

/** Where a refused git command acts, for the refusal's reason, by what touchesProtected answers. */
const WHERE = {
    inside: 'in the protected repository',
    unknown: 'in a folder the guard cannot tell',
    any: 'anywhere: this worker\'s folder is in no git repository, so no other one can be told from it',
};

/**
 * Whether a git command acting on `targets` touches the protected repository (R60a L2): `inside` for a folder
 * inside it (symlinks and case followed) or one sharing its git data (a worktree of it elsewhere, its .git),
 * `unknown` for one that cannot be told, `any` without a protected repository, when every git command counts;
 * null when it does not.
 */
function touchesProtected(targets, protectedRepo) {
    if (!protectedRepo) return 'any';
    const root = pathKey(protectedRepo.root);
    for (const t of targets) {
        if (t === null) return 'unknown';
        const key = pathKey(t);
        if (key === root || key.startsWith(root + sep)) return 'inside';
        if (protectedRepo.common && (key === protectedRepo.common || key.startsWith(protectedRepo.common + sep))) return 'inside';
        if (existsSync(t) && protectedRepo.commonOf(t) === protectedRepo.common) return 'inside';
    }
    return null;
}

/**
 * Whether `path` is part of the push gate (T63g, R3 R1, R3a M2, R3b L1): a git config file the protected
 * repository reads (its own and its worktrees', the user's and the system's), where my-team.* and
 * core.hooksPath live; its hooks folder or anything in it, where the pre-push hook and its copies live; or
 * its git folder itself. Without a protected
 * repository, any repository's counts.
 */
function gateFile(path, protectedRepo) {
    const key = pathKey(path);
    const home = homedir();
    if ([join(home, '.gitconfig'), join(home, '.config', 'git', 'config'), '/etc/gitconfig'].map(pathKey).includes(key)) return true;
    if (!protectedRepo) return /[/\\]\.git([/\\](config(\.worktree)?|hooks([/\\].*)?))?$/s.test(key);
    const common = protectedRepo.common ?? pathKey(join(protectedRepo.root, '.git'));
    const hooks = common + sep + 'hooks';
    // the git folder itself too: moving or removing it takes the hook along (R3b L1)
    return key === common || key === common + sep + 'config' || (key.startsWith(common + sep) && key.endsWith('config.worktree'))
        || key === hooks || key.startsWith(hooks + sep);
}

/** Commands that only read the files they name; any other may write them, but for the SCRIPTED. */
const FILE_READERS = new Set(['cat', 'head', 'tail', 'less', 'more', 'grep', 'egrep', 'fgrep', 'rg', 'wc', 'diff', 'cmp',
    'stat', 'ls', 'file', 'shasum', 'md5', 'echo', 'printf', 'test', '[', '[[', 'du']);

/** A sed script of nothing but addresses, `s`, `y` and the commands that print, delete, move or quit: no `w`, no `e`. */
const SED_READS = /^(?:[\s;{}\d$,!+~pPdDqQnNgGhHxlz=]|\/(?:\\.|[^\\/])*\/I?|[sy]([^\\\n])(?:(?:(?!\1)[^\\]|\\.)*\1){2}[gpIiMm\d]*(?![gpIiMm\d]))*$/s;
/** An awk program that writes a file or runs a command: a redirect or a pipe of print, system(), a command read by getline, gawk's libraries. */
const AWK_WRITES = /\bprintf?\b.*[>|]|\bsystem\b|\|\s*&?\s*getline|@(load|include)/s;
/** A program from variables alone. In single quotes `$x` is a field of awk's, but the quotes are gone here. */
const VARIABLES_ONLY = /^(?:\$(?:\w+|[@*]|\{[^}]*\})|\s)+$/;

/** Commands that only read when their options and script do: whether `args` certainly only read. */
const SCRIPTED = {
    sed(args) {
        const scripts = [], operands = [];
        for (let k = 0; k < args.length; k++) {
            const a = args[k];
            if (a === '--') { operands.push(...args.slice(k + 1)); break; }
            const script = /^(?:-[nErsuza]*e|--expression(?:=|$))(.*)$/s.exec(a);
            if (script) scripts.push(script[1] || (args[++k] ?? ''));
            else if (!a.startsWith('-') || a === '-') operands.push(a);
            // any other option may edit in place (-i, -I) or name a script file (-f)
            else if (!/^(-[nErsuza]+|--(quiet|silent|regexp-extended|separate|unbuffered|null-data|posix|debug|sandbox))$/.test(a)) return false;
        }
        if (scripts.length === 0) scripts.push(operands[0] ?? '');
        return scripts.every((s) => SED_READS.test(s));
    },
    awk(args) {
        let k = 0;
        for (; args[k]?.startsWith('-') && args[k] !== '--'; k++) {
            if (!/^-[Fv]/.test(args[k])) return false;
            if (args[k].length === 2) k++;
        }
        const program = args[args[k] === '--' ? k + 1 : k] ?? '';
        return !program.includes(SUBST) && !VARIABLES_ONLY.test(program) && !AWK_WRITES.test(program);
    },
};

/** The files a command may write among its arguments: none for one that only reads. */
function writableArgs({ name, args }) {
    if (FILE_READERS.has(name) || (Object.hasOwn(SCRIPTED, name) && SCRIPTED[name](args))) return [];
    return args.filter((a) => !a.startsWith('-'));
}

/** The files a command's redirects write; `2>&1` and `>&-` name a file descriptor, not a file. */
function redirectedTo(redirects) {
    return redirects.filter(({ op, target }) => /^(&|>|<>)/.test(op) && !(op === '>&' && /^(\d+-?|-)$/.test(target))).map((r) => r.target);
}

/** The first of `paths`, as written from `dir`, that is a gate file, resolved; or null. */
function gateFileIn(paths, dir, protectedRepo) {
    for (const p of paths) {
        if (unknownWord(p)) continue;
        const full = expandHome(p);
        if (!isAbsolute(full) && dir === null) continue;
        const path = resolve(dir ?? '/', full);
        if (gateFile(path, protectedRepo)) return path;
    }
    return null;
}

/**
 * `git config` options (git-config(1)): those that only read, those taking a value, and those that change
 * neither. Any other (--unset, --add, --replace-all, --rename-section, --remove-section, -e …) is a write.
 */
const CONFIG_READS = new Set(['--get', '--get-all', '--get-regexp', '--get-urlmatch', '--list', '-l', '--get-color', '--get-colorbool']);
const CONFIG_WITH_ARG = new Set(['-f', '--file', '--blob', '--type', '--default', '--comment', '--value']);
const CONFIG_FLAGS = new Set(['--global', '--system', '--local', '--worktree', '--bool', '--int', '--bool-or-int', '--path',
    '--expiry-date', '-z', '--null', '--name-only', '--show-origin', '--show-scope', '--includes', '--no-includes', '--fixed-value', '--all']);
/** git 2.46's subcommand form: `git config get|list|set|unset|…`. */
const CONFIG_SUBCOMMANDS = { get: 'read', list: 'read', set: 'write', unset: 'write', 'rename-section': 'write', 'remove-section': 'write', edit: 'write' };

/**
 * What a `git config` line does: `write` (false only when it certainly only reads: an unknown option or a
 * value from a variable counts as a write), the key or section (null: all of it, or unknown), and where:
 * `scope` local, global, system or file (`file` the path given).
 */
function configCall(rest) {
    let mode = null, scope = 'local', file;
    const pos = [];
    for (let k = 0; k < rest.length; k++) {
        const a = rest[k];
        if (a === '--') { pos.push(...rest.slice(k + 1)); break; }
        if (!a.startsWith('-') || unknownWord(a)) { pos.push(a); continue; }
        const name = a.split('=')[0];
        if (CONFIG_READS.has(name)) mode = 'read';
        else if (name === '--global' || name === '--system') scope = name.slice(2);
        else if (CONFIG_WITH_ARG.has(name)) {
            const value = a.includes('=') ? a.slice(a.indexOf('=') + 1) : rest[++k];
            if (name === '-f' || name === '--file') { scope = 'file'; file = value; }
        } else if (!CONFIG_FLAGS.has(name)) return { write: true, key: null, scope, file };
    }
    if (Object.hasOwn(CONFIG_SUBCOMMANDS, pos[0])) return { write: CONFIG_SUBCOMMANDS[pos[0]] === 'write', key: pos[1] ?? null, scope, file };
    const key = pos[0] ?? null;
    const write = mode === null && (pos.length >= 2 || (key !== null && unknownWord(key)));
    return { write, key: key !== null && unknownWord(key) ? null : key, scope, file };
}

/** The rule a write to the push gate breaks: both keep it. */
function gateRule(rules) {
    return rules.includes('push') ? 'push' : 'repo-write';
}

/**
 * `git config` that writes where it reaches the protected repository (T63g, R3 R1): `repo-write` refuses any
 * such write; `push` refuses one of a my-team.* key (the push gate's settings), in the repository's config or
 * the user's or system's, which it reads too.
 */
function configDenial(git, dir, rules, protectedRepo) {
    const c = configCall(git.rest);
    if (!c.write) return null;
    let reaches;
    if (c.scope === 'global' || c.scope === 'system') reaches = 'everywhere';
    else if (c.scope === 'file') {
        const path = c.file === undefined || unknownWord(c.file) || (dir === null && !isAbsolute(expandHome(c.file)))
            ? null : resolve(git.targets[0] ?? dir ?? '/', expandHome(c.file));
        reaches = path !== null && gateFile(path, protectedRepo) ? 'inside' : touchesProtected([path], protectedRepo);
    } else reaches = touchesProtected(git.targets, protectedRepo);
    if (!reaches) return null;
    const fix = reaches === 'unknown' ? FIX.folder : undefined;
    if (rules.includes('repo-write') && reaches !== 'everywhere') return { rule: 'repo-write', reason: `git config writes a config ${WHERE[reaches]}`, fix };
    // my-team.* sets the gate up; core.hooksPath (or removing its section) moves the pre-push hook away (R3a M2);
    // an included file can set either (R3b R1)
    const gateKey = c.key === null || /^(my-team(\..*)?|core(\.hookspath)?|include(\.path)?|includeif(\..*)?)$/is.test(c.key);
    if (gateKey) {
        const where = WHERE[reaches] ?? 'for every repository';
        return { rule: gateRule(rules), reason: `git config ${c.key ?? 'with a key the guard cannot tell'} may write the push gate's settings or move its hook, ${where}`,
            fix: fix ?? (git.rest.some(unknownWord) ? FIX.literal : undefined) };
    }
    return null;
}

/**
 * The first rule of `rules` that `command` breaks, as `{ rule, reason, fix }`, or null; `fix`, when there is
 * one, says how to write a command refused for its form. `cwd` is where the
 * command starts and `repoRoot` the protected repository: git commands acting elsewhere (a scratch clone,
 * a local bare remote) pass. Without `repoRoot` every git push and write counts.
 */
export function bashDenial(command, rules, { cwd = null, repoRoot = null } = {}) {
    if (rules.length === 0) return null;
    return denial(command, rules, [cwd], repositoryAt(repoRoot));
}

/** The most folders a line is judged from: each block that may have moved it can double them. */
const MAX_FOLDERS = 16;

/**
 * `folders`, each once. Past MAX_FOLDERS the line may be anywhere: the first of them, null for a folder that cannot
 * be told, and the protected repository, which a relative path to a gate file is refused from.
 */
function bounded(folders, protectedRepo) {
    const all = [...new Set(folders)];
    return all.length > MAX_FOLDERS ? [...new Set([...all.slice(0, MAX_FOLDERS), null, protectedRepo?.root ?? null])] : all;
}

/** bashDenial from every folder of `starts`, the ones the command may start in (null: one that cannot be told). */
function denial(command, rules, starts, protectedRepo) {
    const { cmds, subs, heredocs, ok } = lex(command);
    if (!ok && rules.includes('push') && /\bpush\b/.test(command)) return { rule: 'push', reason: 'an unclosed quote, substitution or heredoc around push', fix: FIX.close };
    let gitEnvUnknown = false, gitConfigUnknown = false;
    // the folders the line may be in where it is read, and all it may have been in so far
    let dirs = starts;
    const visited = new Set(starts), outer = [];
    const moveTo = (next) => { dirs = bounded(next, protectedRepo); for (const d of dirs) visited.add(d); };
    // how to make a folder that cannot be told known: it depends on the cd that left it so
    let folderFix = FIX.folder;
    const advised = (found) => (found?.fix === FIX.folder ? { ...found, fix: folderFix } : found);
    /** What `judgeIn` refuses in one of the folders the line may be in; the refusal says so when another would pass. */
    const inEach = (judgeIn) => {
        const all = dirs.map(judgeIn), found = all.find(Boolean);
        return advised(!found || all.every(Boolean) ? found ?? null
            : { ...found, reason: `${found.reason}; it depends on which of several folders the line is in here`, fix: found.fix ?? FIX.folder });
    };
    const afterCd = (cmd, dir) => {
        const to = cmd.name === 'popd' ? null : cdTarget(cmd.args, dir);
        // after `;`, a newline or `||`, a cd that fails still lets the rest run where the line was:
        // only a folder there now is certain (R60b M1); after `&&` the rest runs only if the cd worked
        const certain = cmd.sep === '&&' || (to !== null && existsSync(to));
        if (to !== null) folderFix = certain ? FIX.folder : FIX.cd;
        // unknown for its own words, not for where the line was
        else if (cdTarget(cmd.args, '/') === null) folderFix = FIX.folder;
        return certain ? to : null;
    };
    const judge = (cmd, dir) => {
        if (cmd.text !== undefined) return denial(cmd.text, rules, [dir], protectedRepo);
        if (['export', 'declare', 'typeset', 'set'].includes(cmd.name)) {
            // an exported git location reaches every git after it in ways not followed here (R60b L2); `set`
            // exports only with allexport (-a), not with -e, -u, -o pipefail (R60c R1)
            const allexport = cmd.name === 'set' && cmd.args.some((a, i) => /^-[A-Za-z]*a/.test(a) || (a === '-o' && cmd.args[i + 1] === 'allexport'));
            if (allexport || cmd.args.some((a) => /^(GIT_DIR|GIT_WORK_TREE)(=|$)/.test(a))) gitEnvUnknown = true;
            if (allexport || cmd.args.some((a) => /^GIT_CONFIG/.test(a))) gitConfigUnknown = true;
            return null;
        }
        if (SHELLS.has(cmd.name)) {
            const flag = cmd.args.findIndex((a) => /^-[a-z]*c[a-z]*$/.test(a));
            return flag >= 0 && cmd.args[flag + 1] !== undefined ? denial(cmd.args[flag + 1], rules, [dir], protectedRepo) : null;
        }
        if (cmd.name === 'eval') return denial(cmd.args.join(' '), rules, [dir], protectedRepo);
        if (cmd.name !== 'git') {
            const file = gateFileIn(writableArgs(cmd), dir, protectedRepo);
            return file ? { rule: gateRule(rules), reason: `${cmd.name} may write ${file}, part of the push gate (git config or hooks)`, fix: FIX.read } : null;
        }
        const git = gitCall(cmd.args, cmd.env, dir);
        if (gitEnvUnknown && git.targets) git.targets.push(null);
        if (git.sub === undefined) return { rule: rules[0], reason: 'a git command the guard cannot read (unknown option, -c alias, or a value from a variable)', fix: FIX.git };
        if (git.sub === null || git.help) return null;
        if (git.sub === 'config') return configDenial(git, dir, rules, protectedRepo);
        const pushes = git.sub === 'push' || git.sub === 'send-pack' || (git.sub === 'subtree' && git.rest.includes('push'));
        const rule = rules.includes('push') && pushes ? 'push' : rules.includes('repo-write') && gitWrites(git.sub, git.rest) ? 'repo-write' : null;
        if (!rule) return null;
        const touches = touchesProtected(git.targets, protectedRepo);
        if (touches) return { rule, reason: `git ${git.sub} ${WHERE[touches]}`, fix: touches === 'unknown' ? FIX.folder : undefined };
        // outside it, a push still must stay on this machine (T59c); send-pack and subtree are not read that far
        // config that can move a push elsewhere (pushurl, insteadOf, pushRemote, push.default) is not followed (R60c R2)
        const redirected = gitConfigUnknown || Object.keys(cmd.env).some((k) => k.startsWith('GIT_CONFIG'))
            || git.config.some((k) => /^(remote|url|branch|push)\./.test(k));
        if (rule === 'push' && (redirected || !(git.sub === 'push' && git.targets.length === 1 && pushStaysLocal(git.rest, git.targets[0], protectedRepo)))) {
            return git.rest.some(unknownWord) ? { rule, reason: `git ${git.sub} to a destination the guard cannot tell`, fix: FIX.literal }
                : { rule, reason: `git ${git.sub} to a destination not certainly on this machine and outside the protected repository` };
        }
        return null;
    };
    // for each open block, the folders the line may have been in at its start and at the end of its branches
    const blocks = [];
    for (const line of cmds) {
        if (line === OPEN) { outer.push(dirs); continue; }
        if (line === CLOSE) { if (outer.length) dirs = outer.pop(); continue; }
        const { keywords, words } = pastKeywords(line);
        for (const k of keywords) {
            if (BLOCK_STARTS.has(k)) { blocks.push(dirs); continue; }
            const ends = BLOCK_ENDS.has(k);
            if (!blocks.length || !(ends || k === 'else' || k === 'elif')) continue;
            // a cd inside may not have run (a branch, an empty loop) or ran in a subshell (a block in a pipe)
            moveTo([...blocks.pop(), ...dirs]);
            if (!ends) blocks.push(dirs);
        }
        const redirected = inEach((dir) => {
            const file = gateFileIn(redirectedTo(line.redirects), dir, protectedRepo);
            return file && { rule: gateRule(rules), reason: `a redirect writes ${file}, part of the push gate (git config or hooks)` };
        });
        if (redirected) return redirected;
        for (const cmd of commandsOf(words)) {
            cmd.sep = line.sep;
            if (['cd', 'pushd', 'popd'].includes(cmd.name)) {
                // in a pipe or in the background the cd runs in a subshell of its own (R60b L1)
                if (cmd.sep !== '|' && cmd.sep !== '&') moveTo(dirs.map((dir) => afterCd(cmd, dir)));
                continue;
            }
            const found = inEach((dir) => judge(cmd, dir));
            if (found) return found;
        }
    }
    // a substitution runs where the line was when it ran: any folder it was in
    for (const sub of subs) {
        const found = advised(denial(sub, rules, bounded(visited, protectedRepo), protectedRepo));
        if (found) return found;
    }
    // a heredoc body is judged as commands unless the line is `cat > file <<EOF` alone (T63g); as data, an
    // unquoted delimiter still runs the body's substitutions (bash(1), Here Documents)
    const toFile = heredocToFile(cmds);
    for (const h of heredocs) {
        if (!toFile) {
            const found = advised(denial(h.body, rules, bounded(visited, protectedRepo), protectedRepo));
            if (found) return { ...found, reason: `a line of the heredoc body, judged as a command: ${found.reason}`, fix: [FIX.heredoc, found.fix].filter(Boolean).join(' ') };
            continue;
        }
        if (h.quoted) continue;
        const inner = substitutionsIn(h.body);
        if (!inner.ok && rules.includes('push') && /\bpush\b/.test(h.body)) return { rule: 'push', reason: 'an unclosed substitution in a heredoc body around push', fix: FIX.quote };
        for (const sub of inner.subs) {
            const found = advised(denial(sub, rules, bounded(visited, protectedRepo), protectedRepo));
            if (found) return { ...found, reason: `a substitution in a heredoc body, which the shell runs: ${found.reason}`, fix: [FIX.quote, found.fix].filter(Boolean).join(' ') };
        }
    }
    return null;
}

/**
 * For an edit of `path` (relative to `cwd`): a gate file (git config or hooks, see gateFile) is refused by
 * either rule (T63g, R3 R1, R3a M2); with `repo-write`, so is anything inside
 * `repoRoot`. Null when the edit may go.
 */
export function pathDenial(path, cwd, repoRoot, rules = ['repo-write']) {
    if (!path) return null;
    const full = isAbsolute(path) ? path : resolve(cwd, path);
    if (rules.includes('push') || rules.includes('repo-write')) {
        if (gateFile(full, repositoryAt(repoRoot))) return { rule: gateRule(rules), reason: `${path} is part of the push gate (git config or hooks)` };
    }
    if (!repoRoot || !rules.includes('repo-write')) return null;
    const target = pathKey(full);
    const root = pathKey(repoRoot);
    return target === root || target.startsWith(root + sep) ? { rule: 'repo-write', reason: `inside ${repoRoot}` } : null;
}

export function shellQuote(s) {
    return `'${s.replace(/'/g, `'\\''`)}'`;
}

/**
 * The hook's command line: any failure but its own refusal (exit 2) becomes one too, so a crash never lets a
 * call through. `node` from PATH, not this process's binary: a versioned path (homebrew's Cellar) would go
 * with the next node upgrade and every tool call of the worker would be refused.
 */
export function hookCommand(deny, repoRoot) {
    return ['node', shellQuote(HOOK), '--deny', shellQuote(deny.join(',')),
        ...(repoRoot ? ['--repo', shellQuote(repoRoot)] : [])].join(' ') + ' || exit 2';
}

/** Settings that stop Claude Code from running hooks given in a settings file. */
const HOOK_SWITCHES = ['disableAllHooks', 'allowManagedHooksOnly'];

/**
 * The settings a worker's own launch arguments name with `--settings` (a file or a JSON string), or null for
 * none. Claude Code keeps only the last `--settings` on a command line, and my-team's goes last, so what the
 * worker's own names is carried into my-team's file. Throws when it cannot be read.
 */
function ownSettings(launchArgs, cwd) {
    let value = null;
    launchArgs.forEach((arg, i) => {
        if (arg === '--settings') value = launchArgs[i + 1] ?? null;
        else if (arg.startsWith('--settings=')) value = arg.slice('--settings='.length);
    });
    if (value === null) return null;
    const file = value.startsWith('~/') ? join(homedir(), value.slice(2)) : resolve(cwd, value);
    const parsed = JSON.parse(value.trimStart().startsWith('{') ? value : readFileSync(file, 'utf-8'));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('not a JSON object');
    return parsed;
}

/**
 * The launch arguments that install a claude worker's hooks: `--settings <workerDir>/guard-settings.json` (the
 * file written here; Claude Code adds its hooks to the user's own). The hooks are its deny rules (PreToolUse)
 * and the ones given in `hooks` (the protocol reload, lib/protocol-reload.js; the status writes,
 * lib/status-hook.js); none of either, no file.
 * A `--settings` among the worker's own `launchArgs` is merged in: its settings stay, its hooks run beside
 * these. Other agents have no such hooks: deny rules are not applied and `warning` says so.
 */
export function guardLaunch({ agentType, deny, cwd, workerDir, hooks = {}, launchArgs = [] }) {
    if (agentType !== 'claude') {
        return { args: [], warning: deny?.length ? `${agentType} worker: deny (${deny.join(', ')}) is not applied — only claude workers have the hook` : null };
    }
    const all = { ...hooks };
    const warnings = [];
    if (deny?.length) {
        let repoRoot = null;
        try { repoRoot = execFileSync('git', ['-C', cwd, 'rev-parse', '--show-toplevel'], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); } catch { /* not a repository */ }
        if (deny.includes('repo-write') && !repoRoot) warnings.push(`repo-write: ${cwd} is not in a git repository; only git commands are refused`);
        all.PreToolUse = [{ matcher: 'Bash|Edit|Write|MultiEdit|NotebookEdit', hooks: [{ type: 'command', command: hookCommand(deny, repoRoot) }] }];
    }
    if (!Object.keys(all).length) return { args: [], warning: null };
    let own = null;
    try { own = ownSettings(launchArgs, cwd); } catch (err) {
        warnings.push(`the --settings in launch_args could not be read (${err.message}) and is not applied: my-team passes its own --settings after it`);
    }
    const { hooks: ownHooks, ...rest } = own ?? {};
    // a setting that turns hooks off would turn these off with them
    const off = HOOK_SWITCHES.filter((key) => key in rest);
    for (const key of off) delete rest[key];
    if (off.length) warnings.push(`${off.join(', ')} in the --settings of launch_args is left out: it would turn off the hooks my-team installs`);
    // only what has the shape of hooks is carried over: a file Claude Code cannot read would lose these too
    const merged = {};
    const shaped = ownHooks && typeof ownHooks === 'object' && !Array.isArray(ownHooks);
    for (const [event, entries] of Object.entries(shaped ? ownHooks : {})) if (Array.isArray(entries)) merged[event] = entries;
    if (ownHooks !== undefined && (!shaped || Object.keys(merged).length < Object.keys(ownHooks).length)) {
        warnings.push('hooks in the --settings of launch_args that are not lists of entries are left out');
    }
    for (const [event, entries] of Object.entries(all)) merged[event] = [...(merged[event] ?? []), ...entries];
    const path = join(workerDir, 'guard-settings.json');
    writeFileSync(path, JSON.stringify({ ...rest, hooks: merged }, null, 2) + '\n');
    return { args: ['--settings', path], warning: warnings.join('; ') || null };
}
