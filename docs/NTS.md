# NTS, klokvertrouwen en veilige initialisatie (#18)

> **Status: voorbereidend, niet beschikbaar op `main`.** Dit document beschrijft de
> voorbereiding van [#18](https://github.com/SpirosK13/Primous/issues/18) op de branch
> `feat/issue-18-nts` (gestapeld op `feat/issue-7-bootstrap`). Er wordt nog niets
> geactiveerd: geen enkele NTS-provider is geverifieerd en de integratie met #7, #10, #11,
> #14, #17 en #21 ontbreekt. Tot die tijd melden de betrokken functies `not_implemented`
> en falen ze gesloten. Requirements en besluiten staan in het issue en in Epic
> [#6](https://github.com/SpirosK13/Primous/issues/6) (B4, B5).

## Bestanden

| Pad | Inhoud |
| --- | --- |
| `policy/nts-providers.json` | Providers en bronnen als data, met bewijsniveau, open beslispunten, klokcriteria (M-NTS3) en synchronisatiecriteria (M-NTS4) |
| `policy/network/nts.json` | Toegestane NTS-bestemmingen voor de firewall (#9), gegenereerd uit de providerdata |
| `lib/py/nts_policy.py` | Validatie, chrony-configuratie en -controle, klokaannemelijkheid, beoordeling van `chronyc -c`-uitvoer, handmatige klokcorrectie (`python3 -I`, alleen standaardbibliotheek) |
| `lib/nts.sh` | Chrony toepassen, wachten op synchronisatie, validatie, handmatige correctie |
| `lib/secure_init.sh` | Geïntegreerde veilige initialisatie (B5) voor de orchestrator (#7) |
| `modules/nts.sh` | Module `nts` (definitieve NTS na de CIS-baseline) volgens het modulecontract |

## Providers en verificatie

Bronnen volgens het issue: TimeNL (`ntppool1.time.nl`, `ntppool2.time.nl`), Netnod
(`sth1.nts.netnod.se`, `gbg1.nts.netnod.se`) en PTB (`ptbtime1.ptb.de`,
`ptbtime2.ptb.de`). Alleen hostnamen; chrony controleert het certificaat tegen de naam
(een IP-adres zou een IP-SAN vereisen).

Bewijsniveaus en activeringsregel zijn gelijk aan die van DNS (`verified`, `official`,
`unconfirmed`; zie `docs/DNS.md` op de voorbereidende branch van
[#17](https://github.com/SpirosK13/Primous/issues/17)): een provider is pas bruikbaar als de eigenschappen `nts`, `certificate`,
`chrony_compatible`, `privacy` en `european_jurisdiction` de waarde `true` hebben met
niveau `verified`, alle bronnen `verified` zijn en er geen open beslispunten zijn.

Stand op 2026-12-08 (peildatum van het onderzoek; nog niets rechtstreeks getest):

| Provider | Bevestigd (officiële bron) | Onbevestigd |
| --- | --- | --- |
| TimeNL | NTS-ondersteuning, geen IP-retentie, EU | Certificaat-CA en looptijd, chrony-compatibiliteit |
| Netnod | NTS-namen, EU | NTS-specifiek privacybeleid (M-NTS2), certificaat, compatibiliteit; NTS-KE geeft een andere NTP-naam terug (`sth1-ts.nts.netnod.se`) |
| PTB | NTS, IPv4/IPv6, NTS-KE TCP 4460, EU | Privacyverklaring (M-NTS2), certificaat, compatibiliteit, toewijzing servers aan locaties |

## Chrony-configuratie

Primous beheert `/etc/chrony/chrony.conf` volledig (back-up en atomair schrijven via #10):

- alleen `server <naam> iburst nts` van bruikbare providers; `authselectmode require`;
  `minsources` uit `nts.min_sources` (minimaal 3);
- `makestep 1 3` (nodig na een handmatige correctie), `rtcsync`, `ntsdumpdir`,
  `driftfile`, `leapsectz right/UTC`, `cmdport 0` (geen netwerkbesturing);
- geen `pool`, `sourcedir` (DHCP-bronnen in `/run/chrony-dhcp`), `confdir` of `include`.
  Daarmee worden ook de Ubuntu 26.04-standaardbronnen (`sources.d`) en de
  Canonical-bootstrap-CA (`conf.d/ubuntu-nts.conf`, geldig 1970–2100) niet geladen
  (M-NTS5).

De controle (`lint-chrony`) weigert iedere andere directief en in het bijzonder bronnen
zonder `nts`, niet-goedgekeurde of niet-geverifieerde bronnen, `nocerttimecheck`,
`ntstrustedcerts`, `nosystemcert`, `authselectmode` anders dan `require` en een te lage
`minsources`. `maxchange` is niet ingesteld (M-NTS7). `systemd-timesyncd` wordt
uitgeschakeld (`systemctl disable --now`); een actieve timesyncd is bij de validatie
kritiek.

## Klokvertrouwen (B5)

`clock.trust` in het rapport (#11) heeft drie waarden; #18 bepaalt ze:

| Waarde | Wanneer | Telt als bewijs? |
| --- | --- | --- |
| `unconfirmed` | Begin van iedere uitvoering | Nee |
| `manual` | Na een gecontroleerde handmatige correctie (alleen interactief) | Nee |
| `nts` | Na vastgestelde NTS-synchronisatie | Ja |

**Aannemelijke klok (vóór netwerk, M-NTS3):** de systeemtijd ligt niet vóór de jongste
ondergrens en niet meer dan `clock.max_offline_days` (voorstel 400) dagen erna.
Ondergrenzen: `clock.release_floor` uit het beleid, de wijzigingstijd van
`/var/lib/systemd/timesync/clock` en `/var/lib/chrony/chrony.drift`, en de `Date` van de
jongste `/var/lib/apt/lists/*InRelease`. De laatste journal-entry van de vorige boot is
nog niet opgenomen.

**Vastgestelde synchronisatie (M-NTS4)**, beoordeeld uit `chronyc -c tracking`,
`chronyc -c -N sources` en `chronyc -c -N authdata` (alle tegelijk):

- leap status `Normal`, stratum 1–15, een externe referentie;
- |offset| < `sync.max_offset_ms` (100 ms) en root delay/2 + root dispersion <
  `sync.max_root_distance_ms` (500 ms);
- minstens `nts.min_sources` selecteerbare bronnen (`*` of `+`), alle uit het beleid en
  met modus `NTS` en cookies, waaronder de actuele bron;
- bronnen van minstens `sync.min_providers` (2) providers;
- geen onbekende bronnen.

Het CSV-formaat van `chronyc -c` is ontleend aan de documentatie (**aanname**) en wordt
per Ubuntu-versie op VM #25 bevestigd. Timeout: `timeouts.nts_sync_seconds` uit de
configuratie (#14). Die staat daar nu op `null` (nog niet vastgesteld); dan stopt het
wachten fail closed. Voorstel: 120 s, met `sync.retries` (2) herhalingen na
`sync.retry_pause_seconds` (30 s).

## Veilige initialisatie (B5)

`secure_init_run` (`lib/secure_init.sh`) is de integratie van klok, DNS, pakketvertrouwen
en NTS in de fase "minimale veilige netwerkvoorbereiding" van #7. Die fase is de module
`netprep` (`modules/netprep.sh`): `mod_netprep_apply` roept `secure_init_run` aan en
`mod_netprep_validate` hervalideert DNS, pakketvertrouwen en NTS. Geen enkele stap
verzwakt validatie; iedere stap faalt gesloten:

1. **Klokaannemelijkheid.** Niet aannemelijk: bij `--yes` of zonder terminal stop
   (kritiek); interactief een UTC-tijd vragen (maximaal drie pogingen), die ook
   aannemelijk moet zijn. De klok wordt dan alleen in de systeemklok gezet
   (`clock_settime`), nooit met `timedatectl set-time` of `hwclock`, en het
   klokvertrouwen wordt `manual`.
2. **Initiële DNS-modus** (#17: `dns_initial_apply`). Strikte DoT en lokale DNSSEC; een
   fout door certificaat- of handtekeningtijden is een kloksignaal; nooit een andere
   DNS-modus.
3. **Initieel pakketvertrouwen** (#21: `apt_initial_apply`, voorgestelde naam).
4. **Ontbrekende software** (chrony) alleen via de vertrouwde route van #21
   (`apt_trusted_install`, voorgestelde naam; M-NTS1).
5. **Chrony met NTS** en wachten op vastgestelde synchronisatie; geslaagd: klokvertrouwen
   `nts`. Niet geslaagd tijdens bootstrap: kritiek, stop. Na de bootstrap blijft chrony
   zelf opnieuw proberen.
6. **Hervalidatie** van DNS en pakketvertrouwen onder betrouwbare tijd.

Waarom dit veilig is: met een onjuiste klok falen DoT, HTTPS, NTS-KE en DNSSEC gesloten,
en NTP zonder NTS is nergens toegestaan, dus een aanvaller kan de klok niet via het
netwerk verschuiven. Restrisico: met een aannemelijke maar onjuiste klok kan TLS een
verlopen certificaat accepteren; pakketintegriteit blijft door handtekeningen beschermd.
De firewall (#9) moet in deze fase alleen TCP 853, TCP 4460, UDP 123 en HTTPS naar de
bestemmingen uit `policy/network/` toestaan, zonder brede tijdelijke toegang.

## Hardwareklok (RTC)

Primous schrijft nooit zelf naar de RTC. `rtcsync` laat de kernel de systeemtijd pas naar
de RTC kopiëren als de klok als gesynchroniseerd is gemarkeerd; met
`authselectmode require` is dat alleen na NTS-synchronisatie (**aanname**, te testen op
VM #25). Afstemming met #15 (RTC in UTC): `timedatectl set-local-rtc 0` synchroniseert de
RTC vanuit de systeemklok en mag dus pas na klokvertrouwen `nts`, of #15 past alleen
`/etc/adjtime` aan zonder RTC-schrijfactie.

## Afstemming met USG en CIS (#8)

Uit het USG-vooronderzoek (CIS 2.3.1.1, 2.3.2.x, 2.3.3.x; status per USG-build
**aanname**): het CIS-profiel zet `var_timesync_service=systemd-timesyncd`. Daardoor
schakelt `usg fix` chrony uit (`service_chronyd_disabled`) en installeert en activeert het
timesyncd met Ubuntu- (24.04) of NIST-servers (22.04), dus NTP **zonder** NTS. Dit
conflicteert met #18. Gevolgen en voorgesteld ontwerp (beslissing en eigenaarschap bij
issue #8, dat hier niet is gewijzigd):

| Gevolg | Voorgestelde afstemming |
| --- | --- |
| Na iedere volledige run (B10) staat chrony uit en timesyncd aan | De module `nts` past bij iedere run de definitieve configuratie opnieuw toe (stap "Definitieve beveiligde NTS") en schakelt timesyncd uit; de validatie meldt een actieve timesyncd als kritiek |
| Tussen de USG-fix en die stap kan timesyncd onbeveiligde NTP gebruiken | **M-NTS8:** NTS direct na de USG-fix opnieuw toepassen (aanroep door #8/#7), en #9 beperkt UDP 123 tot de chrony-gebruiker, zodat timesyncd ook in dat venster niet kan synchroniseren |
| Het installeren van timesyncd kan chrony als conflicterend pakket verwijderen (**aanname**, te verifiëren met `usg generate-fix` op VM #25) | `mod_nts_apply` controleert of chrony aanwezig is; herinstallatie alleen via de vertrouwde route van #21 (nu `not_implemented`) |
| Blijvende CIS-afwijkingen op de timesync-controls | Vastleggen als bewuste afwijkingen in de lijst van #8 (M6 in het USG-onderzoek); geen tailoring (B10) |

## Netwerkbestemmingen

`policy/network/nts.json` bevat per provider NTS-KE (TCP 4460) en NTP met NTS (UDP 123)
als hostnamen met `"dynamic": true` (formaat volgens
[INTERFACES.md](INTERFACES.md#netwerkbestemmingen-en-firewall-allowlist-eigenaar-allowlist-9)).
Een NTS-KE-server kan via server negotiation een ander NTP-adres of een andere naam
opgeven (bevestigd bij Netnod); de lijst dekt UDP 123 daarom mogelijk niet volledig.
Veilige behandeling van dynamische adressen is (M2)/(M-FW3) van #9; het advies uit het
onderzoek is UDP 123 alleen voor de chrony-gebruiker (`_chrony`) toe te staan.

## Configuratiesleutels (integratie met #14)

Schema en validatie: #14 (PR #31); het schema van #14 is hier niet gewijzigd
(**integratiepunt**). Gebruikt: `nts.providers` (keuze en volgorde uit
`nts.approved_providers`), `nts.min_sources` (3) en `timeouts.nts_sync_seconds` (nu
`null`; voorstel 120 s, M-NTS4). Vergrendelde eisen die deze module afdwingt:
`nts.nts_only`, `nts.certificate_validation`, `nts.insecure_fallback`. De bronnen per
provider (`nts.sources_per_provider`, 2) staan als data in `policy/nts-providers.json`.

## Integratiepunten (pending)

| Issue | Wat ontbreekt |
| --- | --- |
| #7 | Aanroep van `secure_init_run` in de fase "minimale veilige netwerkvoorbereiding" en van de module `nts` in de keten; doorgeven van `PRIMOUS_ASSUME_YES`/`PRIMOUS_INTERACTIVE` |
| #8 | Afstemming met de USG-fix (zie hierboven, M-NTS8) en de lijst met bewuste CIS-afwijkingen |
| #9 | TCP 4460/UDP 123 voor chrony, ook al in de initialisatiefase; dynamische bestemmingen |
| #10 | `backup_register`, `atomic_write`, `backup_restore`; terugzetten van de dienststatus (timesyncd/chrony) valt buiten het huidige contract |
| #11 | `log_*` en `lib/py/report.py` (`check`, `clock`) |
| #12 | Drift van `chrony.conf` en van de dienststatus |
| #14 | `config_get`, `config_get_array`; waarde van `timeouts.nts_sync_seconds` |
| #15 | RTC in UTC pas na klokvertrouwen `nts` |
| #17 | `dns_initial_apply`, `dns_initial_validate` |
| #21 | `apt_initial_apply`, `apt_initial_validate`, `apt_trusted_install` (voorgestelde namen) |
| #24 | Validatie na herstart (dezelfde `mod_nts_validate`) |
| #25 | Verificatie per provider en Ubuntu-versie (zie [TESTING.md](TESTING.md)) |

## Beslispunten

| Punt | Vraag | Voorlopige, voorzichtigste implementatie |
| --- | --- | --- |
| M-NTS1 | Chrony vóór NTS-verificatie installeren via HTTPS + handtekening, of vooraf vereisen? | Alleen via `apt_trusted_install` van #21; ontbreekt die, dan stop |
| M-NTS2 | Netnod en PTB zonder NTS-specifiek privacybeleid | Niet bruikbaar tot besluit of bevestiging |
| M-NTS3 | Maximale offline periode en ondergrensbronnen | 400 dagen; ondergrenzen zoals hierboven |
| M-NTS4 | Timeout en drempels | Drempels als data (100 ms, 500 ms, 2 providers, 2 herhalingen); timeout uit #14 (`null` = stop) |
| M-NTS5 | Canonical-bootstrapmechanisme (lang geldige CA) niet gebruiken | Niet gebruikt: geen `ntstrustedcerts`, geen `confdir` |
| M-NTS6 | `ntppool1/2` of `ntppool3/4` (TimeNL); PTB-bronkeuze per locatie | Bronnen volgens het issue (`ntppool1/2`, `ptbtime1/2`) |
| M-NTS7 | `maxchange` na verificatie | Niet ingesteld; de controle weigert het tot een besluit |
| M-NTS8 | NTS herstellen direct na de USG-fix en UDP 123 alleen voor chrony | Voorstel aan #8/#9; validatie meldt timesyncd als kritiek |
