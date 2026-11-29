#!/usr/bin/env node
// Refuse to install a dependency published less than --min-hours ago (12 by
// default): a hijacked maintainer account's malicious release is usually
// caught and pulled within hours, so a build never takes a version that new.
//
//   node check-release-age.mjs [--min-hours 12] [path/to/package-lock.json]
//
// `npm ci` installs exactly what package-lock.json pins and ignores npm's own
// `min-release-age` / `before` settings once a lockfile names a version, so
// the pinned versions are checked here, before `npm ci` runs: each one's
// publish time from the registry's metadata. Any version too young, or one
// whose age can't be established (not from the npm registry, a registry
// error), fails the check -- it never passes on a guess. Node builtins only.

import { readFileSync } from 'node:fs';

const args = process.argv.slice(2);
let minHours = 12;
let lockPath = 'package-lock.json';
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--min-hours') minHours = Number(args[++i]);
  else lockPath = args[i];
}
if (!Number.isFinite(minHours) || minHours < 0) {
  console.error('check-release-age: --min-hours needs a number');
  process.exit(2);
}
const registry = (process.env.NPM_CONFIG_REGISTRY || 'https://registry.npmjs.org').replace(/\/+$/, '');
const cutoff = Date.now() - minHours * 3600 * 1000;

const lock = JSON.parse(readFileSync(lockPath, 'utf8'));
if (!lock.packages) {
  console.error(`check-release-age: ${lockPath} has no "packages" (lockfileVersion 2 or later needed)`);
  process.exit(2);
}

// name -> set of pinned versions. A package's name is its path after the last
// node_modules/ (or its `name` field, for an aliased install).
const pinned = new Map();
const problems = [];
for (const [path, meta] of Object.entries(lock.packages)) {
  if (!path || meta.link || meta.inBundle) continue;   // the project itself, workspaces, bundled deps
  const name = meta.name || path.slice(path.lastIndexOf('node_modules/') + 'node_modules/'.length);
  if (!meta.version || !meta.resolved) {
    problems.push(`${name}: no pinned version/resolved URL in the lockfile`);
    continue;
  }
  if (!meta.resolved.startsWith(registry + '/')) {
    problems.push(`${name}@${meta.version}: not from ${registry} (${meta.resolved}), so its age can't be checked`);
    continue;
  }
  // The tarball must be that version's own: an edited lock that kept an old
  // version string but pointed `resolved` elsewhere would pass on the old
  // version's age.
  const tarball = `${registry}/${name}/-/${name.slice(name.lastIndexOf('/') + 1)}-${meta.version}.tgz`;
  if (meta.resolved !== tarball) {
    problems.push(`${name}@${meta.version}: resolved ${meta.resolved}, not that version's tarball ${tarball}`);
    continue;
  }
  if (!pinned.has(name)) pinned.set(name, new Set());
  pinned.get(name).add(meta.version);
}

async function publishTimes(name) {
  const url = `${registry}/${name.replace('/', '%2F')}`;
  for (let attempt = 1; ; attempt++) {
    try {
      // The full document: the abbreviated one npm installs from has no `time`.
      const res = await fetch(url, { headers: { accept: 'application/json' } });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const doc = await res.json();
      return doc.time || {};
    } catch (e) {
      if (attempt >= 3) throw new Error(`${url}: ${e.message}`);
      await new Promise(r => setTimeout(r, 1000 * attempt));
    }
  }
}

const names = [...pinned.keys()];
let next = 0;
async function worker() {
  while (next < names.length) {
    const name = names[next++];
    let times;
    try {
      times = await publishTimes(name);
    } catch (e) {
      problems.push(`${name}: couldn't read its publish times (${e.message})`);
      continue;
    }
    for (const v of pinned.get(name)) {
      const t = Date.parse(times[v]);
      if (!Number.isFinite(t)) problems.push(`${name}@${v}: the registry gives no publish time`);
      else if (t > cutoff) {
        const hours = ((Date.now() - t) / 3600000).toFixed(1);
        problems.push(`${name}@${v}: published ${times[v]} (${hours} h ago, under ${minHours} h)`);
      }
    }
  }
}
await Promise.all(Array.from({ length: 8 }, worker));

if (problems.length) {
  console.error(`check-release-age: ${problems.length} problem(s) in ${lockPath}:`);
  for (const p of problems.sort()) console.error(`  - ${p}`);
  console.error(`Pin older versions in ${lockPath} (or wait until they are ${minHours} h old).`);
  process.exit(1);
}
console.log(`check-release-age: ${[...pinned.values()].reduce((n, s) => n + s.size, 0)} pinned versions, all at least ${minHours} h old.`);
