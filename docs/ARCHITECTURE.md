# Architectuur

Dit document beschrijft eerst de **huidige situatie** (wat nu in de repository werkt) en
daarna de **doelarchitectuur** (goedgekeurd, nog niet gerealiseerd). De gezaghebbende
requirements en besluiten staan in Epic [#6](https://github.com/SpirosK13/Primous/issues/6)
en de bijbehorende issues; dit document verwijst ernaar en herhaalt ze niet volledig.

## Huidige situatie

### Bestanden

| Pad | Rol |
| --- | --- |
| `bootstrap.sh` | Eén script dat alle stappen uitvoert |
| `files/nftables/inet-filter.rules` | Firewallregels die na `usg fix` worden geïnstalleerd |
| `tests/` | Unittests (bats), mocks en een CIS-controle voor de firewallregels |
| `scripts/` | Ontwikkel- en releasetooling: documentatiecontroles, versiebeleid, releasegate en het bouwen van het distributiearchief |
| `release/`, `.releaserc.json` | Configuratie en plugin voor semantic-release (versiebeleid, release notes, archief) en het herstel van een onvolledige release |
| `.github/workflows/` | CI, Commitlint, documentatie, versiebeleid, handmatige CIS-integratietest en release |

Er is geen `VERSION`-bestand in de repository: versies komen uit de Git-tags. Het
officiële distributiearchief bij iedere GitHub Release bevat een gegenereerd `VERSION`
en alleen de runtimebestanden (geen tests of tooling, zie `.gitattributes`). Zie
[CONTRIBUTING.md](../CONTRIBUTING.md#versiebeheer).

### Uitvoering van `bootstrap.sh`

1. **Opties verwerken** zonder root; `--help` en `--version` stoppen hier. `--version`
   leest de versie uit de Git-tags (in een checkout) of uit `VERSION` (in het
   distributiearchief). Daarna vraagt het script zelf om sudo.
2. **Voorbereiding CIS** (niet bij `--skip-cis`): Ubuntu-versie controleren (nu 20.04,
   22.04 en 24.04), het commando `pro` controleren, zo nodig koppelen aan Ubuntu Pro
   (browser, token of `--pro-token-file`) en om bevestiging vragen (niet bij `--yes`).
   Zonder terminal en zonder `--yes` stopt het script.
3. **Systeem bijwerken**: `apt-get update`, `upgrade`, `dist-upgrade` en
   `autoremove --purge`.
4. **CIS Level 1 Workstation** (niet bij `--skip-cis`): `pro enable usg`, `usg` installeren,
   `usg fix cis_level1_workstation` (niet bij `--audit-only`), firewall op standaard
   weigeren zetten met syntaxcontrole, back-up en terugzetten bij een fout, en
   `usg audit` met validatie van het XCCDF-rapport.
5. **Afronden**: melden of een herstart nodig is.

Logging naar bestand, configuratiebestanden, locking, driftcorrectie en eindvalidatie zijn
in de huidige versie **niet** aanwezig. Voor logging en het JSON-rapport zijn bibliotheken
voorbereid die `bootstrap.sh` nog niet gebruikt; zie
[Logging en rapportage (#11)](#logging-en-rapportage-11).

### Testhaken

Variabelen die met `PRIMOUS_TEST_` beginnen, maken unittests mogelijk zonder echte
systeemcommando's (bijv. een ander `os-release`-bestand of andere doelmappen).

**Bekende beperking:** `bootstrap.sh` zelf schermt deze testhaken niet af. Bij een
standaard sudo-configuratie (`env_reset`) worden ze bij de rechtenverhoging gewist, maar
dat is niet gegarandeerd: ze blijven werken bij directe uitvoering als root, bij een
afwijkende sudo-configuratie (bijv. `env_keep`, `SETENV` of `sudo -E`) en wanneer het
script als root wordt gestart met deze variabelen al gezet. Voer `bootstrap.sh` daarom
nooit uit met `PRIMOUS_TEST_`-variabelen in de omgeving. De technische isolatie van
testhaken van normale rootuitvoering is onderdeel van issue
[#7](https://github.com/SpirosK13/Primous/issues/7).

## Doelarchitectuur

> **Gepland.** Alles in deze sectie is goedgekeurd maar nog niet geïmplementeerd. De
> realisatie loopt via de Sub-issues van Epic [#6](https://github.com/SpirosK13/Primous/issues/6).

Primous groeit van één script naar een modulair, maximaal beveiligd
provisioningframework voor Ubuntu LTS-werkstations. `bootstrap.sh` wordt de centrale
orchestrator; alle functionaliteit komt in afgebakende, afzonderlijk testbare modules.
Standaard draait de volledige verplichte keten; een expliciete optie start precies één
module voor onderhoud of diagnose, wat nooit als volledig gevalideerde bootstrap telt.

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

### Logging en rapportage (#11)

> **Voorbereid, niet beschikbaar op `main`.** De bibliotheken staan op de voorbereidende
> branch van [#11](https://github.com/SpirosK13/Primous/issues/11) en worden nog niet door
> `bootstrap.sh` aangeroepen; de integratie in de orchestrator volgt via
> [#7](https://github.com/SpirosK13/Primous/issues/7). De contracten staan in
> [INTERFACES.md](INTERFACES.md#logging-eigenaar-11).

| Pad | Rol |
| --- | --- |
| `lib/log.sh` | Logging per uitvoering naar `/var/log/primous/<run-id>.log` (UTC ISO 8601, INFO/WARN/ERROR), begrijpelijke terminaluitvoer en redactie van secrets, ook in subprocess-uitvoer |
| `lib/py/report.py` | Werkbestand en JSON-eindrapport `/var/log/primous/<run-id>.json`, ook na fouten; bewaakt het statuscontract |
| `policy/report.schema.json` | Geversioneerd rapportschema met uitbreidingspunt `sections.<module>` |
| `files/retention/primous-log-retention.py` | Bewaarbeleid (voorlopig 90 dagen) |
| `files/systemd/primous-log-retention.{service,timer}` | Dagelijkse, afgeschermde uitvoering van het bewaarbeleid |

Samenhang: de orchestrator (#7) maakt het run-ID (`log_new_run_id`), start `log_init` en
`report.py init`, registreert per module stappen en controles en roept aan het einde, ook
na een fout, `report.py finalize` aan. De eindstatus komt van #23 en #24; #11 levert het
schema en weigert inconsistente statussen (fail closed). Toekomstige deployscripts
gebruiken dezelfde interface (gepland, zie
[INTERFACES.md](INTERFACES.md#herbruikbare-interface-voor-deployscripts-gepland)).

**Bewaarbeleid: validatie en afwijkingen.** De voorlopige standaard van 90 dagen is
uitvoerbaar met een eigen opruimscript plus systemd-timer. Onderzochte alternatieven:

- *logrotate* (dagelijks al actief op Ubuntu) is afgewezen: Primous schrijft per uitvoering
  een nieuw bestand in plaats van één groeiend log. Met `rotate 0` en `minage 90`
  verwijdert logrotate een nieuw bestand pas na de eerste registratie in zijn statusbestand,
  en `logrotate -f` (handmatig forceren) negeert `minage` en verwijdert dan álle logs en
  rapporten. Lokaal vastgesteld met logrotate 3.21.0 (Ubuntu 24.04).
- *systemd-tmpfiles* (`d /var/log/primous 0700 root root 90d`) is afgewezen: de leeftijd
  telt standaard ook toegangstijd en ctime mee (lezen of `chmod` verlengt de
  bewaartermijn) en tmpfiles ruimt ook onbekende bestanden in de map op.

Afwijkingen van precies 90 dagen, bewust aan de veilige kant: de leeftijd is de
wijzigingstijd (een werkmap telt vanaf haar jongste bestand); de timer heeft tot een uur
willekeurige vertraging en loopt na een gemiste dag bij de volgende start in
(`Persistent=true`); bestanden met een wijzigingstijd in de toekomst, symlinks, bestanden
van een andere eigenaar, werkmappen met onbekende inhoud en de lopende uitvoering blijven
staan; bij te ruime maprechten verwijdert het script niets. De leeftijd hangt af van de
systeemklok: een klok die te ver vooruit staat, kan logs te vroeg verwijderen. De dienst
start daarom na `time-sync.target`; de betrouwbare klok zelf is eigendom van #18 (B5).
Gevalideerd met unittests en `systemd-analyze verify`; de installatie en een echte
timerrun op een VM volgen met de integratie (#7) en de VM-acceptatie (#25, #13).

### Buiten scope

Het toekomstige platform zelf, serverprofielen, andere distributies, een algemeen
back-upplatform, centrale logging, een permanente driftcorrectieservice, firmware-,
Secure Boot- en TPM-beheer, partitionering en algemeen netwerkinterfacebeheer. Zie
Epic #6 voor de volledige afbakening.
