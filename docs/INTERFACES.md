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

> **Status:** schema, standaardwaarden, parser en tests zijn voorbereid in de PR van
> [#14](https://github.com/SpirosK13/Primous/issues/14) en nog niet op `main`.
> Integratie in de configuratiefase van de orchestrator (#7) en opslaan via de
> herstelinterface van #10 zijn **pending**; zie [Integratie](#integratie-pending).

### Bestanden

| Pad | Inhoud | Schrijfbaar door |
| --- | --- | --- |
| `policy/bootstrap.schema.json` | Schema (eigen formaat, hieronder) | Git (review) |
| `policy/defaults.json` | Centrale standaardwaarden en vergrendelde beveiligingseisen | Git (review) |
| `/etc/primous/bootstrap.json` | Lokale **gewenste** configuratie: alleen `schema_version`, de FQDN en toegestane overrides | alleen root |

- De lokale configuratie bevat uitsluitend gewenste toestand. Toegepaste en gevalideerde
  status staat in het rapport (#11) en de driftcontrole (#12), nooit in dit bestand
  (statusvelden zijn onbekende sleutels en worden geweigerd).
- Werkstationspecifieke gegevens (zoals de FQDN) staan nooit in Git; `policy/defaults.json`
  mag geen FQDN bevatten.

### Schemaformaat

Een klein, eigen formaat dat met de standaardbibliotheek wordt gevalideerd (geen JSON
Schema-implementatie nodig). Het schemabestand zelf wordt ook strikt gecontroleerd
(onbekende attributen, ongeldige verwijzingen en secretachtige veldnamen geweigerd).

- Hoogste niveau: `format` (`primous-config-schema`), `format_version` (1),
  `schema_version` (geheel getal), `description` en `root` (een object-knoop).
- Knooptypes: `object` (`properties`), `string` (`pattern` als volledige match, `enum`,
  `min_length`, `max_length`, `format: "fqdn"`), `integer` (`minimum`, `maximum`, `enum`),
  `boolean` en `array` (`items` van type string of integer, `min_items`, `max_items`,
  `unique_items`).
- Algemene attributen: `description`, `label` (tekst in het overzicht), `owner`
  (eigenaar-issue) en `provisional` (voorlopig; het eigenaar-issue stelt velden en
  waarden definitief vast).
- Iedere niet-object-knoop heeft een verplichte `override`:

  | `override` | Lokaal |
  | --- | --- |
  | `allowed` | Iedere geldige waarde |
  | `locked` | Alleen exact de centrale waarde (herhalen mag, wijzigen niet) |
  | `not_below` / `not_above` | Alleen gelijk of strenger (hoger / lager) dan centraal |
  | `subset` | Alleen een keuze en volgorde uit de centrale lijst in `subset_of` |
  | `none` | Niet toegestaan (centraal beheerd) |

- Verder: `const` (ook de centrale waarde ligt vast; afzwakken vereist een
  schemawijziging), `nullable` (`null` = nog niet vastgesteld door het eigenaar-issue;
  een gebruiker van de waarde stopt dan fail closed) en `no_default` (geen centrale
  standaardwaarde, zoals `fqdn`).
- Semantische regel over velden heen: het aantal NTS-providers maal
  `nts.sources_per_provider` is minimaal `nts.min_sources`.

### Secties

`fqdn` (#16), `locale` (#15), `dns` (#17), `nts` (#18), `apt` (#21), `updates` (#22),
`firewall` (#9), `limits` en `timeouts` (waarden van #7, #11, #17, #18 en #23). DNS- en
NTS-providers staan er alleen met een stabiele naam in (`quad9_unfiltered`, `restena`,
`digitalcourage`; `timenl`, `netnod`, `ptb`); adressen, TLS-namen en eigenschappen zijn
**nog te verifiëren** en worden geleverd door #17 en #18 (bijv. in
`policy/network/<module>.json`), niet in deze configuratie. De eigenaar-module bepaalt
velden en waarden; #14 het schemamechanisme en de validatie. Alle secties behalve `fqdn`
zijn voorlopig (`provisional`); waarden die nog niet zijn vastgesteld staan op `null`.

### Validatie

- Strikte JSON: UTF-8 zonder BOM; geen dubbele of onbekende sleutels; geen `NaN`,
  `Infinity` of `-Infinity`; geen drijvende komma; gehele getallen van hoogstens 18
  cijfers; het hoogste niveau is een object.
- Grenzen: lokaal en standaardwaarden hoogstens 64 KiB en 8 niveaus diep, schema
  256 KiB en 32 niveaus; tekst hoogstens 255 tekens zonder stuur- of onzichtbare tekens
  (Unicode-categorieën Cc, Cf, Cs, Co en Cn); lijsten hoogstens 64 elementen.
- Secrets: iedere sleutel die op een wachtwoord, passphrase, token, credential of
  sleutel wijst, wordt altijd geweigerd, ook als het schema hem zou kennen.
- Lokaal bestand en iedere bovenliggende map (vanaf `/`): geen symlink, eigenaar root,
  niet schrijfbaar door groep of anderen; het bestand is een gewoon bestand met één harde
  link, geopend met `O_NOFOLLOW` en zonder te blokkeren (FIFO's). Een pad met `..` wordt
  geweigerd. Ook een vooraf aangeleverde configuratie moet aan deze eisen voldoen.
- Centraal beleid deelt de vertrouwensgrens van de code (`bootstrap.sh`): geen
  eigenaarcontrole, wel gewoon bestand, geen symlink en niet wereldschrijfbaar.
- `schema_version` is verplicht. Ouder: migratie vereist; nieuwer dan deze
  Primous-versie: geweigerd.
- Iedere fout: melding op stderr (`config: FOUT: ...`, onbetrouwbare tekst geëscaped),
  niets op stdout, exitcode 2. Ook een onverwachte interne fout geeft exitcode 2.

### `lib/py/config.py`

| Subcommando | Uitvoer |
| --- | --- |
| `validate [--central \| --stdin \| --local PAD \| PAD] [--allow-incomplete]` | Controleert het centrale beleid of een lokale configuratie (standaard `/etc/primous/bootstrap.json`) |
| `effective [--stdin \| --local PAD] [--allow-incomplete]` | Centraal + geldige lokale overrides als genormaliseerde JSON (volgorde van het schema) |
| `get [--array] [--stdin \| --local PAD] -- SLEUTEL` | Eén waarde (of met `--array` de elementen), ieder NUL-afgesloten; booleans als `true`/`false`. `null` of een ontbrekende FQDN: exitcode 2 |
| `summary [--stdin \| --local PAD]` | Overzicht als tekst met per veld de bron (`lokaal`, `centrale standaard`, `centraal, vergrendeld`) |
| `set [--stdin \| --local PAD \| --new] [--unset SLEUTEL]... [SLEUTEL=WAARDE]...` | Nieuwe, volledig gevalideerde lokale configuratie op stdout; slaat niets op. Lijsten als komma-gescheiden waarden; de FQDN wordt naar kleine letters genormaliseerd; vergrendelde en centrale velden worden geweigerd |
| `migrate [--stdin \| --local PAD]` | Gemigreerde en gevalideerde configuratie op stdout; slaat niets op |
| `decide --assume-yes 0\|1 --interactive 0\|1 [--input PAD] [--local PAD]` | Volgende stap van de configuratiefase, zie hieronder |

`decide` (logica voor de configuratiefase; `--yes` heeft voorrang op een terminal):

| Situatie | Uitkomst |
| --- | --- |
| `--input` met geldige configuratie | `use_input`, ook als er al een opgeslagen configuratie is **(M14c)** |
| Opgeslagen configuratie geldig | `reuse` (na een geteste migratie: `reuse_migrated`, opslaan via #10) |
| Opgeslagen configuratie ongeldig of onveilig | exitcode 2; nooit stilzwijgend vervangen |
| Geen configuratie, `--yes` | exitcode 2: FQDN verplicht bij de eerste uitvoering |
| Geen configuratie, interactief | `ask`: FQDN vragen, daarna `set --new fqdn=...` |
| Geen configuratie, geen terminal | exitcode 2 |

Migraties: `MIGRATIONS[n]` in `config.py` zet versie `n` om naar `n + 1` als pure
functie zonder I/O. Iedere migratie krijgt een eigen test; het resultaat wordt daarna
volledig gevalideerd (ook op afzwakking). Schemaversie 1 heeft nog geen migraties; het
mechanisme is getest met voorbeeldmigraties in `tests/py/test_config.py`.

### `lib/config.sh`

- `config_get SLEUTEL VARNAAM` en `config_get_array SLEUTEL VARNAAM`: lezen de
  NUL-afgesloten uitvoer van `get` met `mapfile -d ''` en vullen de variabele via
  `printf -v` of een namereference; nooit `eval`. De exitcode van `config.py` wordt
  doorgegeven; bij een fout blijft de variabele ongewijzigd. Dit verfijnt het eerdere
  contract `config_get SLEUTEL` (uitvoer op stdout), zodat er geen command substitution
  nodig is.
- `config_summary [--stdin]`: het overzicht voor de bevestiging; bevat nooit secrets.
- `config_save`: valideert de voorgestelde configuratie van stdin en weigert daarna
  fail closed met `not_implemented` (exitcode 1) tot de integratie met #10.

### Testcontext

Alleen als `PRIMOUS_TEST_ROOT` is gezet: het proces draait niet als root (anders
exitcode 2), de waarde is een absoluut pad zonder `..` naar een map (geen symlink) die
eigendom is van de huidige gebruiker en niet schrijfbaar is voor groep of anderen. Dan
ligt het standaardpad onder `$PRIMOUS_TEST_ROOT/etc/primous/` en geldt voor bestanden
en mappen **binnen** die map de huidige gebruiker als eigenaar (de mapcontrole begint
bij de testmap). Buiten de testmap gelden altijd de productie-eisen. Er is geen andere
testhaak; tests met gewijzigd beleid gebruiken een kopie van de installatie.

### Integratie (pending)

- **#10:** `config_save` gebruikt `backup_register` en `atomic_write PAD 0600 root:root`
  met `config.py validate` als validatiecommando, en maakt `/etc/primous` (`0700`,
  `root:root`) aan; rollback via `backup_restore`. Tot dan weigert `config_save`.
- **#7:** de configuratiefase roept `decide` aan, toont `config_summary`, biedt bij
  interactieve uitvoering wijziging aan via `set`, vraagt één algemene bevestiging en
  slaat op via `config_save`, allemaal vóór systeemwijzigingen. Bij `--yes` geen vragen.
- **#12:** driftdetectie vergelijkt de toegepaste toestand met `effective`.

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
- **(M14a)** Moet centraal beleid bij rootuitvoering eigendom van root zijn? Nu niet: het
  deelt de vertrouwensgrens van `bootstrap.sh` (zie [Validatie](#validatie)).
- **(M14b)** Moet een vooraf aangeleverde configuratie (`--input`) eigendom van root zijn?
  Nu wel (voorzichtigste keuze); een bestand van een gewone gebruiker wordt dan geweigerd.
- **(M14c)** Voorrang van een vooraf aangeleverde configuratie boven de opgeslagen
  configuratie. Nu: de aangeleverde configuratie gaat voor, na volledige validatie.
