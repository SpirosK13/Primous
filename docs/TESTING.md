# Testen

Dit document beschrijft de huidige tests en controles en verwijst naar de geplande
uitbreidingen. Lokale commando's staan in
[CONTRIBUTING.md](../CONTRIBUTING.md#lokale-controles).

## Huidige situatie

### Bij elke pull request

| Laag | Check | Wat |
| --- | --- | --- |
| Statisch | `shellcheck`, `shfmt` | ShellCheck en opmaak volgens `.editorconfig` voor scripts, tests en mocks |
| Unittests | `bats` | `tests/*.bats`; nep-commando's uit `tests/mocks/` en alle systeempaden in een testmap (`PRIMOUS_TEST_ROOT`), er wordt nooit echt apt, dpkg, pro, usg, nft of sudo aangeroepen |
| Integratie | `integration` | Op een Ubuntu 24.04-runner van GitHub Actions: firewallregels laden in een aparte netwerk-namespace en toetsen met `tests/check-nft-cis.sh`, `--help`/`--version`/`--list-modules` zonder root, `--module preflight`, tweemaal `--module packages --yes` (volledige apt-route), en een negatieve test zonder terminal en zonder Pro (exitcode 3) |
| PR-titel | `commitlint` | Titel volgens Conventional Commits |
| Documentatie | `docs` | Zie [Documentatiecontroles](#documentatiecontroles) |
| Versiebeleid | `release-policy` | Zie [Versie- en releasecontroles](#versie--en-releasecontroles) |

### Unittests van de bootstrap

- `tests/bootstrap.bats`: de orchestrator en de modules. Getest worden onder meer de
  ondersteunde (22.04, 24.04), uitgesloten (20.04), kandidaat- (26.04) en onbekende
  versies, steeds vóór iedere wijziging geweigerd (aanroepen én inhoud van de testmap
  ongewijzigd); ontbrekende Pro of USG; schijfruimte en pakketstatus; afwijzing van de
  bevestiging zonder wijzigingen; `--yes`; de volgorde van de keten en de volledige
  apt-route; `--module` met vereisten; `--audit-only`; foutpaden met exitcode 1; het
  Pro-token nooit in argumenten, de omgeving van subprocessen of de uitvoer; de lock
  (tweede uitvoering geweigerd met exitcode 4, geen verouderde lock); de afscherming van
  de testhaken; het modulecontract.
- `tests/policy.bats`: de lezer van het centrale beleid (`lib/py/policy.py`), ook met
  ongeldige invoer (dubbele of onbekende sleutels, `NaN`, niet-LTS-versies, symlinks).
- Iedere test maakt een eigen testmap met het markeringsbestand `.primous-test-root` en
  zet `PRIMOUS_TEST_ROOT`; zie [ARCHITECTURE.md](ARCHITECTURE.md#testhaken).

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

`release/plugin.test.mjs` test ook de koppeling met de gate (andere vorige release of
andere commit dan goedgekeurd: geweigerd), de late controle wanneer `main` tussentijds
verandert, de controle van de vorige release (complete release met juiste inhoud,
afwijkende asset, onvolledige release met rapport, achtergebleven of dubbele asset, de
migratie vanaf de handmatige release `v0.1.0`; nooit een schrijfactie) en het herstel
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
- wijzigt de release runtimecode (`bootstrap.sh`, `lib/`, `modules/`, `policy/` of
  `files/`), dan is ook een geslaagde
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

### Acceptatie vóór een release

Op een eigen machine eerst `--audit-only`, daarna met een snapshot de volledige run,
herstarten en het dagelijkse werk controleren.

## Gepland

> **Gepland.** Nog niet beschikbaar.

- **VM-acceptatietestinfrastructuur** ([#25](https://github.com/SpirosK13/Primous/issues/25)):
  geïsoleerde wegwerp-VM's per ondersteunde Ubuntu LTS-versie, met herstarts,
  LUKS-volumes en Ubuntu Pro/USG, met secrets alleen op vertrouwde code. Voorbereid op
  een eigen branch; zie [VM-acceptatie-infrastructuur](#vm-acceptatie-infrastructuur-gepland-25).
- **Integrale acceptatie en releasevalidatie** ([#13](https://github.com/SpirosK13/Primous/issues/13)):
  de volledige bootstrap op alle ondersteunde versies, inclusief herstart en tweede run,
  als voorwaarde voor een release.
- **Moduletests**: elk functioneel issue van Epic [#6](https://github.com/SpirosK13/Primous/issues/6)
  levert eigen positieve en negatieve tests.

## VM-acceptatie-infrastructuur (gepland, #25)

> **Gepland.** Nog niet beschikbaar op `main`. Deze sectie beschrijft de voorbereiding
> van [#25](https://github.com/SpirosK13/Primous/issues/25) op de branch
> `test/issue-25-vm-infrastructure`, gestapeld op het bootstrapfundament van
> [#7](https://github.com/SpirosK13/Primous/issues/7). Er is nog geen echte VM-run
> uitgevoerd; wat nog niet in een echte VM is gevalideerd, staat onder
> [Nog niet gevalideerd](#nog-niet-gevalideerd).

Gedeelde, herbruikbare infrastructuur om acceptatietests in tijdelijke QEMU/KVM-VM's te
draaien. Functionele issues voegen een scenario toe en gebruiken de testinterface; ze
bouwen geen eigen infrastructuur. De integrale acceptatiematrix en de releasevalidatie
blijven bij [#13](https://github.com/SpirosK13/Primous/issues/13).

### Onderdelen

| Pad | Inhoud |
| --- | --- |
| `tests/vm/run.sh` | Eén scenario in één tijdelijke VM; `--help` toont alle opties |
| `tests/vm/cleanup.sh` | Opruimen van een achtergebleven werkmap (`if: always()`-stap) |
| `tests/vm/kvm-probe.sh` | KVM-capaciteitsproef (fail closed) |
| `tests/vm/lib/vm.sh` | Testinterface (functies `vm_*`) |
| `tests/vm/lib/image.sh` | Cloudimage downloaden en verifiëren |
| `tests/vm/lib/support.py` | Leest `policy/ubuntu-support.json` (eigenaar #7) |
| `tests/vm/lib/redact.py` | Schoont artefacten vóór upload |
| `tests/vm/lib/vmctl.py` | Vrije poort, QMP, seriële console, KVM-controle, `result.json` |
| `tests/vm/lib/check_workflow.py` | Statische beveiligingscontrole van de workflow |
| `tests/vm/scenarios/*.sh` | Scenario's: `smoke`, `reboot` (skelet), `pro-usg-audit` |
| `tests/vm/mocks/` | Nep-`qemu`, `ssh`, `ssh-keygen`, `cloud-localds` en `curl` voor de unittests |
| `tests/vm_infra.bats` | Unittests zonder echte VM |
| `.github/workflows/vm-acceptance.yml` | Workflow *VM-acceptatie* |

### Verloop van één run

```sh
tests/vm/run.sh --ubuntu 24.04 --scenario smoke --artifacts ./vm-artifacts
```

1. **Versie** alleen uit `policy/ubuntu-support.json`: `supported` mag; een kandidaat
   (`candidates`) alleen met `--candidate` en telt nooit als acceptatie; `excluded` en
   onbekende versies geven exit 2. Ontbreekt het bestand, dan exit 2 met een verwijzing
   naar #7. Er is geen tweede versielijst; `lib/image.sh` kent alleen de codenaam van de
   downloadmap.
2. **Vereisten** van het scenario (`pro`, `luks`). Vereist het Ubuntu Pro en is er geen
   token: status `not_run` ("geen Pro-token"), exit 5, zonder VM; nooit geslaagd.
3. **KVM-proef**: zonder bruikbare `/dev/kvm` status `infra_unavailable`, exit 6. Er is
   geen terugval naar TCG.
4. **Werkmap** (modus 0700) met eenmalige SSH-sleutels (client en host), NoCloud-seed,
   overlay en geheimen; nooit een artefact.
5. **Te testen tree**: `git archive` van `--source-ref` (standaard `HEAD`; volgt
   `export-ignore`, dus zonder `tests/`) of `--dist-archive` met controle van het
   `.sha256`-bestand.
6. **Image**: `SHA256SUMS` en `SHA256SUMS.gpg` van `cloud-images.ubuntu.com`,
   handtekening met `gpgv` tegen `/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg` met
   een vastgepinde vingerafdruk (`D2EB 4462 6FDD C30B 513D 5BB7 1A5D 6C4C 7DB8 7C81`,
   "UEC Image Automatic Signing Key"); pas daarna de controlesom van het image. Een
   gecachet image wordt altijd opnieuw geverifieerd. Iedere afwijking: weigeren.
7. **VM**: QEMU met `accel=kvm`, 2 vCPU, 4 GB RAM, overlay van 20 GB (sparse),
   user-mode-netwerk met alleen SSH-doorsturing naar `127.0.0.1`, seriële console als
   UNIX-socket met log, QMP-socket. Het netwerk en de configuratie van de runner worden
   niet gewijzigd. SSH met `StrictHostKeyChecking=yes` tegen de per run gegenereerde
   hostsleutel; geen wachtwoorden (`ssh_pwauth: false`, `lock_passwd: true`).
8. **Scenario** uitvoeren (zie [Testinterface](#testinterface)), met een totale timeout
   (`--timeout`, standaard 120 minuten).
9. **Opruimen, altijd** (trap op `EXIT`, `INT`, `TERM` en `HUP`, ook na een timeout):
   artefacten verzamelen en schonen → Ubuntu Pro ontkoppelen → QEMU stoppen (QMP,
   daarna `TERM`/`KILL`) → werkmap wissen. In de workflow ruimt `tests/vm/cleanup.sh`
   daarnaast in een `if: always()`-stap op na een geannuleerde job.
10. **`result.json`** in de artefactmap: versie, scenario, kandidaat, bron (commit of
    archief-SHA-256), image-SHA-256, de status per controle, de Pro-ontkoppeling en
    `counts_as_acceptance` (alleen `true` bij `passed` op een ondersteunde versie).

| Status | Exit | Betekenis |
| --- | --- | --- |
| `passed` | 0 | Alle controles geslaagd |
| `failed` | 1 | Een controle of het scenario faalde, timeout, signaal, of opruimen/ontkoppelen mislukt; ook een scenario zonder controles |
| — | 2 | Ongeldig gebruik of niet toegestane versie (geen VM gestart) |
| `not_run` | 5 | Niet uitgevoerd, bijv. geen Pro-token; nooit geslaagd |
| `infra_unavailable` | 6 | Geen bruikbare KVM |
| `not_implemented` | 7 | Een controle wacht op integratie (bijv. de preflight van #7) |

### Testinterface

Een scenario is een bash-bestand `tests/vm/scenarios/<naam>.sh` met `SCENARIO_REQUIRES`
(`pro`, `luks` of leeg) en een functie `scenario_main`. `run.sh` sourcet het op de
runner in een subshell; de commando's draaien via de interface in de VM. Zo kan een
scenario de VM herstarten en daarna verder testen. Een onafgevangen fout breekt het
scenario af (`set -e`) en geeft `failed`.

| Functie | Doel |
| --- | --- |
| `vm_exec 'CMD'` / `vm_exec_root 'CMD'` | Commando in de VM (als testgebruiker / als root); stdin wordt doorgegeven |
| `vm_copy_to MAP VM_MAP` / `vm_copy_from VM_PAD MAP` | Bestanden kopiëren |
| `vm_check NAAM STATUS [TOELICHTING]` | Resultaat van één controle (`passed`, `failed`, `not_implemented`, `not_run`) |
| `vm_collect VM_PAD` | Pad (root-only in de VM) als geschoond artefact meenemen, ook bij fouten |
| `vm_reboot [SECONDEN]` | Herstarten; wacht op een nieuw boot-ID en `systemctl is-system-running`; timeout = hangende boot |
| `vm_boot_id`, `vm_wait_ssh` | Boot-ID lezen, op SSH wachten |
| `vm_luks_create NAAM` / `vm_luks_open NAAM` | LUKS2-testvolume als bestand in de VM (nooit op de host); passphrase per run, alleen via stdin |
| `vm_net_down` / `vm_net_up` | Virtuele netwerklink van de VM verbreken of herstellen (QMP) |
| `vm_console_wait REGEX SECONDEN` | Wachten op tekst op de seriële console (consolekanaal) |
| `vm_pro_attach [DIENST...]` / `vm_pro_detach` | Ubuntu Pro koppelen via een root-only attach-config in `/run` (via stdin), ontkoppelen |

Beschikbare variabelen: `VM_UBUNTU`, `VM_PRIMOUS_DIR` (tree in de VM),
`EXCLUDED_VERSION` (eerste uitgesloten versie uit het beleid) en `SOURCE_DESC`.

### Secrets en artefacten (B7)

- Het Pro-token komt alleen via `--pro-token-file` (gewoon bestand van de gebruiker,
  modus 0600 of 0400). Het gaat via stdin van SSH naar `/run/primous-test/attach.yaml`
  (root, 0600) en wordt direct na `pro attach --attach-config` verwijderd. Nooit in
  argumenten, de omgeving van subprocessen, de seed of een image.
- Ontkoppelen: na een (ook mislukte) koppelpoging altijd `pro detach --assume-yes` in de
  opruimfase. Mislukt dat, dan faalt de run met de herstelstap: de machine handmatig
  verwijderen in het [Ubuntu Pro-dashboard](https://ubuntu.com/pro/dashboard).
- LUKS-testpassphrases worden per run gegenereerd, zijn alleen voor tests en gaan alleen
  via stdin naar `cryptsetup`.
- Artefacten: `lib/redact.py` kopieert alleen gewone bestanden, vervangt iedere
  geregistreerde geheime waarde door `[GEREDIGEERD]`, laat bestanden met LUKS-headerdata
  of een privésleutel weg en controleert het resultaat opnieuw (`redactie.json` vermeldt
  wat er is gebeurd). In de Pro-job controleert de workflow de artefacten vóór upload
  nogmaals op het token; bij een treffer wordt niets geüpload. Bewaartermijn: 7 dagen.

### Workflow *VM-acceptatie*

[`vm-acceptance.yml`](../.github/workflows/vm-acceptance.yml): rechten
`contents: read`, actions vastgepind op een volledige SHA, `persist-credentials: false`.

| Trigger | Jobs |
| --- | --- |
| `pull_request` (alleen bij wijzigingen in `tests/vm/`, de workflow of het versiebeleid) | `kvm-probe`; `secrets-afwezig` (negatief scenario: faalt als het Pro-token beschikbaar is). Geen VM's met PR-code, geen secrets, geen environment |
| `push` naar `main` | `matrix` → `vm (<versie>)` met `smoke` per ondersteunde versie → `vm-acceptance` |
| `workflow_dispatch` | Gekozen scenario; optioneel `vm-kandidaat (<versie>)` (`continue-on-error`, telt nooit); Pro-scenario's als `vm-pro (<versie>)` alleen op `main` via de environment `ubuntu-pro`, anders zichtbaar geweigerd (`pro-weigering`) |

- **Matrix**: uitsluitend uit `policy/ubuntu-support.json`; ontbreekt het bestand, dan
  faalt `matrix`.
- **Status per commit**: de job `vm-acceptance` slaagt alleen als alle VM-jobs voor die
  commit slaagden (`skipped` telt niet). De releasegate van #4 kan deze check opnemen
  (`{"name": "vm-acceptance", "workflow": ".github/workflows/vm-acceptance.yml",
  "events": ["push"]}`); welke scenario's verplicht zijn, bepaalt #13. Deze voorbereiding
  wijzigt `.github/release-gate.json` niet.
- **Licentiecapaciteit**: `vm-pro` draait met `max-parallel: 1` in de concurrency-groep
  `ubuntu-pro-license`: maximaal één Pro-gekoppelde VM tegelijk, over alle runs heen.
  GitHub houdt per groep maar één wachtende job aan; een derde gelijktijdige run
  annuleert de wachtende. De bestaande workflow *Integratie CIS (Ubuntu Pro)* gebruikt
  nog een eigen groep (samen hooguit twee machines tegelijk, binnen de 5 van Personal).
- `tests/vm/lib/check_workflow.py` (in `tests/vm_infra.bats`) controleert deze regels
  statisch, met negatieve varianten.

### KVM en fallback

GitHub ondersteunt geneste virtualisatie op hosted runners niet officieel ("not
officially supported", GitHub Docs, peildatum 2026-12-08). Iedere VM-job begint daarom
met `tests/vm/kvm-probe.sh`: zonder bruikbare `/dev/kvm` faalt de job met
"Infrastructuur niet beschikbaar" (fail closed). De proef wijzigt niets aan de runner;
ook de bij Android-emulatoren gebruikelijke udev-regel voor `/dev/kvm` wordt **niet**
toegepast, omdat dat de runnerconfiguratie wijzigt.

**(M) Fallbackopties** — geen ervan is geïmplementeerd; iedere optie vereist een besluit
van de maintainer:

| Optie | Gevolg |
| --- | --- |
| udev-regel voor `/dev/kvm` op de standaardrunner | Gratis; wijzigt de (wegwerp-)runnerconfiguratie, in strijd met de letter van #25 |
| Larger runner met KVM | Betaald, ook in publieke repositories |
| Self-hosted runner | Eigen beheer en beveiliging; nooit voor PR-code van forks |
| TCG-emulatie zonder KVM | Gratis maar naar verwachting vele malen trager (mogelijk boven 6 uur per job) en lagere dekking |

### Resources, duur en kosten per matrixcel

Schattingen (**aanname**, nog niet gemeten) voor een standaardrunner (4 vCPU, 16 GB RAM,
14 GB SSD) met een VM van 2 vCPU en 4 GB:

| Stap | Duur |
| --- | --- |
| Runnerpakketten installeren | 1–2 min |
| Image (± 600 MB) downloaden en verifiëren | 1–2 min |
| VM opstarten en cloud-init | 1–3 min |
| `smoke` | 1–2 min |
| `reboot` (incl. LUKS-testvolume) | 2–5 min |
| `pro-usg-audit` (koppelen, USG installeren, audit, ontkoppelen) | 10–20 min |

- Per push naar `main` (`smoke`, twee versies): twee jobs van elk ± 5–10 minuten.
- Schijf: basisimage ± 0,6 GB plus een overlay van enkele GB per job.
- **Kosten**: de repository is publiek; standaardrunners zijn daar gratis en zonder
  minutenlimiet (maximaal 6 uur per job, 20 gelijktijdige jobs op het Free-plan).
  Larger runners worden ook in publieke repositories gefactureerd en worden niet
  gebruikt. Ubuntu Pro Personal is gratis voor maximaal 5 machines; een machine telt tot
  24 uur na de laatste koppeling mee.

### GitHub-instellingen

Er zijn geen nieuwe instellingen nodig en deze voorbereiding wijzigt niets in GitHub.
De bestaande environment `ubuntu-pro` (alleen `main`, secret `PRO_TOKEN`; zie
[CONTRIBUTING.md](../CONTRIBUTING.md#environment-ubuntu-pro-ubuntu-pro-token)) is de
beveiligingsgrens. De workflow kan pas met secrets draaien nadat hij op `main` staat.

### Handmatig herstel

- **Mislukte Pro-ontkoppeling**: de machine verwijderen in het Ubuntu Pro-dashboard en
  het aantal actieve machines controleren (telt 24 uur mee).
- **Achtergebleven werkmap** (lokaal): `tests/vm/cleanup.sh WERKMAP`; die wist alleen een
  map met de eigen markering van `run.sh`.
- **Artefact met vertrouwelijke gegevens**: het artifact verwijderen (Actions → run →
  Artifacts), het token intrekken en een nieuw token in de environment zetten.

### Open beslispunten

- **(M)** Valt CI-gebruik van een gratis Personal-token voor dit publieke project binnen
  de voorwaarden van Ubuntu Pro? Na te vragen bij Canonical. Tot dan geen structurele
  Pro-runs (alleen handmatig, `pro-usg-audit`).
- **(M)** KVM-fallback (zie hierboven) als de proef op standaardrunners faalt.
- **(M)** Maximaal aantal Pro-runs per 24 uur (5 actieve machines) en of
  *Integratie CIS (Ubuntu Pro)* dezelfde concurrency-groep krijgt.
- **(M)** Kandidaat 26.04: alleen OS- en netwerkscenario's zolang USG er niet voor bestaat.

### Nog niet gevalideerd

Het onderstaande is alleen met nep-commando's getest (`tests/vm_infra.bats`); een echte
VM-run was in de ontwikkelomgeving niet mogelijk (geen `/dev/kvm`):

- KVM-beschikbaarheid op `ubuntu-24.04`-runners (eerste PR-run van `kvm-probe`);
- QEMU-start, cloud-init-seed, SSH met vastgepinde hostsleutel, herstart en het
  seriële-consolelog;
- het LUKS-testvolume na een herstart; een LUKS-versleuteld **systeemvolume** met
  ontgrendeling via de seriële console is nog niet geïmplementeerd (`not_implemented`);
- `vm_net_down`/`vm_net_up` en netwerkfoutinjectie (IPv4/IPv6);
- Ubuntu Pro koppelen, USG-audit en ontkoppelen in een VM.

De handtekening- en controlesomverificatie is op 2026-12-08 wel uitgevoerd tegen de
echte `SHA256SUMS(.gpg)` van 22.04, 24.04 en 26.04 met de Ubuntu-keyring.
