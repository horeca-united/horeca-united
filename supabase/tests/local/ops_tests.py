# Tests voor systeemstatus, foutregistratie, opschoning, back-uphartslag en verwijderlog (lokale Postgres, echte migraties).
import psycopg2, psycopg2.extras, uuid, json, subprocess
psycopg2.extras.register_uuid()
DSN = "host=/tmp/pg port=5499 user=postgres dbname=huos_ops"
RUN = uuid.uuid4().hex[:6]
res = []
def conn(user=None, aal='aal1', anon=False, role=None):
    c = psycopg2.connect(DSN); c.autocommit = True
    if user or anon: c.cursor().execute("select public.zz_su(%s::uuid,%s)", (user, aal))
    if role: c.cursor().execute(f"set role {role}")
    return c
def q(c, sql, a=None):
    cur = c.cursor(); cur.execute(sql, a)
    try: return cur.fetchall()
    except psycopg2.ProgrammingError: return None
def ok(name, cond, info=''): res.append(('OK   ' if cond else 'FAIL ') + name + (('  [' + str(info)[:120] + ']') if not cond and info else ''))
def err(name, c, sql, a=None, must=None):
    try: q(c, sql, a); res.append('FAIL ' + name + ' (geen fout)')
    except Exception as e:
        m = str(e).split('\n')[0]
        res.append(('OK   ' if (must is None or must in m) else 'FAIL ') + name + ' -> ' + m[:70])
admin = conn()
q(admin, "truncate public.huos_ops_events, public.huos_ops_heartbeats")
q(admin, "drop schema if exists cron cascade; drop schema if exists net cascade; drop table if exists storage.buckets")
def mkuser(tag):
    u = str(uuid.uuid4()); q(admin, "insert into auth.users(id,email,email_confirmed_at) values (%s,%s,now())", (u, f"{tag}.{RUN}@t.nl")); return u
A = mkuser('a'); ADM = mkuser('adm'); VIEW = mkuser('view'); ADM2 = mkuser('adm2')
OA = q(admin, "insert into public.huos_pilot_organizations(owner_id,name) values (%s,'Zaak A') returning id", (A,))[0][0]
q(admin, "insert into public.huos_staff(user_id,role,scope,active) values (%s,'admin','all',true),(%s,'viewer','all',true),(%s,'admin','all',true)", (ADM, VIEW, ADM2))
q(admin, "insert into auth.mfa_factors(id,user_id,factor_type,status) values (%s,%s,'totp','verified')", (str(uuid.uuid4()), ADM2))
def status(c=None):
    s = q(c or conn(ADM), "select public.huos_system_status()")[0][0]
    return {i['component']: i for i in s['items']}, s

# 1. Opschoning (geen persoonsgegevens/geheimen in meldingen)
san = lambda t: q(admin, "select public.huos_ops_sanitize(%s)", (t,))[0][0]
ok('S1: e-mailadres verwijderd', san('mislukt voor jan.jansen@restaurant.nl bij upload') == 'mislukt voor [e-mail] bij upload', san('mislukt voor jan.jansen@restaurant.nl bij upload'))
ok('S2: JWT verwijderd', 'eyJ' not in san('auth eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.abcDEF123_xyz faalde'))
ok('S3: URL-parameters (ondertekende link) verwijderd', 'token=' not in san('GET https://x.supabase.co/storage/v1/object/sign/a.pdf?token=abc123 403') and 'a.pdf?[…]' in san('GET https://x.supabase.co/storage/v1/object/sign/a.pdf?token=abc123 403'))
ok('S4: wachtwoord/sleutel verborgen', 'geheim123' not in san('password=geheim123 fout') and 'sk_live' not in san('apikey: sk_live_ABC fout'))
ok('S5: lange codes verwijderd', 'A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7' not in san('sleutel A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7 ongeldig'))
ok('S6: IBAN/telefoon/nummers verwijderd', all(x not in san('IBAN NL91 ABNA 0417 1643 00 en 06-12345678') for x in ['0417', '12345678']), san('IBAN NL91 ABNA 0417 1643 00 en 06-12345678'))
ok('S7: maximaal 300 tekens', len(san('x ' * 1000)) <= 300)
ok('S8: korte gewone tekst blijft leesbaar', san('PDF kon niet worden samengevoegd (pagina 3)') == 'PDF kon niet worden samengevoegd (pagina 3)')
ctx = q(admin, "select public.huos_ops_sanitize_ctx(%s::jsonb)", (json.dumps({'page': 'docs', 'email': 'a@b.nl', 'file_name': 'Loonstrook Jan.pdf', 'count': 3, 'status': 'mail a@b.nl'}),))[0][0]
ok('S9: context alleen toegestane sleutels; geen bestandsnaam/e-mail', set(ctx) == {'page', 'count', 'status'} and '[e-mail]' in ctx['status'], ctx)

# 2. Melden vanuit de browser
ca = conn(A)
q(ca, "select public.huos_ops_report('upload','error','upload_failed','Upload van factuur-jan@x.nl.pdf mislukt',%s::jsonb)", (json.dumps({'file_type': 'pdf', 'size_kb': 900}),))
ev = q(admin, "select source,severity,code,message,organization_id,reported_by,occurrences from public.huos_ops_events")
ok('R1: ondernemer kan fout melden, opgeschoond en gekoppeld aan eigen zaak', len(ev) == 1 and '@' not in ev[0][3] and ev[0][4] == OA and str(ev[0][5]) == A, ev)
q(ca, "select public.huos_ops_report('upload','error','upload_failed','Upload van factuur-jan@x.nl.pdf mislukt')")
ok('R2: herhaling binnen 1 uur samengevoegd', q(admin, "select count(*),max(occurrences) from public.huos_ops_events")[0] == (1, 2))
q(ca, "select public.huos_ops_report('upload','critical','x','y')"); q(ca, "select public.huos_ops_report('backup','error','x','y')")
ok('R3: ondernemer kan geen kritiek/back-upmelding vervalsen', q(admin, "select count(*) from public.huos_ops_events")[0][0] == 1)
for i in range(40): q(ca, "select public.huos_ops_report('export','error',%s,'z')", (f'e{i}',))
ok('R4: maximaal 30 meldingen per gebruiker per uur', q(admin, "select count(*) from public.huos_ops_events where reported_by=%s", (A,))[0][0] == 30)
q(conn(anon=True), "select 1")
err('R5: anoniem kan niet melden', conn(anon=True), "select public.huos_ops_report('upload','error','a','b')", None, 'permission denied')
err('R6: ondernemer kan events niet direct inserten', ca, "insert into public.huos_ops_events(source,severity,code,fingerprint) values ('backup','critical','x','x')", None, 'permission denied')
ok('R7: ondernemer ziet geen meldingen (ook niet eigen)', q(ca, "select count(*) from public.huos_ops_events")[0][0] == 0)
err('R8: ondernemer kan heartbeat niet zetten (vals groen)', ca, "select public.huos_ops_heartbeat('backup',true,'ok')", None, 'permission denied')
err('R9: ondernemer kan interne registratie niet aanroepen', ca, "select public.huos_ops_record('backup','critical','x','y')", None, 'permission denied')

# 3. Systeemstatus: toegang
err('T1: ondernemer geen systeemstatus', ca, "select public.huos_system_status()", None, 'Alleen beheerders')
err('T2: viewer-medewerker geen systeemstatus', conn(VIEW), "select public.huos_system_status()", None, 'Alleen beheerders')
err('T3: admin met MFA-factor maar aal1 geweigerd', conn(ADM2, 'aal1'), "select public.huos_system_status()", None, 'Alleen beheerders')
ok('T4: admin met MFA (aal2) krijgt status', 'items' in q(conn(ADM2, 'aal2'), "select public.huos_system_status()")[0][0])
err('T5: ondernemer kan status-rijen niet direct opvragen', ca, "select * from public.huos_ops_status_rows()", None, 'permission denied')

# 4. Statussen zonder metingen: nooit positief
q(admin, "truncate public.huos_ops_events")
st, raw = status()
ok('T6: zonder metingen: opslag/auth/back-ups/e-mail/controle = niet gecontroleerd',
   all(st[k]['status'] == 'niet gecontroleerd' for k in ['storage', 'auth', 'backup', 'backup_storage', 'email', 'healthcheck']), {k: st[k]['status'] for k in st})
ok('T7: database actief (de query zelf is de controle)', st['database']['status'] == 'actief')
ok('T8: alle 11 onderdelen aanwezig', set(st) == {'database', 'storage', 'auth', 'email', 'backup', 'backup_storage', 'uploads', 'exports', 'jobs', 'errors', 'healthcheck'}, sorted(st))
ok('T9: geen planner lokaal -> achtergrond niet gecontroleerd', st['jobs']['status'] == 'niet gecontroleerd')

# 5. Back-uphartslag via leesrol
bk = conn(role='huos_backup')
q(bk, "select public.huos_ops_heartbeat('backup',true,'dump 12 MB, versleuteld')")
st, _ = status(); ok('B1: back-uprol meldt geslaagde back-up -> actief', st['backup']['status'] == 'actief')
err('B2: back-uprol kan niets wijzigen in klantdata', bk, "update public.huos_pilot_organizations set name='x'", None, 'permission denied')
ok('B3: back-uprol kan alles lezen (ook auth)', q(bk, "select count(*) from auth.users")[0][0] >= 4)
q(admin, "update public.huos_ops_heartbeats set last_ok_at=now()-interval '30 hours', last_check_at=now()-interval '30 hours' where component='backup'")
ok('B4: back-up 30 uur oud -> waarschuwing', status()[0]['backup']['status'] == 'waarschuwing')
q(admin, "update public.huos_ops_heartbeats set last_ok_at=now()-interval '51 hours' where component='backup'")
ok('B5: back-up 51 uur oud -> storing', status()[0]['backup']['status'] == 'storing')
q(bk, "select public.huos_ops_heartbeat('backup_storage',false,'rclone: 401 voor user@hidrive.nl token=abc')")
st, raw = status()
ok('B6: mislukte back-up -> storing + kritieke melding', st['backup_storage']['status'] == 'storing' and st['errors']['status'] == 'storing')
ok('B7: foutdetail opgeschoond (geen e-mail/token)', '@' not in json.dumps(raw) and 'abc' not in st['backup_storage']['detail'], st['backup_storage']['detail'])
q(bk, "select public.huos_ops_heartbeat('backup_storage',true,'812 bestanden')")
ok('B8: daarna geslaagd -> actief', status()[0]['backup_storage']['status'] == 'actief')

# 6. Controle van buitenaf, e-mail, uploads, achtergrond
sr = conn(role='service_role')
for c in ['healthcheck', 'auth', 'storage']: q(sr, "select public.huos_ops_heartbeat(%s,true,null)", (c,))
st, _ = status(); ok('H1: na controle van buitenaf: auth/opslag/controle actief', all(st[k]['status'] == 'actief' for k in ['healthcheck', 'auth', 'storage']), {k: st[k] for k in ['storage']})
q(admin, "update public.huos_ops_heartbeats set last_check_at=now()-interval '4 hours' where component='auth'")
ok('H2: verouderde controle -> niet gecontroleerd (geen oud groen)', status()[0]['auth']['status'] == 'niet gecontroleerd')
q(sr, "select public.huos_ops_heartbeat('storage',false,'download 403')")
ok('H3: mislukte downloadproef -> storing', status()[0]['storage']['status'] == 'storing')
q(sr, "select public.huos_ops_heartbeat('email',true,null)")
ok('E1: geslaagde verzending -> e-mail actief', status()[0]['email']['status'] == 'actief')
q(sr, "select public.huos_ops_heartbeat('email',false,'SMTP 535 voor info@zaak.nl')")
ok('E2: laatste verzending mislukt -> storing', status()[0]['email']['status'] == 'storing')
q(sr, "select public.huos_ops_heartbeat('email',true,null)")
ok('E3: daarna geslaagd -> waarschuwing (fout in 24 u)', status()[0]['email']['status'] == 'waarschuwing')
for i in range(3): q(ca, "select public.huos_ops_report('upload','error',%s,'x')", (f'u{i}',))
ok('U1: 3 mislukte uploads -> waarschuwing', status()[0]['uploads']['status'] == 'waarschuwing')
for i in range(3): q(ca, "select public.huos_ops_report('upload','error',%s,'x')", (f'v{i}',))
ok('U2: 6 mislukte uploads -> storing', status()[0]['uploads']['status'] == 'storing')
ok('U3: exports zonder meldingen -> actief', status()[0]['exports']['status'] == 'actief')

subprocess.run(['psql', '-h', '/tmp/pg', '-p', '5499', '-U', 'postgres', '-q', '-d', 'huos_ops', '-f', 'ops_stub.sql'], check=True, capture_output=True)
q(admin, "delete from cron.job; delete from cron.job_run_details; delete from net._http_response")
q(admin, "insert into cron.job(jobname,active) values ('send-contract-reminders-daily',false)")
st, _ = status(); ok('J1: planner aanwezig, gepauzeerde taak, geen fouten -> actief', st['jobs']['status'] == 'actief' and '1 gepauzeerd' in st['jobs']['detail'], st['jobs'])
q(admin, "insert into net._http_response(status_code,timed_out) values (null,true)")
ok('J2: stil mislukt uitgaand verzoek (time-out) -> storing', status()[0]['jobs']['status'] == 'storing')
q(admin, "delete from net._http_response; insert into cron.job_run_details(jobid,status) values (1,'failed')")
ok('J3: mislukte cron-run -> storing', status()[0]['jobs']['status'] == 'storing')
q(admin, "delete from cron.job_run_details; update storage.buckets set public=true")
ok('J4: bucket openbaar -> opslag storing, ook bij geslaagde proef', (q(sr, "select public.huos_ops_heartbeat('storage',true,null)") or True) and status()[0]['storage']['status'] == 'storing')
q(admin, "update storage.buckets set public=false")

# 7. Samenvatting voor de controle van buitenaf
ov = q(sr, "select public.huos_ops_overall()")[0][0]
ok('O1: samenvatting bevat alleen onderdeelnamen (geen details)', set(ov) == {'storing', 'waarschuwing', 'niet_gecontroleerd'} and 'uploads' in ov['storing'], ov)
err('O2: ondernemer kan samenvatting niet opvragen', ca, "select public.huos_ops_overall()", None, 'permission denied')

# 8. Oplossen
eid = q(admin, "select id from public.huos_ops_events where resolved_at is null order by id limit 1")[0][0]
err('X1: viewer kan niet oplossen', conn(VIEW), "select public.huos_ops_resolve(%s)", (eid,), 'Alleen beheerders')
q(conn(ADM), "select public.huos_ops_resolve(%s)", (eid,))
ok('X2: admin lost melding op', q(admin, "select resolved_by from public.huos_ops_events where id=%s", (eid,))[0][0] is not None)

# 9. Verwijderlog
n0 = q(admin, "select count(*) from public.huos_erasure_log")[0][0]
q(admin, "insert into public.huos_erasure_log(subject_type,subject_id,reason) values ('document',%s,'user_request')", (str(uuid.uuid4()),))
err('L1: verwijderlog niet wijzigbaar (ook niet door postgres)', admin, "update public.huos_erasure_log set reason='admin'", None, 'append-only')
err('L2: verwijderlog niet verwijderbaar', admin, "delete from public.huos_erasure_log", None, 'append-only')
ok('L3: ondernemer ziet verwijderlog niet', q(ca, "select count(*) from public.huos_erasure_log")[0][0] == 0)
ok('L4: admin (MFA) ziet verwijderlog', q(conn(ADM), "select count(*) from public.huos_erasure_log")[0][0] == n0 + 1)
err('L6: verwijderlog niet te legen met TRUNCATE', admin, "truncate public.huos_erasure_log", None, 'append-only')
err('L5: onbekend reden-type geweigerd', admin, "insert into public.huos_erasure_log(subject_type,subject_id,reason) values ('user','x','zomaar')", None, 'check')

# 10. Bestandenlijst voor back-up
q(admin, "insert into storage.objects(bucket_id,name,metadata) values ('huos-pilot-private',%s,'{\"size\":1234}'),('ander-bucket','x/y.pdf','{}')", (f"{A}/{OA}/{RUN}.pdf",))
rows = q(sr, "select name,size from public.huos_ops_backup_objects('',200)")
ok('K1: back-uplijst alleen privébucket, met grootte', any(r[1] == 1234 for r in rows) and all(not r[0].startswith('x/') for r in rows), rows)
err('K2: ondernemer kan back-uplijst niet opvragen', ca, "select * from public.huos_ops_backup_objects()", None, 'permission denied')
err('K3: back-uprol kan back-uplijst niet opvragen (alleen Edge Function)', bk, "select * from public.huos_ops_backup_objects()", None, 'permission denied')
ok('K4: maximaal 200 per pagina', q(sr, "select count(*) from public.huos_ops_backup_objects('',5000)")[0][0] <= 200)

print('\n'.join(res)); print(f"\n{sum(r.startswith('OK') for r in res)}/{len(res)} geslaagd")
