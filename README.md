# primous

Scripts om een Linux-systeem (Debian/Ubuntu) op te zetten en bij te werken.

## Scripts

| Script | Wat het doet |
|---|---|
| `bootstrap.sh` | Werkt het systeem bij: `apt update`, `upgrade`, `dist-upgrade` en `autoremove --purge`. Vraagt zelf om sudo en meldt of een herstart nodig is. |

## Gebruik

```bash
./bootstrap.sh
```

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
