# Beveiligde DNS (#17)

> **Status: voorbereidend, niet beschikbaar op `main`.** Dit document beschrijft de
> voorbereiding van [#17](https://github.com/SpirosK13/Primous/issues/17) op de branch
> `feat/issue-17-dns` (gestapeld op `feat/issue-7-bootstrap`). Er wordt nog niets
> geactiveerd: geen enkele provider is geverifieerd, de resolverkeuze is een open
> beslispunt en de integratie met #7, #10, #11 en #14 ontbreekt. Tot die tijd melden de
> betrokken functies `not_implemented` en falen ze gesloten. Requirements en besluiten
> staan in het issue en in Epic [#6](https://github.com/SpirosK13/Primous/issues/6) (B4, B6).

## Bestanden

| Pad | Inhoud |
| --- | --- |
| `policy/dns-providers.json` | Providerlijst als data: adressen, TLS-naam, eigenschappen met bewijsniveau, open beslispunten, resolverkeuze en health-instellingen |
| `policy/network/dns.json` | Toegestane DNS-bestemmingen voor de firewall (#9), gegenereerd uit de providerdata |
| `lib/py/dns_policy.py` | Validatie van providerdata, genereren en controleren van resolved-, Unbound-, NetworkManager- en networkd-configuratie, DoT-probe, hysterese en runtimecontroles (`python3 -I`, alleen standaardbibliotheek) |
| `lib/dns.sh` | Initiële DNS-modus, validatie en een health-ronde (bash) |
| `modules/dns.sh` | Module `dns` volgens het modulecontract |
| `files/systemd/primous-dns-health.{service,timer}` | Oneshot-dienst en timer voor de health-check |
| `files/dns/primous-dns-health` | Eén health-ronde (gestart door de dienst) |

## Providers en verificatie

Volgorde volgens het issue: Quad9 Unfiltered, Restena, Digitalcourage. De prioriteit komt
uit de configuratie (`dns.providers`, #14); lokaal is alleen een keuze of volgorde uit de
centraal goedgekeurde providers mogelijk.

Iedere verplichte eigenschap (`dot`, `certificate_name`, `dnssec_passthrough`,
`no_filtering`, `no_ecs`, `no_query_logging`, `european_jurisdiction`) en ieder adres
heeft een bewijsniveau:

| Niveau | Betekenis |
| --- | --- |
| `verified` | Rechtstreeks getest (VM-acceptatie #25) of rechtstreeks bij de provider bevestigd |
| `official` | Officiële bron, gelezen via een zoekmachine-extract; nog niet rechtstreeks gecontroleerd |
| `unconfirmed` | Aanname, alleen derde-partijbron of nog te testen |

**Activeringsregel (fail closed):** een provider is pas activeerbaar als iedere verplichte
eigenschap de waarde `true` heeft met niveau `verified`, er minstens één `verified` adres
is en de provider geen open beslispunten heeft. Alleen `verified` adressen komen in de
resolverconfiguratie. Een ongeschikte provider wordt niet vervangen; de redenen worden
gerapporteerd (`dns_policy.py eligible`).

Stand op 2026-12-08 (peildatum van het onderzoek; nog niets rechtstreeks getest):

| Provider | TLS-naam | Adressen | Open punten |
| --- | --- | --- | --- |
| Quad9 Unfiltered | `dns10.quad9.net` | 9.9.9.10, 149.112.112.10, 2620:fe::10, 2620:fe::fe:10 (officieel) | Zwitserse jurisdictie (M-DNS3); certificaat en DNSSEC-doorgifte nog te testen; sinds 2026-11-24 niet beschikbaar in Frankrijk (M-DNS5) |
| Restena | `dnspub.restena.lu` | 158.64.1.29, 2001:a18:1::29 (officieel) | ECS en logging onbevestigd (M-DNS4) |
| Digitalcourage | `dns3.digitalcourage.de` | 5.9.164.112 (officieel); 2a01:4f8:251:554::2 **onbevestigd** | Filtering, ECS en DNSSEC onbevestigd (M-DNS4) |

Niet-geverifieerde eigenschappen staan als `null` of met niveau `official`/`unconfirmed` in
de data en gelden nooit als feit. Een wijziging van de verificatiestatus is een
datawijziging in `policy/dns-providers.json` met bronvermelding (review via PR).

## Resolverkeuze (B6)

Vergelijking uit het vooronderzoek (peildatum 2026-12-08). Bewijs: man-pagina's en
pakketinhoud uit het Ubuntu-archief, tenzij anders vermeld.

| Criterium | systemd-resolved | Unbound |
| --- | --- | --- |
| Versies 22.04 / 24.04 / 26.04 | 249 / 255 / 259, altijd aanwezig | 1.13 / 1.19 / 1.24, pakket in universe (onderhoud via Ubuntu Pro) |
| Lokale DNSSEC-validatie | Stub-validator; CVE-2023-7008 pas in juni 2026 voor 22.04 opgelost; ≤ v251 geen RFC 6840-gedrag | Volwaardige validator, harde bogus-afhandeling |
| Trust anchors | Ingebakken (KSK-2017 en KSK-2024 in de huidige pakketten) | RFC 5011 plus `dns-root-data` (beide sleutels) |
| DoT-naamcontrole | Met `adres#naam`; zonder naam tegen het IP-adres | Met `adres@853#naam` plus CA-bundel; zonder naam wordt **elke** naam geaccepteerd |
| Strikte modus | `DNSOverTLS=yes`, `DNSSEC=yes`; `opportunistic`/`allow-downgrade` zijn downgradebaar | `forward-tls-upstream: yes`, `forward-first: no` |
| Per-link-overrides | Per-link servers en instellingen gaan voor globaal | Niet in Unbound zelf |
| Beheercomplexiteit | Laag (drop-in) | Hoger (extra daemon, resolved als stub) |

Implementatie zonder het besluit te nemen:

- **Initiële modus:** altijd systemd-resolved in strikte DoT- en DNSSEC-modus, omdat
  Unbound op 22.04/24.04 tijdens de minimale veilige netwerkvoorbereiding nog niet
  geïnstalleerd is. Dit is in beide varianten nodig.
- **Definitieve modus:** `resolver.definitive` in `policy/dns-providers.json` staat op
  `null` (**M-DNS1**). Zolang dat zo is, meldt `mod_dns_apply` `not_implemented`. De
  generator en de controle voor Unbound (`render-unbound`, `lint-unbound`) en voor resolved
  als stub (`render-resolved-stub`, **M-DNS2**) zijn voorbereid en getest, maar worden niet
  toegepast.

## Configuratie en controles

Initiële modus (`/etc/systemd/resolved.conf.d/90-primous-dns.conf`): alleen de adressen
van de actieve provider (`DNS=adres#naam`), `DNSOverTLS=yes`, `DNSSEC=yes`,
`FallbackDNS=` (leeg), `Domains=~.`, `LLMNR=no`, `MulticastDNS=no`. Bij volledige uitval
blijft de configuratie ongewijzigd; zonder enige activeerbare provider wordt geen upstream
geconfigureerd (`DNS=` leeg): resolutie faalt, er is nooit een onversleutelde of andere
fallback.

Iedere geschreven configuratie wordt vóór het vervangen gecontroleerd (`lint-resolved`,
`lint-unbound`) en geweigerd bij onder meer: een server zonder `#naam`, een niet
geverifieerd of onbekend adres, een verkeerde TLS-naam, meer dan één provider tegelijk,
`opportunistic`, `allow-downgrade`, een niet-lege `FallbackDNS`, LLMNR of mDNS aan,
`forward-first: yes`, ontbrekende CA-controle, `val-permissive-mode`, `val-override-date`,
querylogging, ECS (`send-client-subnet`, `subnetcache`) en `domain-insecure`.

Per-link DNS (DHCP, RDNSS) wordt geneutraliseerd zonder IP-adressen, routes of wifi te
wijzigen:

- NetworkManager: `/etc/NetworkManager/conf.d/90-primous-dns.conf` met `dns=none` en
  `rc-manager=unmanaged`.
- systemd-networkd/netplan: per `.network`-bestand een drop-in
  `/etc/systemd/network/<naam>.network.d/90-primous-dns.conf` met `UseDNS=no` voor DHCPv4,
  DHCPv6 en router advertisements (**M-DNS6**: netplan zelf blijft ongewijzigd).
- `resolv.conf` wordt nooit overschreven; preflight en validatie eisen de symlink naar
  `/run/systemd/resolve/stub-resolv.conf`.

Validatie (`dns_initial_validate`, alleen lezen): configuratiecontrole, resolv.conf-symlink,
geen per-link servers (`resolvectl dns`), een lokaal geauthenticeerd antwoord voor de
getekende rootzone (toont ook dat de trust anchor werkt) en een negatieve test met een
bogus-naam. De bogus-testnaam is **M-DNS8**; zolang die ontbreekt, is die controle
kritiek met `not_implemented`. Er worden geen querynamen of antwoorden gelogd.

## Failover en failback

`primous-dns-health.timer` start na de boot en daarna periodiek de oneshot-dienst
`primous-dns-health.service` (geen permanente daemon). Een ronde:

1. probeert de lock `primous` niet-blokkerend (#7); bezet: ronde overslaan;
2. test iedere activeerbare provider buiten de resolver om met één DoT-query naar de
   rootzone (TCP 853, certificaat- en naamcontrole altijd aan, alleen standaardbibliotheek);
3. bepaalt met hysterese de actie (`dns_policy.py decide`, pure functie):
   - actieve provider `limits.dns_failover_failures` (standaard 3) keer achtereen
     mislukt: wissel naar de hoogst geprioriteerde gezonde provider;
   - een hoger geprioriteerde provider `limits.dns_failback_successes` (standaard 5) keer
     achtereen gezond: failback naar de hoogste daarvan;
   - geen gezonde provider: volledige uitval, configuratie ongewijzigd, kritiek (fail
     closed);
4. wisselt met back-up, atomair schrijven, herladen en validatie; bij falen herstel (#10);
5. schrijft de toestand atomair naar `/var/lib/primous/dns/state.json` (`0600`).

Alleen providerstatus en wissels worden gelogd. Een structureel onbereikbare provider (zoals
Quad9 in Frankrijk) leidt tot blijvende failover naar de volgende provider; dat wordt
gemeld en niet zelfstandig opgelost (**M-DNS5**).

## Interfaces voor andere issues

| Interface | Gebruiker | Contract |
| --- | --- | --- |
| `dns_initial_apply`, `dns_initial_validate` (`lib/dns.sh`) | Veilige initialisatie van #18 (B5) | Zie [INTERFACES.md](INTERFACES.md#dns-eigenaar-17) |
| `policy/network/dns.json` | Firewall #9 | Formaat volgens [INTERFACES.md](INTERFACES.md#netwerkbestemmingen-en-firewall-allowlist-eigenaar-allowlist-9); alleen adressen met niveau `verified` of `official`, TCP 853, `dynamic: false`, zodat failover geen firewallwijziging vraagt. Het onbevestigde IPv6-adres van Digitalcourage staat er niet in |
| Configuratiesleutels | #14 | Zie hieronder |

Configuratiesleutels (schema en validatie: #14, PR #31; **integratiepunt**, het schema
van #14 is hier niet gewijzigd): `dns.providers` (prioriteit, deelverzameling van
`dns.approved_providers`), de vergrendelde booleans `dns.dot`, `dns.dnssec`,
`dns.plaintext_fallback`, `dns.ecs`, `dns.filtering`, `dns.query_logging`, `dns.llmnr`,
`dns.mdns`, en `limits.dns_failover_failures`, `limits.dns_failback_successes` en
`timeouts.dns_health_interval_seconds`. De timer gebruikt nu vast 60 s; het afleiden van
het interval uit de configuratie hoort bij de integratie.

## Samenhang met CIS-hardening (#8)

De definitieve DNS-configuratie wordt na de CIS-baseline toegepast (B10). Uit het
USG-vooronderzoek: CIS 3.3.11 (geen IPv6 router advertisements accepteren) kan SLAAC/RDNSS
raken; Primous gebruikt RDNSS niet voor DNS, maar het effect op IPv6-connectiviteit is
**nog te testen** op VM #25. Afstemming en eventuele bewuste afwijkingen horen bij #8.

## Integratiepunten (pending)

| Issue | Wat ontbreekt |
| --- | --- |
| #7 | Lock (`lock_acquire`/`lock_release`), plaats in de keten, installatiepad van `primous-dns-health` en activering van de timer |
| #10 | `backup_register`, `atomic_write`, `backup_restore`; ook voor de health-dienst buiten een bootstraprun (run-ID) |
| #11 | `log_*` en `lib/py/report.py`; tot dan meldingen in contractformaat op stderr en `not_implemented` |
| #12 | Driftcontrole op de beheerde bestanden en `state.json` |
| #14 | `config_get`, `config_get_array` |
| #18 | Aanroep van de initiële modus in de veilige initialisatie (B5) |
| #21 | Installatie van Unbound via de vertrouwde pakketroute (alleen als M-DNS1 Unbound wordt) |
| #25 | Verificatie per provider en per Ubuntu-versie (zie [TESTING.md](TESTING.md)) |

## Beslispunten

| Punt | Vraag | Voorlopige, voorzichtigste implementatie |
| --- | --- | --- |
| M-DNS1 | Definitieve resolver: Unbound (advies onderzoek) of alleen systemd-resolved | `resolver.definitive = null`; definitieve modus meldt `not_implemented` |
| M-DNS2 | Bij Unbound: resolved als stub met `DNSSEC=yes` of `no` | Generator gebruikt `yes` (strengst); niet toegepast |
| M-DNS3 | Telt Zwitserse jurisdictie (Quad9) als Europees? | Quad9 niet activeerbaar tot besluit |
| M-DNS4 | Restena en Digitalcourage activeren met onbevestigde ECS/logging/IPv6/DNSSEC? | Niet activeerbaar tot bevestiging; onbevestigd IPv6-adres niet in de allowlist |
| M-DNS5 | Structurele onbeschikbaarheid (Quad9 in Frankrijk): alleen melden of volgorde per locatie | Alleen melden; lokale volgorde via `dns.providers` blijft mogelijk |
| M-DNS6 | Per-link DNS bij netplan/networkd: netplan-override of networkd-drop-in | networkd-drop-in, netplan ongewijzigd |
| M-DNS7 | Avahi/mDNS-dienst op desktops: melden of uitschakelen | Niet uitschakelen; alleen mDNS in resolved uit |
| M-DNS8 | Vaste bogus-testnaam (externe afhankelijkheid) | `bogus_test_name = null`; controle kritiek met `not_implemented` |
