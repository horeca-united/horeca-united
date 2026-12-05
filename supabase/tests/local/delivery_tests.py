# Functionele, beveiligings- en gelijktijdigheidstests voor de boekhouder-aanlevering (lokale Postgres, echte migraties).
import psycopg2, psycopg2.extras, threading, uuid, json
psycopg2.extras.register_uuid()
DSN = "host=/tmp/pg port=5499 user=postgres dbname=huos"
RUN = uuid.uuid4().hex[:6]
res = []
def conn(user=None, aal='aal1', anon=False):
    c = psycopg2.connect(DSN); c.autocommit = True
    if user or anon: c.cursor().execute("select public.zz_su(%s::uuid,%s)", (user, aal))
    return c
def q(c, sql, a=None):
    cur = c.cursor(); cur.execute(sql, a)
    try: return cur.fetchall()
    except psycopg2.ProgrammingError: return None
def ok(name, cond): res.append(('OK   ' if cond else 'FAIL ') + name)
def err(name, c, sql, a=None, must=None):
    try: q(c, sql, a); res.append('FAIL ' + name + ' (geen fout)')
    except Exception as e:
        m = str(e).split('\n')[0]
        res.append(('OK   ' if (must is None or must in m) else 'FAIL ') + name + ' -> ' + m[:70])
admin = conn()
def mkuser(tag):
    u = str(uuid.uuid4()); q(admin, "insert into auth.users(id,email,email_confirmed_at) values (%s,%s,now())", (u, f"{tag}.{RUN}@t.nl")); return u
A = mkuser('a'); B = mkuser('b'); ADM = mkuser('adm'); VIEW = mkuser('view')
OA = q(admin, "insert into public.huos_pilot_organizations(owner_id,name,fiscal_year_start_month) values (%s,'Zaak A',7) returning id", (A,))[0][0]
OB = q(admin, "insert into public.huos_pilot_organizations(owner_id,name) values (%s,'Zaak B') returning id", (B,))[0][0]
q(admin, "insert into public.huos_staff(user_id,role,scope,active) values (%s,'admin','all',true),(%s,'viewer','organization',true)", (ADM, VIEW))
q(admin, "update public.huos_staff set scope_values=array[%s::text] where user_id=%s", (OB, VIEW))
def doc(org, owner, cat='invoice', date=None, sup=None, nr=None, amt=None, vat=None, size=500000):
    return q(admin, """insert into public.huos_pilot_documents(organization_id,uploaded_by,storage_path,file_name,file_type,category,invoice_date,supplier_hint,invoice_number,amount_incl_vat,vat_amount,file_size)
      values (%s,%s,%s,%s,'application/pdf',%s,%s,%s,%s,%s,%s,%s) returning id""",
      (org, owner, f"{owner}/{org}/{uuid.uuid4()}.pdf", f"f{uuid.uuid4().hex[:5]}.pdf", cat, date, sup, nr, amt, vat, size))[0][0]
da = [doc(OA, A, date=f'2026-0{m}-15', sup='Sligro' if m % 2 else 'Hanos', nr=f'S{m}', amt=121*m, vat=21*m) for m in range(1, 7)]
dmand = doc(OA, A, cat='mandate')
db = [doc(OB, B, date='2026-03-01', sup='Sligro') for _ in range(2)]
ca, cb = conn(A), conn(B)

# Metadata
q(ca, "select public.huos_doc_meta_set(%s,'2026-01-20','S1-X',242,42,'Sligro',null,null,false)", (da[0],))
ok('D1: ondernemer past eigen factuurgegevens aan', q(admin, "select invoice_number,meta_source from public.huos_pilot_documents where id=%s", (da[0],))[0] == ('S1-X', 'customer'))
err('D2: andere ondernemer past document A niet aan', cb, "select public.huos_doc_meta_set(%s,null,null,null,null,null)", (da[0],), 'Geen rechten')
err('D3: anoniem geen toegang', conn(anon=True), "select public.huos_doc_meta_set(%s,null,null,null,null,null)", (da[0],), 'permission denied')
err('D4: btw hoger dan totaal geweigerd', ca, "select public.huos_doc_meta_set(%s,null,null,100,200,null)", (da[0],), 'btw')
err('D5: onmogelijke factuurdatum geweigerd', ca, "select public.huos_doc_meta_set(%s,'1990-01-01',null,null,null,null)", (da[0],), 'factuurdatum')
q(ca, "select public.huos_doc_meta_set(%s,'2025-01-01','AUTO',1,0,'Auto',null,null,true)", (da[0],))
ok('D6: automatische herkenning overschrijft invoer ondernemer niet', q(admin, "select invoice_number,supplier_hint from public.huos_pilot_documents where id=%s", (da[0],))[0] == ('S1-X', 'Sligro'))
err('D7: machtiging kan niet worden aangepast', ca, "select public.huos_doc_meta_set(%s,null,null,null,null,null)", (dmand,), 'niet worden aangepast')
ok('D8: documentdatum volgt factuurdatum', str(q(admin, "select doc_date from public.huos_pilot_documents where id=%s", (da[0],))[0][0]) == '2026-01-20')

# Overzicht en filters
pg = q(ca, "select id,total_count from public.huos_docs_page(%s)", (OA,))
ok('D9: overzicht toont 6 eigen documenten (machtiging niet)', len(pg) == 6 and pg[0][1] == 6)
ok('D10: filter leverancier + periode', q(ca, "select count(*) from public.huos_docs_page(%s,'2026-01-01','2026-03-31','sligro')", (OA,))[0][0] == 2)
ok('D11: paginering (2 per pagina, totaal 6)', [r[1] for r in q(ca, "select id,total_count from public.huos_docs_page(%s,null,null,null,null,null,null,2,4)", (OA,))] == [6, 6])
err('D12: overzicht van andere onderneming geweigerd', ca, "select * from public.huos_docs_page(%s)", (OB,), 'Geen rechten')
ok('D13: lijst leveranciers alleen eigen', sorted(r[0] for r in q(ca, "select supplier from public.huos_doc_suppliers(%s)", (OA,))) == ['Hanos', 'Sligro'])

# Aanleveren
err('D14: document van andere onderneming in aanlevering geweigerd', ca, "select public.huos_delivery_create(%s,%s::uuid[],'pdf_files','boekhouder@kantoor.nl')", (OA, [da[1], db[0]]), 'horen niet bij')
err('D15: machtiging kan niet mee in aanlevering', ca, "select public.huos_delivery_create(%s,%s::uuid[],'zip',null)", (OA, [dmand]), 'horen niet bij')
err('D16: aanleveren voor andere onderneming geweigerd', ca, "select public.huos_delivery_create(%s,%s::uuid[],'zip',null)", (OB, [db[0]]), 'Geen rechten')
err('D17: ongeldig e-mailadres ontvanger', ca, "select public.huos_delivery_create(%s,%s::uuid[],'zip','geen-adres')", (OA, [da[1]]), 'e-mailadres')
r = q(ca, "select public.huos_delivery_create(%s,%s::uuid[],'pdf_files','boekhouder@kantoor.nl','{\"periode\":\"K1\"}')", (OA, da[:3]))[0][0]
d1 = r['delivery_id']
ok('D18: export aangemaakt, documenten nog NIET aangeleverd', r['ok'] and q(admin, "select count(*) from public.huos_pilot_documents where id = any(%s::uuid[]) and delivery_state='pending' and last_exported_at is not null", (da[:3],))[0][0] == 3)
r2 = q(ca, "select public.huos_delivery_create(%s,%s::uuid[],'zip',null)", (OA, da[:3]))[0][0]
ok('D19: zelfde documenten nogmaals exporteren -> waarschuwing (al geëxporteerd)', r2['ok'] is False and r2['already_exported'] == 3)
q(ca, "select public.huos_delivery_set_status(%s,'sent')", (d1,))
st = q(admin, "select delivery_state,delivered_count,last_delivered_at is not null from public.huos_pilot_documents where id=%s", (da[0],))[0]
ok('D20: na "verzonden" -> aangeleverd, teller 1, datum vastgelegd', st == ('delivered', 1, True))
r3 = q(ca, "select public.huos_delivery_create(%s,%s::uuid[],'zip','boekhouder@kantoor.nl')", (OA, da[:4]))[0][0]
ok('D21: onbedoeld dubbel aanleveren tegengehouden (3 al aangeleverd)', r3['ok'] is False and r3['already_delivered'] == 3)
r4 = q(ca, "select public.huos_delivery_create(%s,%s::uuid[],'zip','boekhouder@kantoor.nl','{}',true)", (OA, da[:4]))[0][0]
ok('D22: bewust opnieuw versturen kan (gemarkeerd als herhaling)', r4['ok'] and r4['resend'])
q(ca, "select public.huos_delivery_set_status(%s,'sent')", (r4['delivery_id'],))
ok('D23: na tweede verzending teller 2 en eerdere aanlevering bewaard', q(admin, "select delivered_count from public.huos_pilot_documents where id=%s", (da[0],))[0][0] == 2
   and q(ca, "select count(*) from public.huos_document_delivery_items where document_id=%s", (da[0],))[0][0] == 2)
q(ca, "select public.huos_delivery_set_status(%s,'cancelled','per ongeluk')", (r4['delivery_id'],))
ok('D24: verzending terugdraaien (annuleren) -> teller terug naar 1, document 4 weer open',
   q(admin, "select delivered_count from public.huos_pilot_documents where id=%s", (da[0],))[0][0] == 1
   and q(admin, "select delivery_state from public.huos_pilot_documents where id=%s", (da[3],))[0][0] == 'pending')
q(ca, "select public.huos_delivery_set_status(%s,'confirmed')", (d1,))
err('D25: bevestigde aanlevering kan niet terug naar verzonden', ca, "select public.huos_delivery_set_status(%s,'sent')", (d1,), 'huidige status')
err('D26: andere ondernemer kan status niet wijzigen', cb, "select public.huos_delivery_set_status(%s,'cancelled')", (d1,), 'niet gevonden')
ok('D27: andere ondernemer ziet aanleveringen/regels/log van A niet',
   q(cb, "select (select count(*) from public.huos_document_deliveries)+(select count(*) from public.huos_document_delivery_items)+(select count(*) from public.huos_document_events)")[0][0] == 0)
ok('D28: eigenaar ziet eigen historie', q(ca, "select count(*) from public.huos_delivery_history(%s)", (OA,))[0][0] == 2)
f = q(ca, "select storage_path from public.huos_delivery_files(%s)", (d1,))
ok('D29: bestanden van aanlevering alleen eigen paden', len(f) == 3 and all(p[0].startswith(A + '/' + str(OA)) for p in f))
err('D30: andere ondernemer krijgt bestandslijst niet', cb, "select * from public.huos_delivery_files(%s)", (d1,), 'niet gevonden')
for stmt in ["insert into public.huos_document_events(organization_id,action) values ('%s','delivery_sent')" % OA,
             "update public.huos_document_events set action='delivery_sent'", "delete from public.huos_document_events",
             "update public.huos_document_deliveries set status='confirmed'", "insert into public.huos_document_delivery_items values ('%s','%s','%s')" % (d1, da[5], OA)]:
    err('D31: auditlog/aanleveringen niet rechtstreeks te wijzigen: ' + stmt.split(' ')[0], ca, stmt, None, 'permission denied')
ids = q(ca, "select public.huos_docs_select_ids(%s,null,null,null,null,true)", (OA,))[0][0]
ok("D32: selectie alleen nog niet aangeleverd (3 van 6)", len(ids) == 3)
st = {r[0]: r for r in q(ca, "select period,received,delivered,pending,pct,amount_incl_vat,vat_amount from public.huos_delivery_stats(%s,'quarter')", (OA,))}
ok('D33: dashboard per kwartaal klopt (K1: 3 ontvangen, 3 aangeleverd, 100%)', st['2026-K1'][1:5] == (3, 3, 0, 100.0))
yr = q(ca, "select period,received from public.huos_delivery_stats(%s,'year')", (OA,))
ok('D34: boekjaar volgt start in juli (2025/26)', yr == [('2025/26', 6)])
ok('D35: totaalbedragen en btw opgeteld', q(ca, "select sum(amount_incl_vat),sum(vat_amount) from public.huos_delivery_stats(%s,'month')", (OA,))[0] == (242 + 121*2+121*3+121*4+121*5+121*6, 42 + 21*2+21*3+21*4+21*5+21*6))
q(ca, "select public.huos_doc_meta_set(%s,'2026-02-15','S2',null,null,'Hanos',null,null,false)", (da[3],))
ok('D36: mogelijke dubbele factuur gesignaleerd (zelfde leverancier + nummer)', q(ca, "select bool_or(possible_duplicate) from public.huos_docs_page(%s)", (OA,))[0][0] is True)
err('D37: meer dan 2000 documenten per aanlevering geweigerd', ca, "select public.huos_delivery_create(%s,array(select gen_random_uuid() from generate_series(1,2001)),'zip',null)", (OA,), '2000')
# Medewerkers
cad = conn(ADM, 'aal1'); cv = conn(VIEW, 'aal1')
ok('D38: beheerder ziet overzicht en historie van A (alleen lezen)', q(cad, "select count(*) from public.huos_docs_page(%s)", (OA,))[0][0] == 6 and q(cad, "select count(*) from public.huos_document_deliveries where organization_id=%s", (OA,))[0][0] == 2)
err('D39: beheerder kan geen aanlevering namens klant maken', cad, "select public.huos_delivery_create(%s,%s::uuid[],'zip',null)", (OA, [da[5]]), 'Geen rechten')
err('D40: medewerker zonder toegang tot A geweigerd', cv, "select * from public.huos_docs_page(%s)", (OA,), 'Geen rechten')
ok('D41: medewerker ziet geen aanleveringen van A', q(cv, "select count(*) from public.huos_document_deliveries")[0][0] == 0)
# Geblokkeerde ondernemer
q(admin, "insert into public.huos_pilot_participants(email,user_id,organization_id,status) values (%s,%s,%s,'blocked')", (f"a.{RUN}@t.nl", A, OA))
cblk = conn(A)
for name, sql in [('overzicht', "select * from public.huos_docs_page('%s')" % OA), ('aanleveren', "select public.huos_delivery_create('%s',array['%s']::uuid[],'zip',null)" % (OA, da[5])),
                  ('status', "select public.huos_delivery_set_status('%s','cancelled')" % d1), ('metadata', "select public.huos_doc_meta_set('%s',null,null,null,null,null)" % da[5]),
                  ('leverancier (bestaande RPC)', "select public.huos_set_document_supplier('%s','X')" % da[5])]:
    err('D42: geblokkeerd account: ' + name, cblk, sql, None, None)
ok('D43: geblokkeerd account ziet geen aanleveringen', q(cblk, "select count(*) from public.huos_document_deliveries")[0][0] == 0)
q(admin, "update public.huos_pilot_participants set status='active' where user_id=%s", (A,))
# Gelijktijdig dubbelklikken op aanleveren
target = [da[4], da[5]]
out = [None, None]; bar = threading.Barrier(2)
def go(i):
    c = conn(A); bar.wait()
    try: out[i] = q(c, "select public.huos_delivery_create(%s,%s::uuid[],'pdf_merged',null)", (OA, target))[0][0]
    except Exception as e: out[i] = {'err': str(e)}
ts = [threading.Thread(target=go, args=(i,)) for i in range(2)]; [t.start() for t in ts]; [t.join() for t in ts]
ok('D44: dubbelklik op aanleveren -> 1 aanlevering, 1 waarschuwing', sorted(bool(o.get('ok')) for o in out) == [False, True])
print('\n'.join(res)); print(f"{sum(r.startswith('OK') for r in res)}/{len(res)}")
