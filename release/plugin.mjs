// Primous-releaseplugin voor semantic-release (issue #4, besluit B2).
//
// - analyzeCommits: bepaalt het releasetype uitsluitend uit de eerste regel van
//   ieder commitbericht. Bij squash merges is dat de gevalideerde PR-titel.
//   De rest van het bericht (ook een eventuele 'BREAKING CHANGE:'-voettekst)
//   telt niet mee: een breaking change wordt alleen met '!' in de titel gemarkeerd.
// - 0.x-beleid: tijdens 0.x geeft een breaking change een minor-release. De
//   overgang naar 1.0.0 gebeurt alleen als release/policy.json dat expliciet
//   toestaat ("allow_1_0_0": true); verifyRelease weigert anders iedere 1.x.
// - generateNotes: Nederlandse release notes, gegroepeerd per soort wijziging.
// - prepare: bouwt het distributiearchief (met VERSION) via scripts/build-dist.sh
//   en controleert het vóór de tag en de release ontstaan (review R19): precies
//   het archief en de controlesom, archief niet leeg en leesbaar, VERSION gelijk
//   aan de te publiceren versie en controlesom gelijk aan het archief. De
//   GitHub-plugin slaat een ontbrekend assetbestand namelijk alleen met een
//   waarschuwing over en zou de release dan zonder dat asset publiceren.
// - Koppeling met de releasegate (workflow Release): in GitHub Actions moet de
//   vorige release die semantic-release kiest gelijk zijn aan die van de gate
//   (PRIMOUS_GATE_LAST_TAG) en moet de release exact de goedgekeurde commit
//   (PRIMOUS_GATE_SHA) zijn. Vlak voor het aanmaken van de tag (einde van
//   prepare) wordt opnieuw gecontroleerd dat die commit nog de kop van main is.
//
// Deze plugin schrijft niets naar main; tag en GitHub Release maakt
// semantic-release met @semantic-release/github.

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

export const HEADER_RE =
  /^(feat|fix|docs|chore|refactor|perf|test|ci|build|style|revert)(\(([a-z0-9._-]+)\))?(!)?: (.+)$/;

const RANK = { patch: 1, minor: 2, major: 3 };

export function parseHeader(message) {
  const header = String(message ?? "").split("\n", 1)[0].trim();
  const match = HEADER_RE.exec(header);
  if (!match) return null;
  return { type: match[1], scope: match[3] ?? null, breaking: Boolean(match[4]), subject: match[5] };
}

// Releasetype van één commit, los van het 0.x-beleid.
export function commitReleaseType(message) {
  const parsed = parseHeader(message);
  if (!parsed) return null;
  if (parsed.breaking) return "major";
  if (parsed.type === "feat") return "minor";
  if (["fix", "perf", "revert"].includes(parsed.type)) return "patch";
  return null;
}

function majorOf(version) {
  return Number.parseInt(String(version).split(".", 1)[0], 10);
}

// Releasetype voor een reeks commits, met het 0.x-beleid toegepast.
export function decideReleaseType(messages, lastVersion, policy) {
  let highest = null;
  for (const message of messages) {
    const type = commitReleaseType(message);
    if (type && (!highest || RANK[type] > RANK[highest])) highest = type;
  }
  if (!highest) return null;
  if (lastVersion && majorOf(lastVersion) === 0) {
    // Bewuste overgang naar 1.0.0: iedere releasewaardige wijziging wordt 1.0.0.
    if (policy.allow_1_0_0 === true) return "major";
    if (highest === "major") return "minor";
  }
  return highest;
}

export function loadPolicy(cwd) {
  return parsePolicy(readFileSync(path.join(cwd, "release", "policy.json"), "utf8"));
}

// Leest en controleert de inhoud van release/policy.json (ook uit een getagde commit).
export function parsePolicy(text) {
  const policy = JSON.parse(text);
  if (typeof policy.allow_1_0_0 !== "boolean") {
    throw new Error("release/policy.json: 'allow_1_0_0' moet true of false zijn.");
  }
  for (const key of ["changelog_history_until", "manual_releases_until"]) {
    if (key in policy && !/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(policy[key])) {
      throw new Error(`release/policy.json: '${key}' moet een versie X.Y.Z zijn.`);
    }
  }
  return policy;
}

// Gegevens van de releasegate; verplicht wanneer semantic-release in GitHub Actions draait.
export function gateExpectations(env) {
  const inActions = env.GITHUB_ACTIONS === "true";
  const sha = env.PRIMOUS_GATE_SHA;
  const lastTag = env.PRIMOUS_GATE_LAST_TAG;
  if (sha === undefined && lastTag === undefined && !inActions) return null;
  if (!/^[0-9a-f]{40}$/.test(sha ?? "") || lastTag === undefined) {
    throw new Error(
      "PRIMOUS_GATE_SHA en PRIMOUS_GATE_LAST_TAG van de releasegate ontbreken of zijn ongeldig; release geweigerd.",
    );
  }
  return { sha, lastTag };
}

// Controleert vlak voor publicatie dat de goedgekeurde commit nog de kop van main is.
export function assertMainHead({ repositoryUrl, sha, cwd, env }) {
  const output = execFileSync("git", ["ls-remote", "--", repositoryUrl, "refs/heads/main"], {
    cwd,
    env,
    encoding: "utf8",
  });
  const head = output.split(/\s/, 1)[0];
  if (head !== sha) {
    throw new Error(
      `De goedgekeurde commit ${sha} is niet meer de kop van main (${head || "onbekend"}); release geweigerd.`,
    );
  }
}

export function verifyConditions(_pluginConfig, { cwd, env }) {
  loadPolicy(cwd);
  gateExpectations(env);
}

export function analyzeCommits(_pluginConfig, { cwd, env, commits, lastRelease, logger }) {
  const policy = loadPolicy(cwd);
  const gate = gateExpectations(env);
  if (gate && (lastRelease?.gitTag ?? "") !== gate.lastTag) {
    throw new Error(
      `semantic-release kiest als vorige release '${lastRelease?.gitTag ?? ""}', de releasegate ` +
        `'${gate.lastTag}'. De releasegrens is niet eenduidig; release geweigerd.`,
    );
  }
  const type = decideReleaseType(
    commits.map((commit) => commit.message),
    lastRelease?.version,
    policy,
  );
  logger.log("Releasetype volgens het Primous-beleid: %s", type ?? "geen release");
  return type ?? null;
}

export function verifyRelease(_pluginConfig, { cwd, env, lastRelease, nextRelease, options }) {
  const policy = loadPolicy(cwd);
  const gate = gateExpectations(env);
  if (gate) {
    if (nextRelease.gitHead !== gate.sha) {
      throw new Error(
        `semantic-release wil commit ${nextRelease.gitHead} publiceren, de releasegate keurde ${gate.sha} goed; release geweigerd.`,
      );
    }
    assertMainHead({ repositoryUrl: options.repositoryUrl, sha: gate.sha, cwd, env });
  }
  if (!lastRelease?.version) {
    throw new Error(
      "Geen eerdere release-tag gevonden. Primous gaat uit van de bestaande tag v0.1.0; " +
        "zonder die tag zou semantic-release met 1.0.0 beginnen. Release geweigerd.",
    );
  }
  if (majorOf(nextRelease.version) >= 1 && majorOf(lastRelease.version) === 0 && policy.allow_1_0_0 !== true) {
    throw new Error(
      `Release ${nextRelease.version} geweigerd: de overgang naar 1.0.0 vereist "allow_1_0_0": true in release/policy.json.`,
    );
  }
}

const SECTIONS = [
  ["breaking", "Breaking changes"],
  ["feat", "Nieuwe functionaliteit"],
  ["fix", "Reparaties"],
  ["perf", "Prestaties"],
  ["revert", "Teruggedraaid"],
];

export function repositoryWebUrl(repositoryUrl) {
  let url = String(repositoryUrl ?? "").trim();
  url = url.replace(/^git\+/, "").replace(/\.git$/, "");
  const ssh = /^git@([^:]+):(.+)$/.exec(url);
  if (ssh) url = `https://${ssh[1]}/${ssh[2]}`;
  url = url.replace(/^(https?:\/\/)[^@/]+@/, "$1");
  return /^https?:\/\//.test(url) ? url : null;
}

export function buildNotes({ commits, lastRelease, nextRelease, repositoryUrl, policy, date }) {
  const web = repositoryWebUrl(repositoryUrl);
  const groups = Object.fromEntries(SECTIONS.map(([key]) => [key, []]));
  for (const commit of commits) {
    const parsed = parseHeader(commit.message);
    if (!parsed) continue;
    const key = parsed.breaking ? "breaking" : parsed.type;
    if (!groups[key]) continue;
    const scope = parsed.scope ? `**${parsed.scope}:** ` : "";
    const short = String(commit.hash ?? "").slice(0, 7);
    const ref = short ? (web ? ` ([${short}](${web}/commit/${commit.hash}))` : ` (${short})`) : "";
    groups[key].push(`- ${scope}${parsed.subject}${ref}`);
  }

  const compare =
    web && lastRelease?.gitTag ? `${web}/compare/${lastRelease.gitTag}...${nextRelease.gitTag}` : null;
  const title = compare ? `[${nextRelease.version}](${compare})` : nextRelease.version;
  const lines = [`## ${title} (${date})`];
  for (const [key, label] of SECTIONS) {
    if (groups[key].length) lines.push("", `### ${label}`, "", ...groups[key]);
  }
  if (policy.changelog_history_until && lastRelease?.version === policy.changelog_history_until) {
    const link = web ? `${web}/blob/${nextRelease.gitTag}/CHANGELOG.md` : "CHANGELOG.md";
    lines.push(
      "",
      "### Historie",
      "",
      `De uitgebreide beschrijving van de wijzigingen sinds ${policy.changelog_history_until} staat in de ` +
        `bevroren [CHANGELOG.md](${link}). Vanaf deze release staat nieuwe release-informatie ` +
        "uitsluitend in GitHub Releases.",
    );
  }
  return lines.join("\n") + "\n";
}

export function generateNotes(_pluginConfig, { cwd, commits, lastRelease, nextRelease, options }) {
  return buildNotes({
    commits,
    lastRelease,
    nextRelease,
    repositoryUrl: options.repositoryUrl,
    policy: loadPolicy(cwd),
    date: new Date().toISOString().slice(0, 10),
  });
}

// Controleert de te publiceren assets in dir (review R19); gooit bij iedere afwijking.
export function verifyDist(dir, version) {
  const archive = `primous-${version}.tar.gz`;
  const checksum = `${archive}.sha256`;
  const refuse = (reason) => {
    throw new Error(`Distributiearchief ${archive} ongeldig: ${reason}; release geweigerd.`);
  };
  let names;
  try {
    names = readdirSync(dir).sort();
  } catch {
    refuse(`map ${dir} ontbreekt`);
  }
  if (names.join("\n") !== [archive, checksum].join("\n")) {
    refuse(`verwacht precies ${archive} en ${checksum} in ${dir}, gevonden: ${names.join(", ") || "niets"}`);
  }
  const content = readFileSync(path.join(dir, archive));
  if (content.length === 0) refuse("het archief is leeg");
  const digest = createHash("sha256").update(content).digest("hex");
  if (readFileSync(path.join(dir, checksum), "utf8") !== `${digest}  ${archive}\n`) {
    refuse("de controlesom past niet bij het archief");
  }
  let found;
  try {
    found = execFileSync("tar", ["-xzOf", path.join(dir, archive), `primous-${version}/VERSION`], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch {
    refuse("het archief is onleesbaar of bevat geen VERSION");
  }
  if (found !== `${version}\n`) refuse(`VERSION bevat '${found.trim()}' in plaats van '${version}'`);
}

export function prepare(_pluginConfig, { cwd, env, nextRelease, options, logger }) {
  const script = path.join(cwd, "scripts", "build-dist.sh");
  const dist = path.join(cwd, "dist");
  const output = execFileSync(script, [nextRelease.version, dist, nextRelease.gitHead], {
    cwd,
    encoding: "utf8",
  });
  logger.log(output.trim());
  verifyDist(dist, nextRelease.version);
  // Laatste controle vóór semantic-release de tag aanmaakt en pusht. Tussen deze
  // controle en de tagpush blijft een venster van enkele seconden; de tag komt
  // in dat geval nog steeds op de door de gate goedgekeurde commit.
  const gate = gateExpectations(env);
  if (gate) assertMainHead({ repositoryUrl: options.repositoryUrl, sha: gate.sha, cwd, env });
}
