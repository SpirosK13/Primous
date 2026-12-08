# Architectuur

Dit document beschrijft eerst de **huidige situatie** (wat nu in de repository werkt) en
daarna de **doelarchitectuur** (goedgekeurd, nog niet volledig gerealiseerd). De
gezaghebbende requirements en besluiten staan in Epic
[#6](https://github.com/SpirosK13/Primous/issues/6) en de bijbehorende issues; dit document
verwijst ernaar en herhaalt ze niet volledig. De technische contracten tussen de modules
staan in [INTERFACES.md](INTERFACES.md).

> **Main versus deze wijziging.** De modulaire opbouw hieronder (orchestrator, modules,
> centrale versielijst, locking en afgeschermde testhaken) is ingevoerd met issue
> [#7](https://github.com/SpirosK13/Primous/issues/7). Zolang die pull request niet is
> gemerged, is `bootstrap.sh` op `main` nog één script dat alle stappen zelf uitvoert,
> met 20.04 in de lijst van ondersteunde versies en zonder `--module`.
>
> De CIS-baseline-audit, de validatie van het XCCDF-rapport, de vergelijking per regel
> en de herauditinterface zijn voorbereid in de pull request van
> [#8](https://github.com/SpirosK13/Primous/issues/8), gestapeld op die van #7; ook die
> zijn niet beschikbaar op `main`.

## Huidige situatie

### Bestanden

| Pad | Rol |
| --- | --- |
| `bootstrap.sh` | Entrypoint en orchestrator: opties, initialisatie, de geordende keten, preflight, bevestiging, uitvoering en afronding. Bevat zelf geen implementatielogica van de stappen |
| `lib/core.sh` | Runtimecontext, uitvoerings-ID, exitcodes, terminaluitvoer, afgeschermde testhaken en controle van secretbestanden |
| `lib/lock.sh` | Lokale locking met `flock` (zie [Locking](#locking)) |
| `lib/pro.sh` | Alleen-lezende hulpfuncties voor Ubuntu Pro en USG en het vaste CIS-profiel |
| `lib/cis.sh` | CIS-auditfasen, opslag per uitvoering, vergelijking per regel en herauditinterface (#8) |
| `lib/py/policy.py` | Strikte lezer van het centrale beleid in `policy/` (`python3 -I`) |
| `lib/py/cis_results.py` | Validatie van XCCDF-resultaten van USG en vergelijking van audits (`python3 -I`, #8) |
| `modules/<id>.sh` | Eén module per verantwoordelijkheid (zie [Modules](#modules)) |
| `policy/ubuntu-support.json` | Centrale lijst van Ubuntu LTS-versies (B1) |
| `policy/preflight.json` | Voorlopige preflight-grenswaarden voor vrije schijfruimte |
| `policy/cis.json` | Vast CIS-profiel zonder tailoring, volledigheidsdrempel en voorgestelde bewuste afwijkingen (#8) |
| `files/nftables/inet-filter.rules` | Firewallregels die na `usg fix` worden geïnstalleerd |
| `tests/` | Unittests (bats), mocks, XCCDF-fixtures en een CIS-controle voor de firewallregels |
| `scripts/` | Ontwikkel- en releasetooling: documentatiecontroles, versiebeleid, releasegate en het bouwen van het distributiearchief |
| `release/`, `.releaserc.json` | Configuratie en plugin voor semantic-release (versiebeleid, release notes, archief) en het herstel van een onvolledige release |
| `.github/workflows/` | CI, Commitlint, documentatie, versiebeleid, handmatige CIS-integratietest en release |

Er is geen `VERSION`-bestand in de repository: versies komen uit de Git-tags. Het
officiële distributiearchief bij iedere GitHub Release bevat een gegenereerd `VERSION`
en alleen de runtimebestanden (`bootstrap.sh`, `lib/`, `modules/`, `policy/`, `files/`;
geen tests of tooling, zie `.gitattributes`). Zie
[CONTRIBUTING.md](../CONTRIBUTING.md#versiebeheer).

### Uitvoering van `bootstrap.sh`

1. **Opties verwerken** zonder root; `--help`, `--version` en `--list-modules` stoppen
   hier. Ongeldig gebruik geeft exitcode 2.
2. **Initialisatie**: testhaken controleren (zie [Testhaken](#testhaken)), zo nodig
   rechtenverhoging via sudo, runtimecontext vastleggen (uitvoerings-ID, modus,
   oorspronkelijke gebruiker uit `SUDO_UID`, paden) en de lock `primous` nemen. Een andere
   actieve uitvoering geeft exitcode 4.
3. **Preflight** (alleen lezen): de `preflight`-functie van iedere geselecteerde module, in
   ketenvolgorde. Bij `--module` eerst de `validate`-functie van alle (transitief) vereiste
   modules. Een weigering stopt vóór iedere wijziging met exitcode 3.
4. **Overzicht en één bevestiging**: de `plan`-regels van alle geselecteerde modules en de
   nog niet geïmplementeerde fasen. `--yes` slaat alleen de vraag over. Zonder terminal en
   zonder `--yes` stopt het script met exitcode 2; bij afwijzing stopt het zonder enige
   wijziging (exitcode 0, beslispunt M1).
5. **Uitvoering in ketenvolgorde**: per module `apply` en direct daarna `validate`. Een
   mislukte stap stopt de run met exitcode 1 (status `failed`). Een geplande fase krijgt
   de status `not_implemented`.
6. **Afronden**: samenvatting met de geslaagde en de niet-geïmplementeerde stappen. Zolang
   er geplande fasen zijn, geldt een volledige run uitdrukkelijk **niet** als gevalideerde
   bootstrap; de status `validated` bestaat nog niet (eigenaar
   [#23](https://github.com/SpirosK13/Primous/issues/23)).

Statussen in de samenvatting: `ok` (stap uitgevoerd en gevalideerd) en `not_implemented`
(geplande fase). Een mislukte stap (`failed`) stopt de run met exitcode 1. Het JSON-rapport
met alle statussen is eigendom van [#11](https://github.com/SpirosK13/Primous/issues/11).

### De keten

`bootstrap.sh` bevat één geordende lijst in de runtimevolgorde van Epic #6. Iedere regel
is een module (`modules/<id>.sh`) of een geplande fase van het eigenaar-issue. Het
eigenaar-issue maakt van zijn geplande fase een module bij de integratie.

| Volgorde | ID | Type | Eigenaar | Standaard | `--audit-only` |
| --- | --- | --- | --- | --- | --- |
| 1 | `config` | gepland | [#14](https://github.com/SpirosK13/Primous/issues/14) | `not_implemented` | — |
| 2 | `preflight` | module | #7 | ja | ja |
| 3 | `backup` | gepland | [#10](https://github.com/SpirosK13/Primous/issues/10) | `not_implemented` | — |
| 4 | `netprep` | gepland | [#18](https://github.com/SpirosK13/Primous/issues/18) | `not_implemented` | — |
| 5 | `pro` | module | #7 | ja | ja |
| 6 | `packages` | module | #7 | ja | ja |
| 7 | `usg` | module | [#8](https://github.com/SpirosK13/Primous/issues/8) | ja | ja |
| 8 | `cis` | module | #8 | ja | — |
| 9 | `cis_baseline` | module | #8 | ja | — |
| 10–15 | `locale`, `fqdn`, `dns`, `nts`, `apt_sources`, `auto_updates` | gepland | #15, #16, #17, #18, #21, #22 | `not_implemented` | — |
| 16 | `firewall` | module | [#9](https://github.com/SpirosK13/Primous/issues/9) | ja | — |
| 17–18 | `password`, `luks` | gepland | [#19](https://github.com/SpirosK13/Primous/issues/19), [#20](https://github.com/SpirosK13/Primous/issues/20) | `not_implemented` | — |
| 19 | `cis_audit` | module | #8 | ja | ja |
| 20–21 | `validation`, `report` | gepland | #23, [#11](https://github.com/SpirosK13/Primous/issues/11) | `not_implemented` | — |
| 22 | `reboot` | module (afrondingshook, ook bij `--module`) | [#24](https://github.com/SpirosK13/Primous/issues/24) | ja | ja |

Hooks voor andere issues zitten in deze keten en in het modulecontract: de
configuratiefase (#14), de minimale veilige netwerkvoorbereiding (#18), de
preflight-controles van wachtwoord (#19) en LUKS-doel (#20) als `preflight`-functie van hun
module, en de status- en afrondingsfasen (#23, #11, #24). `PRIMOUS_ORIG_USER` en
`PRIMOUS_ORIG_UID` zijn vóór de eerste module vastgelegd.

De CIS-fasen volgen de doelvolgorde: `usg fix` (`cis`), direct daarna de baseline-audit
(`cis_baseline`), dan de Primous-configuratie (nu alleen de firewall) en tot slot de
eindaudit met de vergelijking per regel (`cis_audit`). Er is geen USG-fix na de
firewall; iedere volledige run voert de fix opnieuw uit (B10). De auditsemantiek staat in
[CIS-audit](#cis-audit) en het contract in
[INTERFACES.md](INTERFACES.md#cis-audit-en-auditvergelijking-eigenaar-8).

**Netwerkvoorbereiding (beslispunt M5).** De fase `netprep` staat op de juiste plaats in
de keten (vóór Pro en updates), maar is nog niet geïntegreerd. Ze meldt
`not_implemented` en houdt de run nu niet tegen; anders zou de bestaande, werkende
bootstrap onbruikbaar worden tot #18 klaar is. Er is geen vervangende of onbeveiligde
netwerklogica. Zodra #18 de module levert, stopt een mislukte netwerkvoorbereiding de run
vóór Pro en updates, zoals het modulecontract voorschrijft.

### Modules

| Module | Verantwoordelijkheid | Vereist | Eigenaar inhoud |
| --- | --- | --- | --- |
| `preflight` | Ubuntu en versie volgens de centrale lijst, rootrechten, hulpprogramma's, vrije schijfruimte | — | #7 |
| `pro` | Bestaande Pro-koppeling hergebruiken, anders koppelen met tokenbestand of interactief | `preflight` | #7 |
| `packages` | `dpkg --audit` (preflight en validatie), `apt update`, `upgrade`, `dist-upgrade`, `autoremove --purge` | `preflight` | #7 |
| `usg` | `pro enable usg` (indien nodig) en `usg` installeren of bijwerken | `pro` | #8 |
| `cis` | `usg fix cis_level1_workstation`, zonder tailoring; stopt bij een niet-nul exitcode | `usg` | #8 |
| `cis_baseline` | Baseline-audit direct na de fix, afzonderlijk bewaard; onvolledig is een mislukte hardening | `cis` | #8 |
| `firewall` | nftables standaard weigeren, met syntaxcontrole, back-up en terugzetten | `preflight` | #9 |
| `cis_audit` | Eindaudit (of diagnostische audit), validatie van het XCCDF-rapport en vergelijking met de baseline | `usg` | #8 |
| `reboot` | Melden of een herstart nodig is; herstart nooit zelf | — | #24 |

`./bootstrap.sh --list-modules` toont dezelfde lijst (zonder root). De functies, de
foutafhandeling en de testbaarheid volgen het
[modulecontract](INTERFACES.md#modulecontract-eigenaar-7).

### Modi

| Modus | Optie | Wat | Telt als volledige bootstrap |
| --- | --- | --- | --- |
| `full` | (standaard) | De volledige verplichte keten | Nooit zolang er geplande fasen zijn |
| `module` | `--module ID` | Precies één module, na de preflight van die module en de `validate` van alle vereiste modules; daarna de afrondingshook `reboot`. Ontbreekt een vereiste, dan stopt de run zonder wijzigingen (exitcode 3) | Nee |
| `audit-only` | `--audit-only` | Diagnostisch, zie hieronder | Nee |

**`--audit-only` (besluit).** Behouden als expliciet diagnostische modus. Ook deze modus
vraagt om één bevestiging en wijzigt het systeem: Pro-koppeling indien nodig, de volledige
apt-route en het inschakelen en installeren van USG. Alleen `usg fix` en de firewall
worden overgeslagen; daarna volgt `usg audit`. De modus geldt nooit als volledige of
gevalideerde bootstrap. Of de diagnose zonder updates moet kunnen, is beslispunt M6.

**`--skip-cis` (besluit).** Niet meer voor normaal gebruik: de optie is een verouderde
alias voor `--module packages` (alleen de apt-route) en meldt dat. Er is geen stille
terugval meer: niet-ondersteunde versies worden ook hier in de preflight geweigerd, een
ontbrekende Pro-koppeling stopt de volledige run in de preflight en het interactieve
Pro-menu biedt geen "CIS overslaan" meer. De CI-integratietest gebruikt
`--module packages`. Het definitief verwijderen van de optie is beslispunt M4.

### CIS-audit

De exitcodes van `usg fix` en `usg audit` zijn onbetrouwbaar als uitkomst: USG voert het
fixscript uit met iedere exitcode als toegestaan en geeft na een audit ook bij mislukte
regels exitcode 0 (zie [USG-invloed](#usg-invloed-op-door-primous-beheerde-configuratie)).
Primous bepaalt de uitkomst daarom zelf uit het XCCDF-resultaatbestand
(`lib/py/cis_results.py`):

- iedere audit schrijft naar een eigen pad per uitvoerings-ID en fase
  (`/var/lib/primous/cis/<run-id>/<fase>/`, root-only), zodat oude, verkeerde of
  afgebroken rapporten nooit meetellen;
- het rapport moet bij deze uitvoering (tijdvenster), het vaste profiel (geen tailoring) en
  dit systeem (hostnaam) horen en structureel volledig zijn;
- geldig en volledig met afwijkingen: waarschuwing, exitcode 0; ontbrekend, ongeldig of
  onvolledig: exitcode 1;
- de eindaudit wordt per regel met de baseline vergeleken (regressies, verbeteringen,
  bestaande en bewuste afwijkingen, onzekerheid); de post-reboot-audit (#24) met de
  eindaudit.

De exacte criteria, de indeling van de XCCDF-uitslagen en de interfaces staan in
[INTERFACES.md](INTERFACES.md#cis-audit-en-auditvergelijking-eigenaar-8). Opname in het
JSON-rapport volgt met #11 en meldt tot dan `not_implemented`.

### USG-invloed op door Primous beheerde configuratie

Vooronderzoek voor B10 (peildatum 2026-12-08). **BEWEZEN**: vastgesteld met een officiële
bron. **AANNAME**: plausibel, niet met een primaire bron vastgesteld. **NOG TE TESTEN**:
alleen met een VM-test vast te stellen (#25). De regelinhoud komt uit upstream
ComplianceAsCode; USG bouwt uit een vastgepinde versie, dus per regel geldt AANNAME tot
`usg generate-fix cis_level1_workstation` per versie op een VM is bekeken (NOG TE TESTEN).

Bronnen: Ubuntu-documentatie USG (documentation.ubuntu.com/security/compliance/usg,
2026-10-22), USG-pakketindex (esm.ubuntu.com/usg, 2026-12-08), USG-broncode
(github.com/canonical/ubuntu-security-guide, branch `noble` commit `24e0007`, branch
`jammy` commit `3a1557d`), ComplianceAsCode (commit `3227082`) en `oscap(8)`.

| Onderwerp | Bevinding | Bewijs |
| --- | --- | --- |
| Beschikbaarheid | 22.04: `usg 22.04.19`, kanaal 1 (CIS v1.0.0) en 2 (v2.0.0); 24.04: `usg 24.04.9`, CIS v1.0.0; 26.04: geen USG-index (HTTP 404) | BEWEZEN |
| Profielnaam | `cis_level1_workstation` is een alias voor kanaal 1; op 22.04 dus CIS v1.0.0 (M8-1) | BEWEZEN |
| Default-tailoring | Zonder profiel gebruikt USG `/etc/usg/default-tailoring.xml`; Primous geeft altijd het profiel mee | BEWEZEN |
| Exitcode `usg fix` | Fixscript met iedere exitcode toegestaan; alleen fouten in USG/OpenSCAP geven exitcode 1 | BEWEZEN |
| Exitcode `usg audit` | OpenSCAP 0 en 2 geaccepteerd, dan exitcode 0, ook met mislukte regels | BEWEZEN |
| Rapportpaden | Standaard `/var/lib/usg/usg-results-<JJJJMMDD.UUMM>.xml` (minuutresolutie); `--results-file`/`--html-file` mogelijk; `umask 077` | BEWEZEN (24.04-bron); 22.04 NOG TE TESTEN |
| Formaat | XCCDF 1.2 `Benchmark` met `TestResult/rule-result`, geen ARF | BEWEZEN; velden `target` en tijden AANNAME |
| Gelijktijdigheid | Exclusieve lock `/run/lock/usg.lock`; tweede aanroep faalt direct | BEWEZEN |
| Firewall (#9) | `nftables` gekozen; `ufw` en `iptables-persistent` verwijderd; ontbrekende `inet filter`-tabel en base chains met `accept` toegevoegd; default deny niet geremedieerd; `nftables_rules_permanent` schrijft de actieve ruleset naar `/etc/inet-filter.rules` en past `/etc/nftables.conf` aan (zelfde paden als Primous, M8-5) | AANNAME; tijdelijke opening NOG TE TESTEN |
| Tijdsynchronisatie (#18) | chrony uitgeschakeld, `systemd-timesyncd` ingeschakeld en geconfigureerd; NTS met chrony geeft blijvende afwijkingen (M8-4) | AANNAME |
| PAM en wachtwoord (#19) | pwquality en pwhistory met `enforce_for_root`, faillock, yescrypt; `chage` 365/45 dagen op bestaande accounts (M8-8) | AANNAME |
| sshd | o.a. `PermitRootLogin no`, `DisableForwarding yes`, beperkte algoritmen | AANNAME |
| Logging | journald- en rsyslog-instellingen | AANNAME |
| sysctl (#17) | o.a. IPv6 router advertisements niet accepteren; effect op SLAAC/RDNSS | NOG TE TESTEN |
| Diensten en pakketten | Diverse serverdiensten verwijderd, o.a. `dnsmasq` | AANNAME |
| APT, resolver, locales, unattended-upgrades | Geen remediatie in CIS Level 1 Workstation gevonden | AANNAME |
| Herstart | USG vraagt na de fix om een herstart en een nieuwe audit (M8-7) | BEWEZEN |

Gevolg voor de volgorde: na iedere fix past Primous zijn eigen configuratie opnieuw toe
(firewall, later NTS, DNS en andere); de resulterende CIS-afwijkingen worden alleen als
bewuste afwijking geteld als de maintainer ze in `policy/cis.json` goedkeurt.

### Ondersteunde Ubuntu-versies

`policy/ubuntu-support.json` is de enige bron (B1): ondersteund zijn 22.04 en 24.04;
26.04 is kandidaat en geldt nooit als ondersteund; 20.04 is uitgesloten wegens
technische beperkingen. De preflight weigert iedere andere versie, ook kandidaat- en
uitgesloten versies, vóór iedere wijziging (exitcode 3). `lib/py/policy.py ubuntu-list`
levert dezelfde lijst aan de VM-tests ([#25](https://github.com/SpirosK13/Primous/issues/25))
en de acceptatie ([#13](https://github.com/SpirosK13/Primous/issues/13)).

Toelatingsproces voor een nieuwe LTS-versie (nooit automatisch):

1. De versie staat eerst als kandidaat in `candidates`.
2. Verificatie op die versie: USG en het profiel `cis_level1_workstation`, DNSSEC en DoT
   (#17), NTS (#18) en alle overige requirements van Epic #6.
3. Geslaagde automatische acceptatie op die versie (#25, #13).
4. Pas daarna verplaatst een pull request de versie van `candidates` naar `supported`.

### Preflight-grenswaarden

`policy/preflight.json` legt de minimaal vereiste vrije ruimte vast (voorlopig,
`"provisional": true`): `/` 2048 MiB, `/var` 4096 MiB en `/boot` 300 MiB. Onderbouwing:
een volledige `dist-upgrade` downloadt en pakt pakketten uit in `/var/cache/apt` en
`/var/lib/dpkg` (op een werkstation enkele honderden MiB tot meer dan 1 GiB), USG en
OpenSCAP met rapporten komen in `/usr` en `/var/lib/usg`, en een kernelupdate zet een
extra kernel met initramfs in `/boot` (circa 150–250 MiB). De waarden houden ruime marge
en worden in de VM-acceptatie (#25, #13) getoetst (beslispunt M7). Bestaat een pad niet
als aparte map, dan telt het bestandssysteem van de bovenliggende map. De grenswaarden
van de eindvalidatie zijn eigendom van #23.

### Locking

De lock `primous` (`lib/lock.sh`, `flock` op `/run/primous/primous.lock`) is exclusief
tijdens iedere uitvoering, ook bij `--module` en `--audit-only`. Een tweede uitvoering
stopt direct met exitcode 4 en toont PID en uitvoerings-ID van de houder. `/run` is een
tmpfs en de kernel geeft een `flock` vrij zodra het proces eindigt; een achtergebleven
lockbestand blokkeert dus nooit. Achtergrondtaken (#12, #17, #22) en de hervalidatie
(#24) gebruiken dezelfde interface niet-blokkerend; zie
[INTERFACES.md](INTERFACES.md#locking-en-coördinatie-eigenaar-7).

### Secrets

Het Pro-token (eigenaar #7) komt uit een secretbestand (`--pro-token-file`: eigenaar
root, rechten 600 of 400, geen symlink; anders weigert de preflight) of uit verborgen
interactieve invoer. Het gaat via een tijdelijk configuratiebestand (0600, in de root-only
map `/run/primous`) naar `pro attach --attach-config` en verschijnt nooit in
procesargumenten, de omgeving van subprocessen of de uitvoer.

### Testhaken

Testhaken zijn alleen actief als `PRIMOUS_TEST_ROOT` naar een geldige testmap wijst: een
absoluut pad (geen symlink) van de uitvoerende gebruiker, niet schrijfbaar voor groep of
anderen, met het markeringsbestand `.primous-test-root` van dezelfde gebruiker. Alle
systeempaden liggen dan onder die map en de rechtenverhoging wordt overgeslagen. Bij een
rootuitvoering moet de testmap dus van root zijn; een gewone gebruiker kan via sudo
(`env_keep`, `SETENV`, `sudo -E`) wel de variabele doorgeven, maar geen geldige testmap van
root maken. Een ongeldige testmap of een losse `PRIMOUS_TEST_`-variabele zonder testcontext
wordt geweigerd (exitcode 2), vóór de rechtenverhoging en vóór iedere wijziging.

Bootstrap en toekomstige deployscripts blijven gescheiden: `bootstrap.sh` voert alleen
de Primous-keten uit.

## Doelarchitectuur

> **Gepland.** Alles in deze sectie is goedgekeurd maar nog niet geïmplementeerd,
> behalve het orchestratiefundament van [#7](https://github.com/SpirosK13/Primous/issues/7)
> dat in [Huidige situatie](#huidige-situatie) staat. De realisatie loopt via de
> Sub-issues van Epic [#6](https://github.com/SpirosK13/Primous/issues/6); iedere
> geplande fase in [de keten](#de-keten) wordt een module van haar eigenaar-issue.

Primous groeit naar een modulair, maximaal beveiligd provisioningframework voor Ubuntu
LTS-werkstations. `bootstrap.sh` is de centrale orchestrator; alle functionaliteit komt
in afgebakende, afzonderlijk testbare modules. Standaard draait de volledige verplichte
keten; `--module` start precies één module voor onderhoud of diagnose, wat nooit als
volledig gevalideerde bootstrap telt.

### Leidend principe

Baseline → Hardening → Aanvullende Primous-configuratie → Expliciete uitzonderingen →
Audit → Validatie → Deployment.

USG beheert de algemene hardening (kernel, PAM, auditd, bestandsrechten, diensten).
Primous beheert FQDN, regionale instellingen, DNS, NTS, APT-bronnen, automatische
beveiligingsupdates en de firewall. Toekomstige deployscripts beheren alleen
platformconfiguratie en goedgekeurde uitbreidingen.

### Runtimevolgorde

1. Initialisatie, configuratie, logging en locking.
2. Preflight, bevestiging en back-ups.
3. Minimale veilige netwerkvoorbereiding.
4. Ubuntu Pro en volledige systeemupdates.
5. USG CIS Level 1 Workstation-hardening zonder tailoring.
6. CIS-baseline-audit.
7. Definitieve lokale configuratie.
8. Locales, tijdzone en toetsenbord.
9. FQDN.
10. Definitieve beveiligde DNS.
11. Definitieve beveiligde NTS.
12. Definitief pakketbronbeleid.
13. Automatische beveiligingsupdates.
14. Definitieve nftables-firewall.
15. Eventuele wachtwoordwijziging van de oorspronkelijke gebruiker.
16. Eventuele interactieve LUKS-passphrasewijziging.
17. Definitieve CIS-audit en auditvergelijking.
18. Systeemgezondheid en eindvalidatie.
19. JSON-uitvoeringsrapport.
20. Herstart en hervalidatie indien noodzakelijk.
21. Gereedmelding voor deployment.

De ontwikkelvolgorde van de issues wijkt hiervan af; zie Epic #6.

### Goedgekeurde architectuurbesluiten

| Besluit | Samenvatting | Eigenaar |
| --- | --- | --- |
| B1 | Alleen Ubuntu LTS-versies die aantoonbaar aan alle eisen voldoen; centrale versielijst in Git; voorlopig 22.04 en 24.04 | #7 |
| B2 | semantic-release zonder commits naar `main`; Git-tags gezaghebbend; GitHub Releases; distributiearchief met `VERSION` (gerealiseerd in #4; tagbescherming: #5) | #4, #5 |
| B3 | Afzonderlijke geautomatiseerde VM-acceptatietestinfrastructuur | #25 |
| B4 | Eén eigenaar per verantwoordelijkheid (zie hieronder) | alle |
| B5 | Veilige initiële klokcorrectie zonder onbeveiligde NTP of versoepelde TLS | #18 |
| B6 | Onafhankelijke lokale DNSSEC-validatie, DNS over TLS, geen filtering | #17 |
| B7 | Ubuntu Pro in CI alleen via GitHub Secrets op vertrouwde code | #25 |
| B8 | Geen algemeen internetverkeer; default deny voor input, output en forward | #9 |
| B9 | JSON-configuratie (`/etc/primous/bootstrap.json`), parser `python3 -I` | #14 |
| B10 | Volledige USG-fix bij iedere volledige run, vóór de Primous-configuratie | #8 |

De volledige tekst van de besluiten staat in Epic #6.

### Eigenaarschap

| Verantwoordelijkheid | Issue |
| --- | --- |
| Bootstraporchestratie en locking | [#7](https://github.com/SpirosK13/Primous/issues/7) |
| CIS-hardening, audits en auditvergelijking | [#8](https://github.com/SpirosK13/Primous/issues/8) |
| Firewallbeleid en geïntegreerde netwerkvalidatie | [#9](https://github.com/SpirosK13/Primous/issues/9) |
| Algemeen configuratieherstel | [#10](https://github.com/SpirosK13/Primous/issues/10) |
| Logging en JSON-rapportageschema | [#11](https://github.com/SpirosK13/Primous/issues/11) |
| Driftcorrectie | [#12](https://github.com/SpirosK13/Primous/issues/12) |
| Integrale acceptatietests | [#13](https://github.com/SpirosK13/Primous/issues/13) |
| Configuratieschema en parser | [#14](https://github.com/SpirosK13/Primous/issues/14) |
| Regionale instellingen | [#15](https://github.com/SpirosK13/Primous/issues/15) |
| FQDN | [#16](https://github.com/SpirosK13/Primous/issues/16) |
| DNS | [#17](https://github.com/SpirosK13/Primous/issues/17) |
| NTS | [#18](https://github.com/SpirosK13/Primous/issues/18) |
| Gebruikerswachtwoord | [#19](https://github.com/SpirosK13/Primous/issues/19) |
| LUKS en LUKS-headerback-up | [#20](https://github.com/SpirosK13/Primous/issues/20) |
| Pakketvertrouwen | [#21](https://github.com/SpirosK13/Primous/issues/21) |
| Automatische beveiligingsupdates | [#22](https://github.com/SpirosK13/Primous/issues/22) |
| Definitieve systeemvalidatie | [#23](https://github.com/SpirosK13/Primous/issues/23) |
| Herstart en hervalidatie | [#24](https://github.com/SpirosK13/Primous/issues/24) |
| Gedeelde VM-testinfrastructuur | [#25](https://github.com/SpirosK13/Primous/issues/25) |
| Documentatieproces | [#3](https://github.com/SpirosK13/Primous/issues/3) |
| Versiebeheer en releases | [#4](https://github.com/SpirosK13/Primous/issues/4) |
| Rulesets en Actions-beleid | [#5](https://github.com/SpirosK13/Primous/issues/5) |

### Buiten scope

Het toekomstige platform zelf, serverprofielen, andere distributies, een algemeen
back-upplatform, centrale logging, een permanente driftcorrectieservice, firmware-,
Secure Boot- en TPM-beheer, partitionering en algemeen netwerkinterfacebeheer. Zie
Epic #6 voor de volledige afbakening.
