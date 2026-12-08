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

> **Status:** geïmplementeerd als bibliotheek op de voorbereidende branch van
> [#11](https://github.com/SpirosK13/Primous/issues/11) (`lib/log.sh`); nog niet aangeroepen
> door `bootstrap.sh` (integratie: #7) en niet beschikbaar op `main`.

- `lib/log.sh` (laden met `source`, zonder bijwerkingen):

  | Functie | Contract |
  | --- | --- |
  | `log_new_run_id` | Nieuw uitvoerings-ID op stdout: `YYYYMMDDTHHMMSSZ-<8 hex>` (UTC plus 32 willekeurige bits). Voor de orchestrator (#7) en toekomstige deployscripts |
  | `log_init` | Opent `/var/log/primous/<PRIMOUS_RUN_ID>.log`. Maakt de map `0700` (eigenaar en groep root) en het bestand `0600`; te ruime maprechten worden hersteld, een symlink of een map van een andere eigenaar wordt geweigerd. Een bestaand logbestand voor hetzelfde run-ID geeft een fout (nooit overschrijven). Vereist root, behalve met `PRIMOUS_TEST_ROOT`. Exitcodes: 0, 1 (onveilig of niet aan te maken), 2 (ongeldig run-ID of afwijkende `PRIMOUS_LOG_DIR`) |
  | `log_info`, `log_warn`, `log_error` | Bericht naar terminal en bestand. Een meerregelig bericht wordt per regel gelogd, elk met tijdstempel, niveau en module |
  | `log_step_start ID [OMSCHRIJVING]` | Start een stap; `ID` wordt de modulecontext van de volgende regels |
  | `log_step_end ID STATUS [DETAIL]` | `STATUS` is een stapstatus van het JSON-rapport; niveau INFO (`ok`, `skipped`), WARN (`warning`, `not_run`) of ERROR (`failed`, `not_implemented`). Registreert niets in het rapport; dat doet de aanroeper met `report.py step` |
  | `log_run CMD [ARG...]` | Voert `CMD` uit; stdout en stderr (samengevoegd, volgorde behouden) gaan gemaskeerd naar terminal en bestand (in het bestand met voorvoegsel `\|` en een spatie). De exitcode van `CMD` blijft behouden; faalt alleen het loggen, dan 1. Stdin blijft die van de aanroeper |
  | `log_secret_register` | Leest een te maskeren waarde van stdin via een omleiding (`<bestand` of `< <(printf '%s' "$waarde")`). In een pijplijn of subshell geweigerd (exitcode 2), omdat de registratie daar verloren zou gaan. Alleen in het geheugen, nooit geëxporteerd |
  | `log_path` | Pad van het logbestand op stdout |

- Regelformaat: `<UTC ISO 8601> <INFO|WARN|ERROR> [<module>] <bericht>`, bijvoorbeeld
  `2026-12-08T07:59:27Z WARN [dns] Stap dns: warning (3 s) — fallback actief`. Tijdstempels
  zijn altijd UTC in hele seconden, onafhankelijk van `TZ` en locale.
- Terminal: INFO op stdout, WARN (voorvoegsel `Waarschuwing:`) en ERROR (`Fout:`) op stderr, de start
  van een stap met `==>`; kleur alleen op een terminal en niet bij `NO_COLOR`.
- Redactie in bestand én terminal, ook van subprocess-uitvoer: iedere geregistreerde
  waarde wordt `[VERBORGEN]`, langste waarde eerst. Ook gemaskeerd worden begin- en
  eindfragmenten van een secret vanaf 8 tekens (een secret die over twee uitvoerregels is
  afgebroken of is ingekort) en de afzonderlijke regels vanaf 8 tekens van een
  meerregelige secret. Beperking: een fragment korter dan 8 tekens of een stuk uit het
  midden van een secret wordt niet herkend; een secret korter dan 8 tekens wordt alleen
  als geheel gemaskeerd.
- Stuurtekens (behalve tab) uit berichten en subprocessen worden `?`; CR wordt verwijderd.
  Zo kan uitvoer geen nepregels of terminalescapes in het log zetten.
- Xtrace (`set -x`) is binnen de bibliotheek uitgeschakeld; de aanroeper gebruikt geen
  xtrace in code die secrets verwerkt.
- Mislukt het schrijven naar het logbestand, dan meldt de bibliotheek dat eenmalig op de
  terminal en geeft de logfunctie 1 terug (fail closed voor aanroepers met `set -e`).
- Bestand: `/var/log/primous/<run-id>.log`. Paden worden alleen voor tests omgeleid,
  uitsluitend via `PRIMOUS_TEST_ROOT`; een gezette `PRIMOUS_LOG_DIR` moet daarmee
  overeenkomen.
- Nooit loggen: wachtwoorden, passphrases, Pro-tokens, inhoud van secretbestanden,
  LUKS-headerdata en DNS-queries. Wachtwoord- en LUKS-wijzigingen alleen als resultaat.

### Bewaarbeleid (eigenaar #11)

- Voorlopige standaard: 90 dagen (Epic #6). `files/retention/primous-log-retention.py`
  verwijdert per uitvoering `<run-id>.log`, `<run-id>.json` en de werkmap
  `/var/lib/primous/runs/<run-id>/` als de wijzigingstijd ouder is dan de termijn.
- Fail closed: alleen namen met het patroon van een uitvoerings-ID; geen symlinks; alleen
  gewone bestanden van de uitvoerende gebruiker; mappen met groeps- of andere rechten
  worden geweigerd zonder iets te verwijderen; een wijzigingstijd in de toekomst wordt
  overgeslagen; de lopende uitvoering (`--keep` of `PRIMOUS_RUN_ID`) blijft staan; een
  werkmap met onbekende inhoud blijft staan. Opties: `--days N` (1–3650), `--dry-run`.
- Dagelijkse uitvoering via `files/systemd/primous-log-retention.timer` en
  `primous-log-retention.service` (afgeschermd: geen netwerk, alleen schrijfrechten op de
  twee mappen). De orchestrator installeert het script als
  `/usr/local/sbin/primous-log-retention` en activeert de timer (**integratie pending**,
  #7; installatiepad **(M4)**).
- Validatie en afwijkingen: zie [ARCHITECTURE.md](ARCHITECTURE.md#logging-en-rapportage-11).

### Herbruikbare interface voor deployscripts (gepland)

> **Gepland.** Er bestaan nog geen deployscripts; zie Epic #6.

Toekomstige deployscripts gebruiken dezelfde bibliotheken: `PRIMOUS_RUN_ID` uit
`log_new_run_id`, daarna `log_init`, `log_secret_register` voor iedere secret, `log_run` voor
externe commando's en `report.py` voor stappen, controles en het eindrapport. Een eigen
`mode`-waarde voor deployscripts komt er pas (schemawijziging) wanneer het eerste
deployscript ontstaat **(M5)**. Een deployscript controleert vóór het begin dat het meest
recente bootstraprapport de status `validated` heeft en herhaalt de kritieke controles
(Epic #6).

## JSON-rapport (eigenaar schema: #11; statusbepaling: #23, #24)

> **Status:** geïmplementeerd op de voorbereidende branch van #11 (`lib/py/report.py`,
> `policy/report.schema.json`); nog niet aangeroepen door `bootstrap.sh` (integratie: #7)
> en niet beschikbaar op `main`.

- Hulpprogramma `lib/py/report.py` (`python3 -I`, alleen standaardbibliotheek). Modules
  schrijven nooit rechtstreeks in het rapport. Het run-ID komt uit `PRIMOUS_RUN_ID`.

  | Subcommando | Contract |
  | --- | --- |
  | `init --version V --mode full\|module\|audit-only [--module ID]` | Maakt het werkbestand (status `running`, klokvertrouwen `unconfirmed`, OS uit `/etc/os-release`); bestaat het al, dan een fout |
  | `step --id ID (--start \| --status STATUS) [--message TEKST]` | Start of beëindigt een stap |
  | `check --module M --id ID --severity critical\|warning (--ok \| --fail) [DETAIL]` | Registreert of vervangt een controle (uniek per module en ID) |
  | `section --module ID` | Vervangt `sections.<ID>` door het JSON-object op stdin (strikt, maximaal 1 MiB) |
  | `recovery --module M --action TEKST --result ok\|failed [--detail TEKST]` | Registreert een herstelactie (#10) |
  | `reboot --reason TEKST` | Registreert een herstartbehoefte (`reboot.required=true`) |
  | `clock --trust unconfirmed\|manual\|nts [--offset-seconds N] [--detail TEKST]` | Klokcorrectie of nieuw klokvertrouwen (B5; bepaling #18) |
  | `status validated\|reboot_required\|failed\|completed [--reason TEKST]` | Zet de status; alleen #23 en #24 gebruiken dit |
  | `finalize` | Schrijft het eindrapport, ook na fouten (zie hieronder) |
  | `validate BESTAND [--stage work\|final]` | Valideert tegen het schema en de semantische regels |
  | `path --work\|--final` | Pad van werk- of eindbestand |

  Exitcodes: 0 gelukt; 1 geweigerd of ongeldig (er is niets gewijzigd); 2 ongeldig gebruik.
  `finalize`: 0 eindrapport met `validated` of `reboot_required`; 1 eindrapport met
  `failed` (ook een noodrapport); 3 geen rapport geschreven. Iedere wijziging wordt vóór
  het schrijven gevalideerd en atomair geschreven (tijdelijk bestand, `fsync`, `rename`),
  onder een `flock` per uitvoering.
- Werkbestand `/var/lib/primous/runs/<run-id>/report.json` (met `clock.json` voor de
  monotone duurmeting); het eindrapport komt naast het logbestand als
  `/var/log/primous/<run-id>.json`. Mappen `0700`, bestanden `0600`; een werkbestand met
  een andere eigenaar, ruimere rechten of als symlink wordt geweigerd.
- Schema `policy/report.schema.json` (`schema_version` 1). Het gebruikt alleen een subset
  van JSON Schema 2020-12 (`type`, `enum`, `const`, `properties`, `required`,
  `additionalProperties`, `patternProperties`, `items`, `minItems`, `maxItems`,
  `minLength`, `maxLength`, `pattern`, `minimum`, `maximum` en lokale `$ref`); de eigen
  validator weigert ieder ander sleutelwoord. JSON-invoer is strikt: geen dubbele
  sleutels, `NaN` of `Infinity`, maximaal 4 MiB en 32 niveaus diep.
- Velden op het hoogste niveau (alle verplicht; onbekende velden zijn ongeldig):
  `schema_version`, `run_id`, `primous_version`, `mode`, `module` (alleen bij
  `mode=module`), `os` (`id`, `version_id`), `started_at`, `finished_at`,
  `duration_seconds`, `clock`, `status`, `status_reason`, `steps[]` (`id`, `status`,
  `started_at`, `finished_at`, `message`), `checks[]` (`module`, `id`, `severity`
  `critical`/`warning`, `ok`, `detail`, `at`), `recovery[]` (`module`, `action`, `result`
  `ok`/`failed`, `detail`, `at`), `reboot` (`required`, `reasons[]`) en `sections`.
- `clock` (B5): `trust_at_start`, `trust` (`unconfirmed`, `manual` of `nts`; bepaling #18),
  `changes[]` (`at`, `trust`, `offset_seconds` als geheel getal of `null`, `detail`) en
  `duration_source` (`monotonic`, `wall_clock` of `null`). Tijdstempels vóór de eerste
  wijziging naar `nts` zijn niet bevestigd. Alle tijdstempels zijn UTC in hele seconden;
  de duur wordt bij voorkeur met de monotone klok gemeten, zodat een klokcorrectie tijdens
  de uitvoering de duur niet vervalst.
- `sections` is het uitbreidingspunt: `sections.<module-id>` is een object waarvan de
  eigenaar-module de inhoud bepaalt; een nieuwe module mag een sectie toevoegen zonder
  schemawijziging. Voorlopige definities en eigenaars:

  | Sectie | Inhoud | Eigenaar inhoud |
  | --- | --- | --- |
  | `cis` | `baseline`, `final`, `post_reboot`, `diff`, `report_ref` | #8 |
  | `firewall` | Firewallstatus | #9 |
  | `locale`, `fqdn` | Locale-, tijdzone- en toetsenbordstatus; FQDN | #15, #16 |
  | `dns` | Alleen `status`, `provider`, `fallback_active`, `dot`, `dnssec` en `changes[]` (`at`, `from`, `to`, `reason`); geen andere velden (B6) | #17 |
  | `nts` | NTS-synchronisatie | #18 |
  | `apt`, `updates` | Pakketvertrouwen, beveiligingsupdates | #21, #22 |
  | `system` | Systeemdiensten en luisterende poorten | #23 |
  | `password`, `luks` | Alleen `requested`, `result` en `detail` | #19, #20 |
  | `revalidation` | Hervalidatie na herstart | #24 |

  Kritieke criteria staan als `checks[]` met `severity: critical`, herstel in
  `recovery[]` en de herstartbehoefte in `reboot`.
- Privacy: in de inhoud van secties zijn veldnamen als `password`, `passphrase`, `secret`,
  `token`, `private_key`, `luks_header`, `queries` en `query_log` (ongeacht hoofdletters)
  ongeldig. Waarden kunnen niet worden herkend: geef nooit secrets mee aan `report.py`
  (argumenten zijn zichtbaar in de proceslijst).
- `status`: `validated`, `reboot_required` of `failed`; `running` en `completed` alleen in
  het werkbestand. Alleen #23 (`validated`/`failed`) en #24 (`reboot_required`) zetten de
  status; #11 bewaakt de consistentie (fail closed):
  - `validated` en `reboot_required` worden geweigerd zolang er een mislukte kritieke
    controle is, een stap met `failed`, `not_implemented`, `not_run` of `running`, of een
    mislukt herstel. Mislukte controles met `severity: warning` (bijvoorbeeld geldige
    CIS-afwijkingen) blokkeren nooit.
  - `validated` alleen bij `mode=full`; `reboot_required` alleen met
    `reboot.required=true`; `validated` in het eindrapport vereist `reboot.required=false`.
  - `failed` is definitief binnen een uitvoering.
  - Een kritieke fout mag altijd worden vastgelegd, ook na `validated`; `finalize` maakt
    de status dan `failed`.
- `finalize`, ook na fouten: stappen met `running` worden `failed` (onderbroken); zonder
  eindstatus (`running` of `completed`) wordt de status `failed` met de kritieke controle
  `report/final_status_determined`; een inconsistente status wordt `failed`. Is het
  werkbestand onleesbaar of ongeldig, dan schrijft `finalize` een geldig noodrapport
  (status `failed`, onbekende waarden `null`, controle `report/workfile_valid`) en is de
  exitcode 1.
- Stapstatussen: `ok`, `warning`, `failed`, `skipped`, `not_run`, `not_implemented`
  (`running` alleen intern).
- Schemawijzigingen: velden of secties toevoegen is compatibel; velden verwijderen of de
  betekenis wijzigen verhoogt `schema_version`.
- Rapporten en logs zijn root-only en horen niet in publieke CI-artifacts (#25 schoont
  artefacten).

## Back-up, atomair schrijven en herstel (eigenaar #10)

- `lib/backup.sh`:
  - `backup_register MODULE PAD...`: vóór een wijziging; bewaart inhoud, eigenaar,
    rechten en SELinux/ACL-loze metadata, of de oorspronkelijke afwezigheid.
  - `backup_register_nft MODULE`: bewaart de actieve nftables-ruleset.
  - `atomic_write PAD MODUS EIGENAAR [VALIDATIECOMMANDO...]`: leest de inhoud van stdin,
    schrijft naar een tijdelijk bestand in dezelfde map, valideert, `fsync` en `rename`.
  - `backup_restore MODULE` en `backup_restore_all`: herstellen in omgekeerde volgorde;
    niet-nul als iets niet hersteld kon worden.
  - `rollback_arm SECONDEN MODULE` en `rollback_disarm`: tijdgestuurd lokaal herstel dat
    ook werkt als de uitvoerende verbinding wegvalt (bijv. firewall).
- Opslag: `/var/lib/primous/backups/<run-id>/`, `0700 root:root`.
- Herstel naar een minder strikte toestand geeft status `failed` (geen deploymentgereedheid).
- LUKS-headerback-ups vallen hier buiten (eigenaar #20).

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
- **(M4)** Installatiepad van het bewaarscript (voorstel `/usr/local/sbin/primous-log-retention`)
  en of de bewaartermijn later via de configuratie (#14) instelbaar wordt.
- **(M5)** Rapportstatus van een geslaagde `--module`- of `--audit-only`-uitvoering en de
  `mode` van toekomstige deployscripts. Voorlopig (fail closed): `validated` is alleen
  toegestaan bij `mode=full`; zonder status door #23 wordt het eindrapport `failed`.
