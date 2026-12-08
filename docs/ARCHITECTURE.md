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
> met 20.04 in de lijst van ondersteunde versies en zonder `--module`. De eindvalidatie
> (module `validation`, [#23](https://github.com/SpirosK13/Primous/issues/23)) is voorbereid in
> een daarop gestapelde pull request en staat evenmin op `main`.

## Huidige situatie

### Bestanden

| Pad | Rol |
| --- | --- |
| `bootstrap.sh` | Entrypoint en orchestrator: opties, initialisatie, de geordende keten, preflight, bevestiging, uitvoering en afronding. Bevat zelf geen implementatielogica van de stappen |
| `lib/core.sh` | Runtimecontext, uitvoerings-ID, exitcodes, terminaluitvoer, afgeschermde testhaken en controle van secretbestanden |
| `lib/lock.sh` | Lokale locking met `flock` (zie [Locking](#locking)) |
| `lib/pro.sh` | Alleen-lezende hulpfuncties voor Ubuntu Pro en USG en het vaste CIS-profiel |
| `lib/py/policy.py` | Strikte lezer van het centrale beleid in `policy/` (`python3 -I`) |
| `lib/py/validation.py` | Eindvalidatie, inventaris en deploymentpoort (#23, zie [Eindvalidatie](#eindvalidatie-23)) |
| `modules/<id>.sh` | Eén module per verantwoordelijkheid (zie [Modules](#modules)) |
| `policy/ubuntu-support.json` | Centrale lijst van Ubuntu LTS-versies (B1) |
| `policy/preflight.json` | Voorlopige preflight-grenswaarden voor vrije schijfruimte |
| `policy/validation.json` | Voorlopige criteria en grenswaarden van de eindvalidatie (#23) |
| `files/nftables/inet-filter.rules` | Firewallregels die na `usg fix` worden geïnstalleerd |
| `tests/` | Unittests (bats), mocks en een CIS-controle voor de firewallregels |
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
6. **Eindvalidatie** (module `validation`, eigenaar
   [#23](https://github.com/SpirosK13/Primous/issues/23); voorbereid, niet op `main`):
   eerst een actuele hercontrole van alle eerdere fasen, daarna de beoordeling van de
   kritieke criteria. Zie [Eindvalidatie](#eindvalidatie-23).
7. **Afronden**: samenvatting met de geslaagde en de niet-geïmplementeerde stappen. Zolang
   er geplande fasen zijn, geldt een volledige run uitdrukkelijk **niet** als gevalideerde
   bootstrap: de uitkomst van de eindvalidatie is dan `failed`.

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
| 9 | `cis_baseline` | gepland | #8 | `not_implemented` | — |
| 10–15 | `locale`, `fqdn`, `dns`, `nts`, `apt_sources`, `auto_updates` | gepland | #15, #16, #17, #18, #21, #22 | `not_implemented` | — |
| 16 | `firewall` | module | [#9](https://github.com/SpirosK13/Primous/issues/9) | ja | — |
| 17–18 | `password`, `luks` | gepland | [#19](https://github.com/SpirosK13/Primous/issues/19), [#20](https://github.com/SpirosK13/Primous/issues/20) | `not_implemented` | — |
| 19 | `cis_audit` | module | #8 | ja | ja |
| 20 | `validation` | module | #23 | ja | — |
| 21 | `report` | gepland | [#11](https://github.com/SpirosK13/Primous/issues/11) | `not_implemented` | — |
| 22 | `reboot` | module (afrondingshook, ook bij `--module`) | [#24](https://github.com/SpirosK13/Primous/issues/24) | ja | ja |

Hooks voor andere issues zitten in deze keten en in het modulecontract: de
configuratiefase (#14), de minimale veilige netwerkvoorbereiding (#18), de
preflight-controles van wachtwoord (#19) en LUKS-doel (#20) als `preflight`-functie van hun
module, en de status- en afrondingsfasen (#23, #11, #24). `PRIMOUS_ORIG_USER` en
`PRIMOUS_ORIG_UID` zijn vóór de eerste module vastgelegd.

De huidige uitvoering behoudt het bestaande gedrag: `usg fix`, daarna de firewall en
daarna één CIS-audit. Die audit staat op de plaats van de definitieve audit; een
afzonderlijke baseline-audit en de vergelijking per regel zijn gepland in #8. Er is geen
USG-fix na de firewall.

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
| `cis` | `usg fix cis_level1_workstation`, zonder tailoring | `usg` | #8 |
| `firewall` | nftables standaard weigeren, met syntaxcontrole, back-up en terugzetten | `preflight` | #9 |
| `cis_audit` | `usg audit` en validatie van het XCCDF-rapport | `usg` | #8 |
| `validation` | Eindvalidatie: actuele hercontrole van de keten, kritieke criteria, diensten, poorten en schijfruimte; uitkomst `validated` of `failed` | — | #23 |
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
van de eindvalidatie zijn eigendom van #23 (zie [Eindvalidatie](#eindvalidatie-23)).

### Eindvalidatie (#23)

> **Voorbereid** in de pull request van
> [#23](https://github.com/SpirosK13/Primous/issues/23), gestapeld op die van #7; niet
> beschikbaar op `main`. Het contract staat in
> [INTERFACES.md](INTERFACES.md#validatie-en-eindstatus-eigenaar-23-herstart-24).

De eindvalidatie bepaalt als enige of een volledige run `validated` of `failed` is (B4);
`reboot_required` is van #24. Ze herhaalt geen controles van andere modules, maar
gebruikt hun uitkomst:

1. **Actuele hercontrole.** Vlak vóór de eindvalidatie voert de orchestrator de
   alleen-lezende `validate` van iedere eerdere fase opnieuw uit, met een timeout per
   module. Zo telt de toestand aan het eind van de run en niet die direct na de eigen stap
   (een firewall die later is verbroken, wordt gevonden). Een geplande fase is
   `not_implemented`, een ontbrekende module `missing`: beide kritiek.
2. **Criteria uit het issue** (`criteria` in `policy/validation.json`): Pro/USG,
   hardening, volledige CIS-audit met vergelijking (#8), locale/tijdzone/toetsenbord, FQDN,
   DNS met DoT/DNSSEC, NTS, firewall en connectiviteit, pakketbronbeleid en APT-status,
   beveiligingsupdates, schijfruimte, essentiële diensten en de gevraagde
   wachtwoordwijziging. Ieder criterium verwijst naar de eigenaar-modules in de keten en
   eventueel een eigen bron; het is in orde als al die modules bij de hercontrole slagen,
   geen mislukte kritieke rapportcontrole hebben en de bron in orde is.
3. **CIS (#8).** Het resultaat van #8 (`section.json`): de fase `final` moet geldig en
   volledig zijn, met het vaste profiel zonder tailoring, en vergeleken met de baseline.
   Geldige afwijkingen, regressies (M8-6) en onzekere regels zijn waarschuwingen.
4. **Systeemgezondheid** (eigen bron van #23, sectie `system`): inventaris van actieve,
   ingeschakelde en mislukte systemd-diensten (`systemctl list-units`/`list-unit-files`) en
   luisterende TCP/UDP-poorten (`ss`), en vrije ruimte (`df`). Kritiek: een onvolledige
   inventaris, een essentiële dienst die niet actief is en ruimte onder de kritieke grens.
   Waarschuwing: overige mislukte diensten, conflicterende diensten, onverwachte poorten
   en ruimte onder de waarschuwingsgrens. Niets wordt uitgeschakeld of gewijzigd; algemene
   hardening blijft van USG.

**Grenswaarden (voorlopig, `"provisional": true`).**

| Onderwerp | Waarde | Onderbouwing |
| --- | --- | --- |
| Schijfruimte kritiek | `/` 2048, `/var` 4096, `/boot` 300 MiB | Gelijk aan de preflight: wat een volgende bootstrap, `dist-upgrade` of kernelupdate minimaal nodig heeft; onder die grens is noodzakelijk onderhoud niet zeker mogelijk |
| Schijfruimte waarschuwing | `/` 4096, `/var` 8192, `/boot` 500 MiB | Ongeveer het dubbele: ruimte voor logs (#11, 90 dagen), CIS-rapporten (#8) en meerdere updates |
| Essentiële diensten (22.04 en 24.04) | `apparmor`, `dbus`, `systemd-journald`, `systemd-logind`, `systemd-udevd` | Basisdiensten van het systeem die geen module beheert; diensten van modules (chrony #18, nftables #9, resolver #17, unattended-upgrades #22) controleert de eigen module |
| Toegestane luisterende poorten | 53/tcp+udp en 323/udp alleen loopback, 631/tcp alleen loopback, 68/udp en 546/udp (DHCP-clients) | Lokale DNS-stub, chrony-beheer, lokale printservice en adresconfiguratie; al het andere is een waarschuwing |
| Conflicterende diensten | `firewalld`, `ufw`, `ntp`, `ntpsec`, `openntpd`, `systemd-timesyncd` | Concurreren met nftables (#9) of chrony (#18); alleen melden |
| Timeouts | `validate` per module 120 s, systeemcommando 30 s, maximale leeftijd hercontrole voor deployment 900 s | Ruim boven de normale duur; een hangende controle is kritiek in plaats van eindeloos wachten |

**Uitkomst en gereedmelding.** Alleen `validated` (volledige run, geen kritieke fout, geen
herstart nodig) is een gereedmelding voor deployment. Een deployscript vertrouwt nooit
alleen op een oud rapport: het maakt een actuele hercontrole (`bootstrap.sh --module
validation`, alleen lezen) en laat `validation.py ready` beide toetsen (zelfde boot, niet
ouder dan 900 s, na het eindrapport). Na een herstart voert #24 de hervalidatie uit met
dezelfde module; dan gelden de post-reboot-audit van #8 en de vergelijking `final` →
`post-reboot`.

**Huidige stand op deze branch.** Zolang er geplande fasen zijn en `report.py` (#11) en
de CIS-uitkomst van #8 nog niet zijn geïntegreerd, is de uitkomst van iedere volledige run
`failed` (categorie `not_implemented`) en volgt er geen gereedmelding. De run faalt
daardoor niet (M23-1); een echte kritieke fout, zoals een mislukte essentiële dienst,
geeft wel exitcode 1.

#### Beslispunten eindvalidatie (#23)

Steeds is de voorzichtigste, makkelijk te wijzigen keuze geïmplementeerd; geen van deze
punten is een nieuw architectuurbesluit.

- **(M23-1)** Uitsluitend `not_implemented`-oorzaken: uitkomst `failed`, maar de run faalt
  niet (zoals M5). Na integratie van #11 zou exitcode 0 samenvallen met de rapportstatus
  `failed`, in strijd met de exitcodetabel; dit moet samen met M5 worden beslist.
- **(M23-2)** De grenswaarden hierboven, en hun plaats: nu `policy/validation.json`,
  later `limits`/`timeouts` in `policy/defaults.json` van #14 (zoals M7).
- **(M23-3)** De lijst essentiële diensten per Ubuntu-versie; te verifiëren op de VM's van
  #25 (met en zonder desktop).
- **(M23-4)** De toegestane luisterende poorten en de conflicterende diensten
  (`systemd-timesyncd` hangt samen met M8-4).
- **(M23-5)** De timeoutwaarden.
- **(M23-6)** `--module validation` doet geen nieuwe CIS-audit en meldt de CIS-hercontrole
  daarom als `not_implemented`; een deploymenthercontrole kan zo nooit slagen. Keuze: de
  laatste `final`/`post-reboot`-uitkomst van #8 gebruiken of een nieuwe audit eisen.
- **(M23-7)** CIS-regressies baseline → eind blijven waarschuwingen (volgt M8-6).
- **(M23-8)** Bewijs per module: nu de uitkomst van `validate` en de rapportcontroles;
  geen minimum aantal geregistreerde controles. Een module die `not_implemented` meldt
  met een gewone niet-nul exitcode telt als `failed`; een eigen exitcode voor
  `not_implemented` in het modulecontract (#7) zou dat onderscheid zichtbaar maken.
- **(M23-9)** De hercontrole is een vaste aanroep vóór `validation` in de lus van
  `bootstrap.sh` (`chain_recheck`, met `CHAIN_RECHECK`); alternatief is een algemeen
  hookmechanisme van #7.
- **(M23-10)** Ook fasen zonder criterium in het issue (`config`, `backup`, `luks`) zijn via
  de hercontrole kritiek (fail closed).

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
