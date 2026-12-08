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
   `.markdownlint-cli2.jsonc`. Dit omvat ook ankers binnen hetzelfde bestand (MD051) en
   ontbrekende referentiedefinities (MD052).
2. **Verplichte documenten**: `scripts/check_docs.py required`.
3. **Interne links en ankers** met een echte Markdown-parser:
   [remark-validate-links](https://github.com/remarkjs/remark-validate-links)
   (configuratie in `.remarkrc.json`). Dit controleert relatieve bestandslinks, ook in de
   vorm `[tekst](<pad met spaties.md>)`, referentielinks en ankers in andere bestanden.
   Externe links worden niet gecontroleerd.
4. **Documentatie-impact** (alleen bij PR's): `scripts/check_docs.py impact`, met de
   regels uit [CONTRIBUTING.md](../CONTRIBUTING.md#documentatieafspraken): precies één
   sectie, iedere keuze precies één keer, precies één aangevinkte keuze en precies één
   ingevulde toelichting; HTML-commentaar en codeblokken tellen niet mee. De keuze wordt
   vergeleken met de gewijzigde bestanden; tegenstrijdigheden laten de check falen.

De versies van markdownlint-cli2, remark-cli en remark-validate-links liggen vast in
`package-lock.json` (`npm ci`); Dependabot houdt ze bij.

De PR-beschrijving wordt als onbetrouwbare data behandeld: de workflow heeft alleen
leesrechten, geen secrets, en geeft de tekst via een bestand door aan het script.

De controles zelf hebben positieve en negatieve unittests in `tests/check_docs.bats`
(draaien in de check `bats`, na `npm ci`).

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
