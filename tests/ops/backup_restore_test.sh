#!/usr/bin/env bash
# Eind-tot-eindtest back-up + herstel met synthetische gegevens (lokale Postgres, lokaal 'extern' doel).
set -uo pipefail
cd "$(dirname "$0")"; H=$(pwd); OPS=$H/../../scripts/ops; LOC=$H/../../supabase/tests/local; MIG=$H/../../supabase/migrations
P="psql -h /tmp/pg -p 5499 -U postgres -v ON_ERROR_STOP=1 -q"; pass=0; fail=0
ok(){ if eval "$2"; then echo "OK   $1"; pass=$((pass+1)); else echo "FAIL $1"; fail=$((fail+1)); fi; }
FXPORT=$((20000 + RANDOM % 20000)); W=$(mktemp -d); export HUOS_BACKUP_REMOTE=$W/remote; mkdir -p $W/store $W/remote
$P -c "drop database if exists huos_bkprod" -c "drop database if exists huos_restore" -c "drop database if exists huos_restore2" -c "create database huos_bkprod" -c "create database huos_restore" -c "create database huos_restore2" postgres
for f in $LOC/stub.sql $MIG/20261205010000_huos_pilot_readiness.sql $MIG/20261205020000_huos_document_delivery.sql $MIG/20261205030000_huos_ops.sql; do $P -d huos_bkprod -f $f 2>&1 | grep -v NOTICE; done
# synthetische 'productie': 2 ondernemers, elk 3 documenten met bestand
$P -d huos_bkprod <<'SQL'
insert into auth.users(id,email) values ('00000000-0000-0000-0000-00000000000a','a@test.invalid'),('00000000-0000-0000-0000-00000000000b','b@test.invalid');
insert into public.huos_pilot_organizations(id,owner_id,name) values ('0000000a-0000-0000-0000-000000000000','00000000-0000-0000-0000-00000000000a','Zaak A'),('0000000b-0000-0000-0000-000000000000','00000000-0000-0000-0000-00000000000b','Zaak B');
insert into public.huos_pilot_documents(organization_id,uploaded_by,storage_path,file_name,file_type,category)
select o.id, o.owner_id, o.owner_id||'/'||o.id||'/doc'||g||'.pdf', 'doc'||g||'.pdf','application/pdf','invoice' from public.huos_pilot_organizations o, generate_series(1,3) g;
insert into storage.objects(bucket_id,name,metadata) select 'huos-pilot-private', storage_path, '{"size":20}' from public.huos_pilot_documents;
alter role huos_backup login;  -- alleen lokaal; in productie zet de eigenaar dit zelf, met wachtwoord
SQL
$P -d huos_bkprod -Atc "select storage_path from public.huos_pilot_documents" | while read p; do mkdir -p "$W/store/$(dirname $p)"; echo "inhoud $p" > "$W/store/$p"; done
age-keygen -o $W/key.txt 2>/dev/null; export HUOS_BACKUP_AGE_RECIPIENT=$(age-keygen -y $W/key.txt)
export HUOS_BACKUP_DB_URL="postgresql://huos_backup@/huos_bkprod?host=/tmp/pg&port=5499" HUOS_BACKUP_TOKEN=$(head -c 40 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 48)
export HUOS_BACKUP_EXPORT_URL=http://127.0.0.1:$FXPORT/
python3 fake_export.py "host=/tmp/pg port=5499 user=postgres dbname=huos_bkprod" $W/store $HUOS_BACKUP_TOKEN $FXPORT & FX=$!; sleep 1
python3 $OPS/backup.py > $W/run1.txt; rc=$?
ok "back-up slaagt (database + bestanden)" "[ $rc = 0 ] && grep -q 'bestanden: geslaagd (6)' $W/run1.txt"
ok "dump is versleuteld (geen leesbare e-mail of bedrijfsnaam)" "! grep -rqa -e 'test.invalid' -e 'Zaak A' $W/remote"
ok "bestandsnamen op doel zijn hashes" "! find $W/remote -name '*doc*' | grep -q ."
ok "dagelijkse + maandelijkse kopie + controlesom" "[ \$(ls $W/remote/db/daily/*.age | wc -l) = 1 ] && [ \$(ls $W/remote/db/monthly/*.age | wc -l) = 1 ] && ls $W/remote/db/daily/*.sha256 >/dev/null"
ok "systeemstatus: back-ups actief" "[ \"\$($P -d huos_bkprod -Atc \"select string_agg(status,',' order by component) from public.huos_ops_status_rows() where component like 'backup%'\")\" = 'actief,actief' ]"
python3 $OPS/backup.py files > $W/run2.txt
ok "tweede run incrementeel: 0 nieuw overgezet" "$P -d huos_bkprod -Atc \"select detail from public.huos_ops_heartbeats where component='backup_storage'\" | grep -q '0 nieuw, 0 gewijzigd'"
# Na de back-up: ondernemer B laat zijn gegevens verwijderen (verwijderlog in productie)
$P -d huos_bkprod <<'SQL'
insert into public.huos_erasure_log(subject_type,subject_id,reason) values ('user','00000000-0000-0000-0000-00000000000b','account_deletion'),('organization','0000000b-0000-0000-0000-000000000000','account_deletion');
delete from storage.objects where name like '00000000-0000-0000-0000-00000000000b/%';
delete from public.huos_pilot_documents where organization_id='0000000b-0000-0000-0000-000000000000';
delete from public.huos_pilot_organizations where id='0000000b-0000-0000-0000-000000000000'; delete from auth.users where id='00000000-0000-0000-0000-00000000000b';
SQL
$P -d huos_bkprod -c "\copy (select subject_type, subject_id from public.huos_erasure_log) to '$W/erasure.csv' csv header"
rm -rf $W/store/00000000-0000-0000-0000-00000000000b
DUMP=$(ls $W/remote/db/daily/*.age)
ok "herstel weigert productie als doel" "! python3 $OPS/restore.py --dump $DUMP --identity $W/key.txt --target 'postgresql://postgres@db.yyvzqnjumnpotawnrvfw.supabase.co/postgres' 2>/dev/null"
ok "herstel weigert de back-upbron zelf" "! python3 $OPS/restore.py --dump $DUMP --identity $W/key.txt --target 'postgresql://postgres@/huos_bkprod?host=/tmp/pg&port=5499' 2>/dev/null"
ok "herstel weigert zonder juiste sleutel" "age-keygen -o $W/wrong.txt 2>/dev/null; ! python3 $OPS/restore.py --dump $DUMP --identity $W/wrong.txt --target 'postgresql://postgres@/huos_restore2?host=/tmp/pg&port=5499' 2>/dev/null"
python3 $OPS/restore.py --dump $DUMP --identity $W/key.txt --target "postgresql://postgres@/huos_restore?host=/tmp/pg&port=5499" \
   --files-remote $W/remote --files-dir $W/restored --erasure-csv $W/erasure.csv --report $W/rapport.json > $W/restore.txt 2>&1; rc=$?
ok "herstel naar aparte database slaagt" "[ $rc = 0 ]"
R="$P -d huos_restore -Atc"
ok "B is na herstel NIET teruggekomen (account, zaak, documenten)" "[ \"\$($R \"select (select count(*) from auth.users where email like 'b@%')+(select count(*) from public.huos_pilot_organizations where name='Zaak B')+(select count(*) from public.huos_pilot_documents where organization_id='0000000b-0000-0000-0000-000000000000')\")\" = 0 ]"
ok "A is volledig hersteld (zaak + 3 documenten)" "[ \"\$($R \"select count(*) from public.huos_pilot_documents where organization_id='0000000a-0000-0000-0000-000000000000'\")\" = 3 ]"
ok "alleen bestanden van A teruggezet, inhoud klopt" "[ \$(find $W/restored -type f | wc -l) = 3 ] && grep -q 'inhoud 00000000-0000-0000-0000-00000000000a' \$(find $W/restored -type f | head -1)"
ok "herstelrapport met hersteltijd, zonder persoonsgegevens" "grep -q duur_seconden $W/rapport.json && ! grep -q '@' $W/rapport.json"
ok "herstel weigert een doel dat al gegevens bevat" "! python3 $OPS/restore.py --dump $DUMP --identity $W/key.txt --target 'postgresql://postgres@/huos_restore?host=/tmp/pg&port=5499' 2>/dev/null"
# Rotatie: 31 dagen oude dagkopie en 13 maanden oude maandkopie worden opgeruimd; recente blijven
OLD=$(date -u -d '-31 days' +%Y-%m-%d); OLDM=$(date -u -d '-13 months' +%Y-%m); KEEPM=$(date -u -d '-11 months' +%Y-%m)
touch $W/remote/db/daily/huos-db-${OLD}T0300Z.dump.age $W/remote/db/monthly/huos-db-$OLDM.dump.age $W/remote/db/monthly/huos-db-$KEEPM.dump.age
mkdir -p $W/remote/files/deleted/$OLD; touch $W/remote/files/deleted/$OLD/x.age
python3 $OPS/backup.py db > /dev/null
ok "rotatie: >30 dagen en >12 maanden weg, 11 maanden blijft" "[ ! -e $W/remote/db/daily/huos-db-${OLD}T0300Z.dump.age ] && [ ! -e $W/remote/db/monthly/huos-db-$OLDM.dump.age ] && [ -e $W/remote/db/monthly/huos-db-$KEEPM.dump.age ] && [ ! -d $W/remote/files/deleted/$OLD ]"
python3 $OPS/backup.py files > /dev/null
ok "in productie verwijderde bestanden verhuizen naar deleted/ (30 dagen)" "[ \$(find $W/remote/files/deleted -name '*.age' | wc -l) = 3 ] && [ \$(ls $W/remote/files/current | wc -l) = 3 ]"
# Mislukking wordt zichtbaar
HUOS_BACKUP_TOKEN=fout python3 $OPS/backup.py files > /dev/null; rc=$?
ok "mislukte back-up: taak faalt (GitHub mailt) en status = storing" "[ $rc = 1 ] && [ \"\$($P -d huos_bkprod -Atc \"select status from public.huos_ops_status_rows() where component='backup_storage'\")\" = storing ]"
ok "huos_backup kan niets wijzigen" "! psql 'postgresql://huos_backup@/huos_bkprod?host=/tmp/pg&port=5499' -Atqc \"delete from public.huos_pilot_documents\" 2>/dev/null"
kill $FX; $P -d huos_bkprod -c "alter role huos_backup nologin"
echo; echo "$pass/$((pass+fail)) geslaagd"; [ -n "${KEEP:-}" ] || rm -rf $W; echo W=$W
