# Testen

Dit document beschrijft de huidige tests en controles en verwijst naar de geplande
uitbreidingen. Lokale commando's staan in
[CONTRIBUTING.md](../CONTRIBUTING.md#lokale-controles).

## Huidige situatie

### Bij elke pull request

| Laag | Check | Wat |
| --- | --- | --- |
| Statisch | `shellcheck`, `shfmt` | ShellCheck en opmaak volgens `.editorconfig` voor scripts, tests en mocks |
| Unittests | `bats` | `tests/*.bats`; nep-commando's uit `tests/mocks/`, er wordt nooit echt apt, pro, usg of sudo aangeroepen |
| Integratie | `integration` | Op een Ubuntu 24.04-runner van GitHub Actions: firewallregels laden in een aparte netwerk-namespace en toetsen met `tests/check-nft-cis.sh`, `--help`/`--version` zonder root, tweemaal `bootstrap.sh --skip-cis`, en een negatieve test zonder terminal en zonder Pro |
| PR-titel | `commitlint` | Titel volgens Conventional Commits |
| Documentatie | `docs` | Zie [Documentatiecontroles](#documentatiecontroles) |

### Documentatiecontroles

De workflow [`docs.yml`](../.github/workflows/docs.yml) (check `docs`) draait bij iedere
PR naar `main`, ook na het wijzigen van de PR-beschrijving, en bij pushes naar `main`:

1. **Markdownlint** op alle Markdown-bestanden, met de configuratie in
   `.markdownlint-cli2.jsonc` (versie vastgelegd in `package-lock.json`).
2. **Verplichte documenten**: `scripts/check_docs.py required`.
3. **Interne links**: `scripts/check_docs.py links` controleert relatieve links en
   ankers; externe links worden niet gecontroleerd.
4. **Documentatie-impact** (alleen bij PR's): `scripts/check_docs.py impact` controleert
   dat precies één keuze is aangevinkt, dat een toelichting is ingevuld en dat bij
   "Documentatie bijgewerkt" de PR echt een documentatiebestand (`*.md` of `docs/`)
   wijzigt.

De PR-beschrijving wordt als onbetrouwbare data behandeld: de workflow heeft alleen
leesrechten, geen secrets, en geeft de tekst via een bestand door aan het script.

De controles zelf hebben positieve en negatieve unittests in `tests/check_docs.bats`.

### Handmatige CIS-integratietest

De workflow *Integratie CIS (Ubuntu Pro)* koppelt een GitHub-runner tijdelijk aan Ubuntu
Pro, draait `--audit-only` of de volledige hardening, bewaart het USG-rapport 7 dagen als
artifact en ontkoppelt daarna altijd. Hij vereist het repository-secret `PRO_TOKEN` en wordt
alleen handmatig gestart.

### Acceptatie vóór een release

Op een eigen machine eerst `--audit-only`, daarna met een snapshot de volledige run,
herstarten en het dagelijkse werk controleren.

## Gepland

> **Gepland.** Nog niet beschikbaar.

- **VM-acceptatietestinfrastructuur** ([#25](https://github.com/SpirosK13/Primous/issues/25)):
  geïsoleerde wegwerp-VM's per ondersteunde Ubuntu LTS-versie, met herstarts,
  LUKS-volumes en Ubuntu Pro/USG, met secrets alleen op vertrouwde code.
- **Integrale acceptatie en releasevalidatie** ([#13](https://github.com/SpirosK13/Primous/issues/13)):
  de volledige bootstrap op alle ondersteunde versies, inclusief herstart en tweede run,
  als voorwaarde voor een release.
- **Moduletests**: elk functioneel issue van Epic [#6](https://github.com/SpirosK13/Primous/issues/6)
  levert eigen positieve en negatieve tests.
