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

Verfijning door #7 (geïmplementeerd in `lib/core.sh`):

- `PRIMOUS_ORIG_USER`/`PRIMOUS_ORIG_UID` komen uit `SUDO_UID` (door sudo zelf gezet bij
  de rechtenverhoging, niet door de aanroeper door te geven); zonder sudo is het de
  uitvoerende gebruiker. Een ongeldige of onbekende uid geeft exitcode 2.
- Modules gebruiken voor ieder absoluut systeempad `core_path /pad` (in de testcontext
  onder de testmap), voor terminaluitvoer `say`, `step`, `warn`, `error` en voor een
  kritieke fout `die` (exitcode 1). Logging naar bestand volgt met #11.
- `core_reboot_reason TEKST` registreert een herstartreden voor de afrondingshook (#24);
  `core_cleanup_add PAD` laat tijdelijke bestanden bij het afsluiten altijd opruimen.

Testhaken: paden worden alleen omgeleid als `PRIMOUS_TEST_ROOT` naar een geldige testmap
wijst: absoluut pad, geen symlink, eigendom van de uitvoerende gebruiker, niet schrijfbaar
voor groep of anderen, met het markeringsbestand `.primous-test-root` van dezelfde
gebruiker. Bij een rootuitvoering (EUID 0) moet de testmap dus van root zijn; dat is de
expliciete testcontext. In de testcontext vervalt de rechtenverhoging en geldt
`PRIMOUS_TEST_TTY` als terminal. Een ongeldige testmap of een andere `PRIMOUS_TEST_`-variabele
zonder testcontext geeft exitcode 2, vóór de rechtenverhoging.

## Exitcodes (eigenaar #7)

| Code | Betekenis | Systeemwijzigingen? |
| --- | --- | --- |
| 0 | Uitgevoerd; eindstatus staat in het rapport (`validated` of `reboot_required`, of een geslaagde enkele module) | ja |
| 1 | Kritieke fout tijdens uitvoering (status `failed`) | mogelijk, hersteld waar #10 dat kan |
| 2 | Ongeldig gebruik of ongeldige configuratie | nee |
| 3 | Geweigerd in preflight (bijv. niet-ondersteunde Ubuntu-versie) | nee |
| 4 | Andere Primous-uitvoering actief (lock bezet) | nee |

Een afgewezen bevestiging stopt zonder wijzigingen; de exitcode daarvan blijft voorlopig 0,
zoals nu **(M1)**. Dat geldt ook voor "Stoppen" in het interactieve Pro-menu. Een
bevestiging die nodig is zonder terminal en zonder `--yes` geeft exitcode 2 (na de
preflight, zonder wijzigingen) **(M9)**. Een geldige CIS-audit met afwijkingen blijft een
waarschuwing, geen fout. Zolang de rapportage (#11) en de statusbepaling (#23) ontbreken,
betekent exitcode 0 alleen "uitgevoerd"; de samenvatting meldt dan uitdrukkelijk dat de
run niet als gevalideerde bootstrap geldt.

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

Verfijning door #7 (geïmplementeerd in `bootstrap.sh`):

- De keten is een array `CHAIN` met per regel `ID TYPE EIGENAAR MODI`. `TYPE` is `module`
  (contract hierboven) of `gepland`: een fase van een eigenaar-issue die nog niet is
  geïntegreerd. Een geplande fase voert niets uit, staat in het bevestigingsoverzicht en
  krijgt de status `not_implemented`; een volledige run met een geplande fase geldt nooit
  als gevalideerd. Of een geplande fase de run nu al moet laten falen, is **(M5)**; voor
  nu faalt ze niet, zodat de bestaande bootstrap bruikbaar blijft. Het eigenaar-issue
  vervangt `gepland` door `module` bij de integratie en levert dan een module die bij
  een mislukking niet-nul teruggeeft.
- `MODI`: `full` (standaard), `audit` (`--audit-only`) en `altijd` (afrondingshook die ook
  na `--module` draait, nu alleen `reboot`).
- Volgorde per uitvoering: `validate` van de (transitief) vereiste modules (alleen bij
  `--module`), `preflight` van alle geselecteerde modules, `plan` en één bevestiging, en
  daarna per module `apply` direct gevolgd door `validate`. Alleen als er `plan`-regels
  zijn, is een bevestiging nodig (`--module preflight` is dus alleen-lezen en vraagt
  niets).
- De orchestrator roept de functies aan buiten een conditionele context, met
  `set -euo pipefail` en `inherit_errexit`: iedere mislukte opdracht in een module stopt
  de run. In de preflight wordt dat exitcode 3, tijdens de uitvoering exitcode 1. Een
  verwachte fout vangt een module zelf expliciet af (bijv. `cmd || rc=$?`).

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

Verfijning door #7 (geïmplementeerd in `lib/lock.sh`):

- `lock_acquire` geeft 0 (verkregen), 1 (bezet) of 2 (ongeldige naam, map of symlink;
  fail closed). Zonder `WACHTSECONDEN` of met 0 is de poging niet-blokkerend; dat is
  verplicht voor achtergrondtaken. Namen: `[a-z0-9][a-z0-9_-]*`.
- `lock_holder NAAM` geeft de diagnose-informatie van de houder (`pid=…`, `run_id=…`,
  `since=…`). De lockmap `/run/primous` heeft modus `0700`.
- De orchestrator neemt `primous` na de initialisatie en vóór de preflight, ook bij
  `--module` en `--audit-only`.
- Een lock-fd wordt geërfd door subprocessen van de houder; een module start geen
  achtergronddiensten zelf (systemd start diensten buiten deze procesboom).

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

## Regionale instellingen (eigenaar #15)

> **Gepland.** Voorbereid op de branch van
> [#15](https://github.com/SpirosK13/Primous/issues/15) (`feat/issue-15-locale`); niet op
> `main`. De module staat in de keten van `bootstrap.sh` als type `module` met modi `-`:
> geen volledige of `--audit-only`-run voert haar uit, en `--module locale` stopt fail
> closed zolang de vereiste `cis_baseline` gepland is **(M15i)**. De interfaces van #10,
> #11 en #14 staan nog niet op deze branch: de module meldt dan `not_implemented` en
> faalt (fail closed). Binnen de orchestrator bepaalt `core_path` (#7) de doelmap en
> gaat terminaluitvoer via `say`/`warn`/`error`.

- Module `modules/locale.sh` (ID `locale`) met hulpprogramma `lib/py/regional.py`
  (`python3 -I`). Systeembestanden worden als data gelezen, nooit met `source`.
- Configuratie: uitsluitend de bestaande sectie `locale` van #14 (`locale.system`,
  `locale.regional`, `locale.timezone`, `locale.keyboard.layout`, `.variant`, `.model` en
  het vergrendelde `locale.rtc_utc`), gelezen met `config_get`. Geen nieuwe sleutels. De
  module controleert de waarden opnieuw tegen het doelsysteem: alleen UTF-8-locales uit
  `/usr/share/i18n/SUPPORTED`, een bestaand TZif-bestand onder `/usr/share/zoneinfo`
  (zonder `..`) en een indeling, variant en model uit `/usr/share/X11/xkb/rules/evdev.lst`.
- Beheerde configuraties (`mod_locale_managed_paths`), alle met `backup_register` vóór de
  wijziging en, behalve `/etc/localtime`, geschreven met `atomic_write` en
  `regional.py verify` als validatiecommando:

  | Pad | Inhoud |
  | --- | --- |
  | `/etc/default/locale` | `LANG` en `LC_MESSAGES` = `locale.system`; `LC_TIME`, `LC_NUMERIC`, `LC_MONETARY`, `LC_PAPER`, `LC_MEASUREMENT`, `LC_ADDRESS`, `LC_TELEPHONE`, `LC_IDENTIFICATION` en `LC_NAME` = `locale.regional`; geen `LC_ALL` of `LANGUAGE` **(M15d)** |
  | `/etc/environment` | Alleen regels met `LC_ALL` worden verwijderd; overige regels blijven letterlijk |
  | `/etc/adjtime` | Derde regel `UTC`; ontbreekt het bestand, dan geldt al UTC en wordt niets geschreven |
  | `/etc/localtime`, `/etc/timezone` | Symlink naar de zone (atomair vervangen door `regional.py set-localtime`); `/etc/timezone` alleen bijwerken als het bestaat **(M15e)** |
  | `/etc/default/keyboard` | `XKBMODEL`, `XKBLAYOUT`, `XKBVARIANT`; overige veilige waarden (zoals `XKBOPTIONS`) blijven behouden. Console en initramfs lezen dit bestand |
  | `/etc/locale.gen`, `/var/lib/locales/supported.d/local`, `/usr/lib/locale/locale-archive` | Alleen geregistreerd wanneer `locale-gen` ontbrekende locales genereert |

- Klok (B5, eigenaar #18): de module beschrijft de hardwareklok nooit. Geen `hwclock`,
  `timedatectl set-local-rtc` of `timedatectl set-time`; de RTC-modus gaat vóór de
  tijdzone naar UTC, zodat ook een tijdzonewijziging de RTC niet raakt. De inhoud van de
  RTC volgt pas uit NTS-geverifieerde tijd (`rtcsync`, #18) **(M15b)**.
- LUKS (B4, #20): staat er een actieve regel in `/etc/crypttab` (of is het bestand
  onleesbaar) en moet de toetsenbordindeling wijzigen, dan laat de module
  `/etc/default/keyboard` ongewijzigd, meldt `not_implemented` en faalt de controle
  `luks_keyboard_safe`. Een gewijzigde indeling komt bij de eerstvolgende
  `update-initramfs` in de initramfs en kan de LUKS-invoer veranderen (bijvoorbeeld
  dode toetsen bij `intl`). Pas na geverifieerde invoer (#20, #25) mag dit worden
  vrijgegeven **(M15c)**. De module bouwt de initramfs niet zelf opnieuw.
- Persoonlijke instellingen: bestanden in thuismappen, AccountsService en
  `/etc/locale.conf` worden nooit gewijzigd. Een `LC_ALL` in `/etc/locale.conf` is een
  kritieke afwijking die handmatig moet worden opgelost **(M15g)**.
- Locale-onafhankelijkheid: externe commando's draaien met een tijdelijke `LC_ALL=C`;
  `regional.py` geeft ASCII-JSON of TSV met vaste sleutels. De tests vergelijken de
  uitvoer onder afwijkende `LANG`, `LC_ALL` en `TZ`.
- Rapport (#11): controles `locales_generated`, `default_locale`, `no_permanent_lc_all`,
  `timezone`, `rtc_utc`, `keyboard` en `luks_keyboard_safe` (alle `critical`); sectie
  `locale` met de gewenste waarden en de uitkomst van de controle.
- Driftinterface voor #12 (voorstel, **(M15a)**): `mod_locale_drift` leest alleen en
  drukt per afwijking `drift<TAB><controle><TAB><detail>` af; exitcode 0 geen drift, 1
  drift, 2 niet te bepalen. Herstel van drift is een nieuwe `mod_locale_apply`
  (idempotent).
- `mod_locale_requires` geeft `cis_baseline` (definitieve configuratie na de
  CIS-baseline), zoals de keten van #7 die fase noemt; daar is ze nog gepland (#8)
  **(M15f)**.
- Beslispunten:
  - **(M15a)** Vorm van de driftinterface (`mod_<id>_drift`, `mod_<id>_managed_paths`);
    eigenaar #12 (en #10 voor de registratie).
  - **(M15b)** RTC-modus alleen via `/etc/adjtime`, zonder schrijfactie naar de RTC; de
    RTC-inhoud wordt door #18 gecorrigeerd. Alternatief: `timedatectl set-local-rtc 0`
    pas na `clock.trust = nts`.
  - **(M15c)** Toetsenbordwijziging op systemen met LUKS: geblokkeerd tot een
    geverifieerde invoertest (#20, #25). Of en wanneer de module zelf `setupcon` en
    `update-initramfs` aanroept (`KEYMAP` in `initramfs.conf`), is nog niet besloten.
  - **(M15d)** `LANGUAGE` verdwijnt uit `/etc/default/locale`, omdat die `LC_MESSAGES`
    zou overrulen.
  - **(M15e)** `/etc/timezone` alleen bijwerken als het bestaat (niet aanmaken).
  - **(M15f)** `requires` op `cis_baseline`: zolang die fase niet geïntegreerd is,
    weigert `--module locale` (fail closed).
  - **(M15g)** `/etc/locale.conf` en andere systeembrede plaatsen buiten
    `/etc/default/locale` en `/etc/environment` worden alleen gecontroleerd, niet
    gewijzigd.
  - **(M15h)** Gedrag van `locale-gen`, console-setup en de initramfs per ondersteunde
    Ubuntu-versie (B1) wordt pas op de VM-infrastructuur (#25) geverifieerd.
  - **(M15i)** Plaats in de keten tot de integratie. Nu: type `module` met modi `-`
    (niet in een volledige run). Gevolg: een volledige run noemt `locale` niet meer als
    `not_implemented` (wel blijft gelden dat zo'n run nooit als gevalideerd telt).
    Alternatief: modi `full`; dan faalt iedere volledige run (exitcode 3 in de
    preflight of 1 bij `apply`) tot #10, #11 en #14 zijn geïntegreerd, tegen de keuze
    van #7 in (M5).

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
- Controle van secretbestanden: `core_secret_file_check PAD` (`lib/core.sh`); in de
  testcontext is de vereiste eigenaar de uitvoerende gebruiker.
- Pro-token (#7): uit `--pro-token-file` of verborgen interactieve invoer; alleen de tekens
  `A–Z a–z 0–9 _ -`; via een tijdelijk bestand (0600) in `/run/primous` naar
  `pro attach --attach-config`, dat na gebruik altijd wordt verwijderd. Tot #11 er is,
  gaat het token nooit naar een log; registratie bij de logredactie volgt met #11.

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
- Lezer: `python3 -I lib/py/policy.py ubuntu-list policy/ubuntu-support.json [supported|candidates|excluded]`
  (één versie per regel) en `ubuntu-status BESTAND VERSIE` (`supported`, `candidate`,
  `excluded<TAB><reden>` of `unknown`). Strikt: geen dubbele of onbekende sleutels, geen
  `NaN`/`Infinity`, alleen LTS-versies `JJ.04`, geen versie in twee lijsten; exitcode 1 bij
  een ongeldig bestand.
- Toelatingsproces voor een nieuwe versie: zie
  [ARCHITECTURE.md](ARCHITECTURE.md#ondersteunde-ubuntu-versies).

## Preflight-grenswaarden (eigenaar #7)

- `policy/preflight.json`: `min_free_mib` per pad (voorlopig: `/` 2048, `/var` 4096,
  `/boot` 300) en `"provisional": true`. Lezer: `policy.py disk-limits BESTAND`
  (`<pad><TAB><MiB>`). Onderbouwing in
  [ARCHITECTURE.md](ARCHITECTURE.md#preflight-grenswaarden).
- Zodra #14 de configuratie levert, kan deze waarde naar `limits` in
  `policy/defaults.json` verhuizen **(M7)**; tot dan is `policy/preflight.json` de enige
  bron.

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
- **(M3)** Mappenstructuur `lib/`, `modules/` en `policy/` zoals hierboven (door #7 zo
  ingevoerd).
- **(M4)** `--skip-cis` is nu een verouderde alias van `--module packages`; wanneer de optie
  definitief verdwijnt (breaking change), in afstemming met #25.
- **(M5)** Geplande fasen in de keten (o.a. `netprep` van #18) melden nu `not_implemented`
  zonder de volledige run te laten falen. Alternatief: de volledige run faalt tot alle
  fasen zijn geïntegreerd (dan is de bootstrap tot die tijd onbruikbaar).
- **(M6)** `--audit-only` voert nu Pro-koppeling, apt-updates en USG-installatie uit (zoals
  voorheen). Alternatief: een diagnose zonder updates.
- **(M7)** De voorlopige schijfruimtegrenzen (waarden en plaats; zie
  [Preflight-grenswaarden](#preflight-grenswaarden-eigenaar-7)).
- **(M8)** Een `--pro-token-file` moet eigendom zijn van root (contract Secrets); een
  tokenbestand van de gewone gebruiker wordt nu geweigerd.
- **(M9)** Exitcode 2 als een bevestiging nodig is zonder terminal en zonder `--yes`.
