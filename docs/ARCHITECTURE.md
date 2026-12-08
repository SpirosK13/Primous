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
| `lib/py/firewall.py` | Generator en validator van de strikte nftables-ruleset uit het netwerkbeleid (`python3 -I`, alleen lezen; zie [Firewall](#firewall-9)) |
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
| `firewall` | nftables standaard weigeren, met syntaxcontrole, back-up en terugzetten; vooraf conflictdetectie en controle van de strikte kandidaat; validatie van `policy drop` en van de geïnstalleerde bestanden (zie [Firewall](#firewall-9)) | `preflight` | #9 |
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

### Firewall (#9)

> **Voorbereid, nog niet actief.** Op de branch van [#9](https://github.com/SpirosK13/Primous/issues/9)
> (gestapeld op #7) bestaan de generator `lib/py/firewall.py`, de controle van de strikte
> kandidaat in de preflight, de conflictdetectie en de bestandscontrole in de validatie.
> Het activeren van de strikte firewall, de updater voor dynamische sets, de integratie
> met het herstel van [#10](https://github.com/SpirosK13/Primous/issues/10) en de
> connectiviteitsvalidatie zijn gepland. Op `main` en in de huidige keten blijft de
> overgangsfirewall uit [README.md](../README.md#firewall-standaard-weigeren) actief.

**Bronnen en generator.** De firewall is volledig code: de basisregels staan in
`lib/py/firewall.py`, de toegestane bestemmingen in `policy/network/<module>.json` van de
eigenaar-modules (#17 DNS, #18 NTS, #21/#22 pakketbronnen en Canonical-diensten) en de
deploymentuitbreidingen in `/etc/primous/network.d/deploy_<naam>.json`. De generator
bouwt daaruit één ruleset met default drop voor input, output en forward; het contract
staat in [INTERFACES.md](INTERFACES.md#netwerkbestemmingen-en-firewall-allowlist-eigenaar-allowlist-9).
Uitgaand verkeer is alleen mogelijk naar een set per bestemming, op protocol en poort, en
waar het beleid dat aangeeft alleen voor de dienstgebruiker (`meta skuid`, bijv.
`_apt`, `_chrony`, de resolver). Er is geen algemene HTTP(S)-regel; externe TCP/UDP 53 en
DoT buiten de DNS-module worden gelogd en geweigerd, ook bij IPv6.

**Dynamische bestemmingen (M9-1 t/m M9-3, voorzichtigste keuze).**

| Verkeer | Aanpak | Gedrag bij fouten |
| --- | --- | --- |
| DoT (TCP 853) | Statische, geverifieerde providerset uit `dns.json`; alleen de resolver-uid. Failover en failback van #17 vragen geen firewallwijziging | Onbekend adres: geblokkeerd |
| NTS-KE (TCP 4460), NTP (UDP 123) | Lege timeout-sets per bestemming, gevuld door de updater; alleen `_chrony` en alleen naar geleerde adressen (geen UDP 123 naar willekeurige bestemmingen) | Niet opgelost of verlopen: geblokkeerd; geen onbeveiligde fallback |
| APT, Pro, USG, ESM (TCP 443) | Lege timeout-sets per hostnaam, gevuld door de updater; geen Canonical-adresbereiken als vangnet | Niet opgelost of verlopen: geblokkeerd; de validatie meldt de fout |

De geplande updater (een systemd-oneshot, geen daemon) resolvet alleen hostnamen uit het
manifest (`firewall.py dynamic-sets`) via de lokale validerende resolver (DoT +
DNSSEC van #17), draait na de DNS-healthcheck, periodiek en vóór iedere APT-actie (ook
vóór de APT-acties van de USG-fix), en voegt met `firewall.py elements` alleen globale
unicastadressen toe, met een timeout tussen 15 minuten en 24 uur (TTL) en hoogstens 64
elementen per set. Hij wijzigt nooit regels, verwijdert bij resolutiefouten niets en logt
alleen setnamen, aantallen en fouten (geen DNS-queries). Verlopen elementen maken de
bestemming weer onbereikbaar (fail closed); lopende verbindingen blijven via conntrack
bestaan. Omdat het vervangen van de tabel de sets leegt, draait de updater direct na
iedere keer laden.

**Toepassen (gepland, rebasepunt #10).** De volgorde van `mod_firewall_apply` in de
strikte modus, met het contract van #10:

1. Genereren en `nft -c` (al in de preflight; een fout stopt de run vóór wijzigingen).
2. `backup_register firewall` voor de persistente bestanden en `backup_register_nft firewall`.
3. `rollback_arm 120 firewall`: herstel los van de sessie, ook als SSH wegvalt.
4. Atomair laden met één `nft -f` die alleen de tabel `inet filter` vervangt; daarna de
   updater.
5. Connectiviteitsvalidatie: DoT-query met DNSSEC via de resolver, NTS-synchronisatie,
   `apt-get update` via HTTPS, Pro-status, en negatieve controles (externe 53, DoT naar
   een niet-goedgekeurde server, willekeurige HTTPS) voor IPv4 en, waar geconfigureerd,
   IPv6.
6. Pas daarna de persistente configuratie met `atomic_write` en `nft -c` als
   validatiecommando, en `rollback_disarm`.
7. Bij iedere fout: `backup_restore firewall` (bestanden en actieve ruleset), status
   `failed`. Een herstart binnen de rollbacktermijn laadt nog de oude persistente
   configuratie. Offline herstel loopt via de herstel-CLI van #10.

Tot de strikte modus actief is, meldt de module `not_implemented` voor de strikte
firewall (plan en uitvoering), terwijl de overgangsfirewall wordt toegepast **(M9-11)**.

**USG en herhaalde uitvoering (B10).** USG verwijdert `ufw`, maakt `inet filter` alleen
aan als die ontbreekt en zet nergens een `drop`-beleid; de CIS-regel
`nftables_rules_permanent` schrijft de *actieve* ruleset naar `/etc/inet-filter.rules`
en voegt een include toe aan `/etc/nftables.conf`. Daarom:

- de firewallmodule draait na de USG-fix en schrijft beide bestanden bij iedere run
  opnieuw uit de bron; de validatie controleert dat ze exact overeenkomen met de
  Primous-configuratie (afwijking = kritieke fout) en dat alle drie de chains
  `policy drop` hebben;
- bij een herhaalde run blijft de strikte ruleset tijdens de USG-fix actief (een `drop` in
  één base chain is definitief, ook naast een `accept`-chain van USG; aanname, te
  verifiëren op VM #25); de updater vult
  vóór de fix de APT-sets, zodat USG zonder brede tijdelijke toegang werkt;
- of de strikte regels een eigen persistent pad krijgen naast `/etc/inet-filter.rules`
  is **(M9-10)**.

In de voorbereidende fase (`netprep`, #18) blijft de bestaande firewall staan; er komt
geen algemene tijdelijke internettoegang.

**Conflicten en buitensluiting (al actief in de preflight).** Een actieve `firewalld`
stopt de run vóór wijzigingen. Andere nftables-tabellen (bijv. Docker) worden gemeld: de
overgangsfirewall laadt met `flush ruleset` en verwijdert ze, de strikte firewall vervangt
alleen `inet filter`. Is SSH actief, dan volgt een waarschuwing: inkomend wordt standaard
geweigerd, dus een bestaande sessie blijft werken maar nieuwe inkomende verbindingen niet.

**Beperkingen (B8).** IP-filtering garandeert geen domein- of applicatie-isolatie:
gedeelde CDN- en Canonical-adressen bedienen ook andere diensten, en DoH naar een
toegestane HTTPS-bestemming is niet volledig uit te sluiten. Captive portals (aanmelden
via een browser) werken niet. Gebruikersapplicaties, browsers, de snap-store en andere
niet-noodzakelijke diensten (o.a. `motd-news`, telemetrie, keyservers) hebben geen
netwerktoegang; forward is dicht (Docker- en libvirt-NAT werken niet); ICMP echo is
geblokkeerd. Geweigerd verkeer staat met de prefixen `primous-drop-in`, `-fwd`, `-out` en
`-dns` beperkt (5 per minuut) in de kernellog. IPv4/IPv6-, DHCP-, route- en
interfaceconfiguratie blijven ongemoeid; de regels zijn voor beide adresfamilies
gelijkwaardig.

**Verificatie.** Endpoints en dienstgebruikers per ondersteunde Ubuntu-versie (B1), echte
DoT/DNSSEC, NTS, APT/ESM, failover en herstel na herstart worden geverifieerd op de
VM-infrastructuur van [#25](https://github.com/SpirosK13/Primous/issues/25); dat is nog
niet gebeurd.

#### Beslispunten firewall (#9)

- **(M9-1)** Dynamische bestemmingen: statische sets voor DoT, updater-sets met timeout
  voor hostnamen en dienstgebruikers waar mogelijk (advies A + C + E uit het
  vooronderzoek; was M2 en M-FW1). Geïmplementeerd in de generator; updater gepland.
- **(M9-2)** Geen Canonical-adresbereiken als vangnet voor TCP 443, alleen updater-sets
  (precies, maar gevoelig voor races tussen updater en APT; was M-FW2).
- **(M9-3)** UDP 123 alleen naar geleerde adressen van `_chrony`, niet naar iedere
  bestemming. Door NTS-serveronderhandeling (RFC 8915) kan het NTP-adres afwijken van de
  NTS-KE-naam; #18 moet die namen in `nts.json` opnemen of de updater moet de actieve
  chrony-bronnen leren (was M-FW3).
- **(M9-4)** Geen ICMP echo in of uit (was M-FW4).
- **(M9-5)** Alleen de eigen tabel `inet filter` vervangen; andere tabellen blijven en
  worden gemeld; `firewalld` blokkeert. Tabelnaam `inet filter` om de CIS-controles en
  `set_nftables_table` van USG te volgen, in plaats van een eigen naam (was M-FW5).
- **(M9-6)** Elementtimeout 15 minuten–24 uur, hoogstens 64 elementen per set;
  verversingsfrequentie van de updater (voorstel 5 minuten en vóór iedere APT-actie)
  (was M-FW6).
- **(M9-7)** DHCPv4/v6-clientverkeer altijd toegestaan (alleen clientpoorten en voor
  DHCPv6 alleen link-local/multicast) in plaats van alleen bij gedetecteerd gebruik.
- **(M9-8)** Ongeverifieerde bestemmingen (`"verified": false`) worden nu toegestaan en
  gemeld; alternatief: weigeren tot verificatie op VM #25.
- **(M9-9)** Inkomende deploymentuitbreidingen (bijv. SSH-beheer) staan niet in contract
  versie 1.
- **(M9-10)** Persistent pad van de strikte ruleset (in verband met
  `nftables_rules_permanent`, M7 uit het USG-onderzoek).
- **(M9-11)** Gedeeltelijk geïntegreerde module: de overgangsfirewall is `ok` en de
  strikte firewall wordt als `not_implemented` gemeld zonder de run te laten falen (zoals
  M5). Alternatief: een aparte geplande fase in de keten.
- **(M9-12)** `service_users` met `root` (bijv. de Pro-client) beperkt alleen tot de
  bestemming; per-unit-matching (`socket cgroupv2`) is een mogelijke verfijning.

### Buiten scope

Het toekomstige platform zelf, serverprofielen, andere distributies, een algemeen
back-upplatform, centrale logging, een permanente driftcorrectieservice, firmware-,
Secure Boot- en TPM-beheer, partitionering en algemeen netwerkinterfacebeheer. Zie
Epic #6 voor de volledige afbakening.
