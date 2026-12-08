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
| `bootstrap.sh` | Werkt het systeem bij (`apt update`, `upgrade`, `dist-upgrade`, `autoremove --purge`) en past daarna CIS Level 1 Workstation toe via de Ubuntu Security Guide. Vraagt zelf om sudo en meldt of een herstart nodig is. |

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
./bootstrap.sh                 # updates + CIS Level 1 Workstation (vraagt bevestiging)
./bootstrap.sh --audit-only    # updates + USG installeren + alleen CIS-controle, geen hardening
./bootstrap.sh --skip-cis      # alleen updates
./bootstrap.sh --yes           # zonder bevestiging (bijv. bij automatisering)
./bootstrap.sh --pro-token-file ~/.pro-token   # Ubuntu Pro koppelen zonder vragen
./bootstrap.sh --version       # versie tonen (zonder root)
./bootstrap.sh --help          # hulp tonen (zonder root)
```

## CIS Level 1 Workstation

De hardening gebruikt de officiële route van Canonical: de
[Ubuntu Security Guide (USG)](https://ubuntu.com/security/certifications/docs/usg),
onderdeel van Ubuntu Pro.

### Vereisten

- Ubuntu 20.04, 22.04 of 24.04 LTS (huidige implementatie). Andere versies stoppen
  vóór de updates; gebruik dan `--skip-cis`. Het goedgekeurde toekomstige beleid
  (besluit B1) beperkt de ondersteuning tot versies die aantoonbaar aan alle eisen
  voldoen; dat wordt in issue [#7](https://github.com/SpirosK13/Primous/issues/7) gerealiseerd.
- Ubuntu Pro (gratis voor persoonlijk gebruik op maximaal 5 machines). Is het systeem nog niet gekoppeld, dan helpt het script daarbij:
  - interactief: kiezen tussen koppelen via de browser (code voor ubuntu.com/pro/attach)
    of een token invoeren (wordt niet getoond);
  - automatisch: `--pro-token-file FILE` met alleen het token erin. Bewaar dat bestand
    buiten deze repository en met rechten `600`.

### Wat het script doet

Vóór de updates controleert het script Ubuntu en Ubuntu Pro, koppelt zo nodig en vraagt
om bevestiging. Daarna, na de updates:

1. `pro enable usg` (als dat nog niet aan staat)
2. `apt install usg`
3. `usg fix cis_level1_workstation`
4. firewall instellen op standaard weigeren (zie hieronder)
5. `usg audit cis_level1_workstation`; het rapport staat daarna in `/var/lib/usg/`

Het script leest het nieuwe XML-rapport (XCCDF) en toont hoeveel regels geslaagd en niet
geslaagd zijn. Slagen niet alle regels, dan volgt een waarschuwing (exitcode 0). Ontbreekt
het XML-rapport, of is het leeg, afgebroken of zonder uitgevoerde regels, dan is de audit
niet (volledig) uitgevoerd en stopt het script met een fout.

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
  de hardening (`usg fix`) over; de apt-updates en de installatie van USG gebeuren wel.
- Het profiel ligt vast: Primous past altijd het volledige profiel
  `cis_level1_workstation` toe, zonder tailoring.
- Na de hardening is een herstart nodig.

## Configuratie (gepland)

> **Gepland.** Nog niet beschikbaar in `bootstrap.sh`; zie issue
> [#14](https://github.com/SpirosK13/Primous/issues/14).

Primous krijgt een centrale configuratie in Git (`policy/`) en een lokale gewenste
configuratie in `/etc/primous/bootstrap.json` (alleen schrijfbaar door root). Bij de
eerste uitvoering is de FQDN verplicht: interactief gevraagd, of bij `--yes` uit een
vooraf aangeleverde configuratie. Latere uitvoeringen hergebruiken de opgeslagen
configuratie. Centrale beveiligingseisen (bijv. DNS over TLS, DNSSEC en uitsluitend NTS)
zijn lokaal niet af te zwakken, en wachtwoorden, passphrases en tokens horen nooit in
configuratie. Schema, standaardwaarden en parser zijn voorbereid; het contract staat in
[docs/INTERFACES.md](docs/INTERFACES.md#configuratie-eigenaar-14).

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
