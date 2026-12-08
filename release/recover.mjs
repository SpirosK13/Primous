// Herstel van een onvolledige release (issue #4, reviews R5, R11, R12 en R13).
//
// Situatie: semantic-release heeft de tag vX.Y.Z al gepusht, maar het maken van
// de GitHub Release of het uploaden van het distributiearchief is mislukt. Een
// volgende run van semantic-release ziet de tag als bestaande release en maakt
// niets opnieuw. Deze procedure maakt de release voor die bestaande tag compleet:
//
// - de tag wordt nooit aangemaakt, verplaatst of verwijderd;
// - handmatige releases van vóór de automatisering (t/m "manual_releases_until"
//   in release/policy.json, nu 0.1.0) zijn nooit onvolledig en worden overgeslagen;
// - een onvolledige release wordt alleen hersteld met bewijs (fail closed), en
//   dat bewijs wordt ook in een dry-run gecontroleerd:
//   1. de versie volgt volgens het versiebeleid uit de commits sinds de vorige tag;
//   2. een geautoriseerde uitvoering van de releaseworkflow (release.yml op main,
//      in deze repository) heeft voor precies de getagde commit de publicatiestap
//      uitgevoerd: job "release (SHA)" met stap "semantic-release (publiceren)".
//      Die job draait alleen nadat de releasegate de commit heeft goedgekeurd;
//   3. de releasegate slaagt opnieuw op de getagde commit (historische toets met
//      de gateconfiguratie uit die commit en de wijzigingen sinds de vorige tag);
// - een asset met een verwachte naam die niet volledig is geüpload (status anders
//   dan "uploaded") of dubbel voorkomt, stopt de procedure: niets wordt
//   automatisch verwijderd of overschreven (zie CONTRIBUTING.md);
// - het archief wordt reproduceerbaar opnieuw gebouwd uit precies de getagde
//   commit; een al aanwezige asset moet byte voor byte gelijk zijn;
// - ontbreekt de release, dan wordt hij als concept aangemaakt, worden de assets
//   geüpload en wordt hij daarna gepubliceerd;
// - herhaalbaar: een complete release wordt niet aangeraakt.
//
// Gebruik (workflow Release, job release, vóór semantic-release):
//   node release/recover.mjs --tag vX.Y.Z --previous-tag vA.B.C [--dry-run]
// Vereist GITHUB_TOKEN (contents: write; actions, checks, statuses: read) en
// GITHUB_REPOSITORY.

import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { buildNotes, decideReleaseType, loadPolicy } from "./plugin.mjs";

const TAG_RE = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const SHA_RE = /^[0-9a-f]{40}$/;

// Herkenning van de publicerende releasejob; moet overeenkomen met release.yml.
export const RELEASE_WORKFLOW = ".github/workflows/release.yml";
export const PUBLISH_STEP = "semantic-release (publiceren)";
export const releaseJobName = (sha) => `release (${sha})`;
const RELEASE_EVENTS = ["workflow_run", "workflow_dispatch"];
const RAN = ["success", "failure"];

function parseVersion(version) {
  return String(version).split(".").map((part) => Number.parseInt(part, 10));
}

export function compareVersions(a, b) {
  const [x, y] = [parseVersion(a), parseVersion(b)];
  for (let i = 0; i < 3; i += 1) if (x[i] !== y[i]) return x[i] < y[i] ? -1 : 1;
  return 0;
}

export function nextVersion(version, type) {
  const [major, minor, patch] = parseVersion(version);
  if (type === "major") return `${major + 1}.0.0`;
  if (type === "minor") return `${major}.${minor + 1}.0`;
  return `${major}.${minor}.${patch + 1}`;
}

// Handmatige release van vóór de automatisering (review R12): nooit herstellen.
export function isManualRelease(version, policy) {
  return Boolean(policy.manual_releases_until) && compareVersions(version, policy.manual_releases_until) <= 0;
}

function git(cwd, ...args) {
  return execFileSync("git", args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
}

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
    runsForCommit: (sha) => request("GET", `${base}/actions/runs?head_sha=${sha}&per_page=100`),
    async jobsForRun(id) {
      const all = [];
      for (let page = 1; ; page += 1) {
        const batch = await request("GET", `${base}/actions/runs/${id}/jobs?filter=all&per_page=100&page=${page}`);
        all.push(...batch.jobs);
        if (batch.jobs.length < 100) return all;
      }
    },
    checkRuns: (sha) => request("GET", `${base}/commits/${sha}/check-runs?per_page=100`),
    statuses: (sha) => request("GET", `${base}/commits/${sha}/statuses?per_page=100`),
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

// Bewijs dat de tag door een geautoriseerde release-uitvoering is gemaakt en dat
// de getagde commit aan de releasevoorwaarden voldeed (review R11). Geeft de
// gevonden problemen; een lege lijst betekent: bewijs compleet.
export async function collectEvidence({ api, repository, tag, previousTag, cwd, policy, gate }) {
  const problems = [];
  let sha;
  try {
    sha = git(cwd, "rev-parse", "--verify", "--quiet", "--end-of-options", `refs/tags/${tag}^{commit}`);
  } catch {
    return [`tag ${tag} bestaat niet lokaal`];
  }
  if (!SHA_RE.test(sha)) return [`tag ${tag} wijst niet naar een commit`];

  // 1. De versie volgt uit het versiebeleid.
  if (!previousTag || !TAG_RE.test(previousTag)) {
    problems.push(`geen vorige release-tag voor ${tag}; de versie is niet te controleren`);
  } else {
    let messages = [];
    try {
      const log = git(cwd, "log", "--format=%B%x1e", `${previousTag}..refs/tags/${tag}`);
      messages = log.split("\x1e").map((m) => m.trim()).filter(Boolean);
    } catch {
      problems.push(`${previousTag} is geen voorouder van ${tag}`);
    }
    const previous = previousTag.slice(1);
    const type = decideReleaseType(messages, previous, policy);
    const expected = type ? nextVersion(previous, type) : null;
    if (expected !== tag.slice(1)) {
      problems.push(
        `versie ${tag.slice(1)} volgt niet uit de commits sinds ${previousTag} (verwacht: ${expected ?? "geen release"})`,
      );
    }
  }

  // 2. Een geautoriseerde release-uitvoering heeft precies deze commit gepubliceerd.
  const runs = await api.runsForCommit(sha);
  const list = Array.isArray(runs?.workflow_runs) ? runs.workflow_runs : null;
  if (!list || (runs.total_count ?? list.length) > list.length) {
    problems.push(`onvolledige lijst workflow-runs voor ${sha}`);
  } else {
    const candidates = list.filter(
      (run) =>
        run.path === RELEASE_WORKFLOW &&
        RELEASE_EVENTS.includes(run.event) &&
        run.head_branch === "main" &&
        run.repository?.full_name === repository &&
        run.head_repository?.full_name === repository,
    );
    let found = false;
    for (const run of candidates) {
      const jobs = await api.jobsForRun(run.id);
      found ||= jobs.some(
        (job) =>
          job.name === releaseJobName(sha) &&
          job.head_sha === sha &&
          RAN.includes(job.conclusion) &&
          (job.steps ?? []).some((step) => step.name === PUBLISH_STEP && RAN.includes(step.conclusion)),
      );
      if (found) break;
    }
    if (!found) {
      problems.push(
        `geen geautoriseerde release-uitvoering gevonden die ${sha} heeft gepubliceerd ` +
          `(${RELEASE_WORKFLOW} op main, job '${releaseJobName(sha)}', stap '${PUBLISH_STEP}')`,
      );
    }
    // 3. De releasevoorwaarden golden op de getagde commit.
    const result = await gate({ sha, tag, previousTag, runs });
    if (result.code !== 0) {
      problems.push(`releasegate slaagt niet op ${tag} (${sha}):\n${result.output.trim()}`);
    }
  }
  return problems;
}

// Historische toets met de releasegate (scripts/check_release_gate.py --historical).
export function gateRunner({ api, cwd, repository, script = path.join(cwd, "scripts", "check_release_gate.py") }) {
  return async ({ sha, tag, previousTag, runs }) => {
    const dir = mkdtempSync(path.join(tmpdir(), "primous-gate-"));
    try {
      const file = (name, data) => {
        writeFileSync(path.join(dir, name), typeof data === "string" ? data : JSON.stringify(data));
        return path.join(dir, name);
      };
      let config;
      try {
        config = git(cwd, "show", `refs/tags/${tag}:.github/release-gate.json`);
      } catch {
        return { code: 1, output: `${tag} bevat geen .github/release-gate.json` };
      }
      const changed = git(cwd, "diff", "--name-only", previousTag, `refs/tags/${tag}`);
      const args = [
        "-I", script, "decide", "--historical",
        "--config", file("gate.json", config),
        "--repository", repository,
        "--sha", sha,
        "--check-runs", file("check-runs.json", await api.checkRuns(sha)),
        "--workflow-runs", file("runs.json", runs),
        "--statuses", file("statuses.json", await api.statuses(sha)),
        "--changed-files", file("changed.txt", `${changed}\n`),
      ];
      const result = spawnSync("python3", args, { encoding: "utf8" });
      return { code: result.status ?? 1, output: `${result.stdout ?? ""}${result.stderr ?? ""}` };
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  };
}

export async function recoverRelease({ api, tag, cwd, dryRun = false, logger = console, build, notes, evidence, policy }) {
  const match = TAG_RE.exec(tag ?? "");
  if (!match) throw new Error(`ongeldige release-tag '${tag}'`);
  const version = tag.slice(1);
  if (isManualRelease(version, policy ?? loadPolicy(cwd))) {
    logger.log(`${tag} is een handmatige release van vóór de automatisering; niet herstellen.`);
    return { state: "manual", missing: [] };
  }
  const names = assetNames(version);

  const releases = (await api.listReleases()).filter((release) => release.tag_name === tag);
  if (releases.length > 1) {
    throw new Error(`er zijn ${releases.length} releases voor ${tag}; los dit handmatig op.`);
  }
  let release = releases[0];
  const expected = (release?.assets ?? []).filter((asset) => names.includes(asset.name));
  const conflicts = expected.filter(
    (asset) => asset.state !== "uploaded" || expected.filter((other) => other.name === asset.name).length > 1,
  );
  if (conflicts.length > 0) {
    const list = conflicts.map((asset) => `${asset.name} (id ${asset.id}, status ${asset.state})`).join(", ");
    throw new Error(
      `release ${tag} heeft onvolledige of dubbele assets: ${list}. Niets gewijzigd. Verwijder alleen deze ` +
        `asset(s) handmatig (zie CONTRIBUTING.md, Herstel van een onvolledige release) en start de workflow opnieuw.`,
    );
  }
  const present = new Map(expected.map((asset) => [asset.name, asset]));
  const missing = names.filter((name) => !present.has(name));

  if (release && !release.draft && missing.length === 0) {
    logger.log(`Release ${tag} is compleet.`);
    return { state: "complete", missing: [] };
  }

  const problem = !release ? "geen GitHub Release" : release.draft ? "release is nog een concept" : "assets ontbreken";
  logger.log(`Onvolledige release ${tag}: ${problem}; ontbrekend: ${missing.join(", ") || "geen"}.`);

  const problems = await evidence();
  if (problems.length > 0) {
    throw new Error(
      `herstel van ${tag} geweigerd, onvoldoende bewijs (fail closed):\n- ${problems.join("\n- ")}\n` +
        "Niets gewijzigd; onderzoek dit handmatig (zie CONTRIBUTING.md).",
    );
  }
  logger.log(`Bewijs voor ${tag} compleet: versiebeleid, geautoriseerde release-uitvoering en releasegate.`);
  if (dryRun) return { state: "incomplete", missing, dryRun: true };

  const built = build({ cwd, tag, version });
  for (const [name, asset] of present) {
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
  const api = githubApi({ token, repository });
  const policy = loadPolicy(cwd);
  const result = await recoverRelease({
    api,
    tag: args.tag,
    cwd,
    dryRun: args.dryRun,
    policy,
    build: buildAssets,
    notes: () =>
      releaseNotes({ cwd, tag: args.tag, previousTag: args.previousTag, repositoryUrl: `https://github.com/${repository}` }),
    evidence: () =>
      collectEvidence({
        api,
        repository,
        tag: args.tag,
        previousTag: args.previousTag,
        cwd,
        policy,
        gate: gateRunner({ api, cwd, repository }),
      }),
  });
  console.log(`Resultaat: ${result.state}`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`FOUT: ${error.message}`);
    process.exit(1);
  });
}
