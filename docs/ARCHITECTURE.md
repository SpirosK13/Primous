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
in de huidige versie **niet** aanwezig.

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
| B2 | semantic-release zonder commits naar `main`, uitsluitend met `GITHUB_TOKEN`; Git-tags gezaghebbend; GitHub Releases; distributiearchief met `VERSION`; releasebeveiliging volgens de besluiten M1–M4 (zie [Releasebeveiliging](#releasebeveiliging-b2-besluiten-m1m4)) | #4, #5 |
| B3 | Afzonderlijke geautomatiseerde VM-acceptatietestinfrastructuur | #25 |
| B4 | Eén eigenaar per verantwoordelijkheid (zie hieronder) | alle |
| B5 | Veilige initiële klokcorrectie zonder onbeveiligde NTP of versoepelde TLS | #18 |
| B6 | Onafhankelijke lokale DNSSEC-validatie, DNS over TLS, geen filtering | #17 |
| B7 | Ubuntu Pro in CI alleen via GitHub Secrets op vertrouwde code | #25 |
| B8 | Geen algemeen internetverkeer; default deny voor input, output en forward | #9 |
| B9 | JSON-configuratie (`/etc/primous/bootstrap.json`), parser `python3 -I` | #14 |
| B10 | Volledige USG-fix bij iedere volledige run, vóór de Primous-configuratie | #8 |

De volledige tekst van de besluiten staat in Epic #6.

### Releasebeveiliging (B2, besluiten M1–M4)

De maintainer heeft op 2026-12-08 de besluiten M1–M4 genomen. Ze vullen B2 aan en gaan
voor bij eerdere voorstellen over releasebeveiliging. De onderbouwing en de
reviewhistorie staan in [#4](https://github.com/SpirosK13/Primous/issues/4),
[#5](https://github.com/SpirosK13/Primous/issues/5), PR
[#29](https://github.com/SpirosK13/Primous/pull/29) en PR
[#30](https://github.com/SpirosK13/Primous/pull/30).

| Besluit | Inhoud |
| --- | --- |
| M1 | Environment `ubuntu-pro`: alleen deploymentbranch `main`, geen tags, geen bypass voor admins; `PRO_TOKEN` alleen als environment-secret |
| M2.1 | Alleen `GITHUB_TOKEN` voor releaseautomatisering: geen PAT, GitHub App, deploy key, aanvullende OIDC-identiteit of Ruleset-bypass |
| M2.2 | Tag-Ruleset `refs/tags/v*` blokkeert wijzigen, verwijderen en force push, zonder bypass en zonder *Restrict creations*; restrisico geaccepteerd |
| M3 | Basisvalidatie van de vorige release vóór iedere publicatie; geen historische herkomstvalidatie bij een complete release |
| M4 | Geen immutable releases, geen attestations, geen OIDC; SHA-256 en handmatig herstel blijven |

**Exclusieve tagcreatie is niet afgedwongen.** Het oorspronkelijke requirement was dat
alleen het releasemechanisme `v*`-tags kan aanmaken. Het onderzoek in PR #30 toonde aan
dat dit in deze repository (persoonlijk account) niet samengaat met uitsluitend
`GITHUB_TOKEN`:

- een bypass voor de GitHub Actions-integratie wordt door GitHub geweigerd;
- een bypass voor de gebruiker `github-actions[bot]` of de rol *Write* laat
  `GITHUB_TOKEN` niet door;
- zonder *Restrict creations* kan iedere job met `contents: write` een tag maken.

Dat is een aangetoonde platformbeperking binnen de geteste configuratie. De afwijking
van het requirement is een expliciet goedgekeurde risicoacceptatie (M2.2), geen
technisch gerealiseerde preventie.

#### Technisch afgedwongen

Door GitHub-instellingen (live op `main`):

- de Ruleset `tags` blokkeert wijzigen, verwijderen en force push van `v*`-tags, zonder
  bypass;
- de Ruleset `main` vereist een PR (squash, lineaire historie) met verplichte checks,
  zonder bypass;
- de environment `ubuntu-pro` geeft `PRO_TOKEN` alleen aan jobs op `main`, ook niet aan
  admins;
- `GITHUB_TOKEN` heeft standaard alleen leesrechten (repository-instelling).

Door de workflow *Release* (PR #29). Dit geldt alleen voor publicaties via dat
geautoriseerde proces:

- de releasegate: de exacte kop van `main`, vereiste checks op die SHA uit de verwachte
  workflows, gecontroleerde herkomst, CIS-acceptatie bij hardeningwijzigingen;
- het versiebeleid en een late controle dat `main` niet veranderd is;
- de controle van de assets vóór de tag en release ontstaan (R19);
- de blokkade bij een onvolledige of afwijkende vorige release;
- herstel alleen door de maintainer, vanaf `main`, gebonden aan tag en SHA, standaard
  als dry-run.

#### Beleidsmatig voorgeschreven

- Releases en `v*`-tags ontstaan alleen via semantic-release in de workflow *Release*.
- Alleen `GITHUB_TOKEN`; geen aanvullende credentials en geen brede bypasses.
- `contents: write` alleen in de jobs `release` en `herstel`. Een statische test bewaakt
  dat in de beoordeelde code. Een workflow op een nog niet beoordeelde branch kan er niet
  technisch van worden weerhouden.
- Herstel alleen na expliciete toestemming van de maintainer, met historische
  versievalidatie en historische releasegate.

#### Detectieve controles

- Vóór iedere volgende publicatie controleert `release/recover.mjs check` de vorige
  release (de hoogste `vX.Y.Z` in de historie van de te publiceren commit; andere tags
  niet):
  - geldige tag;
  - tag resolveert naar een commit;
  - beide assets aanwezig, volledig geüpload en niet dubbel;
  - inhoud byte voor byte gelijk aan het reproduceerbaar herbouwde archief van de tag
    (dus ook `VERSION` en SHA-256).

  Bij een afwijking faalt de controle dicht. De handmatige release `v0.1.0` is
  uitgezonderd.
- De handmatige, alleen-lezende Ruleset-controle
  [`scripts/check_rulesets.py`](../scripts/check_rulesets.py) tegen
  [`.github/rulesets/`](../.github/rulesets/).

Er is bewust geen aparte monitoringworkflow, periodieke controle of waarschuwing (M2.2).

#### Geaccepteerde restrisico's

Zie [SECURITY.md](../SECURITY.md#releasebeveiliging-en-geaccepteerde-restrisicos).

#### Niet geïmplementeerd (bewust)

*Restrict creations* op `v*`-tags, aanvullende releasecredentials (PAT, GitHub App,
deploy key), Ruleset-bypasses, immutable releases, artifact- en
build-provenance-attestations, OIDC (`id-token: write`, `attestations: write`), een
monitoringworkflow, controle van release-auteur of asset-uploader, de historische
releasegate bij een complete vorige release en automatisch herstel.

#### Stand van invoering

| Onderdeel | `main` (2026-12-08) | PR #29 | PR #30 | Na integratie |
| --- | --- | --- | --- | --- |
| Ruleset `tags` | actief volgens M2.2 | — | gewenste toestand als code, controle | ongewijzigd |
| Ruleset `main` | actief; zonder `release-policy` en zonder vaste bron bij 5 checks | — | gewenste toestand: 7 checks, bron GitHub Actions | maintainer past toe |
| Environment `ubuntu-pro` | volgens M1 | CIS-workflow gebruikt hem | — | positieve test na merge, met toestemming |
| Releaseautomatisering | geen (`v0.1.0` is handmatig) | semantic-release, gate, basisvalidatie, R19, herstel | — | eerste automatische release na merge |
| Actions-instellingen | standaard alleen lezen, PR-goedkeuring uit; geverifieerde makers toegestaan, SHA-pinning niet afgedwongen | — | gewenste instellingen gedocumenteerd ([onderzoek, §10](research/release-tagbescherming.md#10-actions-beleid-gelezen-op-2026-12-08)) | maintainer past toe; SHA-pinning pas na PR #29 |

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
