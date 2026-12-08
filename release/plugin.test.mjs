// Tests voor het releasebeleid (issue #4). Draaien met: node release/plugin.test.mjs
// (niet via 'node --test': semantic-release vervangt process.stdout.write,
// wat het protocol tussen de testrunner en het testproces verstoort).
//
// Unittests voor de beslisregels en release notes, plus scenario's waarin
// semantic-release zelf (dry-run, zonder GitHub) op een tijdelijke
// testrepository met een lokale bare remote draait. Er wordt nooit een echte
// release gemaakt.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { Writable } from "node:stream";
import { after, describe, test } from "node:test";
import { fileURLToPath } from "node:url";

import semanticRelease from "semantic-release";

import {
  analyzeCommits,
  assertMainHead,
  buildNotes,
  commitReleaseType,
  decideReleaseType,
  gateExpectations,
  parseHeader,
  prepare,
  repositoryWebUrl,
  verifyDist,
  verifyRelease,
} from "./plugin.mjs";
import {
  assetNames,
  buildAssets,
  checkRelease,
  gateRunner,
  recoverRelease,
  releaseNotes,
  validateTag,
} from "./recover.mjs";

const PLUGIN = path.join(path.dirname(fileURLToPath(import.meta.url)), "plugin.mjs");
const CLOSED = { allow_1_0_0: false };
const OPEN = { allow_1_0_0: true };

describe("commitReleaseType: alleen de titelregel telt", () => {
  const cases = [
    ["feat: nieuw", "minor"],
    ["feat(dns): nieuw", "minor"],
    ["fix: reparatie", "patch"],
    ["perf: sneller", "patch"],
    ["revert: terug", "patch"],
    ["feat!: breaking", "major"],
    ["fix(nts)!: breaking", "major"],
    ["chore!: breaking onderhoud", "major"],
    ["docs: tekst", null],
    ["test: tests", null],
    ["ci: workflow", null],
    ["chore(deps): bump", null],
    ["refactor: herstructurering", null],
    ["build: bouw", null],
    ["style: opmaak", null],
    ["Merge pull request #1", null],
    ["feature: geen geldig type", null],
    ["FEAT: hoofdletters", null],
    ["fix: titel\n\nBREAKING CHANGE: in de body telt niet", "patch"],
    ["docs: titel\n\nfeat: tweede regel telt niet", null],
  ];
  for (const [message, expected] of cases) {
    test(JSON.stringify(message), () => assert.equal(commitReleaseType(message), expected));
  }
});

describe("decideReleaseType: 0.x-beleid en bewuste overgang naar 1.0.0", () => {
  test("hoogste type wint", () => {
    assert.equal(decideReleaseType(["fix: a", "feat: b", "docs: c"], "1.2.3", CLOSED), "minor");
  });
  test("geen releasewaardige commits geeft geen release", () => {
    assert.equal(decideReleaseType(["docs: a", "chore: b"], "0.1.0", CLOSED), null);
    assert.equal(decideReleaseType([], "0.1.0", CLOSED), null);
  });
  test("breaking tijdens 0.x geeft minor", () => {
    assert.equal(decideReleaseType(["feat!: a"], "0.1.0", CLOSED), "minor");
    assert.equal(decideReleaseType(["fix!: a", "fix: b"], "0.9.4", CLOSED), "minor");
  });
  test("feat en fix tijdens 0.x", () => {
    assert.equal(decideReleaseType(["feat: a"], "0.1.0", CLOSED), "minor");
    assert.equal(decideReleaseType(["fix: a"], "0.1.0", CLOSED), "patch");
  });
  test("met allow_1_0_0 wordt iedere releasewaardige wijziging op 0.x de overgang naar 1.0.0", () => {
    assert.equal(decideReleaseType(["fix: a"], "0.4.2", OPEN), "major");
    assert.equal(decideReleaseType(["docs: a"], "0.4.2", OPEN), null);
  });
  test("na 1.0.0 geeft breaking major, ongeacht de policy", () => {
    assert.equal(decideReleaseType(["feat!: a"], "1.0.0", CLOSED), "major");
    assert.equal(decideReleaseType(["feat!: a"], "1.0.0", OPEN), "major");
    assert.equal(decideReleaseType(["feat: a"], "1.0.0", OPEN), "minor");
  });
});

describe("verifyRelease", () => {
  const cwd = mkdtempSync(path.join(tmpdir(), "primous-policy-"));
  after(() => rmSync(cwd, { recursive: true, force: true }));
  const withPolicy = (policy) => {
    execFileSync("mkdir", ["-p", path.join(cwd, "release")]);
    writeFileSync(path.join(cwd, "release", "policy.json"), JSON.stringify(policy));
  };

  test("weigert 1.0.0 zonder allow_1_0_0", () => {
    withPolicy(CLOSED);
    assert.throws(
      () => verifyRelease({}, { cwd, env: {}, lastRelease: { version: "0.3.0" }, nextRelease: { version: "1.0.0" } }),
      /allow_1_0_0/,
    );
  });
  test("staat 1.0.0 toe met allow_1_0_0", () => {
    withPolicy(OPEN);
    verifyRelease({}, { cwd, env: {}, lastRelease: { version: "0.3.0" }, nextRelease: { version: "1.0.0" } });
  });
  test("weigert een release zonder eerdere tag (semantic-release zou met 1.0.0 beginnen)", () => {
    withPolicy(CLOSED);
    assert.throws(() => verifyRelease({}, { cwd, env: {}, lastRelease: {}, nextRelease: { version: "1.0.0" } }), /v0\.1\.0/);
  });
  test("weigert een ongeldige policy", () => {
    withPolicy({ allow_1_0_0: "ja" });
    assert.throws(
      () => verifyRelease({}, { cwd, env: {}, lastRelease: { version: "0.3.0" }, nextRelease: { version: "0.4.0" } }),
      /allow_1_0_0/,
    );
  });
});

describe("release notes", () => {
  const commits = [
    { hash: "a".repeat(40), message: "feat(dns): DNSSEC-validatie (#30)" },
    { hash: "b".repeat(40), message: "fix: reparatie\n\nBREAKING CHANGE: genegeerd" },
    { hash: "c".repeat(40), message: "docs: alleen tekst" },
    { hash: "d".repeat(40), message: "feat!: nieuwe configuratie" },
  ];
  const notes = buildNotes({
    commits,
    lastRelease: { version: "0.1.0", gitTag: "v0.1.0" },
    nextRelease: { version: "0.2.0", gitTag: "v0.2.0" },
    repositoryUrl: "https://github.com/SpirosK13/Primous.git",
    policy: { allow_1_0_0: false, changelog_history_until: "0.1.0" },
    date: "2026-12-08",
  });

  test("kop met vergelijkingslink en datum", () => {
    assert.match(notes, /^## \[0\.2\.0\]\(https:\/\/github\.com\/SpirosK13\/Primous\/compare\/v0\.1\.0\.\.\.v0\.2\.0\) \(2026-12-08\)/);
  });
  test("secties per soort; docs niet vermeld; body genegeerd", () => {
    assert.match(notes, /### Breaking changes\n\n- nieuwe configuratie/);
    assert.match(notes, /### Nieuwe functionaliteit\n\n- \*\*dns:\*\* DNSSEC-validatie \(#30\) \(\[aaaaaaa\]/);
    assert.match(notes, /### Reparaties\n\n- reparatie \(/);
    assert.doesNotMatch(notes, /alleen tekst/);
    assert.doesNotMatch(notes, /genegeerd/);
  });
  test("eerste automatische release verwijst eenmalig naar de bevroren CHANGELOG.md", () => {
    assert.match(notes, /### Historie[\s\S]*blob\/v0\.2\.0\/CHANGELOG\.md/);
    const later = buildNotes({
      commits,
      lastRelease: { version: "0.2.0", gitTag: "v0.2.0" },
      nextRelease: { version: "0.3.0", gitTag: "v0.3.0" },
      repositoryUrl: "https://github.com/SpirosK13/Primous.git",
      policy: { allow_1_0_0: false, changelog_history_until: "0.1.0" },
      date: "2026-12-09",
    });
    assert.doesNotMatch(later, /Historie/);
  });
  test("repository-URL zonder credentials", () => {
    assert.equal(repositoryWebUrl("https://x-access-token:geheim@github.com/a/b.git"), "https://github.com/a/b");
    assert.equal(repositoryWebUrl("git@github.com:a/b.git"), "https://github.com/a/b");
    assert.equal(repositoryWebUrl("git+https://github.com/a/b.git"), "https://github.com/a/b");
    assert.equal(repositoryWebUrl("file:///tmp/x"), null);
  });
  test("titel wordt correct ontleed", () => {
    assert.deepEqual(parseHeader("fix(nts)!: tijd"), { type: "fix", scope: "nts", breaking: true, subject: "tijd" });
  });
});

// --- semantic-release zelf, dry-run op een tijdelijke repository ------------

const sink = () =>
  new Writable({
    write(_chunk, _encoding, callback) {
      callback();
    },
  });

function git(cwd, ...args) {
  return execFileSync("git", args, { cwd, encoding: "utf8", env: gitEnv() }).trim();
}

function gitEnv() {
  return {
    PATH: process.env.PATH,
    HOME: process.env.HOME ?? tmpdir(),
    GIT_AUTHOR_NAME: "Test",
    GIT_AUTHOR_EMAIL: "test@example.invalid",
    GIT_COMMITTER_NAME: "Test",
    GIT_COMMITTER_EMAIL: "test@example.invalid",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_CONFIG_GLOBAL: "/dev/null",
  };
}

function scenario({ lastTag, commits, policy = CLOSED }) {
  const base = mkdtempSync(path.join(tmpdir(), "primous-sr-"));
  const remote = path.join(base, "remote.git");
  const work = path.join(base, "work");
  execFileSync("git", ["init", "-q", "--bare", "-b", "main", remote], { env: gitEnv() });
  execFileSync("git", ["init", "-q", "-b", "main", work], { env: gitEnv() });
  git(work, "remote", "add", "origin", remote);
  execFileSync("mkdir", ["-p", path.join(work, "release")]);
  writeFileSync(path.join(work, "release", "policy.json"), JSON.stringify(policy));
  git(work, "add", ".");
  git(work, "commit", "-q", "-m", "chore: start");
  if (lastTag) git(work, "tag", lastTag);
  for (const message of commits) git(work, "commit", "-q", "--allow-empty", "-m", message);
  git(work, "push", "-q", "--tags", "origin", "main");
  return { base, work, remote };
}

async function dryRun(setup, extraEnv = {}) {
  try {
    const result = await semanticRelease(
      {
        branches: ["main"],
        repositoryUrl: `file://${setup.remote}`,
        tagFormat: "v${version}",
        plugins: [PLUGIN],
        dryRun: true,
        ci: false,
      },
      { cwd: setup.work, env: { ...gitEnv(), ...extraEnv }, stdout: sink(), stderr: sink() },
    );
    return result ? result.nextRelease.version : null;
  } finally {
    rmSync(setup.base, { recursive: true, force: true });
  }
}

describe("semantic-release dry-run op een testrepository", () => {
  const cases = [
    ["fix na 0.1.0", "v0.1.0", ["fix: reparatie"], CLOSED, "0.1.1"],
    ["perf na 0.1.0", "v0.1.0", ["perf: sneller"], CLOSED, "0.1.1"],
    ["feat na 0.1.0", "v0.1.0", ["fix: a", "feat: b"], CLOSED, "0.2.0"],
    ["breaking tijdens 0.x", "v0.1.0", ["feat!: breaking"], CLOSED, "0.2.0"],
    ["BREAKING CHANGE alleen in de body", "v0.1.0", ["fix: a\n\nBREAKING CHANGE: telt niet"], CLOSED, "0.1.1"],
    ["niet-releasewaardig", "v0.1.0", ["docs: a", "test: b", "ci: c", "chore: d", "refactor: e"], CLOSED, null],
    ["bewuste overgang naar 1.0.0", "v0.4.2", ["fix: a"], OPEN, "1.0.0"],
    ["breaking na 1.0.0", "v1.2.3", ["feat!: breaking"], CLOSED, "2.0.0"],
    ["feat na 1.0.0", "v1.2.3", ["feat: nieuw"], CLOSED, "1.3.0"],
  ];
  for (const [name, lastTag, commits, policy, expected] of cases) {
    test(`${name}: ${expected ?? "geen release"}`, async () => {
      assert.equal(await dryRun(scenario({ lastTag, commits, policy })), expected);
    });
  }

  test("zonder eerdere tag wordt de release geweigerd", async () => {
    await assert.rejects(dryRun(scenario({ lastTag: null, commits: ["feat: a"] })), /v0\.1\.0/);
  });

  test("een tag op de kop geeft geen tweede release (geen dubbele tags)", async () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["feat: a"] });
    git(setup.work, "tag", "v0.2.0");
    git(setup.work, "push", "-q", "--tags", "origin", "main");
    assert.equal(await dryRun(setup), null);
  });
});

// --- koppeling met de releasegate (review R3/R4) ----------------------------

const GATE_SHA = "a".repeat(40);
const silent = { log() {} };

describe("gateExpectations", () => {
  test("buiten GitHub Actions zonder gegevens: geen eisen", () => {
    assert.equal(gateExpectations({}), null);
  });
  test("in GitHub Actions zijn SHA en vorige tag verplicht", () => {
    assert.throws(() => gateExpectations({ GITHUB_ACTIONS: "true" }), /PRIMOUS_GATE_SHA/);
    assert.throws(
      () => gateExpectations({ GITHUB_ACTIONS: "true", PRIMOUS_GATE_SHA: "abc", PRIMOUS_GATE_LAST_TAG: "v0.1.0" }),
      /ongeldig/,
    );
    assert.deepEqual(
      gateExpectations({ GITHUB_ACTIONS: "true", PRIMOUS_GATE_SHA: GATE_SHA, PRIMOUS_GATE_LAST_TAG: "" }),
      { sha: GATE_SHA, lastTag: "" },
    );
  });
});

describe("één releasegrens en exact de goedgekeurde commit", () => {
  const cwd = mkdtempSync(path.join(tmpdir(), "primous-gate-"));
  after(() => rmSync(cwd, { recursive: true, force: true }));
  execFileSync("mkdir", ["-p", path.join(cwd, "release")]);
  writeFileSync(path.join(cwd, "release", "policy.json"), JSON.stringify(CLOSED));
  const env = { PRIMOUS_GATE_SHA: GATE_SHA, PRIMOUS_GATE_LAST_TAG: "v0.2.0" };

  test("analyzeCommits weigert als semantic-release een andere vorige release kiest dan de gate", () => {
    assert.throws(
      () =>
        analyzeCommits({}, { cwd, env, commits: [{ message: "fix: a" }], lastRelease: { gitTag: "v0.3.0-rc.1" }, logger: silent }),
      /releasegrens is niet eenduidig/,
    );
    assert.equal(
      analyzeCommits({}, { cwd, env, commits: [{ message: "fix: a" }], lastRelease: { version: "0.2.0", gitTag: "v0.2.0" }, logger: silent }),
      "patch",
    );
  });
  test("verifyRelease weigert een andere commit dan de goedgekeurde", () => {
    assert.throws(
      () =>
        verifyRelease({}, {
          cwd,
          env,
          lastRelease: { version: "0.2.0" },
          nextRelease: { version: "0.2.1", gitHead: "b".repeat(40) },
          options: { repositoryUrl: "file:///bestaat-niet" },
        }),
      /releasegate keurde/,
    );
  });
});

describe("assertMainHead: main verandert tussentijds", () => {
  test("slaagt zolang main op de goedgekeurde commit staat en weigert daarna", () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["fix: a"] });
    try {
      const sha = git(setup.work, "rev-parse", "HEAD");
      const repositoryUrl = `file://${setup.remote}`;
      assertMainHead({ repositoryUrl, sha, cwd: setup.work, env: gitEnv() });
      // Een andere PR wordt intussen gemerged.
      const other = path.join(setup.base, "other");
      execFileSync("git", ["clone", "-q", setup.remote, other], { env: gitEnv() });
      git(other, "commit", "-q", "--allow-empty", "-m", "feat: tussendoor");
      git(other, "push", "-q", "origin", "main");
      assert.throws(() => assertMainHead({ repositoryUrl, sha, cwd: setup.work, env: gitEnv() }), /niet meer de kop van main/);
    } finally {
      rmSync(setup.base, { recursive: true, force: true });
    }
  });
});

describe("semantic-release met gegevens van de releasegate", () => {
  test("andere vorige tag dan de gate: release geweigerd", async () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["feat: a"] });
    const sha = git(setup.work, "rev-parse", "HEAD");
    await assert.rejects(dryRun(setup, { PRIMOUS_GATE_SHA: sha, PRIMOUS_GATE_LAST_TAG: "v0.0.9" }), /niet eenduidig/);
  });
  test("andere commit dan de gate: release geweigerd", async () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["feat: a"] });
    await assert.rejects(
      dryRun(setup, { PRIMOUS_GATE_SHA: "c".repeat(40), PRIMOUS_GATE_LAST_TAG: "v0.1.0" }),
      /releasegate keurde/,
    );
  });
  test("overeenkomende gegevens: release 0.2.0", async () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["feat: a"] });
    const sha = git(setup.work, "rev-parse", "HEAD");
    assert.equal(await dryRun(setup, { PRIMOUS_GATE_SHA: sha, PRIMOUS_GATE_LAST_TAG: "v0.1.0" }), "0.2.0");
  });
});

// --- controle en herstel van een onvolledige release (reviews R5, R11–R15) -----

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

// Repository die de echte migratie nabootst: v0.1.0 is de handmatige release van
// vóór de automatisering (met VERSION in de bron en zonder assets); de commit
// voor v0.2.0 verwijdert VERSION, zoals PR #29 doet. Daarna nog een commit.
const GATE_CONFIG = {
  checks: [{ name: "bats", workflow: ".github/workflows/ci.yml", events: ["push"] }],
  conditional: [
    {
      description: "CIS",
      paths: ["bootstrap.sh"],
      checks: [{ name: "cis (fix)", workflow: ".github/workflows/integration-cis.yml", events: ["workflow_dispatch"] }],
    },
  ],
};
const REPOSITORY = "SpirosK13/Primous";
const POLICY = { ...CLOSED, changelog_history_until: "0.1.0", manual_releases_until: "0.1.0" };

function taggedRepo() {
  const base = mkdtempSync(path.join(tmpdir(), "primous-recover-"));
  const work = path.join(base, "work");
  execFileSync("git", ["init", "-q", "-b", "main", work], { env: gitEnv() });
  execFileSync("mkdir", ["-p", path.join(work, "scripts"), path.join(work, "release"), path.join(work, ".github")]);
  execFileSync("cp", [path.join(ROOT, "scripts", "build-dist.sh"), path.join(work, "scripts")]);
  execFileSync("cp", [path.join(ROOT, ".gitattributes"), path.join(ROOT, "bootstrap.sh"), work]);
  writeFileSync(path.join(work, "release", "policy.json"), JSON.stringify(POLICY));
  writeFileSync(path.join(work, "VERSION"), "0.1.0\n");
  git(work, "add", ".");
  git(work, "commit", "-q", "-m", "chore: start");
  git(work, "tag", "v0.1.0");
  git(work, "rm", "-q", "VERSION");
  writeFileSync(path.join(work, ".github", "release-gate.json"), JSON.stringify(GATE_CONFIG));
  git(work, "add", ".");
  git(work, "commit", "-q", "-m", "feat: nieuw (#40)");
  git(work, "tag", "v0.2.0");
  git(work, "commit", "-q", "--allow-empty", "-m", "fix: na de tag");
  return { base, work, sha: git(work, "rev-parse", "v0.2.0^{commit}") };
}

// Nep-API die de GitHub Releases- en Actions-API nabootst en alle schrijfacties registreert.
function fakeApi(releases, { failUpload, checks = [], runs = [] } = {}) {
  const calls = [];
  let nextId = 100;
  return {
    calls,
    releases,
    writes: () => calls.filter((c) => c[0] !== "download"),
    async listReleases() {
      return structuredClone(releases);
    },
    async createRelease(data) {
      calls.push(["create", data.tag_name, data.draft]);
      const release = { id: nextId++, tag_name: data.tag_name, draft: data.draft, assets: [], body: data.body };
      releases.push(release);
      return structuredClone(release);
    },
    async uploadAsset(release, name, content) {
      calls.push(["upload", name]);
      if (failUpload === name) throw new Error("upload mislukt");
      const target = releases.find((r) => r.id === release.id);
      target.assets.push({ id: nextId++, name, state: "uploaded", content: Buffer.from(content) });
    },
    async updateRelease(id, data) {
      calls.push(["update", id, data]);
      Object.assign(releases.find((r) => r.id === id), data);
    },
    async downloadAsset(asset) {
      calls.push(["download", asset.name]);
      return asset.content;
    },
    async runsForCommit() {
      return { total_count: runs.length, workflow_runs: runs };
    },
    async checkRuns() {
      return { total_count: checks.length, check_runs: checks };
    },
    async statuses() {
      return [];
    },
  };
}

// Pakt een archief uit, past de inhoud aan en pakt het opnieuw in; geeft archief en
// een daarbij passende controlesom (een consistent, maar gemanipuleerd assetpaar).
function repack(archive, version, change) {
  const dir = mkdtempSync(path.join(tmpdir(), "primous-repack-"));
  try {
    const name = `primous-${version}.tar.gz`;
    writeFileSync(path.join(dir, "in.tar.gz"), archive);
    mkdirSync(path.join(dir, "x"));
    execFileSync("tar", ["-xzf", path.join(dir, "in.tar.gz"), "-C", path.join(dir, "x")]);
    change(path.join(dir, "x", `primous-${version}`));
    execFileSync("tar", ["--sort=name", "-czf", path.join(dir, name), "-C", path.join(dir, "x"), `primous-${version}`]);
    const content = readFileSync(path.join(dir, name));
    const digest = createHash("sha256").update(content).digest("hex");
    return { archive: content, checksum: Buffer.from(`${digest}  ${name}\n`) };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("controle en herstel van een onvolledige release", () => {
  const repo = taggedRepo();
  after(() => rmSync(repo.base, { recursive: true, force: true }));
  const built = buildAssets({ cwd: repo.work, tag: "v0.2.0", version: "0.2.0" });
  const [archive, checksum] = assetNames("0.2.0");
  const asset = (id, name, extra = {}) => ({ id, name, state: "uploaded", content: built.get(name), ...extra });
  const complete = () => [{ id: 1, tag_name: "v0.2.0", draft: false, assets: [asset(2, archive), asset(3, checksum)] }];
  const notes = () => releaseNotes({ cwd: repo.work, tag: "v0.2.0", previousTag: "v0.1.0", repositoryUrl: "https://github.com/SpirosK13/Primous" });
  const ok = async () => [];
  const common = { tag: "v0.2.0", cwd: repo.work, logger: silent, build: buildAssets, policy: POLICY, validate: ok };
  const check = (api, extra = {}) => checkRelease({ api, ...common, ...extra });
  const recover = (api, extra = {}) => recoverRelease({ api, ...common, sha: repo.sha, notes, ...extra });

  test("het archief wordt uit de getagde commit gebouwd, niet uit HEAD", () => {
    assert.match(checksum, /\.sha256$/);
    assert.ok(built.get(archive).length > 0);
    assert.match(built.get(checksum).toString(), new RegExp(`${archive.replace(/\./g, "\\.")}\\n$`));
  });

  // --- automatische controle: blokkeren, rapporteren, nooit schrijven ---

  test("controle: complete release met juiste inhoud blokkeert niet", async () => {
    const api = fakeApi(complete());
    const result = await check(api);
    assert.equal(result.blocked, false);
    assert.equal(result.state, "complete");
    assert.deepEqual(api.writes(), []);
  });

  test("controle (R14): complete release met afwijkende asset blokkeert", async () => {
    const releases = complete();
    releases[0].assets[1].content = Buffer.from("vervalst  primous-0.2.0.tar.gz\n");
    const api = fakeApi(releases);
    const result = await check(api);
    assert.equal(result.blocked, true);
    assert.equal(result.state, "different");
    assert.match(result.problems[0], /sha256 wijkt af/);
    assert.deepEqual(api.writes(), []);
  });

  test("controle: onvolledige release blokkeert met rapport (tag, commit, assets, validatie), zonder schrijven", async () => {
    const lines = [];
    const api = fakeApi([]);
    const result = await check(api, {
      logger: { log: (line) => lines.push(line) },
      validate: async () => ["releasegate slaagt niet op v0.2.0"],
    });
    assert.equal(result.blocked, true);
    assert.equal(result.state, "incomplete");
    const report = lines.join("\n");
    assert.match(report, /PUBLICATIE GEBLOKKEERD/);
    assert.match(report, new RegExp(`commit: ${repo.sha}`));
    assert.match(report, new RegExp(`ontbrekende assets: ${archive}, ${checksum}`));
    assert.match(report, /NIET voldaan\n {2}releasegate slaagt niet/);
    assert.match(report, /toestemming van de maintainer/);
    assert.deepEqual(api.calls, []);
  });

  test("controle: achtergebleven onvolledige asset blokkeert", async () => {
    const api = fakeApi([{ id: 1, tag_name: "v0.2.0", draft: true, assets: [asset(2, archive), asset(3, checksum, { state: "starter" })] }]);
    const result = await check(api);
    assert.equal(result.blocked, true);
    assert.equal(result.state, "conflict");
    assert.match(result.problems[0], /sha256 \(id 3, status starter\)/);
    assert.deepEqual(api.calls, []);
  });

  // --- basisvalidatie van de vorige release (besluit M3) ---

  test("controle (M3): complete release slaagt zonder historische releasegate", async () => {
    const api = fakeApi(complete());
    const validate = async () => assert.fail("historische validatie is bij een complete release niet nodig (M3)");
    assert.equal((await check(api, { validate })).blocked, false);
    assert.deepEqual(api.calls, [["download", archive], ["download", checksum]]);
  });

  test("controle (M3): ontbrekende release, ontbrekend archief of ontbrekende controlesom blokkeert", async () => {
    for (const [assets, missing] of [
      [null, [archive, checksum]],
      [[asset(3, checksum)], [archive]],
      [[asset(2, archive)], [checksum]],
    ]) {
      const releases = assets ? [{ id: 1, tag_name: "v0.2.0", draft: false, assets }] : [];
      const api = fakeApi(releases);
      const result = await check(api);
      assert.equal(result.blocked, true);
      assert.equal(result.state, "incomplete");
      assert.deepEqual(result.missing, missing);
      assert.deepEqual(api.writes(), []);
    }
  });

  test("controle (M3): release die nog een concept is blokkeert", async () => {
    const releases = complete();
    releases[0].draft = true;
    const result = await check(fakeApi(releases));
    assert.equal(result.blocked, true);
    assert.match(result.problems[0], /concept/);
  });

  test("controle (M3): onjuiste VERSION of gewijzigde inhoud blokkeert, ook met passende controlesom", async () => {
    const changes = [
      (dir) => writeFileSync(path.join(dir, "VERSION"), "0.2.1\n"),
      (dir) => writeFileSync(path.join(dir, "bootstrap.sh"), "#!/bin/sh\necho gewijzigd\n"),
    ];
    for (const change of changes) {
      const forged = repack(built.get(archive), "0.2.0", change);
      const api = fakeApi([{
        id: 1,
        tag_name: "v0.2.0",
        draft: false,
        assets: [asset(2, archive, { content: forged.archive }), asset(3, checksum, { content: forged.checksum })],
      }]);
      const result = await check(api);
      assert.equal(result.blocked, true);
      assert.equal(result.state, "different");
      assert.equal(result.problems.length, 2);
      assert.deepEqual(api.writes(), []);
    }
  });

  test("controle (M3): dubbele asset blokkeert", async () => {
    const releases = complete();
    releases[0].assets.push(asset(4, archive));
    const result = await check(fakeApi(releases));
    assert.equal(result.blocked, true);
    assert.equal(result.state, "conflict");
    assert.match(result.problems[0], /dubbele assets/);
  });

  test("controle (M3): onvoldoende gegevens van de GitHub API: blokkeren of falen, nooit doorlaten", async () => {
    // Release zonder assetlijst telt als onvolledig, asset zonder status als conflict.
    const noAssets = await check(fakeApi([{ id: 1, tag_name: "v0.2.0", draft: false }]));
    assert.equal(noAssets.blocked, true);
    const noState = complete();
    delete noState[0].assets[0].state;
    assert.equal((await check(fakeApi(noState))).state, "conflict");
    // Een API-fout stopt de controle (de workflow faalt dan, er wordt niets gepubliceerd).
    const failing = fakeApi(complete());
    failing.listReleases = async () => {
      throw new Error("GitHub API GET releases: 502");
    };
    await assert.rejects(check(failing), /502/);
    const noDownload = fakeApi(complete());
    noDownload.downloadAsset = async () => {
      throw new Error("GitHub API GET asset: 404");
    };
    await assert.rejects(check(noDownload), /404/);
  });

  test("migratie (R12): v0.1.0 (handmatig, zonder assets, VERSION in de bron) blokkeert niet en wordt nooit hersteld", async () => {
    const api = fakeApi([{ id: 1, tag_name: "v0.1.0", draft: false, assets: [] }]);
    let asked = false;
    const validate = async () => {
      asked = true;
      return [];
    };
    assert.equal((await check(api, { tag: "v0.1.0", validate })).blocked, false);
    const sha = git(repo.work, "rev-parse", "v0.1.0^{commit}");
    await assert.rejects(recover(api, { tag: "v0.1.0", sha, validate }), /handmatige release/);
    assert.deepEqual(api.calls, []);
    assert.equal(asked, false);
    assert.deepEqual(api.releases, [{ id: 1, tag_name: "v0.1.0", draft: false, assets: [] }]);
    // Zonder deze uitzondering zou de eerste automatische release stranden:
    assert.throws(() => buildAssets({ cwd: repo.work, tag: "v0.1.0", version: "0.1.0" }));
  });

  // --- herstel na toestemming, gebonden aan tag en SHA ---

  test("herstel: SHA die niet bij de tag hoort of ontbreekt wordt geweigerd", async () => {
    const api = fakeApi([]);
    const other = git(repo.work, "rev-parse", "main");
    await assert.rejects(recover(api, { sha: other }), /wijst naar .*niet naar de opgegeven/);
    await assert.rejects(recover(api, { sha: undefined }), /volledige commit-SHA/);
    await assert.rejects(recover(api, { tag: "v0.9.0" }), /wijst naar niets/);
    assert.deepEqual(api.calls, []);
  });

  test("herstel: ontbrekende acceptatie op de getagde commit weigert, ook in dry-run", async () => {
    const validate = async () => ["releasegate slaagt niet op v0.2.0: ONTBREEKT: check 'bats'"];
    for (const dryRun of [false, true]) {
      const api = fakeApi([]);
      await assert.rejects(recover(api, { validate, dryRun }), /releasevoorwaarden niet voldaan[\s\S]*ONTBREEKT/);
      assert.deepEqual(api.calls, []);
    }
  });

  test("herstel: tag zonder GitHub Release; daarna veilig herhaalbaar", async () => {
    const api = fakeApi([]);
    assert.equal((await recover(api)).state, "recovered");
    assert.deepEqual(
      api.calls.map((c) => c.slice(0, 2)),
      [["create", "v0.2.0"], ["upload", archive], ["upload", checksum], ["update", 100]],
    );
    assert.equal(api.releases[0].draft, false);
    assert.match(api.releases[0].body, /nieuw \(#40\)/);
    assert.doesNotMatch(api.releases[0].body, /na de tag/);
    assert.match(api.releases[0].body, /achteraf compleet gemaakt/);
    const again = fakeApi(api.releases);
    assert.equal((await recover(again)).state, "complete");
    assert.deepEqual(again.writes(), []);
    assert.equal((await check(fakeApi(api.releases))).blocked, false);
  });

  test("herstel: assetupload mislukt; tweede herstel maakt de release compleet", async () => {
    const api = fakeApi([], { failUpload: checksum });
    await assert.rejects(recover(api), /upload mislukt/);
    assert.equal(api.releases[0].draft, true);
    const second = fakeApi(api.releases);
    assert.equal((await recover(second)).state, "recovered");
    assert.deepEqual(second.writes().map((c) => c.slice(0, 2)), [["upload", checksum], ["update", 100]]);
    assert.equal(second.releases[0].draft, false);
  });

  test("herstel: gepubliceerde release zonder controlesom: alleen die toevoegen", async () => {
    const api = fakeApi([{ id: 1, tag_name: "v0.2.0", draft: false, assets: [asset(2, archive)] }]);
    assert.equal((await recover(api)).state, "recovered");
    assert.deepEqual(api.calls.map((c) => c.slice(0, 2)), [["download", archive], ["upload", checksum]]);
  });

  test("herstel: afwijkende bestaande asset: stoppen zonder iets te wijzigen", async () => {
    const api = fakeApi([{ id: 1, tag_name: "v0.2.0", draft: true, assets: [asset(2, archive, { content: Buffer.from("anders") })] }]);
    await assert.rejects(recover(api), /different[\s\S]*wijkt af/);
    assert.deepEqual(api.writes(), []);
  });

  test("herstel (R13): achtergebleven onvolledige asset stopt; na handmatig verwijderen lukt het", async () => {
    const releases = [{ id: 1, tag_name: "v0.2.0", draft: true, assets: [asset(2, archive), asset(3, checksum, { state: "starter" })] }];
    const api = fakeApi(releases);
    await assert.rejects(recover(api), /conflict[\s\S]*status starter/);
    await assert.rejects(recover(api, { dryRun: true }), /Niets gewijzigd/);
    assert.deepEqual(api.calls, []);
    releases[0].assets = releases[0].assets.filter((a) => a.state === "uploaded");
    const again = fakeApi(releases);
    assert.equal((await recover(again)).state, "recovered");
    assert.deepEqual(again.writes().map((c) => c.slice(0, 2)), [["upload", checksum], ["update", 1]]);
  });

  test("herstel (R13): dubbele asset met een verwachte naam stopt", async () => {
    const api = fakeApi([{ id: 1, tag_name: "v0.2.0", draft: false, assets: [asset(2, archive), asset(3, archive)] }]);
    await assert.rejects(recover(api), /dubbele assets/);
    assert.deepEqual(api.calls, []);
  });

  test("herstel: dry-run meldt alleen", async () => {
    const api = fakeApi([]);
    assert.deepEqual(await recover(api, { dryRun: true }), { state: "incomplete", missing: [archive, checksum], dryRun: true });
    assert.deepEqual(api.calls, []);
  });

  test("meerdere releases voor één tag of een ongeldige tag: stoppen", async () => {
    const api = fakeApi([
      { id: 1, tag_name: "v0.2.0", draft: true, assets: [] },
      { id: 2, tag_name: "v0.2.0", draft: true, assets: [] },
    ]);
    await assert.rejects(recover(api), /2 releases/);
    assert.equal((await check(api)).blocked, true);
    await assert.rejects(recover(fakeApi([]), { tag: "v0.2.0-rc.1" }), /ongeldige release-tag/);
    assert.deepEqual(api.calls, []);
  });

  test("semantic-release maakt bij een bestaande tag zelf niets opnieuw (daarom deze controle)", async () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["feat: a"] });
    git(setup.work, "tag", "v0.2.0");
    git(setup.work, "push", "-q", "--tags", "origin", "main");
    assert.equal(await dryRun(setup), null);
  });
});

describe("assets vóór publicatie controleren (review R19)", () => {
  const repo = taggedRepo();
  after(() => rmSync(repo.base, { recursive: true, force: true }));
  const built = buildAssets({ cwd: repo.work, tag: "v0.2.0", version: "0.2.0" });
  const [archive, checksum] = assetNames("0.2.0");
  const dist = (files) => {
    const dir = mkdtempSync(path.join(repo.base, "dist-"));
    for (const [name, content] of Object.entries(files)) writeFileSync(path.join(dir, name), content);
    return dir;
  };
  const sum = (content) => `${createHash("sha256").update(content).digest("hex")}  ${archive}\n`;

  test("geldig archief met controlesom wordt geaccepteerd", () => {
    verifyDist(dist({ [archive]: built.get(archive), [checksum]: built.get(checksum) }), "0.2.0");
  });

  test("ontbrekend archief, ontbrekende controlesom, extra of lege map: geweigerd", () => {
    assert.throws(() => verifyDist(dist({ [checksum]: built.get(checksum) }), "0.2.0"), /verwacht precies/);
    assert.throws(() => verifyDist(dist({ [archive]: built.get(archive) }), "0.2.0"), /verwacht precies/);
    assert.throws(() => verifyDist(dist({}), "0.2.0"), /gevonden: niets/);
    assert.throws(() => verifyDist(path.join(repo.base, "bestaat-niet"), "0.2.0"), /ontbreekt/);
    const extra = { [archive]: built.get(archive), [checksum]: built.get(checksum), "primous-0.1.9.tar.gz": "oud" };
    assert.throws(() => verifyDist(dist(extra), "0.2.0"), /verwacht precies/);
  });

  test("leeg of onleesbaar archief: geweigerd", () => {
    assert.throws(() => verifyDist(dist({ [archive]: "", [checksum]: sum("") }), "0.2.0"), /leeg/);
    assert.throws(() => verifyDist(dist({ [archive]: "geen gzip", [checksum]: sum("geen gzip") }), "0.2.0"), /onleesbaar/);
  });

  test("controlesom die niet bij het archief past: geweigerd", () => {
    const wrong = { [archive]: built.get(archive), [checksum]: sum("iets anders") };
    assert.throws(() => verifyDist(dist(wrong), "0.2.0"), /controlesom/);
  });

  test("VERSION die niet de te publiceren versie is: geweigerd", () => {
    const forged = repack(built.get(archive), "0.2.0", (dir) => writeFileSync(path.join(dir, "VERSION"), "0.2.1\n"));
    assert.throws(() => verifyDist(dist({ [archive]: forged.archive, [checksum]: forged.checksum }), "0.2.0"), /VERSION bevat '0.2.1'/);
  });

  test("prepare bouwt en controleert; een achtergebleven asset van een andere versie weigert de release", () => {
    const context = { cwd: repo.work, env: {}, options: {}, logger: silent };
    prepare({}, { ...context, nextRelease: { version: "0.2.0", gitHead: repo.sha } });
    assert.deepEqual(readFileSync(path.join(repo.work, "dist", checksum)), built.get(checksum));
    assert.throws(
      () => prepare({}, { ...context, nextRelease: { version: "0.2.1", gitHead: repo.sha } }),
      /verwacht precies primous-0\.2\.1\.tar\.gz/,
    );
  });
});

describe("releasevoorwaarden van de getagde commit (reviews R11 en R15)", () => {
  const repo = taggedRepo();
  after(() => rmSync(repo.base, { recursive: true, force: true }));
  const passing = async () => ({ code: 0, output: "BESLUIT: release toegestaan." });
  const validate = (extra = {}) => validateTag({ cwd: repo.work, tag: "v0.2.0", previousTag: "v0.1.0", gate: passing, ...extra });

  test("voldaan: versie volgt uit het beleid en de releasegate slaagt", async () => {
    assert.deepEqual(await validate(), []);
  });

  test("ontbrekende acceptatie op de getagde commit", async () => {
    const gate = async () => ({ code: 3, output: "ONTBREEKT: check 'bats'\nBESLUIT: nu geen release." });
    const problems = await validate({ gate });
    assert.equal(problems.length, 1);
    assert.match(problems[0], new RegExp(`releasegate slaagt niet op v0\\.2\\.0 \\(${repo.sha}\\)[\\s\\S]*ONTBREEKT`));
  });

  test("versie die niet uit het beleid volgt, geen vorige tag of onbekende tag", async () => {
    git(repo.work, "tag", "v0.3.0", "main");
    try {
      assert.match((await validate({ tag: "v0.3.0", previousTag: "v0.2.0" }))[0], /verwacht: 0\.2\.1/);
    } finally {
      git(repo.work, "tag", "-d", "v0.3.0");
    }
    assert.match((await validate({ previousTag: null }))[0], /geen vorige release-tag/);
    assert.match((await validate({ tag: "v9.9.9" }))[0], /bestaat niet/);
  });

  test("R15: het versiebeleid van de getagde commit telt, niet het huidige", async () => {
    git(repo.work, "checkout", "-q", "-b", "naar-1", "v0.2.0");
    writeFileSync(path.join(repo.work, "release", "policy.json"), JSON.stringify({ ...POLICY, allow_1_0_0: true }));
    git(repo.work, "commit", "-q", "-am", "feat: stabiel");
    git(repo.work, "tag", "v1.0.0");
    git(repo.work, "checkout", "-q", "main");
    try {
      // Het huidige beleid (allow_1_0_0: false) zou 0.3.0 verwachten.
      assert.deepEqual(await validate({ tag: "v1.0.0", previousTag: "v0.2.0" }), []);
    } finally {
      git(repo.work, "tag", "-d", "v1.0.0");
    }
  });

  test("releasegate (echt script, historische toets) op de getagde commit", async () => {
    const check = (name, conclusion) => ({
      id: 1,
      name,
      status: "completed",
      conclusion,
      app: { id: 15368 },
      head_sha: repo.sha,
      check_suite: { id: 11 },
    });
    const runs = [
      {
        id: 8000,
        check_suite_id: 11,
        path: ".github/workflows/ci.yml",
        event: "push",
        head_branch: "main",
        head_sha: repo.sha,
        repository: { full_name: REPOSITORY },
        head_repository: { full_name: REPOSITORY },
      },
    ];
    const runGate = (checks, tag = "v0.2.0", sha = repo.sha) =>
      gateRunner({
        api: fakeApi([], { checks, runs }),
        cwd: repo.work,
        repository: REPOSITORY,
        script: path.join(ROOT, "scripts", "check_release_gate.py"),
      })({ sha, tag, previousTag: "v0.1.0" });
    const good = await runGate([check("bats", "success")]);
    assert.equal(good.code, 0, good.output);
    assert.match(good.output, /historische toets/);
    assert.equal((await runGate([check("bats", "failure")])).code, 1);
    assert.equal((await runGate([])).code, 3);
    const noConfig = await runGate([], "v0.1.0", git(repo.work, "rev-parse", "v0.1.0^{commit}"));
    assert.equal(noConfig.code, 1);
    assert.match(noConfig.output, /geen \.github\/release-gate\.json/);
  });
});
