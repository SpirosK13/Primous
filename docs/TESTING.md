# Testen

Dit document beschrijft de huidige tests en controles en verwijst naar de geplande
uitbreidingen. Lokale commando's staan in
[CONTRIBUTING.md](../CONTRIBUTING.md#lokale-controles).

## Huidige situatie

### Bij elke pull request

| Laag | Check | Wat |
| --- | --- | --- |
| Statisch | `shellcheck`, `shfmt` | ShellCheck en opmaak volgens `.editorconfig` voor scripts, tests en mocks |
| Unittests | `bats` | `tests/*.bats`; nep-commando's uit `tests/mocks/`, er wordt nooit echt apt, pro, usg of sudo aangeroepen |
| Integratie | `integration` | Op een Ubuntu 24.04-runner van GitHub Actions: firewallregels laden in een aparte netwerk-namespace en toetsen met `tests/check-nft-cis.sh`, `--help`/`--version` zonder root, tweemaal `bootstrap.sh --skip-cis`, en een negatieve test zonder terminal en zonder Pro |
| PR-titel | `commitlint` | Titel volgens Conventional Commits |
| Documentatie | `docs` | Zie [Documentatiecontroles](#documentatiecontroles) |
| Versiebeleid | `release-policy` | Zie [Versie- en releasecontroles](#versie--en-releasecontroles) |

### Documentatiecontroles

De workflow [`docs.yml`](../.github/workflows/docs.yml) (check `docs`) draait bij iedere
PR naar `main`, ook na het wijzigen van de PR-beschrijving, en bij pushes naar `main`:

1. **Markdownlint** op alle Markdown-bestanden, met de configuratie in
   `.markdownlint-cli2.jsonc`. Dit omvat ook ankers binnen hetzelfde bestand (MD051) en
   ontbrekende referentiedefinities (MD052).
2. **Verplichte documenten**: `scripts/check_docs.py required`.
3. **Interne links en ankers** met een echte Markdown-parser:
   [remark-validate-links](https://github.com/remarkjs/remark-validate-links)
   (configuratie in `.remarkrc.json`). Dit controleert relatieve bestandslinks, ook in de
   vorm `[tekst](<pad met spaties.md>)`, referentielinks en ankers in andere bestanden.
   Externe links worden niet gecontroleerd.
4. **Documentatie-impact** (alleen bij PR's): `scripts/check_docs.py impact`, met de
   regels uit [CONTRIBUTING.md](../CONTRIBUTING.md#documentatieafspraken): precies één
   sectie, iedere keuze precies één keer, precies één aangevinkte keuze en precies één
   ingevulde toelichting; HTML-commentaar en codeblokken tellen niet mee. De keuze wordt
   vergeleken met de gewijzigde bestanden; tegenstrijdigheden laten de check falen.

De versies van markdownlint-cli2, remark-cli en remark-validate-links liggen vast in
`package-lock.json` (`npm ci`); Dependabot houdt ze bij.

De PR-beschrijving wordt als onbetrouwbare data behandeld: de workflow heeft alleen
leesrechten, geen secrets, en geeft de tekst via een bestand door aan het script.

De controles zelf hebben positieve en negatieve unittests in `tests/check_docs.bats`
(draaien in de check `bats`, na `npm ci`).

### Versie- en releasecontroles

De workflow [`release-policy.yml`](../.github/workflows/release-policy.yml) (check
`release-policy`) draait bij iedere PR naar `main`, ook na het wijzigen van titel of
beschrijving, en bij pushes naar `main`:

1. **Geen handmatig versienummer**: `scripts/check_release_policy.py repo` (geen
   `VERSION`-bestand, geen `version` in `package.json`, geen semantic-release-plugins die
   naar `main` terugschrijven, releases alleen vanaf `main`).
2. **Releasebeleid**: `node release/plugin.test.mjs`. Unittests van de releaseplugin en
   scenario's waarin semantic-release zelf als dry-run op tijdelijke testrepository's
   draait (zonder GitHub): `feat`, `fix`, `perf`, breaking tijdens `0.x` en na `1.0.0`,
   niet-releasewaardige commits, `BREAKING CHANGE` alleen in de body, de bewuste
   overgang naar `1.0.0`, geen release zonder eerdere tag en geen dubbele tag.
3. **Versie-impact** (alleen bij PR's): `scripts/check_release_policy.py pr` controleert
   dat de keuze in de PR-beschrijving bij de titel past, dat `VERSION` niet wordt
   gewijzigd en dat er geen releasesecties of versielinks aan `CHANGELOG.md` worden
   toegevoegd.

`tests/release.bats` (check `bats`) test daarnaast `bootstrap.sh --version` in en buiten
een Git-checkout (ook met gewijzigde, gestagede en nieuwe bestanden), het
distributiearchief (`scripts/build-dist.sh`: inhoud, `VERSION`, controlesom,
reproduceerbaarheid, bouwen uit een opgegeven commit, `--version` uit het uitgepakte
archief), de releasegate inclusief herkomstcontrole en de keuze van de vorige release.
Statische tests op de workflows bewaken dat iedere workflow `permissions` declareert, dat
alleen de jobs `release` en `herstel` schrijfrechten hebben (`contents: write`), dat er
geen `id-token`- of `attestations`-rechten zijn, dat iedere actie op een volledige
commit-SHA is vastgepind en dat checkouts geen credentials bewaren. Zo'n test geldt voor
beoordeelde code; hij kan een workflow op een onbeoordeelde branch niet tegenhouden.

`release/plugin.test.mjs` test ook de koppeling met de gate (andere vorige release of
andere commit dan goedgekeurd: geweigerd), de late controle wanneer `main` tussentijds
verandert, de controle van de assets vóór publicatie (review R19: ontbrekend, leeg of
onleesbaar archief, ontbrekende of onjuiste controlesom, onjuiste `VERSION`, achtergebleven
assets), de basisvalidatie van de vorige release (besluit M3: complete release zonder
historische toets, ontbrekende release of asset, concept, onjuiste `VERSION` of gewijzigde
inhoud met passende controlesom, afwijkende controlesom, achtergebleven of dubbele asset,
onvoldoende API-gegevens, de migratie vanaf de handmatige release `v0.1.0`; nooit een
schrijfactie) en het herstel
na toestemming: SHA die niet bij de tag hoort, ontbrekende acceptatie op de getagde
commit (ook in dry-run), geen release, mislukte upload, ontbrekende controlesom,
afwijkende asset, onvolledige of dubbele asset en veilige herhaling. De
releasevoorwaarden van een getagde commit worden getest met het versiebeleid uit die
commit en met de echte releasegate (historische toets).

### Releasegate

Vóór iedere release past de workflow *Release* de gate toe
([`scripts/check_release_gate.py`](../scripts/check_release_gate.py), configuratie in
[`.github/release-gate.json`](../.github/release-gate.json)):

- de te publiceren commit moet de actuele kop van `main` zijn;
- iedere vereiste check (`shellcheck`, `shfmt`, `bats`, `integration`, `docs`,
  `release-policy`) moet precies op die commit geslaagd zijn; bij meerdere runs telt de
  laatste, `skipped` telt niet als geslaagd;
- **herkomst**: een check telt alleen als hij van de GitHub Actions-app komt en via zijn
  check suite hoort bij een workflow-run met het verwachte workflowbestand, een
  toegestane gebeurtenis (`push`, voor de CIS-test `workflow_dispatch`), branch `main`,
  deze repository en exact deze SHA. Gelijknamige checks uit andere workflows worden
  genegeerd en in de samenvatting vermeld;
- de vorige release-tag (basis voor de gewijzigde bestanden) wordt gekozen zoals
  semantic-release dat doet: de hoogste `vMAJOR.MINOR.PATCH` in de historie van de
  commit, zonder prerelease- of afwijkende tags (`check_release_gate.py last-tag`);
- wijzigt de release `bootstrap.sh` of `files/`, dan is ook een geslaagde
  `cis (fix)` vereist: de handmatige CIS-integratietest hieronder in modus `fix` op die
  commit.
- met `--historical` toetst de gate een al getagde commit met dezelfde eisen maar zonder
  kopcontrole; dat gebruikt het [herstel van een onvolledige
  release](../CONTRIBUTING.md#herstel-van-een-onvolledige-release).

Een mislukte controle weigert de release (de job faalt); een ontbrekende of nog lopende
controle of een verouderde commit geeft geen release (melding in de samenvatting). De
gate is generiek: [#25](https://github.com/SpirosK13/Primous/issues/25) en
[#13](https://github.com/SpirosK13/Primous/issues/13) kunnen later hun eigen checks
(`{"name", "workflow", "events"}`) of commitstatussen toevoegen. Een commitstatus vereist
een vaste afzender (`{"context", "creator"}`); statussen van andere afzenders tellen
niet. Kies daarvoor een afzender die alleen vertrouwde code kan gebruiken (bijv. een
eigen GitHub App), niet `github-actions[bot]`, die iedere workflow kan zijn.

### Handmatige CIS-integratietest

De workflow *Integratie CIS (Ubuntu Pro)* koppelt een GitHub-runner tijdelijk aan Ubuntu
Pro, draait `--audit-only` of de volledige hardening, bewaart het USG-rapport 7 dagen als
artifact en ontkoppelt daarna altijd. Hij wordt alleen handmatig gestart, draait alleen op
`main` en krijgt het secret `PRO_TOKEN` uitsluitend via de beschermde environment
`ubuntu-pro` (zie [CONTRIBUTING.md](../CONTRIBUTING.md#environment-ubuntu-pro-ubuntu-pro-token)). De job heet `cis (audit-only)` of `cis (fix)`; een geslaagde
`cis (fix)` op `main` is voor hardeningwijzigingen een voorwaarde voor een release (zie
[Releasegate](#releasegate)).

Verloop en grenzen:

- Vóórdat het token op de runner komt, verwijdert de workflow de voorgeïnstalleerde
  toolchains die Primous niet gebruikt. Anders duurt het opbouwen van de AIDE-database
  (`aide --init`, onderdeel van het volledige CIS-profiel) langer dan een uur.
- `bootstrap.sh` heeft een eigen time-out van 160 minuten, de hele job 180 minuten.
  Zo blijft tijd over voor de cleanup.
- Na de hardening valideert `scripts/ci-check-sshd.sh` de sshd-configuratie met
  `sshd -t`. Ontbreekt `/run/sshd` omdat ssh niet draait, dan maakt het script die map
  tijdelijk aan (zoals systemd bij het starten van ssh) en verwijdert hem daarna weer.
  Een ongeldige configuratie laat de job falen. De CI oefent deze controle op een
  echte runner, positief en negatief.
- Na `bootstrap.sh` volgen altijd, ook na een fout of een time-out van de stap, eerst
  het ontkoppelen en het wissen van het token (`scripts/ci-pro-cleanup.sh`) en daarna
  het USG-rapport.
- Een mislukte of onduidelijke statuscontrole geldt niet als "niet gekoppeld". Er volgt
  dan toch een ontkoppelpoging. Als het ontkoppelen niet bevestigd is, faalt de job.
- **Beperking:** stopt de runner onverwacht (bijvoorbeeld door een storing bij GitHub
  of het afbreken van de runner zelf), dan draait de cleanup niet. De machine blijft
  dan in het Ubuntu Pro-dashboard staan en moet daar handmatig worden verwijderd. Het
  token zelf verdwijnt met de wegwerp-runner.

### Acceptatie vóór een release

Op een eigen machine eerst `--audit-only`, daarna met een snapshot de volledige run,
herstarten en het dagelijkse werk controleren.

## Gepland

> **Gepland.** Nog niet beschikbaar.

- **VM-acceptatietestinfrastructuur** ([#25](https://github.com/SpirosK13/Primous/issues/25)):
  geïsoleerde wegwerp-VM's per ondersteunde Ubuntu LTS-versie, met herstarts,
  LUKS-volumes en Ubuntu Pro/USG, met secrets alleen op vertrouwde code.
- **Integrale acceptatie en releasevalidatie** ([#13](https://github.com/SpirosK13/Primous/issues/13)):
  de volledige bootstrap op alle ondersteunde versies, inclusief herstart en tweede run,
  als voorwaarde voor een release.
- **Moduletests**: elk functioneel issue van Epic [#6](https://github.com/SpirosK13/Primous/issues/6)
  levert eigen positieve en negatieve tests.
