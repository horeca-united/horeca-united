\timing off
set client_min_messages = warning;
-- 1000 ondernemers, 1 jaar x 150 documenten/maand = 1.800.000 documenten; ondernemer P0 heeft 3 jaar (5.400)
insert into auth.users(id,email) select ('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid, 'perf'||g||'@t.nl' from generate_series(0,999) g on conflict do nothing;
insert into public.huos_pilot_organizations(id,owner_id,name)
 select ('10000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid, ('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid, 'Perf '||g from generate_series(0,999) g on conflict do nothing;
alter table public.huos_pilot_documents disable trigger huos_doc_set_date;
insert into public.huos_pilot_documents(organization_id,uploaded_by,storage_path,file_name,file_type,category,uploaded_at,invoice_date,doc_date,supplier_hint,invoice_number,amount_incl_vat,vat_amount,file_size)
select o, u, u||'/'||o||'/'||gen_random_uuid()||'.pdf', 'f.pdf','application/pdf', case when n%10=0 then 'receipt' else 'invoice' end,
       d::timestamptz, d, d, (array['Sligro','Hanos','Bidfood','Heineken','Vattenfall','Makro'])[1+n%6], 'N'||n, (n%500)+10, ((n%500)+10)*0.17, 500000
from (select ('10000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid o, ('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid u, g from generate_series(0,999) g) x,
lateral (select n, (date '2026-12-31' - ((n * 365) / case when x.g=0 then 5400 else 1800 end))::date d from generate_series(1, case when x.g=0 then 5400 else 1800 end) n) y;
alter table public.huos_pilot_documents enable trigger huos_doc_set_date;
analyze public.huos_pilot_documents;
select count(*) docs, pg_size_pretty(pg_total_relation_size('public.huos_pilot_documents')) tabel_incl_indexen from public.huos_pilot_documents;
