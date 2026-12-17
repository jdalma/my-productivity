/**
 * `my-team api guide` [pure] — a part of the board rules, read right before the work it is for (the overlay says when).
 * It prints what the installed my-team would write into the overlay, so a worker started before an update still reads
 * the rules of now. The worker's role in the team decides the few lines that differ between roles.
 *
 * Input:  { topic, team_name; worker }   topic: review | pm; worker defaults to the one MY_TEAM_WORKER names
 * Output: { ok, topic, guide, warnings? } guide is the Markdown text; warnings names a worker preset that is not JSON
 */

import { existsSync, readdirSync, readFileSync } from 'fs';
import { homedir } from 'os';
import { join } from 'path';

import { BoardError } from '../../board/core/rules.js';
import { GUIDE_TOPICS, generateGuide } from '../../lib/worker-bootstrap.js';
import { loadManifest } from '../_manifest.js';

export function runApiGuide(input = {}, env = process.env) {
    if (!GUIDE_TOPICS.includes(input.topic)) throw new BoardError('invalid', `topic is one of ${GUIDE_TOPICS.join(', ')}`);
    if (!input.team_name) throw new BoardError('invalid', 'team_name is required (a worker process gets it from MY_TEAM_WORKER; elsewhere give --team)');
    const manifest = loadManifest(input.team_name);
    const pinned = env.MY_TEAM_WORKER ?? '';
    const worker = input.worker ?? (pinned.includes('/') ? pinned.slice(pinned.indexOf('/') + 1) : undefined);
    const me = (manifest.workers ?? []).find((w) => w.name === worker);
    // a manifest that does not say (a start before solo was recorded) may be a solo team's, whose pm has no
    // Delegation discipline to be pointed to: the guide spells those rules out, which holds for either kind
    const solo = manifest.solo !== false;
    const { presets, warnings } = input.topic === 'pm' ? readPresets() : { presets: [], warnings: [] };
    const guide = generateGuide(input.topic, { teamName: manifest.team_name ?? input.team_name, workerRole: me?.role ?? null, solo, presets });
    return { ok: true, topic: input.topic, guide, ...(warnings.length ? { warnings } : {}) };
}

// the presets are the user's files (my-team-config skill, "프리셋으로 추가"): a broken one is left out, not fatal
function readPresets() {
    const dir = join(homedir(), '.my-team', 'workers');
    const presets = [], warnings = [];
    if (!existsSync(dir)) return { presets, warnings };
    for (const file of readdirSync(dir).filter((f) => f.endsWith('.json')).sort()) {
        try {
            presets.push({ name: file.slice(0, -'.json'.length), description: JSON.parse(readFileSync(join(dir, file), 'utf-8')).description });
        } catch {
            warnings.push(`worker preset ${file} is not JSON: left out of the list`);
        }
    }
    return { presets, warnings };
}
