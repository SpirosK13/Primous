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
- **Releases alleen via het releasemechanisme.** Alleen de job `release` van de workflow
  *Release* heeft `contents: write`, uitsluitend met `GITHUB_TOKEN` (geen PAT of GitHub
  App-credential), en alleen na de releasegate op een commit van `main`. Er wordt niets
  naar `main` geschreven. Zie [CONTRIBUTING.md](CONTRIBUTING.md#versiebeheer).
- **Archief controleren.** Controleer een gedownload distributiearchief met het
  bijbehorende `.sha256`-bestand (`sha256sum -c`).
- **Minimale rechten in workflows.** Elke workflow declareert `permissions`; GitHub Actions
  worden vastgepind op een volledige commit-SHA (handhaving: issue #5).
- **Fail closed.** Bij twijfel stopt een script met een fout in plaats van een onveilige
  fallback te gebruiken.

## Back-ups en herstel (gepland)

> **Gepland in [#10](https://github.com/SpirosK13/Primous/issues/10).** Voorbereid op de
> branch `feat/issue-10-backup`; **niet beschikbaar op `main`** en nog niet aangeroepen
> door `bootstrap.sh`. Het technische contract staat in
> [docs/INTERFACES.md](docs/INTERFACES.md#back-up-atomair-schrijven-en-herstel-eigenaar-10).

**Vooraf: maak zelf een volledige systeemback-up of snapshot.** Primous herstelt alleen
de configuraties die het zelf beheert. APT-updates en de CIS-hardening van USG
(`usg fix`) kunnen niet volledig worden teruggedraaid; gebruikerswachtwoorden en
LUKS-sleutels worden nooit automatisch teruggezet. Volledig systeemherstel ligt bij de
gebruiker.

- **Opslag:** `/var/lib/primous/backups/<run-id>/`, per uitvoering. Bevat de inhoud en
  metadata (modus, eigenaar, tijden, controlesom) van beheerde configuratiebestanden, de
  oorspronkelijke afwezigheid van bestanden en de actieve nftables-ruleset.
  LUKS-headerback-ups vallen hierbuiten ([#20](https://github.com/SpirosK13/Primous/issues/20)).
- **Toegangsrechten:** mappen `0700`, bestanden `0600`, eigenaar root. Primous weigert de
  opslag te gebruiken als een map een andere eigenaar, ruimere rechten of een symlink
  heeft, en controleert de controlesom vóór ieder herstel. Back-ups kunnen gevoelige
  configuratie bevatten; kopieer ze niet naar plaatsen met ruimere rechten.
- **Bewaarbeleid (voorlopig):** de back-ups van de laatste 10 uitvoeringen. De huidige
  uitvoering, uitvoeringen met een onvolledig herstel en uitvoeringen met een nog actief
  tijdgestuurd herstel worden nooit automatisch verwijderd. Verwijder ze na afhandeling
  zelf met `prune`.
- **Automatisch herstel:** bij een installatie-, laad-, verificatie- of
  connectiviteitsfout herstelt Primous de bestanden en de actieve ruleset van de
  betrokken module. Bij risicovolle wijzigingen (zoals de firewall) loopt er vooraf een
  lokale systemd-timer die ook zonder netwerk en na het wegvallen van de SSH-verbinding
  herstelt als de wijziging niet op tijd is bevestigd. Een uitvoering met herstel geldt
  altijd als mislukt, ook als het herstel slaagt.
- **Handmatig en offline herstel** (als root, zonder netwerk):

  ```sh
  sudo python3 -I lib/py/backup.py list                    # uitvoeringen met back-ups
  sudo python3 -I lib/py/backup.py show RUN-ID             # registraties en eerder herstel
  sudo python3 -I lib/py/backup.py restore --run-id RUN-ID --module MODULE
  sudo python3 -I lib/py/backup.py restore --run-id RUN-ID --all
  sudo python3 -I lib/py/backup.py prune --keep 10         # bewaarbeleid toepassen
  ```

  `restore` eindigt met een niet-nul-exitcode en noemt ieder onderdeel dat handmatig
  herstel vereist. Meldingen van een tijdgestuurd herstel staan in het journaal:
  `journalctl -u primous-rollback-RUN-ID`.

## Bekende grenzen van de huidige versie

- `usg fix` heeft geen automatische 'ongedaan maken'; maak vooraf een back-up of snapshot.
- De huidige firewall staat alle nieuwe uitgaande verbindingen toe. Een strikt
  default-deny-beleid voor uitgaand verkeer is gepland in
  [#9](https://github.com/SpirosK13/Primous/issues/9).

Zie [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) voor de geplande beveiligingsarchitectuur.
