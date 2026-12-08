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

## Huidige situatie

### Bestanden

| Pad | Rol |
| --- | --- |
| `bootstrap.sh` | Entrypoint en orchestrator: opties, initialisatie, de geordende keten, preflight, bevestiging, uitvoering en afronding. Bevat zelf geen implementatielogica van de stappen |
| `lib/core.sh` | Runtimecontext, uitvoerings-ID, exitcodes, terminaluitvoer, afgeschermde testhaken en controle van secretbestanden |
| `lib/lock.sh` | Lokale locking met `flock` (zie [Locking](#locking)) |
| `lib/pro.sh` | Alleen-lezende hulpfuncties voor Ubuntu Pro en USG en het vaste CIS-profiel |
| `lib/py/policy.py` | Strikte lezer van het centrale beleid in `policy/` (`python3 -I`) |
| `modules/<id>.sh` | Eén module per verantwoordelijkheid (zie [Modules](#modules)) |
| `policy/ubuntu-support.json` | Centrale lijst van Ubuntu LTS-versies (B1) |
| `policy/preflight.json` | Voorlopige preflight-grenswaarden voor vrije schijfruimte |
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
| 9 | `cis_baseline` | gepland | #8 | `not_implemented` | — |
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

### Module `password`: gebruikerswachtwoord (#19)

> **Voorbereid, niet beschikbaar op `main`.** `modules/password.sh` staat op de
> voorbereidende branch `feat/issue-19-password` en is nog niet in `bootstrap.sh`
> opgenomen. Requirements: issue [#19](https://github.com/SpirosK13/Primous/issues/19).
> Interfaces: [INTERFACES.md](INTERFACES.md#gebruikerswachtwoord-eigenaar-19).

Werking (runtimestap 15, na CIS-hardening en de definitieve netwerkconfiguratie):

1. **Gebruiker.** Alleen `PRIMOUS_ORIG_USER`/`PRIMOUS_ORIG_UID` uit de runtimecontext
   (#7). De module weigert root, een UID buiten `UID_MIN`–`UID_MAX` uit
   `/etc/login.defs`, een account zonder loginshell, een gebruiker die niet precies één
   keer lokaal in `/etc/passwd` staat (of een UID die gedeeld wordt), een naam die niet bij
   de UID hoort en een ontbrekende of dubbele regel in `/etc/shadow`.
2. **Status** uit `/etc/shadow` (niet uit de gelokaliseerde uitvoer van `chage`):
   `valid`, `expired` (veld 3 = 0, of ouder dan het maximum), `inactive` (ook de
   inactiviteitsperiode voorbij), `empty`, `locked` (`!`), `disabled` (`*`) of
   `account_expired` (veld 8). De hash wordt nooit gelogd of gerapporteerd.
3. **Trigger.** Alleen bij een expliciet verzoek of bij `expired`/`inactive`. Een geldig
   wachtwoord blijft behouden; er is geen rotatie bij een eerste of herhaalde run.
4. **PAM-beleid.** Vóór het inlezen van het wachtwoord controleert de module dat de
   password-stack van `/etc/pam.d/chpasswd` (inclusief `@include`) `pam_pwquality` en
   `pam_pwhistory` als `requisite` of `required` bevat, dat `enforce_for_root` voor beide
   actief is (moduleargument, `pwquality.conf(.d)` of `pwhistory.conf`) en dat
   `enforcing` niet `0` is. Zo niet, dan stopt de module zonder wijziging.
5. **Invoer.** Interactief verborgen met bevestiging via `/dev/tty` (maximaal drie
   pogingen), of in automatische modus uit het beveiligde wachtwoordbestand. Met `--yes`
   wordt nooit interactief gevraagd. Is een wijziging verplicht en is er geen veilige
   invoer, dan stopt de module (kritiek).
6. **Wijziging** via `chpasswd` zonder opties, dus via PAM-service `chpasswd`
   (`chpasswd -e/-c/-m` en `usermod -p` omzeilen PAM en worden niet gebruikt). Het
   wachtwoord gaat als `gebruiker:wachtwoord` uitsluitend via een pipe naar stdin; het
   proces krijgt een minimale omgeving (`env -i`, alleen `PATH` en `LC_ALL=C`). Een
   PAM-melding wordt opgeschoond (wachtwoord gemaskeerd, geen stuurtekens, begrensd)
   voordat ze wordt gelogd. Na succes moet `/etc/shadow` aantoonbaar zijn bijgewerkt
   (nieuwe hash, veld 3 = vandaag); anders is het een fout. Er wordt nooit automatisch
   teruggedraaid.
7. **Rapport.** Alleen status via `report.py check`: `user`, `status`,
   `pam_enforce_for_root`, `change` (alleen bij een verzoek of wijziging) en `aging`.

`passwd --stdin` bestaat pas vanaf shadow 4.17 (Ubuntu 26.04) en wordt niet gebruikt.
Bronnen en onderbouwing: het vooronderzoek bij #19 (pam_pwquality, pam_pwhistory,
shadow-utils).

**Integratie in de orchestrator (open, eigenaar #7):**

- In `CHAIN` van `bootstrap.sh` de regel `password gepland #19 full` wijzigen in
  `password module #19 full` (positie: na `firewall`, vóór `luks`). De bestaande test
  *modulecontract: iedere module staat in de keten en omgekeerd* in
  `tests/bootstrap.bats` eist dat zodra `modules/password.sh` bestaat; deze branch wijzigt
  `bootstrap.sh` niet (eigendom #7), dus die test faalt tot deze regel is aangepast.
- Opties `--change-password` (zet `PRIMOUS_PASSWORD_CHANGE=1`) en
  `--password-file FILE` (zet `PRIMOUS_PASSWORD_FILE`, alleen het pad) toevoegen aan het
  argumentenparsen en `--help`; beide als `readonly` exporteren vóór de eerste module.
  Zonder deze opties kan de module alleen een verlopen wachtwoord afhandelen.
- `lib/log.sh` en `lib/py/report.py` (#11): zolang die ontbreken, logt de module via
  `say`/`warn`/`error` uit `lib/core.sh` en worden controles alleen gelogd; de uitkomst
  (exitcode) van `validate` verandert daardoor niet. Systeempaden lopen via `core_path`.

**Beslispunten (M):**

- **(M-PW1)** Ontbreekt `enforce_for_root` na de CIS-hardening, dan stopt de module
  (gekozen: fail closed). Een wijziging als root zonder `enforce_for_root` zou het beleid
  stil omzeilen, wat achteraf niet aantoonbaar is; stoppen is veilig en omkeerbaar.
  Alternatief: een gedocumenteerde Primous-aanvulling op de door USG beheerde
  PAM-configuratie als bewuste CIS-afwijking; dat besluit ligt bij de maintainer.
- **(M-PW2)** Er wordt geen back-up van `/etc/shadow` geregistreerd (`backup_register`),
  in afwijking van het modulecontract: zo'n back-up zou de oude hash opslaan en een
  automatisch herstel zou een verlopen of gecompromitteerd wachtwoord terugzetten.
  `chpasswd` schrijft `/etc/shadow` zelf atomair.
- **(M-PW3)** USG-wachtwoordveroudering: CIS zet op bestaande accounts een maximum van
  365 dagen en inactiviteit na 45 dagen. De preflight waarschuwt als het wachtwoord daardoor
  direct verloopt of wachtwoordlogin geblokkeerd raakt, maar beslist niets; zonder veilige
  invoer stopt de module na de hardening (kritiek). Open: al in de preflight stoppen, en
  welke herstelinstructie de gebruiker krijgt.
- **(M-PW4)** Het wachtwoordbestand is van de gebruiker en wordt niet verwijderd
  (overschrijven is op SSD/journaling niet betrouwbaar). De module maakt zelf geen
  tijdelijke secretbestanden.
- **(M-PW5)** Vergrendelde (`!`), uitgeschakelde (`*`) en verlopen accounts (veld 8) worden
  niet gewijzigd (accountbeheer). Een leeg wachtwoord wordt alleen op verzoek vervangen.
- **(M-PW6)** Directe rootuitvoering zonder oorspronkelijke gebruiker: op verzoek weigeren,
  zonder verzoek overslaan met een waarschuwing. Een expliciete `--user`-optie is niet
  voorzien.
- **(M-PW7)** Toegestane invoer: niet leeg, maximaal 512 bytes, geen stuurtekens, geldige
  UTF-8. `pwscore` als voorcontrole wordt niet gebruikt; PAM is de enige gezaghebbende
  controle.
- **(M-PW8)** `mod_password_requires` noemt `cis` (het PAM-beleid komt uit de hardening);
  de volgorde na de netwerkconfiguratie legt de orchestrator vast.

### Buiten scope

Het toekomstige platform zelf, serverprofielen, andere distributies, een algemeen
back-upplatform, centrale logging, een permanente driftcorrectieservice, firmware-,
Secure Boot- en TPM-beheer, partitionering en algemeen netwerkinterfacebeheer. Zie
Epic #6 voor de volledige afbakening.
