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

## Beveiligings- en versie-impact

<!-- Wat betekent deze wijziging voor de beveiliging (rechten, secrets, netwerk,
hardening)? Welk versie-effect volgt uit het type in de titel (feat = minor,
fix/perf = patch, overige = geen release, ! = brekend)? -->

## Checklist

- [ ] Getest op een machine of VM, of uitgelegd waarom dat niet nodig is
- [ ] Tests toegevoegd of bijgewerkt
- [ ] `CHANGELOG.md` bijgewerkt onder `[Unreleased]` (bij `feat` of `fix`; tot de overstap naar semantic-release in #4)
- [ ] Definition of Done uit `CONTRIBUTING.md` doorlopen
