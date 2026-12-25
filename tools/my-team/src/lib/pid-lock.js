/**
 * A lock file that names the process holding it, so a lock whose holder died is told from one in use and taken over.
 */

import { linkSync, readFileSync, rmSync, writeFileSync } from 'fs';
import { dirname } from 'path';

import { ensureDirWithMode } from './fs-utils.js';

function readLock(lockPath) {
    try {
        return readFileSync(lockPath, 'utf-8');
    } catch (err) {
        if (err.code === 'ENOENT') return null;
        throw err;
    }
}

function pidAlive(pid) {
    if (!Number.isInteger(pid) || pid <= 0) return false;
    try {
        process.kill(pid, 0);
        return true;
    } catch (err) {
        return err.code !== 'ESRCH';
    }
}

// ponytail: content is re-read right before unlink, so a lock replaced in the microseconds between the
// read and the unlink can still be removed; close that with a rename-based or flock lock if it ever bites.
function unlinkIfContent(lockPath, content) {
    if (readLock(lockPath) === content) rmSync(lockPath, { force: true });
}

/**
 * Takes the lock at `lockPath` without waiting: {release} when it is this call's, {heldBy: pid} while a live process
 * (this one included) holds it. Its content is a token unique to this call, so release() never removes another's lock.
 */
export function tryPidLock(lockPath) {
    ensureDirWithMode(dirname(lockPath));
    const token = `${process.pid}:${Math.random().toString(36).slice(2)}`;
    // The token is written to a private file first and linked into place, so the lock path never
    // exists without its token: a crash between create and write cannot leave an empty lock.
    const tokenFile = `${lockPath}.${token.replace(':', '-')}`;
    writeFileSync(tokenFile, token, { mode: 0o600 });
    try {
        for (;;) {
            try {
                linkSync(tokenFile, lockPath);
                return { release: () => unlinkIfContent(lockPath, token) };
            } catch (err) {
                if (err.code !== 'EEXIST') throw err;
            }
            const held = readLock(lockPath);
            if (held === null) continue;
            const pid = Number.parseInt(held, 10);
            if (pidAlive(pid)) return { heldBy: pid };
            unlinkIfContent(lockPath, held);
        }
    } finally {
        rmSync(tokenFile, { force: true });
    }
}

const sleepCell = new Int32Array(new SharedArrayBuffer(4));

/**
 * Run `fn` while holding the lock at `lockPath`. Synchronous on purpose: no critical section spans an await, so two
 * calls in one process can never deadlock on each other. Only a lock whose holder pid is dead is taken over; a live
 * holder, however slow, keeps it and the waiter throws after `waitMs`.
 */
export function withPidLock(lockPath, fn, waitMs = 10_000) {
    const deadline = Date.now() + waitMs;
    let lock = tryPidLock(lockPath);
    while (!lock.release) {
        if (Date.now() > deadline) throw new Error(`lock ${lockPath} still held by live pid ${lock.heldBy} after ${waitMs}ms`);
        Atomics.wait(sleepCell, 0, 0, 5);
        lock = tryPidLock(lockPath);
    }
    try {
        return fn();
    } finally {
        lock.release();
    }
}
