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
  buildNotes,
  commitReleaseType,
  decideReleaseType,
  parseHeader,
  repositoryWebUrl,
  verifyRelease,
} from "./plugin.mjs";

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
      () => verifyRelease({}, { cwd, lastRelease: { version: "0.3.0" }, nextRelease: { version: "1.0.0" } }),
      /allow_1_0_0/,
    );
  });
  test("staat 1.0.0 toe met allow_1_0_0", () => {
    withPolicy(OPEN);
    verifyRelease({}, { cwd, lastRelease: { version: "0.3.0" }, nextRelease: { version: "1.0.0" } });
  });
  test("weigert een release zonder eerdere tag (semantic-release zou met 1.0.0 beginnen)", () => {
    withPolicy(CLOSED);
    assert.throws(() => verifyRelease({}, { cwd, lastRelease: {}, nextRelease: { version: "1.0.0" } }), /v0\.1\.0/);
  });
  test("weigert een ongeldige policy", () => {
    withPolicy({ allow_1_0_0: "ja" });
    assert.throws(
      () => verifyRelease({}, { cwd, lastRelease: { version: "0.3.0" }, nextRelease: { version: "0.4.0" } }),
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

async function dryRun(setup) {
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
      { cwd: setup.work, env: gitEnv(), stdout: sink(), stderr: sink() },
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
