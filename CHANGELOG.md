# Changelog

Alle noemenswaardige wijzigingen aan dit project staan in dit bestand.

De indeling volgt [Keep a Changelog](https://keepachangelog.com/nl/1.1.0/)
en het project gebruikt [Semantic Versioning](https://semver.org/lang/nl/).

> **Bevroren historie.** Dit bestand wordt niet meer bijgewerkt. Releases zijn sinds
> issue [#4](https://github.com/SpirosK13/Primous/issues/4) automatisch; nieuwe
> release-informatie staat uitsluitend in
> [GitHub Releases](https://github.com/SpirosK13/Primous/releases). De punten onder
> `[Unreleased]` hieronder zijn de wijzigingen na `0.1.0` tot de overstap; ze worden
> uitgebracht in de eerste automatische release, waarvan de release notes naar dit
> bestand verwijzen in plaats van ze te herhalen. Zie
> [CONTRIBUTING.md](CONTRIBUTING.md#versiebeheer).

## [Unreleased]

### Added

- `bootstrap.sh`: CIS Level 1 Workstation via de Ubuntu Security Guide (`usg fix` en `usg audit`), met bevestiging vooraf.
- `bootstrap.sh`: opties `--skip-cis`, `--audit-only`, `--pro-token-file`, `--yes`, `--version` en `--help`.
- `bootstrap.sh`: firewall met standaard weigeren (nftables, CIS `nftables_ensure_default_deny_policy`) na `usg fix`, met syntaxcontrole, back-up en terugzetten bij een fout.
- `bootstrap.sh`: controleert vóór de updates of de Ubuntu-versie wordt ondersteund (20.04, 22.04, 24.04).
- `bootstrap.sh`: onderscheidt een audit met niet-geslaagde regels (waarschuwing) van een audit die niet (volledig) kon worden uitgevoerd (fout), door het XML-rapport te valideren; toont het aantal geslaagde en niet-geslaagde regels.
- `bootstrap.sh`: helpt bij het koppelen aan Ubuntu Pro (via de browser, met een token of met `--pro-token-file`); controles en vragen gebeuren vóór de updates.
- MIT-licentie.
- GitHub Actions: ShellCheck, Commitlint (PR-titels) en automatische releases bij een tag.
- Dependabot voor GitHub Actions, PR-template en `.editorconfig`.
- Tests in drie lagen: ShellCheck en shfmt, unittests met bats (`tests/`) en een integratietest op een Ubuntu 24.04-runner; handmatige CIS-integratietest met Ubuntu Pro.
- Docs as Code: `CONTRIBUTING.md`, `SECURITY.md`, `AGENTS.md`, `docs/ARCHITECTURE.md`, `docs/TESTING.md`, issue-template en PR-template met verplichte documentatie-impact.
- GitHub Actions: documentatiecontrole (`docs`) met markdownlint, verplichte documenten, interne links en de documentatie-impactverklaring van iedere PR.
- Automatische releases met semantic-release vanaf `main` (tag, GitHub Release, distributiearchief met `VERSION`), releasegate, versiebeleidcheck (`release-policy`) en versie uit Git-tags in `bootstrap.sh --version`; `VERSION` staat niet meer in de repository.

## [0.1.0] - 2026-12-05

### Added

- `bootstrap.sh`: werkt het systeem bij met `apt update`, `upgrade`,
  `dist-upgrade` en `autoremove --purge`; vraagt zelf om sudo en meldt
  of een herstart nodig is.
- README, `.gitignore`, `VERSION` en deze changelog.

[Unreleased]: https://github.com/SpirosK13/Primous/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/SpirosK13/Primous/releases/tag/v0.1.0
