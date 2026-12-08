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

| Type | Betekenis | Versie-impact |
| --- | --- | --- |
| `feat:` | nieuwe functie of nieuw script | Minor |
| `fix:` | reparatie | Patch |
| `perf:` | prestatieverbetering | Patch |
| `revert:` | eerdere wijziging terugdraaien | Patch |
| `docs:` | alleen documentatie | Geen release |
| `test:` | alleen tests | Geen release |
| `ci:` | CI-configuratie | Geen release |
| `chore:` | onderhoud (config, opruimen, afhankelijkheden) | Geen release |
| `refactor:` | herschrijven zonder gedragswijziging | Geen release |
| `build:` / `style:` | bouwsysteem / opmaak | Geen release |
| `<type>!:` | brekende wijziging (bijv. `feat!:`) | Breaking change, zie [Versiebeheer](#versiebeheer) |

Een scope is toegestaan: `fix(bootstrap): ...`. Alleen de **titel** telt: een
`BREAKING CHANGE:`-regel in de beschrijving of in losse commits heeft geen effect.

## Lokale controles

Installeer de hulpmiddelen op Ubuntu met `sudo apt install shellcheck shfmt bats`
en (voor de documentatie- en releasecontroles) Node.js 22 (minimaal 22.14) en Python 3.

| Controle | Commando |
| --- | --- |
| ShellCheck | `shellcheck bootstrap.sh scripts/*.sh tests/mocks/* tests/*.bash tests/*.bats` |
| Opmaak (shfmt) | `shfmt -d bootstrap.sh scripts/*.sh tests/mocks/* tests/*.bash` |
| Unittests | `bats tests/` |
| Node-tooling (eenmalig) | `npm ci` |
| Markdownlint | `npx markdownlint-cli2` |
| Verplichte documenten | `python3 -I scripts/check_docs.py required` |
| Interne links en ankers | `npx remark --frail --quiet --no-stdout .` |
| Versiebeleid (repository) | `python3 -I scripts/check_release_policy.py repo` |
| Releasebeleid (semantic-release dry-run op testrepository's) | `node release/plugin.test.mjs` |
| Rulesets tegen de gewenste toestand (maintainer, met live gegevens) | zie [Rulesets als code](#rulesets-als-code) |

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
| Werkwijze, Definition of Done, versiebeheer en releases, instellingen | dit document |
| Beveiligingsbeleid en melden van kwetsbaarheden | [SECURITY.md](SECURITY.md) |
| Opbouw en doelarchitectuur | [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| Tests en controles | [docs/TESTING.md](docs/TESTING.md) |
| Afspraken voor AI-codeagents | [AGENTS.md](AGENTS.md) |
| Historische wijzigingen tot de automatische releases | [CHANGELOG.md](CHANGELOG.md) |
| Release-informatie | [GitHub Releases](https://github.com/SpirosK13/Primous/releases) |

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

## Versiebeheer

Het project volgt [Semantic Versioning](https://semver.org/lang/nl/) (`MAJOR.MINOR.PATCH`)
en Trunk-Based Development zonder release-PR of dev-branch. Releases zijn volledig
automatisch (issue [#4](https://github.com/SpirosK13/Primous/issues/4), besluit B2).

### Hoe een release ontstaat

1. Een PR wordt met *Squash and merge* samengevoegd; de gevalideerde PR-titel wordt het
   commitbericht op `main`.
2. Na afloop van de workflows op `main` start de workflow *Release*
   ([`.github/workflows/release.yml`](.github/workflows/release.yml)). De job `gate`
   bepaalt de vorige release-tag en controleert dat de commit nog de kop van `main` is
   en dat alle vereiste controles precies op die commit, uit de verwachte workflows,
   zijn geslaagd ([releasegate](docs/TESTING.md#releasegate)). Zo niet, dan volgt geen
   release.
3. De job `release` maakt eerst een eventueel half gelukte vorige release compleet
   (zie [Herstel](#herstel-van-een-onvolledige-release)) en draait daarna
   [semantic-release](https://semantic-release.gitbook.io/) op die commit. Uit de
   titels van de commits sinds de vorige tag volgt het releasetype; is dat er, dan
   maakt semantic-release de tag `vX.Y.Z` op exact die commit, de GitHub Release met
   release notes en het distributiearchief `primous-X.Y.Z.tar.gz` (met `VERSION`) plus
   SHA-256-controlesom. Vóór de tag ontstaat, controleert de releaseplugin dat precies
   die twee bestanden er zijn, dat het archief leesbaar is en `VERSION` de nieuwe versie
   bevat, en dat de controlesom klopt. Anders volgt geen release.

Er wordt **niets naar `main` geschreven** en er is geen andere credential dan
`GITHUB_TOKEN` (`contents: write` alleen in de jobs `release` en `herstel`; besluit M2.1). Gelijktijdige releases
worden voorkomen met `concurrency`; een bestaande tag wordt nooit opnieuw gemaakt.

**Eén releasegrens.** De gate en semantic-release kiezen de vorige release op dezelfde
manier: de hoogste tag `vMAJOR.MINOR.PATCH` (zonder prerelease of build-metadata) in de
historie van de commit. De releaseplugin weigert de release als semantic-release toch
een andere vorige release kiest, of een andere commit wil publiceren dan de gate heeft
goedgekeurd.

**Main verandert tijdens de release.** De releaseplugin controleert vlak vóór het
aanmaken van de tag opnieuw dat de goedgekeurde commit de kop van `main` is. Tussen die
controle en de tagpush blijven enkele seconden waarin een andere merge kan landen; de
tag staat dan nog steeds op de goedgekeurde commit, alleen is die niet meer de nieuwste.
Een absolute atomiciteitsgarantie geeft GitHub hiervoor niet.

### Versie-impact

| Commits sinds de vorige release (hoogste telt) | Tijdens `0.x` | Vanaf `1.0.0` |
| --- | --- | --- |
| alleen `docs`, `test`, `ci`, `chore`, `refactor`, `build`, `style` | geen release | geen release |
| `fix`, `perf`, `revert` | PATCH | PATCH |
| `feat` | MINOR | MINOR |
| breaking change (`!` in de titel) | MINOR | MAJOR |

Kies in de PR-template bij *Versie-impact* de optie die bij de titel past; de check
`release-policy` controleert dat. Een releasewaardige wijziging met een niet-releasetype
(bijv. `chore`) markeer je niet met een ander vinkje maar met een passende titel.

**Overgang naar `1.0.0`** is een bewust besluit van de maintainer: zet in
[`release/policy.json`](release/policy.json) `"allow_1_0_0": true` via een PR met een
releasewaardige titel. De eerstvolgende release is dan `1.0.0`. Zonder die instelling
weigert de releaseplugin iedere `1.x`-versie.

### Versienummer en archief

- **Git-tags zijn gezaghebbend.** De repository bevat geen `VERSION`-bestand en
  `package.json` geen `version`; de check `release-policy` blokkeert handmatige
  versieverhogingen.
- `bootstrap.sh --version` toont in een schone checkout precies op een tag `vX.Y.Z` de
  versie `X.Y.Z`. Op een andere commit, met lokale wijzigingen of zonder tags toont het
  `ontwikkelversie (...)` met de uitvoer van `git describe`, nooit een misleidend
  releasenummer. Buiten Git (het uitgepakte officiële archief) leest het `VERSION`.
- `CHANGELOG.md` is **bevroren historie** tot en met de overstap naar automatische
  releases. Nieuwe release-informatie staat alleen in
  [GitHub Releases](https://github.com/SpirosK13/Primous/releases). Een PR mag geen
  releasesecties (`## ...`) of versielinks aan `CHANGELOG.md` toevoegen.

### Hardeningwijzigingen

Wijzigt een release `bootstrap.sh` of `files/`, dan vereist de releasegate een geslaagde
echte CIS-integratietest op de te publiceren commit: start na de merge *Actions →
Integratie CIS (Ubuntu Pro) → Run workflow* op `main` met modus `fix`. Na een geslaagde
run start de workflow *Release* vanzelf opnieuw. De CIS-integratietest draait alleen op
`main` en krijgt het Ubuntu Pro-token alleen via de beschermde environment `ubuntu-pro`
(zie [GitHub-instellingen](#github-instellingen) en [SECURITY.md](SECURITY.md)).

### Herstel van een onvolledige release

Mislukt na het pushen van de tag het maken van de GitHub Release of het uploaden van
het archief, dan ziet semantic-release de tag bij een volgende run als bestaande
release en maakt niets opnieuw. De herkomst van een tag of release is niet onafhankelijk
vast te stellen (besluiten M2.2 en M4, zie [Tagbescherming en
`GITHUB_TOKEN`](#tagbescherming-en-github_token)). Daarom herstelt de workflow zo'n release
niet zelf. De werkwijze is:

1. **Automatisch blokkeren.** Vóór iedere publicatie controleert
   [`release/recover.mjs`](release/recover.mjs) `check` de vorige release-tag. De job
   `release` faalt en publiceert niets als die release onvolledig is (geen release, nog
   een concept of ontbrekende assets), als een asset niet volledig is geüpload of dubbel
   voorkomt, of als een aanwezige asset afwijkt van het reproduceerbaar herbouwde archief
   van de tag. Het rapport in de samenvatting noemt tag, commit, ontbrekende assets en de
   releasevoorwaarden van de getagde commit. Een complete release met correcte assets
   doorstaat deze basisvalidatie zonder historische toets (besluit M3). Dat bewijst niet
   dat het releasemechanisme hem heeft gemaakt (zie
   [SECURITY.md](SECURITY.md#releasebeveiliging-en-geaccepteerde-restrisicos)). Handmatige releases van vóór de
   automatisering (tot en met `manual_releases_until` in
   [`release/policy.json`](release/policy.json), nu `0.1.0`) worden overgeslagen en nooit
   aangepast.
2. **Beoordelen.** Ga na hoe de tag is ontstaan: is hij gemaakt door een run van de
   workflow Release (zie de Actions-historie) en wijst hij naar de commit uit het
   rapport? Bij twijfel niet herstellen; wijzig of verwijder beschermde tags niet.
3. **Herstellen met toestemming van de maintainer.** *Actions → Release → Run workflow*
   op `main` met `herstel_tag` en `herstel_sha` (de volledige SHA uit het rapport),
   eerst met dry-run aan en daarna uit. De job `herstel` draait alleen als de eigenaar
   van de repository de run start, en controleert dat:
   - de tag precies naar `herstel_sha` wijst;
   - de versie volgt uit de commits sinds de vorige tag, volgens het versiebeleid in de
     getagde commit;
   - de releasegate op de getagde commit slaagt, met de gateconfiguratie uit die commit
     en de wijzigingen sinds de vorige tag (historische toets, zonder kopcontrole).

   Daarna maakt hij zo nodig een concept-release met release notes, uploadt hij alleen
   de ontbrekende assets (gebouwd uit de getagde commit) en publiceert hij de release.
   Hij maakt geen nieuwe versie, raakt de tag niet aan en overschrijft geen geldige
   asset. Een complete release blijft ongewijzigd, dus herhalen is veilig.
4. **Onvolledige of dubbele asset.** Het herstel stopt dan zonder iets te wijzigen.
   Verwijder als maintainer alleen de genoemde asset (naam, id en status staan in de
   melding) via de release-pagina en start het herstel opnieuw. Een afwijkende, volledig
   geüploade asset wordt nooit automatisch vervangen: onderzoek die handmatig.

Automatisch herstel is bewust niet voorzien (besluit M3): herstel blijft een handmatige
stap met toestemming van de maintainer. Raakt een publicatie ondanks de controle vooraf
onvolledig (bijvoorbeeld een mislukte upload, waarna de release als concept blijft staan),
dan blokkeert de volgende run en volgt deze procedure.

### Dry-run

*Actions → Release → Run workflow* op `main` draait standaard als dry-run: de gate,
het herstel en semantic-release bepalen wat er zou gebeuren, maar maken geen tag of
release en wijzigen niets.

## GitHub-instellingen

Sommige afspraken worden afgedwongen door instellingen buiten Git. Een maintainer
controleert ze onder **Settings** van de repository.

| Instelling | Waar | Verwachte waarde |
| --- | --- | --- |
| Issues en Actions | Settings → General / Actions | ingeschakeld |
| Standaardbranch | Settings → General | `main` |
| Merge-methode | Settings → General → Pull Requests | alleen *Allow squash merging*, standaardcommitbericht met de PR-titel als titel |
| Branches opruimen | Settings → General → Pull Requests | *Automatically delete head branches* aan |
| Ruleset `main` | Settings → Rules → Rulesets | volgens [`.github/rulesets/main.json`](.github/rulesets/main.json): PR verplicht, alleen squash, lineaire historie, geen verwijdering of force push, verplichte checks met bron GitHub Actions (zie hieronder), geen bypass |
| Ruleset `tags` | Settings → Rules → Rulesets | volgens [`.github/rulesets/tags.json`](.github/rulesets/tags.json): `refs/tags/v*`, geen verwijdering, wijziging of force push, geen bypass; aanmaken bewust niet beperkt (besluit M2.2, zie [Tagbescherming](#tagbescherming-en-github_token)) |
| Immutable releases | Settings → General → Releases | uit (besluit M4) |
| Workflowrechten | Settings → Actions → General → *Workflow permissions* | *Read repository contents and packages permissions*; *Allow GitHub Actions to create and approve pull requests* uit |
| Toegestane acties | Settings → Actions → General → *Actions permissions* | alleen acties van GitHub (`actions/*`), zonder geverifieerde makers of andere patronen; op 2026-12-08 stonden geverifieerde makers nog aan ([onderzoek, §10](docs/research/release-tagbescherming.md#10-actions-beleid-gelezen-op-2026-12-08)) |
| SHA-pinning afdwingen | Settings → Actions → General | *Require actions to be pinned to a full-length commit SHA* aan, na de merge van PR #29; op 2026-12-08 nog uit |
| Environment `ubuntu-pro` | Settings → Environments | *Deployment branches and tags*: alleen `main`; secret `PRO_TOKEN` staat hier en **niet** als repository-secret |
| Private vulnerability reporting | Settings → Security | ingeschakeld (zie [SECURITY.md](SECURITY.md)) |

### Environment `ubuntu-pro` (Ubuntu Pro-token)

De CIS-integratietest gebruikt de environment `ubuntu-pro`. De branchbeperking van de
environment is de eigenlijke beveiligingsgrens: een gewijzigde workflow op een andere
branch krijgt het token dan niet, ook niet als hij de `if`-controle weglaat. Instellen:

1. Settings → Environments → *New environment* `ubuntu-pro` (of de bestaande openen).
2. *Deployment branches and tags* → *Selected branches and tags* → regel `main`.
3. *Environment secrets* → *Add secret* `PRO_TOKEN` met het Ubuntu Pro-token.
4. Settings → Secrets and variables → Actions → verwijder het **repository**-secret
   `PRO_TOKEN`.

**Controleren:** start de workflow op een andere branch: de job wordt geweigerd. Op
`main` werkt hij zoals voorheen.

### Tagbescherming en `GITHUB_TOKEN`

De Ruleset `tags` beschermt bestaande `v*`-tags tegen wijzigen, verwijderen en force push,
zonder bypass. Het **aanmaken** van tags is bewust niet beperkt (besluit M2.2). *Restrict
creations* zou ook de release blokkeren: met uitsluitend `GITHUB_TOKEN` (besluit M2.1)
bestaat in deze repository geen bypass die alleen het releasemechanisme doorlaat. Dat is
aangetoond in het onderzoek van issue [#5](https://github.com/SpirosK13/Primous/issues/5):
[docs/research/release-tagbescherming.md](docs/research/release-tagbescherming.md).

Gebruikers met schrijfrechten en workflows met `contents: write` kunnen dus een releasetag
maken. De maintainer heeft dat risico geaccepteerd. Maak daarom nooit handmatig een
`v*`-tag. Een vervolgrelease controleert alleen de vorige release, de hoogste tag in de
historie (zie [Herstel](#herstel-van-een-onvolledige-release)). Zie
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#releasebeveiliging-b2-besluiten-m1m4) en
[SECURITY.md](SECURITY.md#releasebeveiliging-en-geaccepteerde-restrisicos).

### Rulesets als code

De gewenste toestand van de Rulesets staat in [`.github/rulesets/`](.github/rulesets/),
in het exportformaat van de REST API. De sleutel `_primous` (beschrijving en eventuele
open beslispunten) is alleen voor de controle en gaat niet naar GitHub.
[`scripts/check_rulesets.py`](scripts/check_rulesets.py) vergelijkt de live Rulesets met
die bestanden. Het script is alleen-lezen: het gebruikt geen netwerk en geen credentials.
Er is bewust geen workflow die Rulesets leest of schrijft (zie het onderzoek, §6).

**Controleren** (maintainer, met de eigen `gh`-sessie; alleen lezen):

```bash
d="$(mktemp -d)"
gh api repos/SpirosK13/Primous/rulesets > "$d/index.json"
for id in $(gh api repos/SpirosK13/Primous/rulesets --jq '.[].id'); do
    gh api "repos/SpirosK13/Primous/rulesets/$id" > "$d/$id.json"
done
python3 -I scripts/check_rulesets.py check --desired .github/rulesets \
    --index "$d/index.json" $(for f in "$d"/[0-9]*.json; do printf -- '--live %s ' "$f"; done)
```

Exitcode 0 betekent conform, 1 afwijkingen (iedere afwijking staat op een regel
`AFWIJKING:`), 2 ongeldige of onvolledige invoer en 3 conform met open beslispunten.
Ontbreekt `bypass_actors` in de gegevens, dan faalt de controle: het script neemt nooit
aan dat er geen bypass is.

**Toepassen** (handmatig door de maintainer, na review van de wijziging in
`.github/rulesets/`):

1. Bepaal het id: `gh api repos/SpirosK13/Primous/rulesets --jq '.[] | "\(.id) \(.name)"'`.
2. Bekijk de payload: `python3 -I scripts/check_rulesets.py payload .github/rulesets/main.json`.
3. Pas toe:
   `python3 -I scripts/check_rulesets.py payload .github/rulesets/main.json | gh api --method PUT repos/SpirosK13/Primous/rulesets/<id> --input -`.
   Een nieuwe ruleset maak je met `--method POST repos/SpirosK13/Primous/rulesets`.
   Via de UI kan het ook: Settings → Rules → Rulesets.
4. Controleer daarna opnieuw (zie boven). Verwacht: exitcode 0, geen `AFWIJKING`.

Wijzig een Ruleset nooit alleen in de UI: werk eerst het bestand bij in een PR, zodat
code en instelling gelijk blijven. Een genomen besluit over een beslispunt komt in de
regels zelf te staan, en het beslispunt verdwijnt dan.

### Verplichte statuschecks voor `main`

`shellcheck`, `shfmt`, `bats`, `integration`, `commitlint`, `docs` en `release-policy`,
alle met bron *GitHub Actions* (`integration_id` 15368), zodat een gelijknamige status
van een andere bron niet telt. Zo staat het in
[`.github/rulesets/main.json`](.github/rulesets/main.json). Op 2026-12-08 ontbraken live
nog `release-policy` en de vaste bron van vijf checks; de maintainer past dat toe zoals
beschreven in [Rulesets als code](#rulesets-als-code).
Dezelfde checks (behalve `commitlint`, dat alleen bij PR's draait) vereist de
[releasegate](docs/TESTING.md#releasegate) op de te publiceren commit.

De checks `docs` ([`.github/workflows/docs.yml`](.github/workflows/docs.yml)) en
`release-policy` ([`.github/workflows/release-policy.yml`](.github/workflows/release-policy.yml))
draaien bij iedere PR naar `main` (ook bij een gewijzigde titel of beschrijving) en bij
pushes naar `main`, zonder path-filter, zodat ze nooit ontbreken. Een nieuwe check komt
na de eerste geslaagde run in de Ruleset `main`: voeg hem in een PR toe aan
[`.github/rulesets/main.json`](.github/rulesets/main.json) en pas het bestand toe zoals
beschreven in [Rulesets als code](#rulesets-als-code). In de UI gaat dat via Settings →
Rules → Rulesets → `main` → *Require status checks to pass* → *Add checks* (bron: GitHub
Actions) → *Save changes*.

**Controleren:** open een PR waarin de documentatie- of versie-impact niet is ingevuld;
de check `docs` of `release-policy` faalt en de knop *Squash and merge* is geblokkeerd.

**Herstellen:** zet ontbrekende checks of regels terug door de bestanden in
`.github/rulesets/` opnieuw toe te passen ([Rulesets als code](#rulesets-als-code)).
Gebruik geen bypass-actoren; afstemming van Rulesets, tagbescherming en Actions-beleid
gebeurt in issue [#5](https://github.com/SpirosK13/Primous/issues/5).
