# Interfacecontracten (voorlopig)

> **Status: voorlopig.** Dit document legt de gedeelde interfaces vast tussen de modules
> van Epic [#6](https://github.com/SpirosK13/Primous/issues/6), zodat parallel
> voorbereide issues geen tegenstrijdige implementaties maken. Het is **geen nieuw
> architectuurbesluit**: het werkt de goedgekeurde besluiten B1–B10 en de
> eigenaarschapsmatrix (B4) uit tot technische contracten. Ieder contract heeft een
> eigenaar-issue; die eigenaar mag het contract in zijn eigen PR verfijnen en werkt dit
> document dan bij. Zolang de eigenaar-PR niet op `main` staat, is het contract niet
> beschikbaar op `main`.
>
> Aannames zijn gemarkeerd met **(A)**. Punten waarover de maintainer moet beslissen zijn
> gemarkeerd met **(M)** en verzameld in [Beslispunten](#beslispunten).

## Uitgangspunten

- Eén eigenaar per verantwoordelijkheid (B4); andere modules gebruiken het contract en
  dupliceren de logica niet.
- Configuratie en beleid zijn data, nooit shellcode (B9): geen `eval`, `source` of
  ongecontroleerde interpolatie van configuratiewaarden.
- Python-hulpprogramma's draaien altijd met `python3 -I` en gebruiken alleen de
  standaardbibliotheek.
- Fail closed: een ontbrekende of onvolledige afhankelijkheid geeft een fout, nooit
  stilzwijgend succes. Een module die nog niet is geïntegreerd, meldt dat expliciet
  (status `not_implemented`, kritiek) in plaats van succes te rapporteren.
- Alle technische tijdstempels zijn UTC ISO 8601 (`2026-12-08T07:59:27Z`).

## Mappenstructuur (A)

| Pad | Inhoud | Eigenaar |
| --- | --- | --- |
| `bootstrap.sh` | Entrypoint en orchestrator; alleen volgorde, lifecycle en status | #7 |
| `lib/*.sh` | Gedeelde bash-bibliotheken; bij `source` geen bijwerkingen | per bibliotheek, zie hieronder |
| `lib/py/*.py` | Gedeelde Python-hulpprogramma's (`python3 -I`) | per programma |
| `modules/<id>.sh` | Eén module per verantwoordelijkheid | het issue van de module |
| `policy/` | Centraal beleid, schema's en standaardwaarden in Git | per bestand |
| `files/` | Statische configuratiesjablonen | het issue van de module |
| `tests/` | bats-tests, mocks en fixtures; testdoubles nooit buiten `tests/` | per onderdeel |
| `tests/vm/` | Gedeelde VM-acceptatie-infrastructuur | #25 |

## Runtimecontext (eigenaar #7)

De orchestrator zet vóór de eerste module de volgende variabelen (`readonly`, geëxporteerd):

| Variabele | Betekenis |
| --- | --- |
| `PRIMOUS_RUN_ID` | Uniek uitvoerings-ID: `YYYYMMDDTHHMMSSZ-<8 hex>` (UTC) |
| `PRIMOUS_ROOT` | Map van de Primous-installatie (repository of uitgepakt archief) |
| `PRIMOUS_MODE` | `full`, `module` (één module, `--module ID`) of `audit-only` |
| `PRIMOUS_ASSUME_YES` | `1` bij `--yes`, anders `0` |
| `PRIMOUS_INTERACTIVE` | `1` als er een terminal is, anders `0` |
| `PRIMOUS_ORIG_USER`, `PRIMOUS_ORIG_UID` | Oorspronkelijke gebruiker, vastgelegd vóór rechtenverhoging |
| `PRIMOUS_CONF_DIR` | `/etc/primous` (B9) |
| `PRIMOUS_STATE_DIR` | `/var/lib/primous` (back-ups, rapporten, status) |
| `PRIMOUS_LOG_DIR` | `/var/log/primous` (#11) |
| `PRIMOUS_RUN_DIR` | `/run/primous` (locks) |

Testhaken: paden worden alleen omgeleid als `PRIMOUS_TEST_ROOT` naar een testmap wijst.
De orchestrator weigert testhaken bij een echte rootuitvoering (EUID 0) zonder expliciete
testcontext; de exacte afscherming is eigendom van #7.

## Exitcodes (eigenaar #7)

| Code | Betekenis | Systeemwijzigingen? |
| --- | --- | --- |
| 0 | Uitgevoerd; eindstatus staat in het rapport (`validated` of `reboot_required`, of een geslaagde enkele module) | ja |
| 1 | Kritieke fout tijdens uitvoering (status `failed`) | mogelijk, hersteld waar #10 dat kan |
| 2 | Ongeldig gebruik of ongeldige configuratie | nee |
| 3 | Geweigerd in preflight (bijv. niet-ondersteunde Ubuntu-versie) | nee |
| 4 | Andere Primous-uitvoering actief (lock bezet) | nee |

Een afgewezen bevestiging stopt zonder wijzigingen; de exitcode daarvan blijft voorlopig 0,
zoals nu **(M1)**. Een geldige CIS-audit met afwijkingen blijft een waarschuwing, geen fout.

## Modulecontract (eigenaar #7)

Een module is `modules/<id>.sh` en definieert uitsluitend functies; `source` heeft geen
bijwerkingen. `<id>` bestaat uit kleine letters, cijfers en `_`.

| Functie | Verplicht | Contract |
| --- | --- | --- |
| `mod_<id>_describe` | ja | Eén regel beschrijving op stdout |
| `mod_<id>_requires` | ja | Module-ID's die eerder in de keten geslaagd moeten zijn (één per regel) |
| `mod_<id>_preflight` | ja | Alleen lezen. Niet-nul: run stopt vóór wijzigingen (exitcode 3) |
| `mod_<id>_plan` | ja | Alleen lezen. Regels voor het bevestigingsoverzicht; nooit secrets |
| `mod_<id>_apply` | ja | Voert wijzigingen uit. Registreert vóór iedere wijziging back-ups (#10). Niet-nul is kritiek |
| `mod_<id>_validate` | ja | Alleen lezen. Registreert controles via het rapport (#11); niet-nul bij een kritieke afwijking |

- De orchestrator bepaalt de volgorde in één lijst in `bootstrap.sh` (runtimevolgorde van
  Epic #6); modules roepen elkaar niet rechtstreeks aan.
- `--module ID` voert precies één module uit: eerst `preflight` van die module en
  `validate` van alle modules uit `requires`. Faalt er één, dan stopt de run zonder
  wijzigingen. Een enkele module geeft nooit de status `validated`.
- Een nog niet geïntegreerde module mag in de keten staan met een `apply` en `validate`
  die `not_implemented` registreren en niet-nul teruggeven; de volledige run faalt dan.

## Locking en coördinatie (eigenaar #7)

- `lib/lock.sh`: `lock_acquire NAAM [WACHTSECONDEN]` en `lock_release NAAM`, op basis van
  `flock` op `/run/primous/<naam>.lock` (tmpfs; een lock verdwijnt met het proces, dus geen
  verouderde locks na een crash of herstart). Het lockbestand bevat PID en run-ID ter
  diagnose.
- Lock `primous`: exclusief tijdens een volledige run, een enkele module en de hervalidatie
  (#24). Een tweede uitvoering stopt direct met exitcode 4.
- Achtergrondtaken (DNS-health-timer #17, unattended-upgrades-hook #22, driftcorrectie #12)
  proberen `primous` niet-blokkerend en slaan hun ronde over als die bezet is; zij wachten
  nooit op elkaar (geen deadlock).
- APT zelf wordt gecoördineerd via de dpkg-lock van Ubuntu; Primous voegt daar niets aan toe.

## Logging (eigenaar #11)

- `lib/log.sh`: `log_init`, `log_info`, `log_warn`, `log_error`, `log_step_start ID`,
  `log_step_end ID STATUS [DETAIL]`, `log_run CMD...` (voert een commando uit en logt
  stdout/stderr via de redactie), `log_secret_register` (leest een te maskeren waarde van
  stdin, alleen in het geheugen).
- Regelformaat: `<UTC ISO 8601> <INFO|WARN|ERROR> [<module>] <bericht>`.
- Bestand: `/var/log/primous/<run-id>.log`, map `0700 root:root`, bestand `0600`. De
  terminaluitvoer blijft begrijpelijk en behoudt kleuren alleen op een terminal.
- Nooit loggen: wachtwoorden, passphrases, Pro-tokens, inhoud van secretbestanden,
  LUKS-headerdata en DNS-queries.

## JSON-rapport (eigenaar schema: #11; statusbepaling: #23, #24)

- Hulpprogramma `lib/py/report.py` (subcommando's `init`, `step`, `check`, `section`,
  `status`, `finalize`, `validate`). Modules schrijven nooit rechtstreeks in het rapport.
- Werkbestand `/var/lib/primous/runs/<run-id>/report.json`; het eindrapport komt naast het
  logbestand als `/var/log/primous/<run-id>.json`. Alles root-only.
- Schema `policy/report.schema.json`, met `schema_version` (geheel getal, start bij 1).
- Velden op het hoogste niveau: `schema_version`, `run_id`, `primous_version`, `mode`,
  `os` (`id`, `version_id`), `started_at`, `finished_at`, `duration_seconds`, `clock`
  (`trust`: `unconfirmed`, `manual` of `nts`; eigenaar bepaling #18), `status`, `steps[]`
  (`id`, `status`, `started_at`, `finished_at`, `message`), `checks[]` (`module`, `id`,
  `severity` `critical`/`warning`, `ok`, `detail`), `recovery[]`, `reboot`
  (`required`, `reasons[]`) en `sections` (`<module-id>`: inhoud bepaald door de module).
- `status`: `validated`, `reboot_required` of `failed`; `running` en `completed` alleen
  intern. Alleen #23 (`validated`/`failed`) en #24 (`reboot_required`) zetten de status.
- Stapstatussen: `ok`, `warning`, `failed`, `skipped`, `not_run`, `not_implemented`.

## Back-up, atomair schrijven en herstel (eigenaar #10)

> Verfijnd door #10 (branch `feat/issue-10-backup`, nog niet op `main`).

- `lib/backup.sh` (dunne bash-laag) en `lib/py/backup.py` (`python3 -I`; motor én
  offline herstel-CLI). Vereist `PRIMOUS_RUN_ID`. Meldingen gaan via `log_info`,
  `log_warn` en `log_error` van #11; tot de integratie met #11 is er alleen een
  gemarkeerde terugval naar stderr (geen eigen logbestand).
  - `backup_register MODULE PAD...`: vóór een wijziging. Bewaart inhoud, modus,
    eigenaar, groep, atime/mtime en SHA-256 van een gewoon bestand, het doel van een
    symlink, of de oorspronkelijke afwezigheid (inclusief ontbrekende bovenliggende
    mappen). Mappen, apparaten, ACL's en xattrs worden niet bewaard (xattrs geven een
    waarschuwing). Herhaalde aanroep voor dezelfde module en hetzelfde pad is
    idempotent: de eerste toestand blijft bewaard. De eerste registratie van een pad in
    een uitvoering is het herstelpunt `original`; een latere registratie door een andere
    module (bijv. na USG) is een tussentijds herstelpunt `intermediate`.
  - `backup_register_nft MODULE`: bewaart `nft list ruleset`. Niet-nul als de ruleset
    niet leesbaar is; de module mag dan niets wijzigen.
  - `atomic_write PAD MODUS EIGENAAR [VALIDATIECOMMANDO...]`: leest de inhoud van
    stdin, schrijft naar `.<naam>.primous-tmp-<hex>` in dezelfde map met de definitieve
    modus (maximaal `0777`) en eigenaar (`GEBRUIKER:GROEP`, namen of getallen), roept
    `VALIDATIECOMMANDO... <tijdelijk bestand>` aan (pad als laatste argument), en doet
    alleen bij exitcode 0 `fsync`, `rename` en `fsync` van de map. Weigert: een pad
    zonder `backup_register` in deze uitvoering, een doel dat een symlink of geen gewoon
    bestand is (ook als dat tijdens de validatie verandert), een bovenliggende map die
    schrijfbaar is voor groep of anderen of niet van root/de uitvoerder is, en ontbrekende
    mappen (de module maakt die zelf, ná de registratie).
  - `backup_restore MODULE` en `backup_restore_all`: herstellen de registraties in
    omgekeerde volgorde (netto: de toestand van vóór de eerste wijziging van de module,
    respectievelijk de oorspronkelijke toestand). Oorspronkelijk afwezige bestanden en
    door de uitvoering aangemaakte lege mappen worden verwijderd; de ruleset wordt met
    `flush ruleset` + bewaarde regels als één transactie geladen (`nft -c -f`, `nft -f`)
    en daarna vergeleken. Iedere stap wordt geverifieerd. Achtergebleven tijdelijke
    bestanden van een onderbroken `atomic_write` worden opgeruimd. Niet-nul met een
    `ERROR`-melding per onderdeel dat handmatig herstel vereist; de overige onderdelen
    worden wel hersteld. Na een timerherstel weigeren `backup_register` en
    `atomic_write` verdere wijzigingen in die uitvoering.
  - `rollback_arm SECONDEN MODULE` (30–86400) en `rollback_disarm`: plant met
    `systemd-run --on-active` een transient systemd-timer `primous-rollback-<run-id>`
    die zonder netwerk en los van de uitvoerende sessie (SSH, terminal, het
    Primous-proces zelf) `backup_restore MODULE` uitvoert. De timer voert een kopie
    van `backup.py` uit de root-only back-upmap uit, niet de checkout. `rollback_disarm`
    stopt de timer en markeert het herstel als uitgeschakeld (ook een timer die toch nog
    start, doet dan niets); exitcode 3 als het herstel al is uitgevoerd. Niet-nul bij
    `rollback_arm` betekent: de risicovolle wijziging niet uitvoeren. Testabstractie: de
    nep-commando's `tests/mocks/systemd-run` en `tests/mocks/systemctl`.
  - `backup_recovery_status`: drukt `none`, `restored` of `restore_failed` af; exitcode
    0 alleen bij `none`. Iedere uitgevoerde rollback betekent dat de doeltoestand niet
    is bereikt en mogelijk een minder strikte toestand is teruggezet: #23 zet dan
    `failed` (geen deploymentgereedheid). `restored` is nooit een geslaagde eindstatus.
  - `backup_recovery_json`: herstelresultaten als JSON-array (`module`, `target`,
    `point`, `action` `restored`/`removed`/`unchanged`/`failed`, `detail`, `at`,
    `reason`, `scope`) voor `recovery[]` in het rapport. **Integratie met
    `report.py` (#11) volgt bij de rebase op #11.**
  - `backup_prune [AANTAL]`: bewaarbeleid, zie hieronder. De orchestrator (#7) roept dit
    aan het einde van een uitvoering aan.
- Herstel-CLI (offline, zonder bash-bibliotheken of netwerk): `python3 -I
  lib/py/backup.py list | show RUN-ID | restore --run-id RUN-ID (--module ID | --all) |
  status --run-id RUN-ID | prune [--keep N]`.
- Opslag: `/var/lib/primous/backups/<run-id>/` met `manifest.json`, `blobs/`,
  `recovery.json`, `rollback.json` en `restore.py`; mappen `0700`, bestanden `0600`,
  eigenaar de uitvoerder (root). Mappen met andere eigenaar, ruimere rechten of een
  symlink worden geweigerd. Een globale `flock` (`backups/.lock`) ordent registratie,
  herstel en timer. Alleen `PRIMOUS_TEST_ROOT` verplaatst de opslag (tests); de
  afscherming van testhaken bij echte rootuitvoering is van #7.
- Bewaarbeleid (voorlopig, **(M4)**): de back-ups van de laatste 10 uitvoeringen,
  geordend op een eigen volgnummer (niet op de klok, die vóór NTS (#18) onbetrouwbaar
  kan zijn). Nooit verwijderd: de huidige uitvoering, uitvoeringen met onvolledig
  herstel en uitvoeringen met een actief tijdgestuurd herstel.
- Geen automatische terugdraaiing van gebruikerswachtwoorden (#19) of LUKS-sleutels; een
  mislukte verificatie verwijdert nooit werkende toegang. LUKS-headerback-ups vallen
  buiten deze opslag (eigenaar #20). APT-updates en USG worden niet teruggedraaid.
- Iedere module registreert haar eigen beheerde configuraties en levert de hersteltests
  daarvan (T19); integrale foutinjectie is van #13.

## Configuratie (eigenaar #14)

- Centraal in Git: `policy/bootstrap.schema.json` (schema) en `policy/defaults.json`
  (standaardwaarden en vergrendelde beveiligingseisen). Lokaal: `/etc/primous/bootstrap.json`
  (B9).
- `lib/py/config.py`:
  - `validate BESTAND`: strikt; weigert onbekende en dubbele sleutels, `NaN`/`Infinity`,
    te grote of te diep geneste invoer, verkeerde eigenaar/rechten en symlinks.
  - `effective`: centrale standaarden + geldige lokale overrides, als genormaliseerde JSON.
  - `get SLEUTEL`: één waarde, NUL-afgesloten, voor veilig inlezen in bash
    (`IFS= read -r -d ''`).
- `lib/config.sh`: `config_get SLEUTEL` (dunne wrapper; nooit `eval`).
- Moduleconfiguratie staat onder een eigen sleutel (`locale`, `fqdn`, `dns`, `nts`, `apt`,
  `updates`, `firewall`, `limits`). De eigenaar-module bepaalt velden en waarden; #14 het
  schemamechanisme en de validatie.
- Grenswaarden en timeouts staan onder `limits` en `timeouts`; de waarden komen van de
  eigenaar-issues (#7, #17, #18, #23).

## Netwerkbestemmingen en firewall-allowlist (eigenaar allowlist: #9)

- Iedere module die uitgaand verkeer nodig heeft, levert `policy/network/<module>.json`:

  ```json
  {
    "schema_version": 1,
    "module": "dns",
    "destinations": [
      { "purpose": "DoT Quad9", "protocol": "tcp", "port": 853,
        "addresses": ["9.9.9.9", "2620:fe::fe"], "dynamic": false }
    ]
  }
  ```

- `addresses` bevat vaste IPv4/IPv6-adressen; `hosts` (met `"dynamic": true`) bevat namen
  waarvan de adressen pas tijdens de uitvoering bekend zijn (CDN). Hoe dynamische
  bestemmingen veilig worden toegestaan, onderzoekt #9 **(M2)**.
- #9 compileert de allowlist uit alle aanwezige bestanden; een module zonder bestand krijgt
  geen uitgaand verkeer. Deploymentuitbreidingen volgen een eigen, gecontroleerd pad (#9).

## Validatie en eindstatus (eigenaar #23; herstart #24)

- Iedere module registreert in `mod_<id>_validate` controles met
  `report.py check --module ID --id CONTROLE --severity critical|warning --ok|--fail DETAIL`.
- #23 bepaalt de eindstatus: `failed` bij één mislukte kritieke controle of een kritieke
  stap, anders `validated` (tenzij #24 `reboot_required` zet).
- #24 registreert een eenmalige hervalidatie na herstart in
  `/var/lib/primous/pending-revalidation` en voert die uit via een systemd-oneshot-dienst;
  die gebruikt dezelfde `validate`-functies en de lock `primous`.

## Secrets (eigenaar per secret: #7 Pro-token, #19 wachtwoord, #20 LUKS)

- Secrets nooit in argumenten, omgevingsvariabelen van subprocessen, configuratie, logs of
  rapporten. Doorgeven via stdin of een bestandsdescriptor.
- Secretbestanden: eigenaar root, modus `0600` of `0400`, geen symlink, geen map; anders
  weigeren. Na gebruik variabelen wissen (`unset`).
- Iedere ingelezen secret wordt geregistreerd bij de logredactie (`log_secret_register`).

## Ondersteunde Ubuntu-versies (eigenaar #7, B1)

- Eén bestand `policy/ubuntu-support.json`:

  ```json
  { "schema_version": 1,
    "supported": ["22.04", "24.04"],
    "candidates": ["26.04"],
    "excluded": { "20.04": "technische beperkingen (B1)" } }
  ```

- `bootstrap.sh` (preflight), #25 en #13 lezen alleen dit bestand. `candidates` gelden
  nooit als ondersteund.

## VM-testinterface (eigenaar #25)

- `tests/vm/run.sh --ubuntu VERSIE --scenario NAAM`: start een tijdelijke VM, voert het
  scenario uit, verzamelt geschoonde artefacten en ruimt altijd op.
- Scenario's staan in `tests/vm/scenarios/<naam>.sh`; #13 levert de integrale scenario's.
- Ubuntu Pro-tokens alleen via de beschermde environment op `main` (B7); nooit in
  PR-uitvoeringen.

## Release- en acceptatiestatus (eigenaar mechanisme #4; acceptatie #13)

- De releasegate (`.github/release-gate.json`, PR #29) krijgt per ondersteunde versie een
  vereiste check van #13, bijvoorbeeld `acceptance (24.04)` uit
  `.github/workflows/acceptance.yml`, zodra #13 die levert.

## Beslispunten

- **(M1)** Exitcode bij een afgewezen bevestiging: 0 behouden of een eigen code invoeren.
- **(M2)** Veilige behandeling van dynamische (CDN-)bestemmingen in een default-deny-firewall.
- **(M3)** Mappenstructuur `lib/`, `modules/` en `policy/` zoals hierboven.
- **(M4)** Bewaarbeleid van configuratieback-ups: voorlopig de laatste 10 uitvoeringen
  (#10).
- **(M5)** Tijdgestuurd herstel na een herstart: de transient timer van `rollback_arm`
  overleeft geen herstart. Bestanden staan dan al in de nieuwe toestand; herstel gaat via
  de herstel-CLI. Een persistente variant (unit in `/etc/systemd/system`) is mogelijk
  maar niet besloten (#10, #9).
