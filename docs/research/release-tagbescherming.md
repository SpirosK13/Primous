# Onderzoek: tagbescherming met uitsluitend `GITHUB_TOKEN`

Datum: 2026-12-08. Issue: [#5](https://github.com/SpirosK13/Primous/issues/5), met
samenhang met [#4](https://github.com/SpirosK13/Primous/issues/4) (besluit B2, reviewpunten
R6 en R18 van PR #29).

> **Status.** Dit is een onderzoeksverslag. Er is niets aan Rulesets, environments,
> secrets of repository-instellingen gewijzigd. De conclusies over het gedrag van GitHub
> zijn bevestigd waar dat in dit verslag staat, en anders gemarkeerd als aanname of
> als nog te testen. Ze worden pas definitief na de [proef](#5-proef-voor-de-maintainer)
> door de maintainer.
>
> **Update 2026-12-08 (middag).** De proef P0–P6 is uitgevoerd in een tijdelijke
> namespace (`r6-proef-*`) en daarna opgeruimd. De resultaten staan in
> [§9](#9-resultaten-van-de-proef-2026-12-08) en gaan vóór de aannames hieronder.
>
> **Besluit 2026-12-08 (avond).** De maintainer heeft de besluiten M1–M4 genomen; zie
> [§7](#7-besluiten-en-oorspronkelijke-beslisnotitie). R6 is daarmee geen open beslispunt
> meer. §1–§6 en §9 blijven als audittrail van het onderzoek ongewijzigd, op de
> verwijzingen naar de besluiten na.

Markering per bewering:

- **[F]** bewezen feit: officiële GitHub-documentatie of zelf waargenomen via de API;
- **[A]** aanname: praktijkmeldingen van derden of afgeleid, niet zelf aangetoond;
- **[T]** nog te testen in deze repository (zie de proef).

## 1. Vraag en antwoord

**Vraag (R6, Epic #6, B2/#5).** Kan `GITHUB_TOKEN` als enige tagmaker worden ingericht
onder een tag-creatieregel (*Restrict creations* op `refs/tags/v*`), zonder PAT, GitHub
App of brede bypass?

**Antwoord: naar de huidige kennis niet.** Dit is een blokkade voor de maintainer. Er is
niets versoepeld.

1. *Restrict creations* staat het aanmaken alleen toe aan actoren op de bypass-lijst
   **[F]**. Zonder bypass weigert de regel dus ook de releasejob. Dat is in de praktijk
   waargenomen als HTTP 422 voor `GITHUB_TOKEN` **[A]**; in deze repository is het nog niet
   getest **[T]**.
2. De officiële lijst met bypass-actoren noemt rollen, teams, GitHub Apps en Dependabot.
   "GitHub Actions" staat er niet apart in **[F]**. Twee onafhankelijke meldingen uit 2026
   zeggen dat de GitHub Actions-integratie geen bypass-actor kan worden in een repository
   die niet bij een organisatie hoort. De API geeft dan de fout *"must be part of the
   ruleset source or owner organization"*; in de UI ontbreekt de optie **[A]**. Voor deze
   repository is dat nog niet getest **[T]**.
3. Ook als het wel kan, is het geen beperking tot het releasemechanisme. `GITHUB_TOKEN`
   is een installatietoken van de GitHub Actions-app **[F]**. Een bypass voor die app
   geldt dus voor **iedere** job met `contents: write`, in iedere workflow en op iedere
   branch, en niet alleen voor de job `release` op `main` **[A, afgeleid]**.

De alternatieven die wel preventief werken (GitHub App, PAT, deploy key) gebruiken een
extra credential en zijn daardoor strijdig met B2. Zie [Opties](#3-opties).

## 2. Uitgangssituatie (live, alleen-lezen gelezen op 2026-12-08)

Gelezen met `gh api repos/SpirosK13/Primous/rulesets` en `.../rulesets/<id>`. Het
lezen werkte via de proxy van deze sessie. De uitvoer staat als fixture in
[`tests/fixtures/rulesets/live-2026-12-08/`](../../tests/fixtures/rulesets/live-2026-12-08/).

| Ruleset | Inhoud | Bypass |
| --- | --- | --- |
| `main` (id 28834458) | `deletion`, `non_fast_forward`, `required_linear_history`, PR verplicht (0 goedkeuringen, alleen squash), verplichte checks strikt: `shellcheck`, `shfmt`, `bats`, `integration`, `commitlint` zonder vaste bron, `docs` met bron GitHub Actions (15368) | geen |
| `tags` (id 28834459) | `refs/tags/v*`: `deletion`, `update`, `non_fast_forward`; **geen `creation`** | geen |

Overige waarnemingen **[F]**:

- `GET /repos/SpirosK13/Primous/immutable-releases` geeft `{"enabled": false}`;
- de enige tag is `v0.1.0`. De bijbehorende release is handmatig gepubliceerd door de
  eigenaar en is niet immutable;
- de endpoints voor Actions-rechten en environments zijn via de proxy van deze sessie
  geblokkeerd (HTTP 403). Environment `ubuntu-pro` (R1) en het Actions-beleid zijn hier
  dus niet controleerbaar (later wel gelezen, zie [§10](#10-actions-beleid-gelezen-op-2026-12-08));
- de API meldt voor het ruleset-endpoint `X-Accepted-Github-Permissions: metadata=read`.

## 3. Opties

| # | Optie | Haalbaar | Wat het beschermt | Verenigbaar met B2 | Besluit maintainer |
| --- | --- | --- | --- | --- | --- |
| A | *Restrict creations* zonder bypass | ja | niemand kan `v*` aanmaken | nee in effect: blokkeert ook de release van #4 | niet doen |
| B | *Restrict creations* + bypass GitHub Actions-integratie | waarschijnlijk niet op een persoonlijk account **[A/T]** | mensen kunnen geen `v*` aanmaken; iedere workflow met `contents: write` wel | formeel ja, alleen `GITHUB_TOKEN`; materieel een brede bypass | alleen als de proef P0/P4 slaagt, en dan bewust de breedte accepteren |
| C | *Restrict creations* + individuele gebruiker `github-actions[bot]` als bypass (sinds 2026-05 kunnen gebruikers bypass-actor zijn) **[A]** | onbekend; bots zijn waarschijnlijk niet selecteerbaar **[T]** | als B | als B | als B |
| D | *Restrict creations* + bypass op rol (Write, Maintain of Admin) | ja **[F]**, maar of `GITHUB_TOKEN` als rol telt is onbekend **[T]** | alleen actoren met die rol; met Admin ook de maintainer zelf | rol-bypass is een algemene bypass; strijdig met "geen algemene bypass" (#5) | niet doen |
| E | Eigen GitHub App als enige bypass; private key als secret in een environment die alleen `main` toestaat | ja **[A]**, gangbare praktijk | alleen het releasemechanisme kan `v*` aanmaken | **nee**: extra credential, B2 sluit een GitHub App uit | alleen na wijziging van B2 |
| F | PAT van de maintainer | ja | weinig: de PAT is net zo breed als de eigenaar | nee | niet doen |
| G | Deploy key als bypass (`DeployKey`) | ja op github.com volgens een praktijkmelding uit 2026-11 **[A]**; de documentatie noemt deploy keys alleen bij GHES **[F]** | alleen houders van de sleutel | **nee**: een SSH-sleutel is een credential | alleen na wijziging van B2 |
| H | Oude tagbescherming (*tag protection rules*) | nee: uitgefaseerd en sinds 2024-08-30 omgezet naar Rulesets **[F]** | – | – | – |
| I | Environment met deploymentbeleid voor branches en tags | ja | bepaalt welke ref een job met die environment mag starten. Het bepaalt niet wie tags aanmaakt, want `GITHUB_TOKEN` is geen environment-secret **[F/A]** | ja | optioneel, als extra herkomstspoor (deployment-record); geen tagbescherming |
| J | *Require deployments to succeed* | nee voor tags: de regel geldt bij het mergen van PR's **[F]** | – | – | – |
| K | Push rulesets | nee: alleen voor private en internal repositories **[F]** | – | – | – |
| L | **Immutable releases** (repository-instelling) | ja **[F]** | na publicatie kunnen tag en assets niet worden gewijzigd of verwijderd, de tagnaam is niet herbruikbaar en GitHub maakt een release-attestation **[F]**. Beschermt niet tegen het aanmaken. | ja: geen credential | **aanbevolen**; eerst de wisselwerking met herstel testen (zie §4.3) |
| M | Build-provenance-attestation van het archief in de job `release` | ja **[F]** | cryptografisch bewijs dat het asset uit `release.yml` op `refs/heads/main` en op die commit komt | twijfel: vereist `id-token: write` (kortlevend OIDC-token, geen opgeslagen credential) | **(M)**: valt dit binnen "uitsluitend `GITHUB_TOKEN`"? |
| N | Detectieve controle in de releaseflow: historische gate-toets en herkomstcontrole van de vorige release | ja | een niet-geautoriseerde complete release blokkeert verdere publicatie (fail closed) | ja | **aanbevolen**, uitvoering in #4-code (zie §4.3) |

## 4. Race-conditions en herkomst in de releaseflow

Bekeken: `.github/workflows/release.yml` en `release/plugin.mjs` op branch
`claude/primous-backlog-architecture-pah208` (PR #29, commit `ecc42a5`).

### 4.1 Bestaande maatregelen (zoals ontworpen in #4)

- `concurrency: release` zonder `cancel-in-progress`: hooguit één run tegelijk, ook voor
  `herstel`.
- De gate stelt vast dat de SHA de kop van `main` is. De job `release` controleert dat
  opnieuw, en daarna nog eens in `verifyRelease` en aan het eind van `prepare` (vlak vóór
  de tagpush).
- `analyzeCommits` weigert als semantic-release een andere vorige tag kiest dan de gate.
  Een tag die tussendoor op de kop wordt gezet, stopt de release dus (fail closed).
- `recover.mjs check` blokkeert verdere publicatie als de vorige release onvolledig is of
  afwijkt van een reproduceerbare herbouw.

### 4.2 Resterende race-conditions

| # | Situatie | Gevolg | Beoordeling |
| --- | --- | --- | --- |
| RC1 | `main` verandert tussen de laatste kopcontrole (einde `prepare`) en de tagpush | tag op een goedgekeurde commit die net niet meer de kop is | gedocumenteerd restrisico. Een atomaire controle van tag en branch samen kan alleen met een push naar `main`, en dat sluit B2 uit. Aanvaardbaar. |
| RC2 | Een run voor een oudere SHA (bijv. een late `cis (fix)`) vervangt in de concurrency-wachtrij een wachtende run voor de nieuwste SHA | de oudere run geeft "geen release" (niet de kop); de nieuwste commit wordt pas bij een volgende gebeurtenis uitgebracht | alleen een probleem van voortgang, niet van veiligheid. Herstel: handmatig *Run workflow* op `main`. |
| RC3 | Iemand met schrijfrechten maakt tussen de gate en de tagpush een `v*`-tag (op de kop of elders) | gelijke kop: `analyzeCommits` weigert. Andere commit met dezelfde versie: de tagpush faalt, en `update` blokkeert verplaatsen | fail closed, maar de release is geblokkeerd (DoS). Kan alleen zolang `creation` open is (R6). |
| RC4 | Een vervalste **onvolledige** release (tag zonder release) | `check` blokkeert. `herstel` vereist toestemming van de maintainer en een historische gate-toets | veilig |
| RC5 | Een vervalste **complete** release op een commit van `main`, met assets die gelijk zijn aan de herbouw | `check` accepteert hem, want alleen de integriteit wordt getoetst. Gebruikers zien hem als *Latest*. Is de commit niet door de gate gekomen (bijv. zonder CIS-acceptatie), dan wordt ongeteste code verspreid. | **open gat (R18)**. Alleen te dichten met preventie (R6) of met detectie (§4.3). |
| RC6 | Een andere job met `contents: write` (nu of later) | kan `v*`-tags en releases maken | nu alleen `release` en `herstel`. Bewaakt door een statische test in `tests/check_rulesets.bats`. |

### 4.3 Historische acceptatie en herkomst zonder tagcreatiebeperking (R18)

Aanbevolen combinatie, waarbij niets wordt versoepeld en geen credential wordt
toegevoegd:

1. **Historische gate-toets ook bij een complete vorige release.** `recover.mjs check`
   voert nu alleen bij herstel `check_release_gate.py decide --historical` uit. Doe dat
   ook voor de vorige complete release. Faalt de toets, dan volgt geen nieuwe publicatie
   en verschijnt er een rapport. Zo is de *historische acceptatie* geborgd: de getagde
   commit voldeed aan de releasevoorwaarden. Dit dekt RC5 voor ongeteste commits. Eigenaar
   van de code: #4 (releasegate); hier alleen voorgesteld.
2. **Herkomstcontrole.** Controleer in dezelfde stap dat `release.author.login` en de
   `uploader.login` van iedere asset gelijk zijn aan `github-actions[bot]`, met
   uitzondering van handmatige releases tot `manual_releases_until`. Dit bewijs is zwak,
   want iedere workflow is `github-actions[bot]`, maar het weert handmatig of met een PAT
   gepubliceerde releases. RC6 houdt de groep workflows met schrijfrechten klein.
3. **Immutable releases aanzetten** (optie L). Dat voorkomt manipulatie achteraf.
   semantic-release (`@semantic-release/github` 12.0.11) maakt bij assets eerst een
   concept, uploadt de assets en publiceert pas daarna **[F, broncode]**; dat werkt dus
   samen met immutable releases. `recover.mjs` doet hetzelfde. Een **gepubliceerde**
   release met ontbrekende assets kan dan niet meer worden hersteld; het herstel faalt
   in dat geval dicht. Eerst testen **[T]**.
4. **Optioneel (M): attestation** (optie M). Daarmee is cryptografisch te verifiëren met
   welke workflow, welke ref en welke commit een asset is gebouwd
   (`gh attestation verify --signer-workflow` en `--source-ref refs/heads/main`). Dit
   vraagt `id-token: write` en `attestations: write` in de job `release`, en een besluit
   of dat binnen B2 valt.

Volledig automatisch herstel blijft ook dan uitgesloten, zoals #4 al vastlegt.

## 5. Proef voor de maintainer

Doel: R6 voor deze repository aantonen, positief en negatief, zonder de
`v*`-namespace en de bestaande Ruleset `tags` aan te raken. Alle stappen voert de
maintainer zelf uit. Noteer per stap het resultaat in issue #5.

**P0 – Bypass-opties bekijken (niets opslaan).** Settings → Rules → Rulesets → *New
ruleset* → *New tag ruleset* → *Bypass list* → *Add bypass*. Kijk of "GitHub Actions"
selecteerbaar is (zoek ook op `github-actions`). Kijk daarna bij gebruikers of
`github-actions[bot]` te vinden is. Sluit het venster zonder *Create*.
Verwacht **[A]**: geen van beide is selecteerbaar.

**P1 – Proef-Ruleset.** Maak de tag-ruleset `proef-tags`: *Active*, doel
`refs/tags/proef-*`, regels *Restrict creations*, *Restrict updates* en *Restrict
deletions*, *Block force pushes*, geen bypass.

**P2 – Negatief, mens.** Lokaal: `git tag proef-mens-1 && git push origin proef-mens-1`.
Verwacht: geweigerd (`GH013`, *Repository rule violations*). Het kan ook bewijzen dat de
eigenaar en een agent met dezelfde rechten geen tags meer kunnen maken.

**P3 – Negatief, `GITHUB_TOKEN`.** Maak de branch `proef/tagmaker` (nooit mergen) met
alleen dit bestand als `.github/workflows/proef-tagmaker.yml` en push hem:

```yaml
name: Proef tagmaker (tijdelijk, niet mergen)
on:
  push:
    branches: ["proef/tagmaker*"]
permissions: {}
jobs:
  tag:
    runs-on: ubuntu-24.04
    permissions:
      contents: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - name: Tag via de REST API
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          gh api "repos/$GITHUB_REPOSITORY/git/refs" \
            -f ref="refs/tags/proef-api-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT" -f sha="$GITHUB_SHA"
      - name: Tag via git push
        if: always()
        run: |
          git tag "proef-git-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
          git push origin "refs/tags/proef-git-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
```

Verwacht: beide stappen falen (HTTP 422 of `GH013`). Daarmee is aangetoond dat
`creation` zonder bypass ook `GITHUB_TOKEN` en dus de release blokkeert.

**P4 – Alleen als P0 "ja" gaf.** Voeg de gevonden actor toe aan `proef-tags` en start de
run opnieuw. Verwacht: beide stappen slagen. Herhaal P2: dat moet nog steeds geweigerd
worden. Push daarna dezelfde workflow op een tweede branch `proef/tagmaker-2`. Slaagt die
ook, dan is aangetoond dat de bypass voor iedere workflow geldt (breedte).

**P5 – Positief, huidige configuratie.** Haal *Restrict creations* weg uit
`proef-tags` en start de run opnieuw. Verwacht: beide stappen slagen. De huidige Ruleset
`tags` blokkeert de release dus niet. Probeer daarna lokaal, met de tags uit deze run,
`git push --force origin <andere-sha>:refs/tags/proef-api-<run>-1` en
`git push origin :refs/tags/proef-git-<run>-1`. Verwacht: beide geweigerd. Dat is de
negatieve proef voor wijzigen en verwijderen met dezelfde regels als `tags`.

**P6 – Leesbaarheid van bypass-actoren.** Alleen als P4 een bypass opleverde: vergelijk
`gh api repos/SpirosK13/Primous/rulesets/<id-proef-tags>` (als eigenaar) met de uitvoer
zonder token (`curl -s https://api.github.com/repos/SpirosK13/Primous/rulesets/<id>`).
Toont de anonieme uitvoer de bypass niet, dan kan een workflow met `GITHUB_TOKEN` de
Rulesets niet betrouwbaar controleren.

**Opruimen.** Verwijder eerst de Ruleset `proef-tags`, daarna de tags `proef-*` en de
branches `proef/tagmaker*`. Controleer met `git ls-remote --tags origin 'v*'` dat er
alleen `v0.1.0` is.

## 6. Rulesets lezen in een workflow

- Voor het lezen volstaat `metadata: read` **[F, header]**. Een publieke repository is ook
  zonder token leesbaar **[A]**.
- Of `bypass_actors` volledig wordt teruggegeven aan een lezer zonder adminrechten, is
  niet aangetoond **[T, P6]**. Een lege lijst zou dan ten onrechte "geen bypass" kunnen
  betekenen.
- Daarom is **geen workflow toegevoegd**. Het controlescript draait lokaal op gegevens die
  de maintainer met eigen rechten ophaalt. Het faalt dicht als `bypass_actors` ontbreekt.
- P6 ([§9](#9-resultaten-van-de-proef-2026-12-08)) toonde aan dat `bypass_actors` voor
  anonieme lezers en voor `GITHUB_TOKEN` ontbreekt. Een volledige controle in een workflow
  zou een extra credential met adminrechten vereisen; dat sluit M2.1 uit, en M2.2 kiest
  bewust geen monitoringworkflow. De controle blijft dus handmatig.

## 7. Besluiten en oorspronkelijke beslisnotitie

### 7.1 Besluiten van de maintainer (2026-12-08)

| Besluit | Inhoud | Gevolg voor dit onderzoek |
| --- | --- | --- |
| M1 | Environment `ubuntu-pro` blijft zoals ingericht (R1 geaccepteerd) | geen |
| M2.1 (optie A) | Alleen `GITHUB_TOKEN`; geen PAT, GitHub App, deploy key, extra OIDC-identiteit of bypass | opties E, F en G vervallen |
| M2.2 (optie A) | Tag-Ruleset ongewijzigd: `update`, `deletion`, `non_fast_forward`, geen *Restrict creations*, geen bypass; restrisico geaccepteerd; detectie alleen in de releaseflow, geen monitoringworkflow | keuze (a) hieronder; R6 afgehandeld als geaccepteerde platformbeperking |
| M3 (optie A) | Basisvalidatie van de vorige release (tag, commit, assets, reproduceerbare inhoud); geen historische herkomstvalidatie bij een complete release | optie N in beperkte vorm: geen historische gate-toets of herkomstcontrole bij een complete release; R18 beleidsmatig afgehandeld |
| M4 (optie A) | Geen immutable releases, geen attestations, geen OIDC | opties L (immutable releases) en M (attestation) vervallen |

Het oorspronkelijke acceptatiecriterium van #5 ("een `v*`-tag die niet door het
releasemechanisme wordt aangemaakt, wordt aantoonbaar geweigerd") is vervangen. De
proef toonde aan dat het binnen B2 niet haalbaar is. De nieuwe criteria staan in
issue #5, de geaccepteerde restrisico's in [SECURITY.md](../../SECURITY.md#releasebeveiliging-en-geaccepteerde-restrisicos)
en de indeling van de maatregelen in
[docs/ARCHITECTURE.md](../ARCHITECTURE.md#releasebeveiliging-b2-besluiten-m1m4). De
gewenste Ruleset [`.github/rulesets/tags.json`](../../.github/rulesets/tags.json) volgt
M2.2. De aanbeveling voor statuschecks met een vaste bron blijft ongewijzigd: de
maintainer past [`.github/rulesets/main.json`](../../.github/rulesets/main.json) toe.

### 7.2 Oorspronkelijke beslisnotitie (historisch, vóór de besluiten)

| Punt | Keuze | Aanbeveling |
| --- | --- | --- |
| **R6** – tagcreatie beperken | (a) B2 handhaven: geen `creation`, restrisico accepteren met detectie (opties L, N); (b) B2 wijzigen: eigen GitHub App als enige bypass (optie E); (c) bypass voor GitHub Actions, alleen als P0/P4 dat toelaat (optie B), bewust breed | **(a)**, na P0–P5 als bevestiging. Kies (b) alleen als preventie zwaarder weegt dan "geen extra credential". |
| **R18** – herkomst en historische acceptatie | historische gate-toets en herkomstcontrole in `check` (in #4-code); immutable releases aan; optioneel attestation | alle drie; attestation pas na besluit over `id-token: write` |
| Status checks met vaste bron | alle verplichte checks met bron GitHub Actions (15368) en `release-policy` toevoegen (zie [`.github/rulesets/main.json`](../../.github/rulesets/main.json)) | toepassen; dit versoepelt niets |

Zolang R6 open was, kon het acceptatiecriterium "een `v*`-tag die niet door het
releasemechanisme wordt aangemaakt, wordt aantoonbaar geweigerd" niet worden gehaald. Het
gold als gerapporteerde blokkade, zoals #5 voorschreef.

## 8. Bronnen

Geraadpleegd op 2026-12-08. De sites `docs.github.com` en `github.blog` waren vanuit de
onderzoeksomgeving niet bereikbaar. De documentatie is daarom gelezen uit de broncode van
[github/docs](https://github.com/github/docs) (commit `aa63ff5b`, 2026-12-07). De
changelogberichten zijn alleen via zoekresultaten bekeken.

- [Creating rulesets for a repository – bypass](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/creating-rulesets-for-a-repository#granting-bypass-permissions-for-your-branch-or-tag-ruleset)
- [Available rules for rulesets – Restrict creations](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets#restrict-creations)
- [About rulesets](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/about-rulesets)
- [GITHUB_TOKEN (installatietoken van de GitHub Actions-app)](https://docs.github.com/en/actions/concepts/security/github_token)
- [Triggering a workflow (gebeurtenissen van `GITHUB_TOKEN` starten geen workflows)](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)
- [Immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)
- [Artifact attestations](https://docs.github.com/en/actions/concepts/security/artifact-attestations) en [gebruik](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations)
- [REST API endpoints for rules](https://docs.github.com/en/rest/repos/rules)
- [Changelog 2024-05-29: sunset notice tag protections](https://github.blog/changelog/2024-05-29-sunset-notice-tag-protections)
- [Changelog 2026-05-07: repository rulesets user bypass](https://github.blog/changelog/2026-05-07-repository-rulesets-user-bypass-and-branch-renaming)
- [Changelog 2025-09-10: exempt bypass type](https://github.blog/changelog/2025-09-10-github-ruleset-exemptions-and-repository-insights-updates/)
- Praktijkmelding 422 en weigering van de GitHub Actions-bypass: [WGSExtract/wgsextract-cli#567](https://github.com/WGSExtract/wgsextract-cli/issues/567), oplossing met een deploy key: [#574](https://github.com/WGSExtract/wgsextract-cli/pull/574)
- Praktijkmelding: GitHub Actions niet selecteerbaar in een gebruikersrepository: [hossain-khan/social-sync#31](https://github.com/hossain-khan/social-sync/issues/31)
- Tegenvoorbeeld (bypass niet nodig zonder `creation`): [shakenfist/development#215](https://github.com/shakenfist/development/issues/215)
- `@semantic-release/github` 12.0.11, `lib/publish.js`: eerst een concept, dan de assets, dan publiceren

## 9. Resultaten van de proef (2026-12-08)

Uitgevoerd met een tijdelijke Ruleset `r6-proef-tags` (alleen `refs/tags/r6-proef-*`),
tijdelijke branches `r6-proef/*` en tijdelijke workflows. De productie-Rulesets `main` en
`tags`, de `v*`-tags, de releases en `main` (`bc1673b`) zijn vóór en na vergeleken en
ongewijzigd. Alle tijdelijke voorzieningen (Ruleset, 59 tags, 2 branches) zijn verwijderd;
de workflow-runs blijven als bewijs bewaard.

Controlemethode: iedere job maakte naast de proeftag ook een controletag in
`r6-proef-ctrl-*`, die van de Ruleset was uitgesloten. Slaagt de controletag met dezelfde
identiteit en methode en faalt de proeftag, dan komt de weigering aantoonbaar van de Ruleset
en niet van authenticatie, tokenrechten of het verzoek.

| Proef | Configuratie | Resultaat | Bewijs |
| --- | --- | --- | --- |
| P0 | bypass-actoren via de API op de proef-Ruleset | GitHub Actions-app (`Integration` 15368): **HTTP 422** *"Actor GitHub Actions integration must be part of the ruleset source or owner organization"* (ook met `bypass_mode: exempt`). `OrganizationAdmin`: 422 *"ruleset source must be in an organization"*. Geaccepteerd (HTTP 200): `User` `github-actions[bot]` (41898282), `User` maintainer, `RepositoryRole` Write/Maintain/Admin, `DeployKey`, `Integration` Dependabot. Geen enkele actor is aan een workflow, job of branch te koppelen. | API-respons |
| P1 | *Restrict creations*, *updates*, *deletions*, *force pushes*, geen bypass | actief, alleen `refs/tags/r6-proef-*` | API |
| P2 | idem; maintainer (admin) | REST `POST git/refs`: 422 *"Reference update failed"*; `git push`: `GH013` *"Cannot create ref due to creations being restricted"*; release-API met nieuwe tag: 422 `pre_receive` *"creations being restricted"* | lokaal |
| P3 | idem; `GITHUB_TOKEN`, `contents: write` | REST 422 en `GH013`; controletags wel aangemaakt. `contents: read`: 403 *"Resource not accessible by integration"* (tokenrechten, niet de Ruleset) | [run 48107986925](https://github.com/SpirosK13/Primous/actions/runs/48107986925) (poging 1), [48107986497](https://github.com/SpirosK13/Primous/actions/runs/48107986497) |
| P4a | bypass `User` `github-actions[bot]` | API accepteert de actor, maar **`GITHUB_TOKEN` wordt nog steeds geweigerd** (REST 422, `GH013`), in beide workflows, op beide branches en in de gesimuleerde hersteljob. Maintainer: ook geweigerd. | runs hierboven (poging 2), [48108280395](https://github.com/SpirosK13/Primous/actions/runs/48108280395), [48108280482](https://github.com/SpirosK13/Primous/actions/runs/48108280482) |
| P4b | bypass `RepositoryRole` Write | **maintainer (admin) mag tags maken** (`current_user_can_bypass: always`); **`GITHUB_TOKEN` niet** (geweigerd, en `current_user_can_bypass: never` voor de token) | runs hierboven (poging 3), [48108510830](https://github.com/SpirosK13/Primous/actions/runs/48108510830), [48108510877](https://github.com/SpirosK13/Primous/actions/runs/48108510877) |
| P4c | bypass `DeployKey` | niet uitgevoerd: vereist een deploy key (extra credential, strijdig met B2) | – |
| P5 | zonder *Restrict creations* (gelijk aan productie `tags`) | `GITHUB_TOKEN` maakt via REST en `git push` tags aan in **iedere** job met `contents: write`: beide workflows, release- en hersteljob. Maintainer ook. Wijzigen (REST `PATCH` en force push): 422/`GH013` *"Cannot update this protected ref"*, *"Cannot force-push to this tag"*. Verwijderen (REST en git): *"Cannot delete this tag"*. | runs hierboven (poging 4) |
| P6 | lezen van Rulesets | `bypass_actors` en ook `current_user_can_bypass` zijn **afwezig** (veld ontbreekt) bij anoniem lezen; met `GITHUB_TOKEN` (`permissions: {}` en `contents: read`) ontbreekt `bypass_actors` eveneens, ook terwijl er een bypass actief was. Doel, regels, handhaving en verplichte checks inclusief `integration_id` zijn wel leesbaar. `scripts/check_rulesets.py` faalt hierop dicht (exitcode 2). | [run 48108510802](https://github.com/SpirosK13/Primous/actions/runs/48108510802) |

Conclusies **[F, in deze repository aangetoond]**:

1. Exclusieve tagcreatie door het releasemechanisme met uitsluitend `GITHUB_TOKEN` is
   **niet mogelijk**. Met *Restrict creations* kan `GITHUB_TOKEN` geen tags maken, en geen
   enkele bypass-actor die de API accepteert, laat `GITHUB_TOKEN` toe. De GitHub
   Actions-app zelf is als bypass-actor geweigerd.
2. Een bypass op een rol helpt alleen mensen en is dus het omgekeerde van wat nodig is.
3. Zonder *Restrict creations* (huidige productie) kan iedere job met `contents: write`,
   in iedere workflow en op iedere branch, `v*`-tags aanmaken. Wijzigen, verplaatsen en
   verwijderen zijn wel geblokkeerd.
4. Een workflow met `GITHUB_TOKEN` kan de bypass-configuratie niet lezen. Een
   geautomatiseerde Ruleset-controle in CI is daarom alleen volledig met admin-leesrechten;
   zonder die rechten moet ze dicht falen, zoals `check_rulesets.py` nu doet.

Daarmee is R6 onder B2 een **aangetoonde architectuurbeperking**: alleen een detectieve
aanpak (optie N, plus L en eventueel M) of een wijziging van B2 (optie E) is mogelijk.
De maintainer koos de detectieve aanpak zonder monitoringworkflow (M2.2, zie §7.1).

Aanvullend, uit de broncode van `@semantic-release/github` 12.0.11 (`lib/publish.js`):
bij assets wordt eerst een concept gemaakt, dan geüpload en pas daarna gepubliceerd. Een
mislukte upload laat een concept achter; een **onleesbaar of ontbrekend assetbestand wordt
alleen gelogd en overgeslagen**, waarna de release zonder dat asset wordt gepubliceerd.
Met immutable releases is zo'n release niet meer aan te vullen. In PR #29 bouwt `prepare`
beide bestanden met `scripts/build-dist.sh` en stopt bij een fout van dat script. Een
expliciete controle aan het einde van `prepare` was als kleine aanvullende borging
voorgesteld. Die is inmiddels in PR #29 toegevoegd (`verifyDist`, review R19). Immutable
releases zijn afgewezen (M4).

## 10. Actions-beleid (gelezen op 2026-12-08)

Alleen-lezen gelezen met de `gh`-sessie van de maintainer (`actions/permissions`,
`.../workflow`, `.../selected-actions`). Er is niets gewijzigd. De gewenste toestand volgt
uit issue #5 en staat in [CONTRIBUTING.md](../../CONTRIBUTING.md#github-instellingen).

| Instelling | Live | Gewenst (issue #5) | Afwijking |
| --- | --- | --- | --- |
| Standaardrechten `GITHUB_TOKEN` | `read` | `read` | nee |
| Actions mogen PR's goedkeuren | `false` | `false` | nee |
| Toegestane acties | `selected`: GitHub-eigen **en** geverifieerde makers, geen patronen | alleen GitHub-eigen acties plus een expliciete allowlist (nu leeg: alle workflows gebruiken alleen `actions/*`) | **ja**: `verified_allowed` staat aan |
| SHA-pinning afdwingen | `sha_pinning_required: false` | aan | **ja** |

Het afdwingen van SHA-pinning kan pas na de merge van PR #29. Op `main` gebruiken
`ci.yml` en `integration-cis.yml` nog versietags (`actions/checkout@v7`,
`actions/upload-artifact@v4`); de Dependabot-branch voor `upload-artifact` ook. Die
workflows zouden met de instelling aan niet meer starten. Beide wijzigingen vereisen
toestemming van de maintainer en zijn niet uitgevoerd.
