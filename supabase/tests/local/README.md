# Lokale databasetests (geen productiedata)

Draaien tegen een lokale PostgreSQL 16 met een nabootsing van de Supabase-schema's (`stub.sql`),
waarop de échte migraties worden uitgevoerd:

```bash
initdb -D /tmp/pg/data -A trust -U postgres && pg_ctl -D /tmp/pg/data -o "-p 5499 -k /tmp/pg" start
createdb -h /tmp/pg -p 5499 -U postgres huos
psql -h /tmp/pg -p 5499 -U postgres -d huos -f stub.sql
psql ... -f ../../migrations/20261205010000_huos_pilot_readiness.sql
psql ... -f ../../migrations/20261205020000_huos_document_delivery.sql
python3 concurrency.py      # gelijktijdige uitnodigingsacties (echte parallelle sessies)
python3 delivery_tests.py   # boekhouder-aanlevering: functioneel, beveiliging, dubbele aanlevering
psql ... -f perf.sql && python3 perf_run.py   # 1,8 miljoen documenten, 1.000 ondernemers
```
