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
  alleen op `main`; het token `PRO_TOKEN` staat in de environment `ubuntu-pro`, die alleen
  deployments vanaf `main` toestaat.
- **Releases alleen via het releasemechanisme.** Alleen de jobs `release` en `herstel` van
  de workflow *Release* hebben `contents: write`, uitsluitend met `GITHUB_TOKEN` (geen
  PAT, GitHub App, deploy key of OIDC). Een release volgt alleen na de releasegate op een
  commit van `main`, herstel alleen na toestemming van de maintainer. Er wordt niets naar
  `main` geschreven. Zie [CONTRIBUTING.md](CONTRIBUTING.md#versiebeheer) en de
  [releasebeveiliging](#releasebeveiliging-en-geaccepteerde-restrisicos) hieronder.
- **Beschermde refs als code.** De Rulesets voor `main` en `v*`-tags zijn vastgelegd in
  `.github/rulesets/` en worden alleen-lezend gecontroleerd met
  `scripts/check_rulesets.py`. Wijzigingen lopen via een PR en worden daarna door de
  maintainer toegepast; zie [CONTRIBUTING.md](CONTRIBUTING.md#rulesets-als-code). Geen
  bypass-actoren.
- **Archief controleren.** Controleer een gedownload distributiearchief met het
  bijbehorende `.sha256`-bestand (`sha256sum -c`). Dat toont aan dat de download
  onbeschadigd is, niet wie de release heeft gemaakt.
- **Minimale rechten in workflows.** Elke workflow declareert `permissions`; GitHub Actions
  worden vastgepind op een volledige commit-SHA (handhaving: issue #5).
- **Fail closed.** Bij twijfel stopt een script met een fout in plaats van een onveilige
  fallback te gebruiken.

## Releasebeveiliging en geaccepteerde restrisico's

De releasebeveiliging volgt besluit B2 met de besluiten M1–M4 van de maintainer
(2026-12-08). Wat technisch is afgedwongen, wat beleid is en wat bewust niet is
gebouwd, staat in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#releasebeveiliging-b2-besluiten-m1m4).

Bestaande `v*`-tags kunnen niet worden gewijzigd, verwijderd of geforceerd overschreven.
Vóór iedere nieuwe release controleert de workflow de vorige release (basisvalidatie)
en stopt bij een afwijking.

De maintainer heeft de volgende restrisico's expliciet geaccepteerd (M2.2, M3 en M4):

1. Gebruikers met voldoende schrijfrechten en workflows met `contents: write` kunnen
   releasetags aanmaken.
2. Exclusieve tagcreatie door het releasemechanisme is niet preventief afgedwongen. Met
   uitsluitend `GITHUB_TOKEN` kan dat in deze repository niet: dat is een aangetoonde
   platformbeperking.
3. Een ongeautoriseerde release kan beschikbaar blijven totdat een volgende
   releasecontrole een detecteerbare afwijking vaststelt. Die controle betreft alleen de
   vorige release: de hoogste `vX.Y.Z` in de historie van de te publiceren commit. Een tag
   met een lagere versie of op een commit buiten die historie wordt niet gecontroleerd.
4. Een complete en reproduceerbare ongeautoriseerde release kan de basisvalidatie
   doorstaan.
5. Er is geen onafhankelijke cryptografische validatie van de releaseherkomst.
6. Er zijn geen immutable releases.
7. Assets en release-metadata kunnen door bevoegde identiteiten worden gewijzigd. De
   Git-tags zelf blijven beschermd.
8. Een checksum alleen biedt geen authenticiteitsgarantie. Reproduceerbare assets en
   SHA-256 zijn geen bewijs van geautoriseerde herkomst.
9. De normale releasegate blijft verplicht voor het geautoriseerde releaseproces.
10. De releasegate voorkomt niet zelfstandig publicaties buiten dat proces.

## Bekende grenzen van de huidige versie

- `usg fix` heeft geen automatische 'ongedaan maken'; maak vooraf een back-up of snapshot.
- De huidige firewall staat alle nieuwe uitgaande verbindingen toe. Een strikt
  default-deny-beleid voor uitgaand verkeer is gepland in
  [#9](https://github.com/SpirosK13/Primous/issues/9).

Zie [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) voor de geplande beveiligingsarchitectuur.
