// Controle en herstel van een onvolledige release (issue #4, reviews R5 en R11–R15).
//
// Situatie: semantic-release heeft de tag vX.Y.Z al gepusht, maar het maken van
// de GitHub Release of het uploaden van het distributiearchief is mislukt. Een
// volgende run van semantic-release ziet de tag als bestaande release en maakt
// niets opnieuw.
//
// check (automatisch, job release, vóór semantic-release; schrijft nooit):
// - handmatige releases van vóór de automatisering (t/m "manual_releases_until"
//   in release/policy.json, nu 0.1.0) worden overgeslagen;
// - een complete release wordt gecontroleerd op inhoud: beide assets moeten byte
//   voor byte gelijk zijn aan het reproduceerbaar herbouwde archief van de tag;
// - is de vorige release onvolledig, afwijkend of heeft hij onvolledige of dubbele
//   assets, dan wordt verdere publicatie geblokkeerd (exitcode 1) met een rapport:
//   tag, commit, ontbrekende assets en de beschikbare validatieresultaten.
//
// recover (alleen na expliciete toestemming van de maintainer, workflow Release
// handmatig met herstel_tag en herstel_sha; zie CONTRIBUTING.md):
// - de tag moet precies naar de opgegeven SHA wijzen;
// - de getagde commit moet aan de releasevoorwaarden voldoen: de versie volgt uit
//   de commits sinds de vorige tag volgens het versiebeleid van de getagde commit,
//   en de releasegate slaagt op die commit (historische toets);
// - de tag wordt nooit aangemaakt, verplaatst of verwijderd; een geldige asset wordt
//   nooit overschreven; onvolledige of dubbele assets stoppen het herstel;
// - ontbreekt de release, dan wordt hij als concept aangemaakt, worden de assets
//   geüpload en wordt hij daarna gepubliceerd; herhaalbaar.
//
// check is de basisvalidatie van besluit M3: een complete release met correcte
// assets slaagt zonder historische toets. Dat bewijst niet dat het
// releasemechanisme hem heeft gemaakt (besluiten M2.2 en M4, SECURITY.md).
// Automatisch herstel is bewust niet voorzien (M3, reviews R6/R11).
//
// Gebruik:
//   node release/recover.mjs check --tag vX.Y.Z [--previous-tag vA.B.C]
//   node release/recover.mjs recover --tag vX.Y.Z --sha SHA [--previous-tag vA.B.C] [--dry-run]
// Vereist GITHUB_TOKEN en GITHUB_REPOSITORY.

import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { buildNotes, decideReleaseType, loadPolicy, parsePolicy } from "./plugin.mjs";

const TAG_RE = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const SHA_RE = /^[0-9a-f]{40}$/;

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

export function tagCommit(cwd, tag) {
  try {
    const sha = git(cwd, "rev-parse", "--verify", "--quiet", "--end-of-options", `refs/tags/${tag}^{commit}`);
    return SHA_RE.test(sha) ? sha : null;
  } catch {
    return null;
  }
}

// Releasevoorwaarden van de getagde commit (reviews R11 en R15). Geeft de gevonden
// problemen; een lege lijst betekent: de tag voldoet.
export async function validateTag({ cwd, tag, previousTag, gate }) {
  const sha = tagCommit(cwd, tag);
  if (!sha) return [`tag ${tag} bestaat niet of wijst niet naar een commit`];
  const problems = [];
  if (!previousTag || !TAG_RE.test(previousTag)) {
    problems.push(`geen vorige release-tag voor ${tag}; de versie is niet te controleren`);
  } else {
    let policy = null;
    try {
      policy = parsePolicy(git(cwd, "show", `refs/tags/${tag}:release/policy.json`));
    } catch (error) {
      problems.push(`versiebeleid van ${tag} niet leesbaar: ${error.message}`);
    }
    if (policy) {
      let messages = null;
      try {
        const log = git(cwd, "log", "--format=%B%x1e", `refs/tags/${previousTag}..refs/tags/${tag}`);
        messages = log.split("\x1e").map((m) => m.trim()).filter(Boolean);
      } catch {
        problems.push(`commits tussen ${previousTag} en ${tag} niet te bepalen`);
      }
      if (messages) {
        const previous = previousTag.slice(1);
        const type = decideReleaseType(messages, previous, policy);
        const expected = type ? nextVersion(previous, type) : null;
        if (expected !== tag.slice(1)) {
          problems.push(
            `versie ${tag.slice(1)} volgt niet uit de commits sinds ${previousTag} (verwacht: ${expected ?? "geen release"})`,
          );
        }
      }
    }
  }
  const result = await gate({ sha, tag, previousTag });
  if (result.code !== 0) problems.push(`releasegate slaagt niet op ${tag} (${sha}):\n${result.output.trim()}`);
  return problems;
}

// Historische toets met de releasegate (scripts/check_release_gate.py --historical),
// met de gateconfiguratie uit de getagde commit en de wijzigingen sinds de vorige tag.
export function gateRunner({ api, cwd, repository, script = path.join(cwd, "scripts", "check_release_gate.py") }) {
  return async ({ sha, tag, previousTag }) => {
    let config;
    try {
      config = git(cwd, "show", `refs/tags/${tag}:.github/release-gate.json`);
    } catch {
      return { code: 1, output: `${tag} bevat geen .github/release-gate.json` };
    }
    if (!previousTag) return { code: 1, output: "geen vorige release-tag" };
    const dir = mkdtempSync(path.join(tmpdir(), "primous-gate-"));
    try {
      const file = (name, data) => {
        writeFileSync(path.join(dir, name), typeof data === "string" ? data : JSON.stringify(data));
        return path.join(dir, name);
      };
      const changed = git(cwd, "diff", "--name-only", `refs/tags/${previousTag}`, `refs/tags/${tag}`);
      const args = [
        "-I", script, "decide", "--historical",
        "--config", file("gate.json", config),
        "--repository", repository,
        "--sha", sha,
        "--check-runs", file("check-runs.json", await api.checkRuns(sha)),
        "--workflow-runs", file("runs.json", await api.runsForCommit(sha)),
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

// Toestand van de GitHub Release voor een tag. Schrijft nooit; downloadt alleen
// om de inhoud van aanwezige assets te vergelijken met het herbouwde archief.
export async function inspectRelease({ api, tag, cwd, policy, build }) {
  if (!TAG_RE.test(tag ?? "")) throw new Error(`ongeldige release-tag '${tag}'`);
  const version = tag.slice(1);
  if (isManualRelease(version, policy)) return { state: "manual", missing: [], problems: [] };
  const names = assetNames(version);

  const releases = (await api.listReleases()).filter((release) => release.tag_name === tag);
  if (releases.length > 1) {
    return { state: "conflict", missing: [], problems: [`er zijn ${releases.length} releases voor ${tag}`] };
  }
  const release = releases[0];
  const expected = (release?.assets ?? []).filter((asset) => names.includes(asset.name));
  const conflicts = expected.filter(
    (asset) => asset.state !== "uploaded" || expected.filter((other) => other.name === asset.name).length > 1,
  );
  if (conflicts.length > 0) {
    const list = conflicts.map((asset) => `${asset.name} (id ${asset.id}, status ${asset.state})`).join(", ");
    return { state: "conflict", release, missing: [], problems: [`onvolledige of dubbele assets: ${list}`] };
  }
  const present = new Map(expected.map((asset) => [asset.name, asset]));
  const missing = names.filter((name) => !present.has(name));

  // Aanwezigheid is geen bewijs van geldige inhoud (review R14).
  const problems = [];
  if (present.size > 0) {
    const built = build({ cwd, tag, version });
    for (const [name, asset] of present) {
      if (!Buffer.from(await api.downloadAsset(asset)).equals(built.get(name))) {
        problems.push(`asset ${name} wijkt af van het herbouwde archief van ${tag}`);
      }
    }
  }
  if (problems.length > 0) return { state: "different", release, missing, problems };
  if (release && !release.draft && missing.length === 0) return { state: "complete", release, missing, problems };
  const reason = !release ? "geen GitHub Release" : release.draft ? "release is nog een concept" : "assets ontbreken";
  return { state: "incomplete", release, missing, problems: [reason] };
}

// Automatische controle vóór iedere release: blokkeert bij een onvolledige of
// afwijkende vorige release en rapporteert wat er bekend is. Schrijft nooit.
export async function checkRelease({ api, tag, cwd, policy, build, validate, logger = console }) {
  const result = await inspectRelease({ api, tag, cwd, policy, build });
  if (result.state === "manual") {
    logger.log(`${tag} is een handmatige release van vóór de automatisering; niet gecontroleerd.`);
    return { blocked: false, ...result };
  }
  if (result.state === "complete") {
    logger.log(`Release ${tag} is compleet; assets gelijk aan het herbouwde archief.`);
    return { blocked: false, ...result };
  }
  const validation = await validate();
  const lines = [
    `PUBLICATIE GEBLOKKEERD: vorige release ${tag} is niet in orde (${result.state}).`,
    `- tag: ${tag}`,
    `- commit: ${tagCommit(cwd, tag) ?? "onbekend"}`,
    `- ontbrekende assets: ${result.missing.join(", ") || "geen"}`,
    ...result.problems.map((problem) => `- probleem: ${problem}`),
    validation.length === 0
      ? "- releasevoorwaarden van de getagde commit: voldaan"
      : `- releasevoorwaarden van de getagde commit: NIET voldaan\n  ${validation.join("\n  ")}`,
    "Herstel vereist expliciete toestemming van de maintainer (zie CONTRIBUTING.md, Herstel van een onvolledige release).",
  ];
  logger.log(lines.join("\n"));
  return { blocked: true, validation, ...result };
}

// Herstel na toestemming van de maintainer, gebonden aan tag en SHA.
export async function recoverRelease({ api, tag, sha, cwd, dryRun = false, logger = console, build, notes, validate, policy }) {
  if (!TAG_RE.test(tag ?? "")) throw new Error(`ongeldige release-tag '${tag}'`);
  if (!SHA_RE.test(sha ?? "")) throw new Error("herstel vereist de volledige commit-SHA van de tag");
  const actual = tagCommit(cwd, tag);
  if (actual !== sha) {
    throw new Error(`tag ${tag} wijst naar ${actual ?? "niets"}, niet naar de opgegeven ${sha}; niets gewijzigd.`);
  }
  const state = await inspectRelease({ api, tag, cwd, policy, build });
  if (state.state === "manual") throw new Error(`${tag} is een handmatige release; die wordt nooit hersteld.`);
  if (state.state === "complete") {
    logger.log(`Release ${tag} is compleet; niets te doen.`);
    return { state: "complete", missing: [] };
  }
  if (state.state !== "incomplete") {
    throw new Error(
      `release ${tag} kan niet automatisch worden hersteld (${state.state}): ${state.problems.join("; ")}. ` +
        "Niets gewijzigd; verwijder alleen onvolledige of dubbele assets handmatig (zie CONTRIBUTING.md).",
    );
  }
  const problems = await validate();
  if (problems.length > 0) {
    throw new Error(`herstel van ${tag} geweigerd, releasevoorwaarden niet voldaan:\n- ${problems.join("\n- ")}\nNiets gewijzigd.`);
  }
  logger.log(`Onvolledige release ${tag} (${sha}): ${state.problems.join("; ")}; ontbrekend: ${state.missing.join(", ") || "geen"}.`);
  if (dryRun) return { state: "incomplete", missing: state.missing, dryRun: true };

  const version = tag.slice(1);
  const built = build({ cwd, tag, version });
  let { release } = state;
  if (!release) {
    release = await api.createRelease({ tag_name: tag, name: tag, body: notes(), draft: true });
    logger.log(`Concept-release voor ${tag} aangemaakt.`);
  }
  for (const name of state.missing) {
    await api.uploadAsset(release, name, built.get(name));
    logger.log(`Asset ${name} geüpload.`);
  }
  if (release.draft) {
    await api.updateRelease(release.id, { draft: false });
    logger.log(`Release ${tag} gepubliceerd.`);
  }
  return { state: "recovered", missing: state.missing };
}

async function main(argv) {
  const [command, ...rest] = argv;
  if (!["check", "recover"].includes(command)) throw new Error("gebruik: recover.mjs check|recover --tag vX.Y.Z ...");
  const args = { dryRun: false };
  for (let i = 0; i < rest.length; i += 1) {
    if (rest[i] === "--tag") args.tag = rest[++i];
    else if (rest[i] === "--sha") args.sha = rest[++i];
    else if (rest[i] === "--previous-tag") args.previousTag = rest[++i];
    else if (rest[i] === "--dry-run" && command === "recover") args.dryRun = true;
    else throw new Error(`onbekende optie ${rest[i]}`);
  }
  if (command === "check" && !args.tag) {
    console.log("Geen vorige release-tag; niets te controleren.");
    return 0;
  }
  if (!TAG_RE.test(args.tag ?? "")) throw new Error(`ongeldige tag '${args.tag}'`);
  if (args.previousTag && !TAG_RE.test(args.previousTag)) throw new Error(`ongeldige vorige tag '${args.previousTag}'`);
  const { GITHUB_TOKEN: token, GITHUB_REPOSITORY: repository } = process.env;
  if (!token || !/^[\w.-]+\/[\w.-]+$/.test(repository ?? "")) throw new Error("GITHUB_TOKEN of GITHUB_REPOSITORY ontbreekt.");
  const cwd = process.cwd();
  const api = githubApi({ token, repository });
  const common = {
    api,
    tag: args.tag,
    cwd,
    policy: loadPolicy(cwd),
    build: buildAssets,
    validate: () =>
      validateTag({ cwd, tag: args.tag, previousTag: args.previousTag, gate: gateRunner({ api, cwd, repository }) }),
  };
  if (command === "check") return (await checkRelease(common)).blocked ? 1 : 0;
  const result = await recoverRelease({
    ...common,
    sha: args.sha,
    dryRun: args.dryRun,
    notes: () =>
      releaseNotes({ cwd, tag: args.tag, previousTag: args.previousTag, repositoryUrl: `https://github.com/${repository}` }),
  });
  console.log(`Resultaat: ${result.state}`);
  return 0;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).then((code) => {
    process.exitCode = code;
  }, (error) => {
    console.error(`FOUT: ${error.message}`);
    process.exit(1);
  });
}
