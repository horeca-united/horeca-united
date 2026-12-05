# Gepauzeerde achtergrondtaken

## send-contract-reminders-daily (v1)

| | |
| --- | --- |
| Gepauzeerd op | 2026-12-05, met akkoord van de eigenaar |
| Hoe | `select cron.alter_job(job_id := 1, active := false);` |
| Wat is er NIET verwijderd | de taak zelf (cron job 1), de Edge Function `send-contract-reminders` (v1), de tabel `contract_reminders`, de vault-geheimen `contract_reminder_project_url` en `contract_reminder_anon_key` |

### Waarom

- De taak draaide sinds 17 september 2026 elke dag om 07:00 UTC (80 keer).
- `cron.job_run_details` meldde elke keer "succeeded", maar dat betekent alleen dat het verzoek in de wachtrij is gezet.
- Werkelijke uitkomst (5 december 2026): de functie antwoordde na 7 seconden met **503** (`RESEND_API_KEY is not configured`);
  `pg_net` had na 5 seconden al opgegeven (time-out). De taak faalde dus elke dag zonder dat iemand dat zag.
- De taak hoort bij v1: hij leest `contract_reminders` (0 rijen) en mailt via Resend, dat voor de pilot geparkeerd is.
  HUOS 2.0 gebruikt deze taak niet; contracttermijnen staan in v2 in `huos_pilot_contracts`.

### Opnieuw activeren (alleen na akkoord)

1. Bepaal eerst of v1-herinneringen nog nodig zijn. Voor v2 hoort een nieuwe herinnering op `huos_pilot_contracts` te komen,
   niet deze v1-taak.
2. Als de taak terug moet: zet `RESEND_API_KEY` en `RESEND_FROM_EMAIL` als Edge Function-geheim, sluit een verwerkersovereenkomst
   met Resend en neem Resend op in het verwerkersoverzicht.
3. Verhoog de time-out zodat de uitkomst wordt vastgelegd: in de taak `timeout_milliseconds := 30000` meegeven aan `net.http_post`.
4. Activeren: `select cron.alter_job(job_id := 1, active := true);`
5. De dag erna controleren: `select status_code, error_msg from net._http_response order by created desc limit 1;`
   moet 200 zijn. De systeemstatus in HUOS Beheer toont dit ook.

### Oorspronkelijke definitie (ter referentie)

```sql
-- schedule: '0 7 * * *'  (dagelijks 07:00 UTC), username postgres
select net.http_post(
  url := (select decrypted_secret from vault.decrypted_secrets where name = 'contract_reminder_project_url')
    || '/functions/v1/send-contract-reminders',
  headers := jsonb_build_object(
    'Content-Type', 'application/json',
    'Authorization', 'Bearer ' ||
      (select decrypted_secret from vault.decrypted_secrets where name = 'contract_reminder_anon_key')
  ),
  body := jsonb_build_object('scheduled_at', now())
);
```

## Overige achtergrondprocessen (gecontroleerd 2026-12-05)

| Proces | Status |
| --- | --- |
| Andere cron-taken | Geen |
| Database-webhooks (`supabase_functions.hooks`) | Geen |
| Triggers die externe aanroepen doen (`net.http_*`) | Geen |
| Wachtrij uitgaande verzoeken (`net.http_request_queue`) | Leeg |
| Edge Functions zonder planning: `notify-proposal`, `send-upload-confirmation`, `extract-pdf` (v1) | Worden alleen door de oude v1-pagina aangeroepen; geen aanroepen in de laatste 24 uur |
