#!/usr/bin/env node
/**
 * github-release.mjs — make sure a release exists on GitHub for a version
 * that was just pushed to the appcast, with its DMG attached.
 *
 * The in-app updater reads the appcast (release-upload.mjs); the GitHub
 * Releases page was only ever filled in by hand, so versions shipped through
 * the updater could be missing from it (issue #75: 5.0.6 and 5.0.7). Running
 * this right after release-upload.mjs keeps the two in step.
 *
 * Idempotent: an existing release for the tag is reused (its notes, title and
 * state are left alone, so notes written by hand survive a re-run), and the
 * asset is uploaded only when the release has no asset of that name yet.
 * Uses only Node's built-in fetch; no npm dependencies.
 *
 * Required env vars:
 *   GITHUB_TOKEN   Token allowed to write the repository's contents
 *                  (fine-grained: Contents read & write).
 *
 * Usage:
 *   node tools/github-release.mjs \
 *        --file Bromure-5.0.8.dmg \
 *        --version 5.0.8 \
 *        --commit "$GIT_COMMIT" \
 *        [--repo rderaison/bromure] \
 *        [--tag-prefix v] \
 *        [--name-prefix "Bromure Web Browser"] \
 *        [--notes-file notes.md] \
 *        [--prerelease] [--draft] [--dry-run]
 */

import { readFileSync, statSync } from "node:fs";
import { basename } from "node:path";
import { parseArgs } from "node:util";

const { values } = parseArgs({
  options: {
    file: { type: "string" },
    version: { type: "string" },
    commit: { type: "string" },
    repo: { type: "string", default: "rderaison/bromure" },
    "tag-prefix": { type: "string", default: "v" },
    "name-prefix": { type: "string", default: "Bromure Web Browser" },
    "notes-file": { type: "string" },
    prerelease: { type: "boolean", default: false },
    draft: { type: "boolean", default: false },
    "dry-run": { type: "boolean", default: false },
  },
});

function die(msg) {
  console.error(`github-release: ${msg}`);
  process.exit(1);
}

if (!values.file) die("--file is required");
if (!values.version) die("--version is required");
if (!/^\d+\.\d+(\.\d+)?(-[A-Za-z0-9._-]+)?$/.test(values.version)) {
  die(`invalid version string: ${values.version}`);
}
if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(values.repo)) {
  die(`invalid --repo: ${values.repo}`);
}
if (values.commit && !/^[0-9a-f]{7,40}$/i.test(values.commit)) {
  die(`--commit must be a commit SHA: ${values.commit}`);
}

const FILE = values.file;
const ASSET_NAME = basename(FILE);
const VERSION = values.version;
const REPO = values.repo;
const TAG = `${values["tag-prefix"]}${VERSION}`;
const NAME = `${values["name-prefix"]} ${VERSION}`;
const BODY = values["notes-file"]
  ? readFileSync(values["notes-file"], "utf8")
  : `Version ${VERSION} of ${values["name-prefix"]}.\n`;
const DRY_RUN = values["dry-run"];
const API = "https://api.github.com";
const UPLOADS = "https://uploads.github.com";

let size;
try {
  size = statSync(FILE).size;
} catch (e) {
  die(`cannot read ${FILE}: ${e.message}`);
}

const token = process.env.GITHUB_TOKEN;
if (!token && !DRY_RUN) die("GITHUB_TOKEN is not set");

const headers = {
  Accept: "application/vnd.github+json",
  "X-GitHub-Api-Version": "2022-11-28",
  "User-Agent": "bromure-release-tools",
  ...(token ? { Authorization: `Bearer ${token}` } : {}),
};

async function gh(method, url, body, extraHeaders = {}) {
  const res = await fetch(url, {
    method,
    headers: { ...headers, ...extraHeaders },
    body,
  });
  const text = await res.text();
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
    /* non-JSON error page */
  }
  return { status: res.status, ok: res.ok, json, text };
}

async function findRelease() {
  // releases/tags/{tag} does not return drafts, so a draft made by an
  // earlier run (or by hand) is looked for in the list as well.
  const byTag = await gh("GET", `${API}/repos/${REPO}/releases/tags/${encodeURIComponent(TAG)}`);
  if (byTag.ok) return byTag.json;
  if (byTag.status !== 404) die(`looking up ${TAG}: HTTP ${byTag.status} ${byTag.text}`);
  const list = await gh("GET", `${API}/repos/${REPO}/releases?per_page=100`);
  if (!list.ok) die(`listing releases: HTTP ${list.status} ${list.text}`);
  return (list.json || []).find((r) => r.tag_name === TAG) || null;
}

async function main() {
  console.log(`github-release: ${REPO} ${TAG} "${NAME}" ← ${ASSET_NAME} (${size} bytes)`);
  if (DRY_RUN) {
    console.log(JSON.stringify({
      tag_name: TAG,
      target_commitish: values.commit || "(default branch)",
      name: NAME,
      body: BODY,
      draft: values.draft,
      prerelease: values.prerelease,
    }, null, 2));
    return;
  }

  let release = await findRelease();
  if (release) {
    console.log(`github-release: release for ${TAG} exists (id ${release.id}), keeping its notes`);
  } else {
    const payload = {
      tag_name: TAG,
      name: NAME,
      body: BODY,
      draft: values.draft,
      prerelease: values.prerelease,
      // Only a stable, published browser release should become "Latest";
      // GitHub picks by date and semver otherwise ("legacy" = by date).
      make_latest: values.draft || values.prerelease ? "false" : "legacy",
    };
    if (values.commit) payload.target_commitish = values.commit;
    const created = await gh("POST", `${API}/repos/${REPO}/releases`, JSON.stringify(payload), {
      "Content-Type": "application/json",
    });
    if (!created.ok) die(`creating release ${TAG}: HTTP ${created.status} ${created.text}`);
    release = created.json;
    console.log(`github-release: created ${release.html_url}`);
  }

  if ((release.assets || []).some((a) => a.name === ASSET_NAME)) {
    console.log(`github-release: ${ASSET_NAME} already attached, nothing to upload`);
    return;
  }

  const uploadURL = `${UPLOADS}/repos/${REPO}/releases/${release.id}/assets?name=${encodeURIComponent(ASSET_NAME)}`;
  const contentType = ASSET_NAME.endsWith(".dmg") ? "application/x-apple-diskimage" : "application/octet-stream";
  const up = await gh("POST", uploadURL, readFileSync(FILE), {
    "Content-Type": contentType,
    "Content-Length": String(size),
  });
  if (!up.ok) die(`uploading ${ASSET_NAME}: HTTP ${up.status} ${up.text}`);
  console.log(`github-release: uploaded ${up.json.browser_download_url}`);
}

main().catch((e) => die(e.stack || String(e)));
