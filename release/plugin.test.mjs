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
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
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
  repositoryWebUrl,
  verifyRelease,
} from "./plugin.mjs";
import {
  PUBLISH_STEP,
  RELEASE_WORKFLOW,
  assetNames,
  buildAssets,
  collectEvidence,
  gateRunner,
  recoverRelease,
  releaseJobName,
  releaseNotes,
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

// --- herstel van een onvolledige release (review R5) --------------------------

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

function taggedRepo() {
  const base = mkdtempSync(path.join(tmpdir(), "primous-recover-"));
  const work = path.join(base, "work");
  execFileSync("git", ["init", "-q", "-b", "main", work], { env: gitEnv() });
  execFileSync("mkdir", ["-p", path.join(work, "scripts"), path.join(work, "release"), path.join(work, ".github")]);
  execFileSync("cp", [path.join(ROOT, "scripts", "build-dist.sh"), path.join(work, "scripts")]);
  execFileSync("cp", [path.join(ROOT, ".gitattributes"), path.join(ROOT, "bootstrap.sh"), work]);
  writeFileSync(
    path.join(work, "release", "policy.json"),
    JSON.stringify({ ...CLOSED, changelog_history_until: "0.1.0", manual_releases_until: "0.1.0" }),
  );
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

// Workflow-run en jobs zoals de GitHub API ze geeft voor een publicerende releasejob.
function releaseRun(sha, overrides = {}, job = {}) {
  return {
    run: {
      id: 7000,
      path: RELEASE_WORKFLOW,
      event: "workflow_run",
      head_branch: "main",
      head_sha: sha,
      repository: { full_name: REPOSITORY },
      head_repository: { full_name: REPOSITORY },
      ...overrides,
    },
    jobs: [
      { name: "gate", head_sha: sha, conclusion: "success", steps: [] },
      {
        name: releaseJobName(sha),
        head_sha: sha,
        conclusion: "failure",
        steps: [
          { name: "semantic-release (dry-run)", conclusion: "skipped" },
          { name: PUBLISH_STEP, conclusion: "failure" },
        ],
        ...job,
      },
    ],
  };
}

// Nep-API die de GitHub Releases- en Actions-API nabootst en alle schrijfacties registreert.
function fakeApi(releases, { failUpload, runs = [], checks = [], totalRuns } = {}) {
  const calls = [];
  let nextId = 100;
  return {
    calls,
    releases,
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
      return { total_count: totalRuns ?? runs.length, workflow_runs: runs.map((r) => r.run) };
    },
    async jobsForRun(id) {
      return runs.find((r) => r.run.id === id)?.jobs ?? [];
    },
    async checkRuns() {
      return { total_count: checks.length, check_runs: checks };
    },
    async statuses() {
      return [];
    },
  };
}

describe("herstel van een onvolledige release", () => {
  const repo = taggedRepo();
  after(() => rmSync(repo.base, { recursive: true, force: true }));
  const built = buildAssets({ cwd: repo.work, tag: "v0.2.0", version: "0.2.0" });
  const [archive, checksum] = assetNames("0.2.0");
  const notes = () =>
    releaseNotes({ cwd: repo.work, tag: "v0.2.0", previousTag: "v0.1.0", repositoryUrl: "https://github.com/SpirosK13/Primous" });
  const ok = async () => [];
  const run = (api, extra = {}) =>
    recoverRelease({ api, tag: "v0.2.0", cwd: repo.work, logger: silent, build: buildAssets, notes, evidence: ok, ...extra });

  test("het archief wordt uit de getagde commit gebouwd, niet uit HEAD", () => {
    assert.match(checksum, /\.sha256$/);
    assert.ok(built.get(archive).length > 0);
    assert.match(built.get(checksum).toString(), new RegExp(`${archive.replace(/\./g, "\\.")}\\n$`));
  });

  test("complete release: niets doen", async () => {
    const api = fakeApi([
      {
        id: 1,
        tag_name: "v0.2.0",
        draft: false,
        assets: [
          { id: 2, name: archive, state: "uploaded", content: built.get(archive) },
          { id: 3, name: checksum, state: "uploaded", content: built.get(checksum) },
        ],
      },
    ]);
    assert.equal((await run(api)).state, "complete");
    assert.deepEqual(api.calls, []);
  });

  test("tag zonder GitHub Release: concept, beide assets, publiceren", async () => {
    const api = fakeApi([]);
    assert.equal((await run(api)).state, "recovered");
    assert.deepEqual(
      api.calls.map((c) => c.slice(0, 2)),
      [["create", "v0.2.0"], ["upload", archive], ["upload", checksum], ["update", 100]],
    );
    assert.equal(api.releases[0].draft, false);
    assert.match(api.releases[0].body, /nieuw \(#40\)/);
    assert.doesNotMatch(api.releases[0].body, /na de tag/);
    assert.match(api.releases[0].body, /achteraf compleet gemaakt/);
    assert.ok(api.releases[0].assets[0].content.equals(built.get(archive)));
  });

  test("assetupload mislukt na tagcreatie: tweede run maakt de release compleet", async () => {
    const api = fakeApi([], { failUpload: checksum });
    await assert.rejects(run(api), /upload mislukt/);
    assert.equal(api.releases[0].draft, true);
    assert.deepEqual(api.releases[0].assets.map((a) => a.name), [archive]);
    api.calls.length = 0;
    const second = fakeApi(api.releases);
    assert.equal((await run(second)).state, "recovered");
    assert.deepEqual(
      second.calls.map((c) => c.slice(0, 2)),
      [["download", archive], ["upload", checksum], ["update", 100]],
    );
    assert.equal(second.releases[0].draft, false);
    assert.equal((await run(fakeApi(second.releases))).state, "complete");
  });

  test("gepubliceerde release zonder controlesom: alleen die toevoegen", async () => {
    const api = fakeApi([
      { id: 1, tag_name: "v0.2.0", draft: false, assets: [{ id: 2, name: archive, state: "uploaded", content: built.get(archive) }] },
    ]);
    assert.equal((await run(api)).state, "recovered");
    assert.deepEqual(api.calls.map((c) => c.slice(0, 2)), [["download", archive], ["upload", checksum]]);
  });

  test("afwijkende bestaande asset: stoppen zonder iets te wijzigen", async () => {
    const api = fakeApi([
      { id: 1, tag_name: "v0.2.0", draft: true, assets: [{ id: 2, name: archive, state: "uploaded", content: Buffer.from("anders") }] },
    ]);
    await assert.rejects(run(api), /wijkt af/);
    assert.deepEqual(api.calls, [["download", archive]]);
  });

  test("dry-run: alleen melden", async () => {
    const api = fakeApi([]);
    assert.deepEqual(await run(api, { dryRun: true }), { state: "incomplete", missing: [archive, checksum], dryRun: true });
    assert.deepEqual(api.calls, []);
  });

  test("meerdere releases voor één tag of een ongeldige tag: stoppen", async () => {
    const api = fakeApi([
      { id: 1, tag_name: "v0.2.0", draft: true, assets: [] },
      { id: 2, tag_name: "v0.2.0", draft: true, assets: [] },
    ]);
    await assert.rejects(run(api), /2 releases/);
    await assert.rejects(run(fakeApi([]), { tag: "v0.2.0-rc.1" }), /ongeldige release-tag/);
    assert.deepEqual(api.calls, []);
  });

  // --- R12: migratie vanaf de handmatige release v0.1.0 ---

  test("migratie: v0.1.0 (handmatig, zonder assets, VERSION in de bron) wordt nooit hersteld", async () => {
    const api = fakeApi([{ id: 1, tag_name: "v0.1.0", draft: false, assets: [] }]);
    let asked = false;
    const evidence = async () => {
      asked = true;
      return [];
    };
    const result = await run(api, { tag: "v0.1.0", evidence });
    assert.deepEqual(result, { state: "manual", missing: [] });
    assert.deepEqual(api.calls, []);
    assert.equal(asked, false);
    assert.deepEqual(api.releases, [{ id: 1, tag_name: "v0.1.0", draft: false, assets: [] }]);
    // Zonder deze uitzondering zou de eerste automatische release stranden:
    assert.throws(() => buildAssets({ cwd: repo.work, tag: "v0.1.0", version: "0.1.0" }));
  });

  test("migratie: ook zonder GitHub Release voor v0.1.0 niets doen; v0.2.0 wordt wel beoordeeld", async () => {
    assert.equal((await run(fakeApi([]), { tag: "v0.1.0", dryRun: true })).state, "manual");
    assert.equal((await run(fakeApi([]), { dryRun: true })).state, "incomplete");
  });

  // --- R13: onvolledige of conflicterende assets ---

  test("achtergebleven onvolledige asset met dezelfde naam: stoppen, niets wijzigen", async () => {
    const releases = [
      {
        id: 1,
        tag_name: "v0.2.0",
        draft: true,
        assets: [
          { id: 2, name: archive, state: "uploaded", content: built.get(archive) },
          { id: 3, name: checksum, state: "starter", content: Buffer.from("") },
        ],
      },
    ];
    const api = fakeApi(releases);
    await assert.rejects(run(api), /onvolledige of dubbele assets: .*sha256 \(id 3, status starter\)/);
    await assert.rejects(run(api, { dryRun: true }), /Niets gewijzigd/);
    assert.deepEqual(api.calls, []);
    // Veilige, herhaalbare route: alleen de onvolledige asset handmatig verwijderen, daarna opnieuw.
    releases[0].assets = releases[0].assets.filter((asset) => asset.state === "uploaded");
    const again = fakeApi(releases);
    assert.equal((await run(again)).state, "recovered");
    assert.deepEqual(again.calls.map((c) => c.slice(0, 2)), [["download", archive], ["upload", checksum], ["update", 1]]);
  });

  test("dubbele asset met een verwachte naam: stoppen, niets wijzigen", async () => {
    const api = fakeApi([
      {
        id: 1,
        tag_name: "v0.2.0",
        draft: false,
        assets: [
          { id: 2, name: archive, state: "uploaded", content: built.get(archive) },
          { id: 3, name: archive, state: "uploaded", content: built.get(archive) },
        ],
      },
    ]);
    await assert.rejects(run(api), /onvolledige of dubbele assets/);
    assert.deepEqual(api.calls, []);
  });

  // --- R11: alleen herstellen met bewijs (fail closed) ---

  test("onvoldoende bewijs: herstel en dry-run stoppen zonder schrijfactie", async () => {
    const evidence = async () => ["geen geautoriseerde release-uitvoering"];
    for (const dryRun of [false, true]) {
      const api = fakeApi([]);
      await assert.rejects(run(api, { evidence, dryRun }), /onvoldoende bewijs \(fail closed\)[\s\S]*geautoriseerde/);
      assert.deepEqual(api.calls, []);
    }
  });

  test("semantic-release maakt bij een bestaande tag zelf niets opnieuw (daarom dit herstel)", async () => {
    const setup = scenario({ lastTag: "v0.1.0", commits: ["feat: a"] });
    git(setup.work, "tag", "v0.2.0");
    git(setup.work, "push", "-q", "--tags", "origin", "main");
    assert.equal(await dryRun(setup), null);
  });
});

describe("bewijs voor herstel (review R11)", () => {
  const repo = taggedRepo();
  after(() => rmSync(repo.base, { recursive: true, force: true }));
  const passing = async () => ({ code: 0, output: "BESLUIT: release toegestaan." });
  const evidence = ({ runs = [releaseRun(repo.sha)], gate = passing, tag = "v0.2.0", previousTag = "v0.1.0", ...rest } = {}) =>
    collectEvidence({
      api: fakeApi([], { runs, ...rest }),
      repository: REPOSITORY,
      tag,
      previousTag,
      cwd: repo.work,
      policy: { ...CLOSED, manual_releases_until: "0.1.0" },
      gate,
    });

  test("compleet bewijs: geautoriseerde releasejob, versiebeleid en releasegate", async () => {
    assert.deepEqual(await evidence(), []);
    const dispatch = releaseRun(repo.sha, { event: "workflow_dispatch" }, { conclusion: "success" });
    assert.deepEqual(await evidence({ runs: [dispatch] }), []);
  });

  test("handmatig aangemaakte tag (geen release-uitvoering): geweigerd", async () => {
    const problems = await evidence({ runs: [] });
    assert.equal(problems.length, 1);
    assert.match(problems[0], /geen geautoriseerde release-uitvoering/);
  });

  test("release-uitvoering met onjuiste herkomst telt niet", async () => {
    for (const overrides of [
      { path: ".github/workflows/ci.yml" },
      { event: "pull_request" },
      { event: "push" },
      { head_branch: "feature" },
      { head_repository: { full_name: "aanvaller/Primous" } },
      { repository: { full_name: "aanvaller/Primous" } },
    ]) {
      assert.match((await evidence({ runs: [releaseRun(repo.sha, overrides)] }))[0], /geen geautoriseerde/, JSON.stringify(overrides));
    }
  });

  test("afwijkende SHA: releasejob voor een andere commit is geen bewijs", async () => {
    const other = git(repo.work, "rev-parse", "v0.1.0^{commit}");
    assert.match((await evidence({ runs: [releaseRun(repo.sha, {}, { name: releaseJobName(other) })] }))[0], /geen geautoriseerde/);
    assert.match((await evidence({ runs: [releaseRun(repo.sha, {}, { head_sha: other })] }))[0], /geen geautoriseerde/);
  });

  test("releasejob zonder uitgevoerde publicatiestap (overgeslagen of alleen dry-run): geweigerd", async () => {
    const skipped = releaseRun(repo.sha, {}, { conclusion: "skipped" });
    const dryRunOnly = releaseRun(repo.sha, {}, {
      conclusion: "success",
      steps: [
        { name: "semantic-release (dry-run)", conclusion: "success" },
        { name: PUBLISH_STEP, conclusion: "skipped" },
      ],
    });
    for (const runs of [[skipped], [dryRunOnly]]) {
      assert.match((await evidence({ runs }))[0], /geen geautoriseerde/);
    }
  });

  test("onvolledige lijst workflow-runs: geweigerd", async () => {
    assert.match((await evidence({ totalRuns: 150 }))[0], /onvolledige lijst/);
  });

  test("ontbrekende acceptatie op de getagde commit: geweigerd", async () => {
    const failing = async () => ({ code: 3, output: "ONTBREEKT: check 'bats'\nBESLUIT: nu geen release." });
    const problems = await evidence({ gate: failing });
    assert.equal(problems.length, 1);
    assert.match(problems[0], /releasegate slaagt niet op v0\.2\.0[\s\S]*ONTBREEKT: check 'bats'/);
  });

  test("versie die niet uit het beleid volgt of zonder vorige tag: geweigerd", async () => {
    git(repo.work, "tag", "v0.3.0", "main");
    try {
      const runs = [releaseRun(git(repo.work, "rev-parse", "main"))];
      assert.match((await evidence({ runs, tag: "v0.3.0", previousTag: "v0.2.0" }))[0], /verwacht: 0\.2\.1/);
    } finally {
      git(repo.work, "tag", "-d", "v0.3.0");
    }
    assert.match((await evidence({ previousTag: null }))[0], /geen vorige release-tag/);
    assert.match((await evidence({ tag: "v9.9.9" }))[0], /bestaat niet/);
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
    const ciRun = {
      id: 8000,
      check_suite_id: 11,
      path: ".github/workflows/ci.yml",
      event: "push",
      head_branch: "main",
      head_sha: repo.sha,
      repository: { full_name: REPOSITORY },
      head_repository: { full_name: REPOSITORY },
    };
    const runGate = (checks) =>
      gateRunner({
        api: fakeApi([], { checks }),
        cwd: repo.work,
        repository: REPOSITORY,
        script: path.join(ROOT, "scripts", "check_release_gate.py"),
      })({ sha: repo.sha, tag: "v0.2.0", previousTag: "v0.1.0", runs: { total_count: 1, workflow_runs: [ciRun] } });
    const good = await runGate([check("bats", "success")]);
    assert.equal(good.code, 0, good.output);
    assert.match(good.output, /historische toets/);
    assert.equal((await runGate([check("bats", "failure")])).code, 1);
    assert.equal((await runGate([])).code, 3);
    const noConfig = await gateRunner({ api: fakeApi([]), cwd: repo.work, repository: REPOSITORY })({
      sha: git(repo.work, "rev-parse", "v0.1.0^{commit}"),
      tag: "v0.1.0",
      previousTag: "v0.1.0",
      runs: { total_count: 0, workflow_runs: [] },
    });
    assert.equal(noConfig.code, 1);
    assert.match(noConfig.output, /geen \.github\/release-gate\.json/);
  });
});
