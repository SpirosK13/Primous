// Herstel van een onvolledige release (issue #4, review R5).
//
// Situatie: semantic-release heeft de tag vX.Y.Z al gepusht, maar het maken van
// de GitHub Release of het uploaden van het distributiearchief is mislukt. Een
// volgende run van semantic-release ziet de tag als bestaande release en maakt
// niets opnieuw. Deze procedure maakt de release voor die bestaande tag compleet:
//
// - de tag wordt nooit aangemaakt, verplaatst of verwijderd;
// - het archief wordt reproduceerbaar opnieuw gebouwd uit precies de getagde
//   commit (scripts/build-dist.sh VERSIE MAP TAG);
// - ontbreekt de release, dan wordt hij als concept aangemaakt, worden de assets
//   geüpload en wordt hij daarna gepubliceerd;
// - ontbrekende assets worden toegevoegd; een al aanwezige asset moet byte voor
//   byte gelijk zijn aan de herbouwde versie, anders stopt de procedure (handmatig
//   onderzoeken; niets wordt overschreven);
// - herhaalbaar: een complete release wordt niet aangeraakt.
//
// Gebruik (workflow Release, job release, vóór semantic-release):
//   node release/recover.mjs --tag vX.Y.Z --previous-tag vA.B.C [--dry-run]
// Vereist GITHUB_TOKEN en GITHUB_REPOSITORY.

import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { buildNotes, loadPolicy } from "./plugin.mjs";

const TAG_RE = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;

export function assetNames(version) {
  return [`primous-${version}.tar.gz`, `primous-${version}.tar.gz.sha256`];
}

export function githubApi({ token, repository, apiUrl = "https://api.github.com", fetchImpl = fetch }) {
  const headers = {
    Authorization: `Bearer ${token}`,
    Accept: "application/vnd.github+json",
    "X-GitHub-Api-Version": "2022-11-28",
  };
  async function request(method, url, { body, extraHeaders, raw } = {}) {
    const response = await fetchImpl(url, { method, headers: { ...headers, ...extraHeaders }, body });
    if (!response.ok) throw new Error(`GitHub API ${method} ${url}: ${response.status}`);
    return raw ? Buffer.from(await response.arrayBuffer()) : response.json();
  }
  const base = `${apiUrl}/repos/${repository}`;
  return {
    async listReleases() {
      const all = [];
      for (let page = 1; ; page += 1) {
        const batch = await request("GET", `${base}/releases?per_page=100&page=${page}`);
        all.push(...batch);
        if (batch.length < 100) return all;
      }
    },
    createRelease: (data) =>
      request("POST", `${base}/releases`, { body: JSON.stringify(data), extraHeaders: { "Content-Type": "application/json" } }),
    updateRelease: (id, data) =>
      request("PATCH", `${base}/releases/${id}`, {
        body: JSON.stringify(data),
        extraHeaders: { "Content-Type": "application/json" },
      }),
    uploadAsset: (release, name, content) =>
      request("POST", `${release.upload_url.replace(/\{.*$/, "")}?name=${encodeURIComponent(name)}`, {
        body: content,
        extraHeaders: { "Content-Type": "application/octet-stream" },
      }),
    downloadAsset: (asset) =>
      request("GET", `${base}/releases/assets/${asset.id}`, {
        raw: true,
        extraHeaders: { Accept: "application/octet-stream" },
      }),
  };
}

// Bouwt het archief voor de tag in een tijdelijke map en geeft de inhoud per assetnaam.
export function buildAssets({ cwd, tag, version }) {
  const out = mkdtempSync(path.join(tmpdir(), "primous-recover-"));
  try {
    execFileSync(path.join(cwd, "scripts", "build-dist.sh"), [version, out, tag], { cwd, stdio: "pipe" });
    return new Map(assetNames(version).map((name) => [name, readFileSync(path.join(out, name))]));
  } finally {
    rmSync(out, { recursive: true, force: true });
  }
}

export function releaseNotes({ cwd, tag, previousTag, repositoryUrl }) {
  const range = previousTag ? `${previousTag}..${tag}` : tag;
  const log = execFileSync("git", ["log", "--format=%H%x1f%B%x1e", range], { cwd, encoding: "utf8" });
  const commits = log
    .split("\x1e")
    .map((entry) => entry.trim())
    .filter(Boolean)
    .map((entry) => {
      const [hash, message] = entry.split("\x1f");
      return { hash, message };
    });
  const date = execFileSync("git", ["log", "-1", "--format=%cs", tag], { cwd, encoding: "utf8" }).trim();
  const notes = buildNotes({
    commits,
    lastRelease: previousTag ? { version: previousTag.slice(1), gitTag: previousTag } : {},
    nextRelease: { version: tag.slice(1), gitTag: tag },
    repositoryUrl,
    policy: loadPolicy(cwd),
    date,
  });
  return `${notes}\n_Deze release is achteraf compleet gemaakt door de releaseworkflow na een onvolledige publicatie._\n`;
}

export async function recoverRelease({ api, tag, cwd, dryRun = false, logger = console, build, notes }) {
  const match = TAG_RE.exec(tag ?? "");
  if (!match) throw new Error(`ongeldige release-tag '${tag}'`);
  const version = tag.slice(1);
  const names = assetNames(version);

  const releases = (await api.listReleases()).filter((release) => release.tag_name === tag);
  if (releases.length > 1) {
    throw new Error(`er zijn ${releases.length} releases voor ${tag}; los dit handmatig op.`);
  }
  let release = releases[0];
  const present = new Map(
    (release?.assets ?? []).filter((asset) => asset.state === "uploaded").map((asset) => [asset.name, asset]),
  );
  const missing = names.filter((name) => !present.has(name));

  if (release && !release.draft && missing.length === 0) {
    logger.log(`Release ${tag} is compleet.`);
    return { state: "complete", missing: [] };
  }

  const problem = !release ? "geen GitHub Release" : release.draft ? "release is nog een concept" : "assets ontbreken";
  logger.log(`Onvolledige release ${tag}: ${problem}; ontbrekend: ${missing.join(", ") || "geen"}.`);
  if (dryRun) return { state: "incomplete", missing, dryRun: true };

  const built = build({ cwd, tag, version });
  for (const [name, asset] of present) {
    if (!names.includes(name)) continue;
    const existing = Buffer.from(await api.downloadAsset(asset));
    if (!existing.equals(built.get(name))) {
      throw new Error(
        `asset ${name} van ${tag} wijkt af van het herbouwde archief; niets gewijzigd, onderzoek dit handmatig.`,
      );
    }
  }

  if (!release) {
    release = await api.createRelease({ tag_name: tag, name: tag, body: notes(), draft: true });
    logger.log(`Concept-release voor ${tag} aangemaakt.`);
  }
  for (const name of missing) {
    await api.uploadAsset(release, name, built.get(name));
    logger.log(`Asset ${name} geüpload.`);
  }
  if (release.draft) {
    await api.updateRelease(release.id, { draft: false });
    logger.log(`Release ${tag} gepubliceerd.`);
  }
  return { state: "recovered", missing };
}

async function main(argv) {
  const args = { dryRun: false };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--tag") args.tag = argv[++i];
    else if (argv[i] === "--previous-tag") args.previousTag = argv[++i];
    else if (argv[i] === "--dry-run") args.dryRun = true;
    else throw new Error(`onbekende optie ${argv[i]}`);
  }
  if (!args.tag) {
    console.log("Geen vorige release-tag; niets te herstellen.");
    return;
  }
  if (args.previousTag && !TAG_RE.test(args.previousTag)) throw new Error(`ongeldige vorige tag '${args.previousTag}'`);
  const { GITHUB_TOKEN: token, GITHUB_REPOSITORY: repository } = process.env;
  if (!token || !/^[\w.-]+\/[\w.-]+$/.test(repository ?? "")) throw new Error("GITHUB_TOKEN of GITHUB_REPOSITORY ontbreekt.");
  const cwd = process.cwd();
  const result = await recoverRelease({
    api: githubApi({ token, repository }),
    tag: args.tag,
    cwd,
    dryRun: args.dryRun,
    build: buildAssets,
    notes: () =>
      releaseNotes({ cwd, tag: args.tag, previousTag: args.previousTag, repositoryUrl: `https://github.com/${repository}` }),
  });
  console.log(`Resultaat: ${result.state}`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`FOUT: ${error.message}`);
    process.exit(1);
  });
}
