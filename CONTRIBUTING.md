# Bijdragen aan Primous

Dit document beschrijft hoe wijzigingen tot stand komen. Het geldt voor mensen en
voor AI-codeagents (zie ook [AGENTS.md](AGENTS.md)). De documentatie is in het
Nederlands.

## Werkwijze

Primous werkt met Trunk-Based Development:

- `main` is de enige permanente branch en bevat alleen geteste, werkende code.
- Elke wijziging gaat via een korte branch vanaf `main` en een pull request (PR).
- Directe pushes naar `main` zijn geblokkeerd; alleen squash merges zijn toegestaan.
- De **PR-titel** volgt [Conventional Commits](https://www.conventionalcommits.org/nl/v1.0.0/)
  en wordt bij de squash merge het commitbericht.
- Werk vanuit een issue. Gebruik voor nieuwe issues de template *Ontwikkelissue*
  ([`.github/ISSUE_TEMPLATE/development.md`](.github/ISSUE_TEMPLATE/development.md)).
- Tests worden in dezelfde PR als de implementatie ontwikkeld.

### Commitberichten en PR-titels

| Type | Betekenis | Versie-effect |
| --- | --- | --- |
| `feat:` | nieuwe functie of nieuw script | MINOR |
| `fix:` | reparatie | PATCH |
| `perf:` | prestatieverbetering | PATCH |
| `docs:` | alleen documentatie | geen |
| `test:` | alleen tests | geen |
| `ci:` | CI-configuratie | geen |
| `chore:` | onderhoud (config, opruimen) | geen |
| `refactor:` | herschrijven zonder gedragswijziging | geen |
| `feat!:` / `fix!:` | brekende wijziging | zie [Versies en releases](#versies-en-releases) |

## Lokale controles

Installeer de hulpmiddelen op Ubuntu met `sudo apt install shellcheck shfmt bats`
en (voor de documentatiecontroles) Node.js 20 of nieuwer en Python 3.

| Controle | Commando |
| --- | --- |
| ShellCheck | `shellcheck bootstrap.sh tests/mocks/* tests/*.bash tests/*.bats` |
| Opmaak (shfmt) | `shfmt -d bootstrap.sh tests/mocks/* tests/*.bash` |
| Unittests | `bats tests/` |
| Node-tooling (eenmalig) | `npm ci` |
| Markdownlint | `npx markdownlint-cli2` |
| Verplichte documenten | `python3 -I scripts/check_docs.py required` |
| Interne links en ankers | `npx remark --frail --quiet --no-stdout .` |

Zie [docs/TESTING.md](docs/TESTING.md) voor de volledige teststrategie.

## Documentatieafspraken

Documentatie is code (Docs as Code): ze staat in deze repository, wordt in dezelfde PR
als de wijziging bijgewerkt en wordt automatisch gecontroleerd.

- **Eén bron per onderwerp.** Verwijs naar het gezaghebbende document in plaats van
  tekst te kopiëren. Requirements en architectuurbesluiten staan in Epic
  [#6](https://github.com/SpirosK13/Primous/issues/6) en de bijbehorende issues.
- **Huidig versus gepland.** Beschrijf alleen wat werkt als beschikbaar. Geplande
  functionaliteit staat in een duidelijk gemarkeerde sectie (bijv. "Doelarchitectuur")
  met een verwijzing naar het issue.
- **Waar staat wat:**

| Onderwerp | Document |
| --- | --- |
| Gebruik van de scripts | [README.md](README.md) |
| Werkwijze, Definition of Done, releases, instellingen | dit document |
| Beveiligingsbeleid en melden van kwetsbaarheden | [SECURITY.md](SECURITY.md) |
| Opbouw en doelarchitectuur | [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| Tests en controles | [docs/TESTING.md](docs/TESTING.md) |
| Afspraken voor AI-codeagents | [AGENTS.md](AGENTS.md) |
| Historische wijzigingen | [CHANGELOG.md](CHANGELOG.md) |

- **Documentatie-impact in elke PR.** De PR-template bevat de sectie
  *Documentatie-impact* met precies één keuze:
  - `Documentatie bijgewerkt`: de PR wijzigt inhoudelijke documentatie, dat wil zeggen
    een `*.md`-bestand buiten `.github/` (behalve `CHANGELOG.md`) of een bestand onder
    `docs/`;
  - `Geen documentatiewijziging noodzakelijk`: de PR wijzigt geen inhoudelijke
    documentatie, met een korte motivering.

  `CHANGELOG.md` en de templates onder `.github/` zijn ondersteunende bestanden: alleen
  die wijzigen telt niet als documentatie-update, maar is wel toegestaan bij
  "Geen documentatiewijziging noodzakelijk". Vul in beide gevallen precies één keer
  `Toelichting:` in. De sectie, iedere keuze en de toelichting komen precies één keer
  voor; HTML-commentaar en codeblokken tellen niet mee. De CI-check `docs` controleert
  dit, ook als je de PR-beschrijving later wijzigt, en faalt bij een tegenstrijdige keuze.
- **Automatisch aangemaakte PR's** (bijv. Dependabot) hebben geen
  documentatie-impactsectie, waardoor de check `docs` faalt. Er is bewust geen
  uitzondering: de maintainer beoordeelt de PR, voegt via *Edit* de sectie uit de
  PR-template toe aan de beschrijving en vult die in (meestal
  "Geen documentatiewijziging noodzakelijk"). De check draait daarna automatisch opnieuw.
- **Inhoudelijke juistheid** wordt in de review beoordeeld; CI controleert alleen
  aanwezigheid, opmaak, links en de impactverklaring.

## Definition of Done

Een wijziging is klaar als:

- [ ] de requirements en acceptatiecriteria van het issue zijn gerealiseerd;
- [ ] relevante positieve en negatieve tests zijn toegevoegd of bijgewerkt en slagen;
- [ ] de **documentatie-impact** is beoordeeld en de documentatie zo nodig is bijgewerkt;
- [ ] de **beveiligingsimpact** is beoordeeld (rechten, secrets, netwerktoegang,
  hardening); er staan geen secrets in code, logs, tests of artifacts;
- [ ] de **versie-impact** klopt met het type in de PR-titel;
- [ ] alle verplichte CI-controles zijn geslaagd.

## Versies en releases

Het project volgt [Semantic Versioning](https://semver.org/lang/nl/) (`MAJOR.MINOR.PATCH`).
Een `0.x`-versie betekent dat de opzet nog kan veranderen.

### Huidige werkwijze (tot issue #4)

Het versienummer staat in `VERSION`, de wijzigingen staan in `CHANGELOG.md`
([Keep a Changelog](https://keepachangelog.com/nl/1.1.0/)). Bij `feat` en `fix` werk je
`CHANGELOG.md` bij onder `[Unreleased]`. Een release maken:

1. Werk `VERSION` bij en verplaats de punten onder `[Unreleased]` naar een nieuwe versie.
2. Commit via een PR: `chore(release): vX.Y.Z`.
3. Tag: `git tag -a vX.Y.Z -m "vX.Y.Z"` en push de tag; de workflow *Release* maakt
   de GitHub Release met de tekst uit `CHANGELOG.md`.

### Gepland (issue #4, besluit B2)

Issue [#4](https://github.com/SpirosK13/Primous/issues/4) vervangt dit door
semantic-release. Volgens het goedgekeurde besluit B2:

- Git-tags worden de gezaghebbende bron voor versienummers; release-informatie wordt
  automatisch gegenereerd in GitHub Releases;
- `CHANGELOG.md` blijft bestaan als historische documentatie, zonder nieuwe handmatige
  releasesecties;
- er worden geen releasecommits naar `main` geschreven en alleen `GITHUB_TOKEN` wordt
  gebruikt;
- tijdens `0.x` geeft een brekende wijziging een MINOR-verhoging; de overgang naar
  `1.0.0` is een bewust besluit.

Tot #4 is afgerond geldt de huidige werkwijze hierboven.

## GitHub-instellingen

Sommige afspraken worden afgedwongen door instellingen buiten Git. Een maintainer
controleert ze onder **Settings** van de repository.

| Instelling | Waar | Verwachte waarde |
| --- | --- | --- |
| Issues en Actions | Settings → General / Actions | ingeschakeld |
| Standaardbranch | Settings → General | `main` |
| Merge-methode | Settings → General → Pull Requests | alleen *Allow squash merging*, standaard commitbericht = PR-titel |
| Branches opruimen | Settings → General → Pull Requests | *Automatically delete head branches* aan |
| Ruleset `main` | Settings → Rules → Rulesets | PR verplicht, alleen squash, lineaire historie, geen verwijdering of force push, verplichte checks (zie hieronder), geen bypass |
| Ruleset `tags` | Settings → Rules → Rulesets | `refs/tags/v*`: geen verwijdering, wijziging of force push (aanvulling op tagcreatie: issue #5) |
| Private vulnerability reporting | Settings → Security | ingeschakeld (zie [SECURITY.md](SECURITY.md)) |

### Verplichte statuschecks voor `main`

`shellcheck`, `shfmt`, `bats`, `integration` en `commitlint`, aangevuld met `docs`
zodra die na de eerste geslaagde run is toegevoegd (stappen hieronder).

De check `docs` komt uit [`.github/workflows/docs.yml`](.github/workflows/docs.yml). Hij
draait bij iedere PR naar `main` (ook bij een gewijzigde beschrijving) en bij pushes naar
`main`, zonder path-filter, zodat hij nooit ontbreekt. Voeg hem na de eerste geslaagde
run toe aan de Ruleset `main`:

1. Settings → Rules → Rulesets → `main` → *Require status checks to pass*.
2. *Add checks* → `docs` (bron: GitHub Actions) → *Save changes*.

**Controleren:** open een PR waarin de documentatie-impact niet is ingevuld; de check
`docs` faalt en de knop *Squash and merge* is geblokkeerd.

**Herstellen:** zet ontbrekende checks of regels terug via dezelfde schermen. Gebruik
geen bypass-actoren; afstemming van Rulesets, tagbescherming en Actions-beleid gebeurt in
issue [#5](https://github.com/SpirosK13/Primous/issues/5).
