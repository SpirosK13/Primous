# Primous

Scripts om een Ubuntu-werkstation veilig op te zetten en bij te werken.

> **Status:** Primous is in ontwikkeling (`0.x`). Dit document beschrijft wat
> nu werkt. De geplande doelarchitectuur (een modulair, maximaal beveiligd
> provisioningframework) staat in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#doelarchitectuur)
> en in Epic [#6](https://github.com/SpirosK13/Primous/issues/6); die
> functionaliteit is nog **niet** beschikbaar.

## Scripts

| Script | Wat het doet |
| --- | --- |
| `bootstrap.sh` | Centrale orchestrator: controleert het systeem, vraagt één bevestiging, koppelt zo nodig Ubuntu Pro, werkt het systeem bij (`apt update`, `upgrade`, `dist-upgrade`, `autoremove --purge`) en past daarna CIS Level 1 Workstation toe via de Ubuntu Security Guide. Vraagt zelf om sudo en meldt of een herstart nodig is. De stappen staan in afzonderlijke modules; zie [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#huidige-situatie). |

## Installatie

Iedere release op [GitHub Releases](https://github.com/SpirosK13/Primous/releases)
(vanaf de eerste automatische release na `0.1.0`) bevat het distributiearchief
`primous-X.Y.Z.tar.gz` met een SHA-256-controlesom:

```bash
sha256sum -c primous-X.Y.Z.tar.gz.sha256
tar -xzf primous-X.Y.Z.tar.gz
cd primous-X.Y.Z
```

Een Git-checkout werkt ook; `--version` toont dan alleen op een schone checkout van een
release-tag een releasenummer en anders `ontwikkelversie (...)`.

## Gebruik

```bash
./bootstrap.sh                   # volledige keten: Pro, updates, CIS Level 1 Workstation (vraagt bevestiging)
./bootstrap.sh --yes             # zonder bevestiging (bijv. bij automatisering); controles blijven actief
./bootstrap.sh --audit-only      # diagnose: Pro, updates en USG installeren, alleen CIS-controle, geen hardening
./bootstrap.sh --module packages # precies één module (hier: alleen de apt-updates)
./bootstrap.sh --module preflight  # alleen de systeemcontroles, wijzigt niets
./bootstrap.sh --pro-token-file /root/pro-token   # Ubuntu Pro koppelen zonder vragen
./bootstrap.sh --list-modules    # modules en vereisten tonen (zonder root)
./bootstrap.sh --version         # versie tonen (zonder root)
./bootstrap.sh --help            # hulp tonen (zonder root)
```

Vóór iedere wijziging controleert het script het systeem (preflight) en toont het één
overzicht van de beoogde wijzigingen met één bevestiging. Wijs je die af, dan verandert er
niets. `--module` en `--audit-only` gelden nooit als volledige bootstrap. `--skip-cis` is
verouderd en niet bedoeld voor normaal gebruik; het doet hetzelfde als
`--module packages`.

| Exitcode | Betekenis |
| --- | --- |
| 0 | Uitgevoerd, of bevestiging afgewezen (niets gewijzigd) |
| 1 | Fout tijdens de uitvoering; de run is gestopt |
| 2 | Ongeldig gebruik, of bevestiging nodig zonder terminal en zonder `--yes` (niets gewijzigd) |
| 3 | Geweigerd in de preflight (niets gewijzigd) |
| 4 | Er is al een andere Primous-uitvoering actief (niets gewijzigd) |

Zolang nog niet alle fasen van de doelarchitectuur zijn geïmplementeerd, meldt een
volledige run welke fasen `not_implemented` zijn en geldt die run niet als gevalideerde
bootstrap.

## CIS Level 1 Workstation

De hardening gebruikt de officiële route van Canonical: de
[Ubuntu Security Guide (USG)](https://ubuntu.com/security/certifications/docs/usg),
onderdeel van Ubuntu Pro.

### Vereisten

- Ubuntu 22.04 of 24.04 LTS, volgens de centrale lijst
  [`policy/ubuntu-support.json`](policy/ubuntu-support.json) (besluit B1). Andere versies,
  ook 20.04 (uitgesloten) en 26.04 (kandidaat, nog niet geverifieerd), worden vóór iedere
  wijziging geweigerd.
- Voldoende vrije schijfruimte (voorlopige grenzen in
  [`policy/preflight.json`](policy/preflight.json)) en een consistente pakketstatus
  (`dpkg --audit`).
- Ubuntu Pro (gratis voor persoonlijk gebruik op maximaal 5 machines). Een bestaande
  koppeling wordt hergebruikt. Is het systeem nog niet gekoppeld, dan helpt het script
  daarbij, na de bevestiging:
  - interactief: kiezen tussen koppelen via de browser (code voor ubuntu.com/pro/attach),
    een token invoeren (wordt niet getoond) of stoppen;
  - automatisch: `--pro-token-file FILE` met alleen het token erin. Het bestand moet van
    root zijn, rechten `600` of `400` hebben en geen symlink zijn, bijvoorbeeld
    `sudo sh -c 'umask 077 && cat > /root/pro-token'` (plak het token en sluit af met
    Ctrl-D). Bewaar het buiten deze repository.

  Zonder koppeling, zonder terminal en zonder tokenbestand stopt het script in de
  preflight.

### Wat het script doet

Vóór iedere wijziging controleert het script Ubuntu, de schijfruimte, de pakketstatus en
Ubuntu Pro en vraagt het om bevestiging. Daarna koppelt het zo nodig Ubuntu Pro en volgen
de updates en:

1. `pro enable usg` (als dat nog niet aan staat)
2. `apt install usg`
3. `usg fix cis_level1_workstation` (zonder tailoring, bij iedere volledige run)
4. baseline-audit: `usg audit cis_level1_workstation` direct na de hardening
5. firewall instellen op standaard weigeren (zie hieronder)
6. eindaudit: opnieuw `usg audit`, vergeleken per regel met de baseline

Iedere audit schrijft naar een eigen map per uitvoering en fase,
`/var/lib/primous/cis/<uitvoerings-ID>/<fase>/` (alleen leesbaar voor root). Het script
gebruikt de exitcode van `usg` niet als uitslag, maar leest zelf het XML-rapport (XCCDF) en
controleert dat het bij deze uitvoering, het vaste profiel en dit systeem hoort en
volledig is. Het toont per audit hoeveel regels geslaagd, niet geslaagd, niet van
toepassing en niet beoordeeld zijn, en na de eindaudit de vergelijking met de baseline
(onbedoelde regressies, verbeteringen, bestaande en bewuste afwijkingen). Niet-geslaagde
regels en regressies geven een waarschuwing (exitcode 0). Een ontbrekend, oud, verkeerd,
afgebroken of onvolledig rapport, of een mislukte `usg fix`, stopt het script met een
fout. De precieze criteria staan in
[docs/INTERFACES.md](docs/INTERFACES.md#cis-audit-en-auditvergelijking-eigenaar-8).

### Firewall: standaard weigeren

USG voert de CIS-regel `nftables_ensure_default_deny_policy` bewust niet uit, omdat je
jezelf op afstand kunt buitensluiten. Op een werkstation is dat veilig, dus `bootstrap.sh`
doet het na `usg fix` zelf (niet bij `--audit-only`):

- installeert [`files/nftables/inet-filter.rules`](files/nftables/inet-filter.rules) als
  `/etc/inet-filter.rules` en maakt `/etc/nftables.conf` die alleen dat bestand laadt;
- **inkomend**: alleen antwoorden op eigen verbindingen, loopback, ICMP-foutmeldingen,
  IPv6 neighbor discovery en DHCPv6; al het andere wordt geweigerd;
- **uitgaand**: `policy drop` volgens CIS, maar alle nieuwe verbindingen zijn toegestaan
  (strikt uitgaand beleid volgt in [#9](https://github.com/SpirosK13/Primous/issues/9));
- **forward**: geweigerd (Docker, libvirt-NAT en dergelijke werken dan niet);
- controleert eerst de syntax (`nft -c`), bewaart de oude bestanden met het achtervoegsel
  `.primous-bak-<tijd>`, zet ze terug als het laden mislukt, en controleert daarna dat
  `policy drop` actief is.

Wil je een inkomende poort openzetten, pas dan `files/nftables/inet-filter.rules` aan via
een pull request.

### Let op

- `usg fix` wijzigt systeembrede instellingen (o.a. firewall, SSH, wachtwoordbeleid,
  auditd, kernelparameters) en heeft geen 'ongedaan maken'. Maak eerst een back-up of
  snapshot en test bij voorkeur eerst in een VM.
- Begin met `--audit-only` om te zien wat er zou veranderen. `--audit-only` slaat alleen
  de hardening (`usg fix`) en de firewall over; de Pro-koppeling, de apt-updates en de
  installatie van USG gebeuren wel. Het is een diagnose, geen volledige bootstrap.
- Het profiel ligt vast: Primous past altijd het volledige profiel
  `cis_level1_workstation` toe, zonder tailoring.
- Na de hardening is een herstart nodig.

## Documentatie

| Document | Inhoud |
| --- | --- |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Werkwijze, documentatieafspraken, Definition of Done, versiebeheer en releases, GitHub-instellingen |
| [SECURITY.md](SECURITY.md) | Beveiligingsbeleid en het melden van kwetsbaarheden |
| [AGENTS.md](AGENTS.md) | Afspraken voor AI-codeagents |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Huidige opbouw en doelarchitectuur |
| [docs/TESTING.md](docs/TESTING.md) | Teststrategie en lokale controles |
| [CHANGELOG.md](CHANGELOG.md) | Historische wijzigingen tot de automatische releases |
| [GitHub Releases](https://github.com/SpirosK13/Primous/releases) | Release-informatie en distributiearchieven |

## Licentie

[MIT](LICENSE)
