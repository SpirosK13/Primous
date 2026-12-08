# Beveiligingsbeleid

Primous wijzigt systeembrede beveiligingsinstellingen. Beveiliging gaat daarom voor
gemak: Security by Design, Secure by Default en Least Privilege.

## Ondersteunde versies

Primous is in ontwikkeling (`0.x`). Alleen de laatste release en `main` krijgen
beveiligingsreparaties.

| Versie | Ondersteund |
| --- | --- |
| laatste `0.x`-release | ja |
| oudere releases | nee |

## Een kwetsbaarheid melden

Meld kwetsbaarheden **niet** in een openbaar issue of pull request.

1. Gebruik *Report a vulnerability* op het tabblad
   [Security](https://github.com/SpirosK13/Primous/security/advisories/new) van de
   repository (GitHub private vulnerability reporting).
2. Beschrijf het probleem, de getroffen versie, de stappen om het te reproduceren en de
   mogelijke impact. Stuur geen echte tokens, wachtwoorden of andere geheimen mee.

De maintainer bevestigt de melding, beoordeelt de impact en publiceert na een reparatie
een security advisory. Er is geen vaste reactietermijn; meldingen worden zo snel mogelijk
behandeld.

## Afspraken voor bijdragen

- **Geen secrets in de repository.** Ubuntu Pro-tokens, wachtwoorden, LUKS-passphrases en
  andere geheimen horen niet in code, configuratie, tests, logs of CI-artifacts. Tokens voor
  CI staan uitsluitend in GitHub Secrets. `.gitignore` sluit `*.pro-token` uit.
- **Geen geheimen in procesargumenten of logs.** Geef geheimen door via een beveiligd
  bestand (rechten `600`) of verborgen invoer, nooit als leesbaar argument.
- **Onbeoordeelde code krijgt geen secrets.** Workflows die op pull requests draaien hebben
  geen toegang tot secrets en minimale rechten. Echte Ubuntu Pro- en USG-tests draaien
  alleen op vertrouwde code.
- **Minimale rechten in workflows.** Elke workflow declareert `permissions`; GitHub Actions
  worden vastgepind op een volledige commit-SHA (handhaving: issue #5).
- **Fail closed.** Bij twijfel stopt een script met een fout in plaats van een onveilige
  fallback te gebruiken.

## Bekende grenzen van de huidige versie

- `usg fix` heeft geen automatische 'ongedaan maken'; maak vooraf een back-up of snapshot.
- De huidige firewall staat alle nieuwe uitgaande verbindingen toe. Een strikt
  default-deny-beleid voor uitgaand verkeer is gepland in
  [#9](https://github.com/SpirosK13/Primous/issues/9).

Zie [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) voor de geplande beveiligingsarchitectuur.
