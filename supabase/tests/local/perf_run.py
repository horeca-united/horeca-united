import psycopg2, psycopg2.extras, time, statistics, json
psycopg2.extras.register_uuid()
U='00000000-0000-4000-8000-000000000000'; O='10000000-0000-4000-8000-000000000000'
c=psycopg2.connect("host=/tmp/pg port=5499 user=postgres dbname=huos"); c.autocommit=True
cur=c.cursor(); cur.execute("set work_mem='2184kB'"); cur.execute("select public.zz_su(%s::uuid,'aal1')",(U,))
def t(name,sql,a=None,n=7):
    ts=[]
    for _ in range(n):
        s=time.perf_counter(); cur.execute(sql,a); r=cur.fetchall(); ts.append((time.perf_counter()-s)*1000)
    print(f"{name:<62} {statistics.median(ts):8.1f} ms  ({len(r)} rijen)"); return r
print("Database: 1.803.636 documenten van 1.000 ondernemers; ondernemer P0 heeft 5.400 documenten (3 jaar)")
t("Overzicht eerste pagina (50, alle jaren)","select id from public.huos_docs_page(%s)",(O,))
t("Overzicht pagina 50 (offset 2.450)","select id from public.huos_docs_page(%s,null,null,null,null,null,null,50,2450)",(O,))
t("Overzicht boekjaar 2026 + leverancier + facturen","select id from public.huos_docs_page(%s,'2026-01-01','2026-12-31','Sligro',array['invoice'])",(O,))
t("Overzicht kwartaal, alleen nog aan te leveren","select id from public.huos_docs_page(%s,'2026-10-01','2026-12-31',null,null,'pending')",(O,))
t("Zoeken op factuurnummer","select id from public.huos_docs_page(%s,null,null,null,null,null,'N123')",(O,))
t("Dashboard per maand (3 jaar)","select * from public.huos_delivery_stats(%s,'month')",(O,))
t("Dashboard per kwartaal","select * from public.huos_delivery_stats(%s,'quarter')",(O,))
t("Dashboard per boekjaar","select * from public.huos_delivery_stats(%s,'year')",(O,))
t("Leverancierslijst","select * from public.huos_doc_suppliers(%s)",(O,))
ids=t("Selecteer alles nog niet aangeleverd (max 2.000)","select public.huos_docs_select_ids(%s,null,null,null,null,true)",(O,),n=3)[0][0]
s=time.perf_counter(); cur.execute("select public.huos_delivery_create(%s,%s::uuid[],'zip','boekhouder@kantoor.nl')",(O,ids)); r=cur.fetchone()[0]; print(f"{'Aanlevering maken met 2.000 documenten':<62} {(time.perf_counter()-s)*1000:8.1f} ms")
s=time.perf_counter(); cur.execute("select public.huos_delivery_set_status(%s,'sent')",(r['delivery_id'],)); cur.fetchall(); print(f"{'Markeren als verzonden (2.000 documenten bijwerken)':<62} {(time.perf_counter()-s)*1000:8.1f} ms")
t("Dashboard per maand na aanlevering","select * from public.huos_delivery_stats(%s,'month')",(O,))
t("Aanleverhistorie","select * from public.huos_delivery_history(%s)",(O,))
t("Bestandslijst van aanlevering (2.000)","select * from public.huos_delivery_files(%s)",(r['delivery_id'],),n=3)
cur.execute("reset role"); cur.execute("explain (analyze, buffers off) select d.id from public.huos_pilot_documents d where d.organization_id=%s and d.category<>'mandate' order by d.doc_date desc, d.id limit 50",(O,))
print("Plan eerste pagina:", [l[0] for l in cur.fetchall()][:3])
