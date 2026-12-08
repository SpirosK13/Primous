## Wat verandert er?

<!-- Korte omschrijving en het issue (bijv. "Closes #3").
De titel van de PR volgt Conventional Commits (feat:, fix:, docs:, chore:, ...);
bij een squash merge wordt de titel het commitbericht. -->

## Documentatie-impact

<!-- Verplicht. Vink precies één optie aan en vul de toelichting in.
De CI-check "docs" controleert dit, ook nadat je deze beschrijving wijzigt.
Kies "Documentatie bijgewerkt" als de PR inhoudelijke documentatie wijzigt (*.md buiten
.github/ en behalve CHANGELOG.md, of iets onder docs/); anders "Geen documentatiewijziging
noodzakelijk". Een tegenstrijdige keuze laat de check falen. -->

- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting:

## Versie-impact

<!-- Verplicht. Vink precies één optie aan: die moet passen bij het type in de PR-titel.
De CI-check "release-policy" controleert dit, ook nadat je titel of beschrijving wijzigt.
Na de squash merge bepaalt alleen de titel de release (zie CONTRIBUTING.md#versiebeheer);
een breaking change markeer je met "!" in de titel, niet in de beschrijving.
Tijdens 0.x geeft een breaking change een minor-release. -->

- [ ] Geen release — docs, test, ci, chore, refactor, build, style
- [ ] Patch — fix, perf, revert
- [ ] Minor — feat
- [ ] Breaking change — `!` in de titel, bijv. `feat!:`

## Beveiligingsimpact

<!-- Wat betekent deze wijziging voor de beveiliging (rechten, secrets, netwerk,
hardening)? Hardeningwijzigingen worden pas uitgebracht na een geslaagde echte
CIS-integratietest op main (zie docs/TESTING.md). -->

## Checklist

- [ ] Getest op een machine of VM, of uitgelegd waarom dat niet nodig is
- [ ] Tests toegevoegd of bijgewerkt
- [ ] Geen versienummer of releasesectie handmatig toegevoegd (releases en release notes zijn automatisch)
- [ ] Definition of Done uit `CONTRIBUTING.md` doorlopen
