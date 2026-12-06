# primous

Scripts om een Linux-systeem (Debian/Ubuntu) op te zetten en bij te werken.

## Scripts

| Script | Wat het doet |
|---|---|
| `bootstrap.sh` | Werkt het systeem bij (`apt update`, `upgrade`, `dist-upgrade`, `autoremove --purge`) en past daarna CIS Level 1 Workstation toe via de Ubuntu Security Guide. Vraagt zelf om sudo en meldt of een herstart nodig is. |

## Gebruik

```bash
./bootstrap.sh                 # updates + CIS Level 1 Workstation (vraagt bevestiging)
./bootstrap.sh --audit-only    # updates + USG installeren + alleen CIS-controle, geen hardening
./bootstrap.sh --skip-cis      # alleen updates
./bootstrap.sh --yes           # zonder bevestiging (bijv. bij automatisering)
./bootstrap.sh --pro-token-file ~/.pro-token   # Ubuntu Pro koppelen zonder vragen
./bootstrap.sh --help
```

## CIS Level 1 Workstation

De hardening gebruikt de officiële route van Canonical: de
[Ubuntu Security Guide (USG)](https://ubuntu.com/security/certifications/docs/usg),
onderdeel van Ubuntu Pro.

**Vereisten**

- Ubuntu 20.04, 22.04 of 24.04 LTS; alleen voor die versies levert USG het profiel `cis_level1_workstation`. Andere versies stoppen vóór de updates (gebruik dan `--skip-cis`).
- Ubuntu Pro (gratis voor persoonlijk gebruik op maximaal 5 machines). Is het systeem nog niet gekoppeld, dan helpt het script daarbij:
  - interactief: kiezen tussen koppelen via de browser (code voor ubuntu.com/pro/attach) of een token invoeren (wordt niet getoond);
  - automatisch: `--pro-token-file FILE` met alleen het token erin. Bewaar dat bestand buiten deze repository en met rechten `600`.

**Wat het script doet**

Vóór de updates controleert het script Ubuntu en Ubuntu Pro, koppelt zo nodig en vraagt om bevestiging. Daarna, na de updates:

1. `pro enable usg` (als dat nog niet aan staat)
2. `apt install usg`
3. `usg fix cis_level1_workstation`
4. `usg audit cis_level1_workstation`; het rapport staat daarna in `/var/lib/usg/`

**Firewall: standaard weigeren.** USG voert de CIS-regel `nftables_ensure_default_deny_policy`
bewust niet uit, omdat je jezelf op afstand kunt buitensluiten. Op een werkstation is dat veilig, dus
`bootstrap.sh` doet het na `usg fix` zelf (niet bij `--audit-only`):

- installeert [`files/nftables/inet-filter.rules`](files/nftables/inet-filter.rules) als `/etc/inet-filter.rules`
  en maakt `/etc/nftables.conf` die alleen dat bestand laadt;
- **inkomend**: alleen antwoorden op eigen verbindingen, loopback, ICMP-foutmeldingen, IPv6 neighbor
  discovery en DHCPv6; al het andere wordt geweigerd;
- **uitgaand**: `policy drop` volgens CIS, maar alle nieuwe verbindingen zijn toegestaan;
- **forward**: geweigerd (Docker, libvirt-NAT en dergelijke werken dan niet);
- controleert eerst de syntax (`nft -c`), bewaart de oude bestanden met het achtervoegsel
  `.primous-bak-<tijd>`, zet ze terug als het laden mislukt, en controleert daarna dat `policy drop` actief is.

Wil je een inkomende poort openzetten, pas dan `files/nftables/inet-filter.rules` aan via een pull request.

Het script leest het nieuwe XML-rapport (XCCDF, het formaat van OpenSCAP) en toont hoeveel regels geslaagd en niet geslaagd zijn. Slagen niet alle regels, dan volgt een waarschuwing (exitcode 0). Ontbreekt het XML-rapport, of is het leeg, afgebroken of zonder uitgevoerde regels, dan is de audit niet (volledig) uitgevoerd en stopt het script met een fout.

**Let op**

- `usg fix` wijzigt systeembrede instellingen (o.a. firewall, SSH, wachtwoordbeleid, auditd, kernelparameters) en heeft geen 'ongedaan maken'. Maak eerst een back-up of snapshot en test bij voorkeur eerst in een VM.
- Begin met `--audit-only` om te zien wat er zou veranderen. Let op: `--audit-only` slaat alleen de hardening (`usg fix`) over; de apt-updates en de installatie van USG gebeuren wel.
- Het profiel ligt vast: primous past altijd het volledige profiel `cis_level1_workstation` toe, zonder tailoring. Regels die op een machine niet kunnen of niet mogen, worden opgelost in latere bootstrap- en deployscripts, niet door regels uit te zetten.
- Na de hardening is een herstart nodig.

## Testen

Er zijn drie lagen; alle drie draaien automatisch bij elke pull request.

| Laag | Wat | Lokaal |
|---|---|---|
| Statisch | ShellCheck en shfmt (opmaak volgens `.editorconfig`) | `shellcheck bootstrap.sh tests/mocks/* tests/*.bash tests/*.bats` en `shfmt -d bootstrap.sh tests/mocks/* tests/*.bash` |
| Unittests | `tests/bootstrap.bats` met nep-commando's uit `tests/mocks/`; er wordt nooit echt apt, pro, usg of sudo aangeroepen | `bats tests/` |
| Integratie | `bootstrap.sh --skip-cis` op een echte Ubuntu 24.04-VM van GitHub Actions | niet nodig |

Installeren op Ubuntu: `sudo apt install shellcheck shfmt bats`.

**CIS-integratietest (handmatig).** De workflow *Integratie CIS (Ubuntu Pro)* koppelt een
GitHub-runner tijdelijk aan Ubuntu Pro, draait `--audit-only` of de volledige hardening,
bewaart het USG-rapport 7 dagen als artifact en ontkoppelt daarna altijd. Vereist het
repository-secret `PRO_TOKEN`.

**Testhaken.** `bootstrap.sh` kent een paar omgevingsvariabelen die met `PRIMOUS_TEST_`
beginnen. Die zijn alleen voor de unittests; `sudo` wist ze, dus bij normaal gebruik
hebben ze geen effect.

**Acceptatie.** Voor een release: op je eigen machine eerst `--audit-only`, dan met een
snapshot de volledige run, herstarten en je dagelijkse werk controleren.

## Werkwijze

- `main` bevat alleen geteste, werkende scripts.
- Elke wijziging gaat via een korte branch vanaf `main`:
  - `feature/<naam>` voor iets nieuws
  - `fix/<naam>` voor een reparatie
- Na het testen samenvoegen in `main`, de branch verwijderen en zo nodig een tag zetten (`v1.0`, `v1.1`, ...).

## Versies

Het project volgt [Semantic Versioning](https://semver.org/lang/nl/): `MAJOR.MINOR.PATCH`.
Het huidige versienummer staat in `VERSION`, de wijzigingen staan in `CHANGELOG.md`.

| Deel | Ophogen bij |
|---|---|
| MAJOR | een wijziging die bestaand gebruik breekt |
| MINOR | een nieuwe functie of een nieuw script |
| PATCH | een reparatie |

Een `0.x`-versie betekent dat de opzet nog kan veranderen.

### Commitberichten

Commitberichten volgen [Conventional Commits](https://www.conventionalcommits.org/nl/v1.0.0/):

| Type | Betekenis | Versie |
|---|---|---|
| `feat:` | nieuwe functie of nieuw script | MINOR |
| `fix:` | reparatie | PATCH |
| `feat!:` / `fix!:` | brekende wijziging | MAJOR |
| `docs:` | alleen documentatie | geen |
| `chore:` | onderhoud (config, opruimen) | geen |
| `refactor:` | herschrijven zonder gedragswijziging | geen |

### Een release maken

1. Werk `VERSION` bij en verplaats de punten onder `[Unreleased]` in `CHANGELOG.md` naar een nieuwe versie.
2. Commit: `chore(release): vX.Y.Z`
3. Tag: `git tag -a vX.Y.Z -m "vX.Y.Z"`

## Licentie

[MIT](LICENSE)
