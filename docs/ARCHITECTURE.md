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
> **Herstart en hervalidatie** ([#24](https://github.com/SpirosK13/Primous/issues/24))
> zijn voorbereid op een branch die op die van #7 voortbouwt (`--reboot`, `--revalidate`,
> marker en hervalidatiedienst; zie [Herstart en hervalidatie](#herstart-en-hervalidatie)).
> Dat is niet beschikbaar op `main` zolang die pull requests niet zijn gemerged.

## Huidige situatie

### Bestanden

| Pad | Rol |
| --- | --- |
| `bootstrap.sh` | Entrypoint en orchestrator: opties, initialisatie, de geordende keten, preflight, bevestiging, uitvoering en afronding. Bevat zelf geen implementatielogica van de stappen |
| `lib/core.sh` | Runtimecontext, uitvoerings-ID, exitcodes, terminaluitvoer, afgeschermde testhaken en controle van secretbestanden |
| `lib/lock.sh` | Lokale locking met `flock` (zie [Locking](#locking)) |
| `lib/pro.sh` | Alleen-lezende hulpfuncties voor Ubuntu Pro en USG en het vaste CIS-profiel |
| `lib/py/policy.py` | Strikte lezer van het centrale beleid in `policy/` (`python3 -I`) |
| `lib/py/revalidation.py` | Persistente hervalidatiemarker, deploymentblokkade en hulpfuncties voor herstartdetectie (#24, `python3 -I`) |
| `modules/<id>.sh` | Eén module per verantwoordelijkheid (zie [Modules](#modules)) |
| `policy/ubuntu-support.json` | Centrale lijst van Ubuntu LTS-versies (B1) |
| `policy/preflight.json` | Voorlopige preflight-grenswaarden voor vrije schijfruimte |
| `files/nftables/inet-filter.rules` | Firewallregels die na `usg fix` worden geïnstalleerd |
| `files/systemd/primous-revalidate.service` | Sjabloon van de eenmalige hervalidatiedienst na herstart (#24) |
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

| Volgorde | ID | Type | Eigenaar | Standaard | `--audit-only` | `--revalidate` |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | `config` | gepland | [#14](https://github.com/SpirosK13/Primous/issues/14) | `not_implemented` | — | — |
| 2 | `preflight` | module | #7 | ja | ja | `validate` |
| 3 | `backup` | gepland | [#10](https://github.com/SpirosK13/Primous/issues/10) | `not_implemented` | — | — |
| 4 | `netprep` | gepland | [#18](https://github.com/SpirosK13/Primous/issues/18) | `not_implemented` | — | — |
| 5 | `pro` | module | #7 | ja | ja | `validate` |
| 6 | `packages` | module | #7 | ja | ja | `validate` |
| 7 | `usg` | module | [#8](https://github.com/SpirosK13/Primous/issues/8) | ja | ja | `validate` |
| 8 | `cis` | module | #8 | ja | — | `validate` |
| 9 | `cis_baseline` | gepland | #8 | `not_implemented` | — | — |
| 10–15 | `locale`, `fqdn`, `dns`, `nts`, `apt_sources`, `auto_updates` | gepland | #15, #16, #17, #18, #21, #22 | `not_implemented` | — | — |
| 16 | `firewall` | module | [#9](https://github.com/SpirosK13/Primous/issues/9) | ja | — | `validate` |
| 17–18 | `password`, `luks` | gepland | [#19](https://github.com/SpirosK13/Primous/issues/19), [#20](https://github.com/SpirosK13/Primous/issues/20) | `not_implemented` | — | — |
| 19 | `cis_audit` | module | #8 | ja | ja | — |
| 20 | `cis_postboot` | gepland (post-reboot-CIS-audit via de herauditinterface) | #8 | — | — | `not_implemented` |
| 21–22 | `validation`, `report` | gepland | #23, [#11](https://github.com/SpirosK13/Primous/issues/11) | `not_implemented` | — | `validation`: `not_implemented` |
| 23 | `reboot` | module (afrondingshook, ook bij `--module`) | [#24](https://github.com/SpirosK13/Primous/issues/24) | ja | ja | `validate` |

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
| `reboot` | Herstartbehoefte bepalen en melden, alleen met `--reboot` herstarten, marker en hervalidatiedienst; zie [Herstart en hervalidatie](#herstart-en-hervalidatie) | — | #24 |

`./bootstrap.sh --list-modules` toont dezelfde lijst (zonder root). De functies, de
foutafhandeling en de testbaarheid volgen het
[modulecontract](INTERFACES.md#modulecontract-eigenaar-7).

### Modi

| Modus | Optie | Wat | Telt als volledige bootstrap |
| --- | --- | --- | --- |
| `full` | (standaard) | De volledige verplichte keten | Nooit zolang er geplande fasen zijn |
| `module` | `--module ID` | Precies één module, na de preflight van die module en de `validate` van alle vereiste modules; daarna de afrondingshook `reboot`. Ontbreekt een vereiste, dan stopt de run zonder wijzigingen (exitcode 3) | Nee |
| `audit-only` | `--audit-only` | Diagnostisch, zie hieronder | Nee |
| `revalidate` | `--revalidate [--retry]` | Eenmalige hervalidatie na een herstart: alleen de `validate`-functies uit de kolom `--revalidate` van de keten, geen wijzigingen aan het systeem, nooit een herstart (#24) | Nee; bepaalt alleen of de herstartblokkade vervalt |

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

### Herstart en hervalidatie

> **Voorbereid voor [#24](https://github.com/SpirosK13/Primous/issues/24); niet op `main`.**
> Het contract staat in [INTERFACES.md](INTERFACES.md#validatie-en-eindstatus-eigenaar-23-herstart-24).

**Herstartbehoefte.** De afrondingshook `reboot` verzamelt alle redenen:

1. eigen redenen van modules (`core_reboot_reason`, bijvoorbeeld `usg fix`);
2. `/run/reboot-required` en `/var/run/reboot-required`, met de pakketnamen uit `.pkgs`
   (alleen geldige pakketnamen, maximaal 20);
3. kernel en processormicrocode via `needrestart -b -r l` (batchmodus: toont alleen en
   herstart nooit iets). Zonder `needrestart` vergelijkt Primous de actieve kernel met de
   nieuwste `/boot/vmlinuz-*`. Een onbekende kernelstatus telt als herstartbehoefte (fail
   closed, M24-2).

Diensten met verouderde bibliotheken (`NEEDRESTART-SVC`) worden alleen als waarschuwing
gemeld en nooit herstart (M24-3).

**Toestemming.** Zonder `--reboot` wordt nooit herstart, ook niet met `--yes`; er volgt
een melding met de redenen. `--reboot` is alleen toegestaan bij een volledige uitvoering
(anders exitcode 2) en staat dan in het bevestigingsoverzicht. Er wordt ook interactief
niet om een herstart gevraagd (M24-1). Automatische herstarts door beveiligingsupdates
worden uitgeschakeld via unattended-upgrades (gepland, eigenaar
[#22](https://github.com/SpirosK13/Primous/issues/22)).

**Volledige uitvoering met herstartbehoefte** (in deze volgorde):

1. melding met de redenen; status `reboot_required` (via het JSON-rapport van #11 zodra
   dat is geïntegreerd; tot dan meldt de hook `not_implemented` voor het rapport);
2. marker `/var/lib/primous/pending-revalidation` (JSON, `0600`, map `0700`) met alleen
   niet-vertrouwelijke gegevens: run-ID, tijdstippen, boot-ID vóór de herstart, redenen,
   of `--reboot` is gegeven, pogingenteller, status (`pending`, `running`, `failed`) en
   een korte toelichting;
3. de eenmalige dienst `primous-revalidate.service` (`Type=oneshot`,
   `ConditionPathExists=` op de marker, na `network-online.target`, `time-sync.target` en
   `nftables.service`; geen automatische herhaling) wordt geschreven en ingeschakeld.
   Een rootdienst voert alleen code uit een installatiemap uit die volledig van root is en
   nergens schrijfbaar voor anderen (ook niet via een bovenliggende map; een map met
   sticky bit zoals `/tmp` is toegestaan). Anders wordt de dienst niet ingericht en meldt
   Primous de handmatige route `sudo <map>/bootstrap.sh --revalidate` (M24-4);
4. met `--reboot`: na de samenvatting en het vrijgeven van de lock worden de tijdelijke
   bestanden opgeruimd. Staat er daarna nog iets anders dan een lockbestand in
   `/run/primous` (bijv. een Pro-attach-configuratie), dan wordt **niet** herstart
   (exitcode 1). Anders volgt `systemctl reboot`; mislukt dat, dan exitcode 1 en de
   marker blijft staan.

Een mislukte uitvoering herstart nooit. Bij `--module` en `--audit-only` wordt alleen
gemeld; er komt geen marker en geen dienst (M24-5). Een volledige uitvoering zonder
herstartbehoefte verwijdert een eerdere marker met status `failed`.

**Blokkade.** Zolang de marker `pending` of `running` is, weigert iedere nieuwe
uitvoering (ook `--module`) in de preflight met exitcode 3. Een ongeldige of onveilige
marker (verkeerde eigenaar of rechten, symlink, onbekende sleutels) blokkeert ook.
Deployment is geblokkeerd zolang er een marker is;
dan geeft `python3 -I lib/py/revalidation.py --state-dir /var/lib/primous gate` een
exitcode ongelijk aan 0. De volledige deploymentgereedheid (status `validated` en actuele
hercontrole) is eigendom van [#23](https://github.com/SpirosK13/Primous/issues/23).

**Hervalidatie (`--revalidate`).** De dienst start na iedere herstart, ook na een
handmatige; bij LUKS pas nadat het systeemvolume op de console is ontgrendeld. Primous
omzeilt dat nooit en meldt het vóór de herstart als `/etc/crypttab` vermeldingen heeft.
Werking:

1. de lock `primous` niet-blokkerend; bezet: exitcode 4, marker ongewijzigd;
2. geen marker: niets te doen (exitcode 0). Zelfde boot-ID als vóór de herstart: er is
   nog niet herstart (exitcode 3, marker ongewijzigd);
3. lusbeveiliging: de poging wordt vóór de validatie vastgelegd (pogingen + 1, status
   `running`). Is er al een poging geweest (status `running` of `failed`), dan volgt geen
   nieuwe automatische poging: de marker wordt `failed` en de uitvoering stopt met
   exitcode 1;
4. de `validate`-functies van de modules uit de keten, elk als afzonderlijk proces zodat
   een mislukking zichtbaar blijft, plus de post-reboot-CIS-audit van #8 (`cis_postboot`)
   en de eindvalidatie van #23 (`validation`). Die laatste twee zijn nog niet
   geïntegreerd en melden `not_implemented`;
5. alleen als alles is geslaagd en niets `not_implemented` is, wordt de marker verwijderd;
   anders krijgt hij status `failed` met de mislukte en ontbrekende stappen, blijft
   deployment geblokkeerd en eindigt de dienst met exitcode 1 (zichtbaar als mislukte
   unit). Is na de herstart nog steeds een herstart nodig, dan is dat een kritieke fout;
   er wordt nooit opnieuw automatisch herstart.

Zolang #23 en de herauditinterface van #8 ontbreken, eindigt iedere hervalidatie dus met
`failed`. Dat is bedoeld: `validated` kan pas na een volledige, geslaagde hervalidatie.

**Handmatige herstelroute.**

1. Bekijk de oorzaak: `sudo journalctl -u primous-revalidate.service`, de uitvoer van de
   laatste uitvoering en het veld `detail` in `/var/lib/primous/pending-revalidation`.
2. Herstel de oorzaak (bijvoorbeeld netwerk, tijd of een mislukte dienst).
3. Probeer de hervalidatie opnieuw met `sudo ./bootstrap.sh --revalidate --retry` (ook dan
   alleen na een herstart sinds de oorspronkelijke uitvoering), of voer een nieuwe
   volledige uitvoering uit (`sudo ./bootstrap.sh`); die mag na een mislukte hervalidatie
   wel starten en legt zo nodig een nieuwe marker vast.
4. Staat de marker op `pending` en is er nog niet herstart: herstart het systeem
   (`sudo systemctl reboot`). De hervalidatie volgt automatisch, of handmatig met
   `sudo ./bootstrap.sh --revalidate` als de dienst niet kon worden ingericht.
5. Een ongeldige of onveilige marker wordt nooit automatisch verwijderd. Controleer hem en
   verwijder hem alleen bewust; voer daarna een volledige uitvoering uit.

**Beslispunten (M) van #24.**

- **M24-1** Geen interactieve herstartvraag: alleen `--reboot` geeft toestemming.
  Alternatief: interactief vragen (standaard "nee").
- **M24-2** Onbekende kernelstatus (needrestart `KSTA=0`, mislukte detectie) telt als
  herstartbehoefte (fail closed). Alternatief: alleen een waarschuwing.
- **M24-3** Diensten met verouderde bibliotheken worden alleen gemeld, niet herstart.
- **M24-4** Installatiemap van de rootdienst: alleen een volledig root-only map; een
  checkout in een gebruikersmap krijgt geen dienst (handmatige route). Alternatief: een
  vaste installatie in bijv. `/usr/local/lib/primous` (vraagt een installatiebesluit).
- **M24-5** `--reboot` alleen bij een volledige uitvoering; `--module` en `--audit-only`
  leggen geen hervalidatie vast.
- **M24-6** Eén automatische hervalidatiepoging; daarna alleen de handmatige route
  `--revalidate --retry` of een nieuwe volledige uitvoering. Wachttijden voor NTS/DNS
  binnen de hervalidatie komen uit de validatie van #18/#23.
- **M24-7** Moment van de post-reboot-CIS-audit ten opzichte van de baseline-audit van
  #8 (zie ook de beslispunten van #8).
- **M24-8** Een nieuwe volledige uitvoering mag een marker met status `failed`
  vervangen; een open marker (`pending`/`running`) blokkeert altijd.
- **M24-9** Het rapport van de hervalidatie: het schema van #11 kent geen modus
  `revalidate` en `validated` vereist `mode=full`. Voorstel: een eigen rapport per
  hervalidatie met de sectie `revalidation` (verwijzing naar het oorspronkelijke run-ID),
  of uitbreiding van het schema; besluit bij de integratie met #11.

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
