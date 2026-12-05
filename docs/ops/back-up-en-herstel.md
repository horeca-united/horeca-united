# HUOS 2.0 — Back-up en herstel

Status: **gebouwd en getest in ontwikkeling** (19/19 eind-tot-eindtest, 62/62 databasetests). **Nog niet actief in productie.**
Voorwaarde vóór go-live: stap 1–9 hieronder uitgevoerd én één geslaagde herstelproef.

## 1. Huidige situatie (gecontroleerd op 5 december 2026)

| Onderdeel | Nu | Risico |
|---|---|---|
| Database (Supabase, gratis plan) | **geen back-ups** | Verlies bij fout, verkeerde migratie of project dat wordt gepauzeerd |
| Originele bestanden (Storage) | **geen kopie** | Ook Supabase Pro maakt hier geen back-up van |
| Accounts (auth) | alleen in de database | Gaat mee met de database-back-up |
| Broncode, migraties, Edge Functions | GitHub | In orde (git is zelf de back-up) |
| Instellingen Supabase / Vercel | alleen in de dashboards | Vastleggen in een instellingenlijst (§8) |

## 2. Doelen

| Eis | Doel | Haalbaar? |
|---|---|---|
| RPO (max. gegevensverlies) | ≤ 24 uur | Ja: elke nacht om 02:17 UTC |
| RTO (max. hersteltijd) | ≤ 4 uur | Ja: database in minuten; bestanden ± 30 min per 7 GB |
| Dagelijkse kopieën | 30 dagen | Ja (automatische rotatie) |
| Maandelijkse kopieën | 12 maanden | Ja (automatische rotatie) |
| Versleuteld, los van productie | ja | Ja: `age`-versleuteling vóór verzending; privésleutel offline bij de eigenaar |
| Herstelproef | vóór go-live, daarna elk kwartaal | Ja: `restore.py` naar een aparte database |

## 3. Vergelijking

| | A. Supabase Pro | B. Eigen versleutelde back-up | **C. Aanbevolen: Pro + eigen back-up** |
|---|---|---|---|
| Database | dagelijks, 7 dagen | dagelijks 30 d + maandelijks 12 m | beide |
| Originele bestanden | **niet** | ja (incrementeel, versleuteld) | ja |
| Bewaartermijn 30 d / 12 m | nee (7 dagen) | ja | ja |
| Herstel | één klik in dashboard (overschrijft het project) | naar aparte omgeving, script | snel herstel via Pro, lange termijn en bestanden via eigen kopie |
| Gepauzeerd project | voorkomen | niet voorkomen | voorkomen |
| Afhankelijkheid | alleen Supabase | GitHub + STRATO | gespreid |
| Kosten / maand (indicatief) | ± $25 (≈ €23) | € 17,50 (HiDrive Business Essential, 1 TB) + € 0 GitHub Actions | ± € 41 |

Waarom C: Pro alleen voldoet niet (geen bestanden, maar 7 dagen); eigen back-up alleen laat het gratis plan bestaan
(pauzeren na inactiviteit, geen ondersteuning). PITR (± $100/maand per 7 dagen) is voor de pilot niet nodig: RPO 24 uur volstaat.
**Er wordt niets afgesloten zonder uw akkoord.**

GitHub Actions: zolang de repository openbaar is gratis; als privé ± 1.000 van de 2.000 gratis minuten per maand
(back-up ± 10 min/nacht, controle ± 1 min/uur).

## 4. Hoe het werkt

```
GitHub Actions (02:17 UTC)                                  STRATO HiDrive (DE)
  pg_dump als leesrol huos_backup ──► age-versleuteling ──►  db/daily/   (30 dagen)
  (public, auth, storage-metadata)                           db/monthly/ (12 maanden)
  Edge Function huos-ops-backup-export ──► download (120 s-links) ──► age ──► files/current/<hash>.age
                                                              files/deleted/<datum>/ (30 dagen, daarna weg)
  huos_ops_heartbeat('backup' | 'backup_storage') ──► Beheer › Systeemstatus
  mislukt? ──► workflow faalt ──► GitHub mailt de eigenaar
```

- **Geen service_role in GitHub.** De database-dump gebruikt de aparte leesrol `huos_backup` (alleen lezen, kan niets wijzigen —
  getest). De bestanden komen via een Edge Function met een eigen token die alleen kortlevende downloadlinks geeft.
  Supabase S3-sleutels worden bewust niet gebruikt: die omzeilen RLS en zijn gelijk aan service_role.
- **Versleuteling vóór verzending.** STRATO ziet alleen versleutelde blokken; bestandsnamen zijn hashes. De publieke sleutel staat
  in GitHub, de privésleutel **alleen offline** bij u (wachtwoordmanager + papieren kopie in de kluis). Zonder privésleutel
  is herstel onmogelijk — ook voor Horeca United.
- **Incrementeel.** Alleen nieuwe of gewijzigde bestanden worden overgezet.
- **Logs** bevatten alleen aantallen en groottes, geen paden, e-mailadressen of inhoud.

## 5. Verwijderde persoonsgegevens komen niet terug

- Elke definitieve verwijdering (account, onderneming, document, bestand) schrijft één regel in `huos_erasure_log`:
  alleen type + technische sleutel + reden, geen namen of e-mailadressen. De tabel is append-only (ook TRUNCATE geblokkeerd).
- Na elk herstel past `restore.py` automatisch alle regels toe uit (a) de back-up zelf en (b) de nieuwste export uit productie.
  Getest: een ondernemer die ná de back-up werd verwijderd, komt na herstel niet terug (account, zaak, documenten, bestanden).
- Bestanden die in productie zijn verwijderd, verhuizen in de back-up naar `deleted/` en zijn na 30 dagen definitief weg.
- Database-kopieën bevatten verwijderde gegevens maximaal 12 maanden (maandkopie). Dit wordt in de privacyverklaring
  vermeld; bij herstel worden ze direct opnieuw verwijderd.
- **Let op:** de functie voor definitief verwijderen (gepland tijdens de pilot) moet bij elke verwijdering een regel in
  `huos_erasure_log` schrijven. Dat is een harde eis voor die functie.

## 6. Bewaartermijnen en wet

- Fiscale bewaarplicht (7 jaar) geldt voor de administratie van de ondernemer zelf; HUOS is geen archief daarvoor. Back-ups
  zijn bedoeld voor herstel, niet voor archivering: max. 12 maanden.
- Opnemen in de privacyverklaring en verwerkersovereenkomst: back-ups versleuteld in Duitsland (STRATO, sub-verwerker),
  max. 12 maanden, verwijderingen worden bij herstel opnieuw toegepast. STRATO toevoegen aan de lijst (sub)verwerkers.

## 7. Herstel (alleen naar een aparte omgeving)

`scripts/ops/restore.py` weigert: de productiedatabase, de back-upbron zelf, een doel met bestaande HUOS-gegevens, en
een verkeerde sleutel. Het overschrijft nooit iets.

**Herstelproef (vóór go-live, daarna elk kwartaal: januari, april, juli, oktober)**
1. Maak een lege database: een nieuw gratis Supabase-project ("huos-herstelproef") of lokaal PostgreSQL 17.
2. Download de nieuwste `db/daily/…dump.age` en de verwijderlog-export uit productie (Beheer, later knop).
3. `python3 scripts/ops/restore.py --dump … --identity <privésleutel> --target <lege database> --files-remote hidrive:huos-backup --files-dir ./bestanden --erasure-csv verwijderlog.csv`
4. Controleer het rapport: hersteltijd < 4 uur, aantallen kloppen, steekproef van 3 documenten opent goed.
5. Verwijder de proefomgeving en de lokale bestanden. Leg datum, duur en uitkomst vast in `docs/ops/herstelproeven.md`.

**Echt herstel bij een calamiteit**: eerst Supabase Pro-herstel (als het binnen 7 dagen valt), anders een nieuw project
herstellen met `restore.py`, daarna de app laten wijzen naar het nieuwe project. Altijd eerst een kopie van de defecte
database bewaren.

## 8. Wat niet in de database-back-up zit

| Onderdeel | Waar vastgelegd |
|---|---|
| Broncode, migraties, Edge Functions, workflows | GitHub (`pilot-readiness`, later `main`) |
| Edge Function-secrets | Alleen namen in `docs/ops/instellingen.md`; waarden in de wachtwoordmanager |
| Supabase-instellingen (auth-termijnen, SMTP, MFA, redirect-URL's) | `docs/ops/instellingen.md` (handmatig bijhouden) |
| Vercel-instellingen en domeinen | idem |
| Wachtwoorden van accounts | Zitten als hash in de dump; bij herstel in een nieuw project werken ze; anders opnieuw instellen via e-mail |
| MFA-factoren | In de dump; na herstel in een nieuw project opnieuw instellen voor medewerkers (veiliger) |

## 9. Handmatige stappen (één tegelijk, alleen na uw akkoord)

1. Beslissen: Supabase Pro ja/nee; HiDrive-tarief (Business Essential is genoeg).
2. HiDrive-account + map `huos-backup` + app-wachtwoord voor WebDAV.
3. Lokaal een age-sleutel maken (`age-keygen`), privésleutel offline bewaren.
4. Migratie `20261205030000_huos_ops` toepassen (maakt rol `huos_backup` NOLOGIN) — productiewijziging, apart akkoord.
5. In de Supabase SQL-editor zelf: `alter role huos_backup login password '<sterk wachtwoord>';` (wachtwoord nooit in chat).
6. Edge Function `huos-ops-backup-export` uitrollen + secret `HUOS_BACKUP_TOKEN` (≥ 40 tekens) — apart akkoord.
7. GitHub › Settings › Environments › `huos-backup`: secrets `HUOS_BACKUP_DB_URL`, `HUOS_BACKUP_AGE_RECIPIENT`,
   `HUOS_BACKUP_REMOTE`, `HUOS_BACKUP_EXPORT_URL`, `HUOS_BACKUP_TOKEN`, `HUOS_RCLONE_CONF`, `HUOS_SUPABASE_ANON_KEY`.
8. Workflows naar `main` (geplande workflows draaien alleen daar) — apart akkoord. Daarna één keer handmatig starten.
9. Herstelproef uitvoeren (§7). Pas dan is back-up "actief en getest in productie".

## 10. Bestanden

- `scripts/ops/backup.py`, `scripts/ops/restore.py`, `scripts/ops/erasure_replay.sql`, `scripts/ops/healthcheck.py`
- `supabase/functions/huos-ops-backup-export/index.ts`
- `supabase/migrations/20261205030000_huos_ops.sql` (+ rollback)
- `.github/workflows/huos-backup.yml`, `.github/workflows/huos-healthcheck.yml`
- Tests: `tests/ops/backup_restore_test.sh` (19/19), `supabase/tests/local/ops_tests.py` (62/62)
