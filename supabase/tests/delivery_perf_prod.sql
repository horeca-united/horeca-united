do $dry$
declare v int; t0 timestamptz; po uuid; out text := '';
begin
execute $mig$create or replace function public.huos_customer_access_ok() returns boolean language sql stable security definer set search_path = '' as $$ select true $$;
alter table public.huos_pilot_documents
add column if not exists invoice_date date,
add column if not exists invoice_number text check (invoice_number is null or length(invoice_number) <= 60),
add column if not exists amount_incl_vat numeric(14,2) check (amount_incl_vat is null or amount_incl_vat between -10000000 and 10000000),
add column if not exists vat_amount numeric(14,2) check (vat_amount is null or vat_amount between -10000000 and 10000000),
add column if not exists meta_source text check (meta_source is null or meta_source in ('auto','customer','staff')),
add column if not exists file_size bigint check (file_size is null or file_size >= 0),
add column if not exists doc_date date,
add column if not exists delivery_state text not null default 'pending' check (delivery_state in ('pending','delivered','booked')),
add column if not exists last_delivered_at timestamptz,
add column if not exists delivered_count int not null default 0,
add column if not exists last_exported_at timestamptz,
add column if not exists booked_at timestamptz,
add column if not exists booking_ref text check (booking_ref is null or length(booking_ref) <= 120),
add column if not exists booking_source text check (booking_source is null or booking_source in ('exact_online','manual'));
create or replace function public.huos_doc_set_date()
returns trigger language plpgsql set search_path = '' as $$
begin
new.doc_date := coalesce(new.invoice_date, (coalesce(new.uploaded_at, now()) at time zone 'Europe/Amsterdam')::date);
return new;
end $$;
drop trigger if exists huos_doc_set_date on public.huos_pilot_documents;
create trigger huos_doc_set_date before insert or update of invoice_date, uploaded_at on public.huos_pilot_documents
for each row execute function public.huos_doc_set_date();
create index if not exists huos_docs_org_date_idx on public.huos_pilot_documents (organization_id, doc_date desc, id);
create index if not exists huos_docs_org_state_idx on public.huos_pilot_documents (organization_id, delivery_state, doc_date desc);
create index if not exists huos_docs_org_supplier_idx on public.huos_pilot_documents (organization_id, lower(supplier_hint));
create index if not exists huos_docs_dup_invoice_idx on public.huos_pilot_documents (organization_id, lower(supplier_hint), lower(invoice_number))
where invoice_number is not null;
create table if not exists public.huos_document_deliveries (
id uuid primary key default gen_random_uuid(),
organization_id uuid not null references public.huos_pilot_organizations(id) on delete cascade,
created_by uuid not null,
created_at timestamptz not null default now(),
recipient_email text check (recipient_email is null or (length(recipient_email) <= 254 and recipient_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')),
format text not null check (format in ('pdf_files','pdf_merged','zip')),
channel text not null default 'own_mail' check (channel in ('own_mail','download','secure_link')),
status text not null default 'exported' check (status in ('exported','sent','confirmed','cancelled')),
is_resend boolean not null default false,
doc_count int not null check (doc_count between 1 and 5000),
total_bytes bigint,
filter jsonb not null default '{}'::jsonb check (length(filter::text) <= 2000),
note text check (length(note) <= 500),
sent_at timestamptz,
confirmed_at timestamptz,
cancelled_at timestamptz
);
create index if not exists huos_deliveries_org_idx on public.huos_document_deliveries (organization_id, created_at desc);
create table if not exists public.huos_document_delivery_items (
delivery_id uuid not null references public.huos_document_deliveries(id) on delete cascade,
document_id uuid not null references public.huos_pilot_documents(id) on delete cascade,
organization_id uuid not null references public.huos_pilot_organizations(id) on delete cascade,
primary key (delivery_id, document_id)
);
create index if not exists huos_delivery_items_doc_idx on public.huos_document_delivery_items (document_id);
create or replace function public.huos_owner_ok(p_org uuid)
returns boolean language sql stable security definer set search_path = '' as $$
select (select auth.uid()) is not null
and exists (select 1 from public.huos_pilot_organizations o where o.id = p_org and o.owner_id = (select auth.uid()))
and public.huos_customer_access_ok()
$$;
create or replace function public.huos_docs_page(
p_org uuid, p_from date default null, p_to date default null, p_supplier text default null,
p_categories text[] default null, p_state text default null, p_search text default null,
p_limit int default 50, p_offset int default 0)
returns table (id uuid, file_name text, file_type text, category text, uploaded_at timestamptz, doc_date date,
invoice_date date, invoice_number text, supplier text, amount_incl_vat numeric, vat_amount numeric, file_size bigint,
meta_source text, delivery_state text, last_delivered_at timestamptz, delivered_count int, last_exported_at timestamptz,
last_recipient text, possible_duplicate boolean, total_count bigint)
language plpgsql stable security definer set search_path = '' set jit = off as $$
begin
if not (public.huos_owner_ok(p_org) or (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(p_org))) then
raise exception 'Geen rechten';
end if;
return query
with f as materialized (
select d.id, d.doc_date from public.huos_pilot_documents d
where d.organization_id = p_org and d.category <> 'mandate'
and (p_from is null or d.doc_date >= p_from) and (p_to is null or d.doc_date <= p_to)
and (p_supplier is null or lower(d.supplier_hint) = lower(btrim(p_supplier)))
and (p_categories is null or d.category = any (p_categories))
and (p_state is null or d.delivery_state = p_state)
and (p_search is null or d.file_name ilike '%' || replace(replace(left(p_search,60),'%','\%'),'_','\_') || '%'
or d.invoice_number ilike '%' || replace(replace(left(p_search,60),'%','\%'),'_','\_') || '%')),
n as (select count(*) as total from f),
k as (select f.id from f order by f.doc_date desc, f.id
limit least(greatest(coalesce(p_limit,50),1),200) offset greatest(coalesce(p_offset,0),0))
select pg.id, pg.file_name, pg.file_type, pg.category, pg.uploaded_at, pg.doc_date, pg.invoice_date, pg.invoice_number,
pg.supplier_hint, pg.amount_incl_vat, pg.vat_amount, pg.file_size, pg.meta_source, pg.delivery_state,
pg.last_delivered_at, pg.delivered_count, pg.last_exported_at,
(select dl.recipient_email from public.huos_document_delivery_items it
join public.huos_document_deliveries dl on dl.id = it.delivery_id
where it.document_id = pg.id and dl.status in ('sent','confirmed') order by dl.sent_at desc nulls last limit 1),
(pg.invoice_number is not null and exists (select 1 from public.huos_pilot_documents x
where x.organization_id = pg.organization_id and x.id <> pg.id and x.invoice_number is not null
and lower(x.supplier_hint) is not distinct from lower(pg.supplier_hint)
and lower(x.invoice_number) = lower(pg.invoice_number))),
n.total
from k join public.huos_pilot_documents pg on pg.id = k.id cross join n
order by pg.doc_date desc, pg.id;
end $$;
grant execute on function public.huos_docs_page(uuid,date,date,text,text[],text,text,integer,integer), public.huos_owner_ok(uuid) to authenticated;
$mig$;
insert into auth.users(id,instance_id,aud,role,email,created_at,updated_at) select ('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid,'00000000-0000-0000-0000-000000000000','authenticated','authenticated','perf'||g||'@example.com',now(),now() from generate_series(0,49) g;
insert into public.huos_pilot_organizations(id,owner_id,name) select ('10000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid,('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid,'Perf '||g from generate_series(0,49) g;
insert into public.huos_pilot_documents(organization_id,uploaded_by,storage_path,file_name,file_type,category,uploaded_at,invoice_date,supplier_hint,invoice_number,amount_incl_vat,vat_amount,file_size)
select o,u,u||'/'||o||'/'||gen_random_uuid()||'.pdf','f.pdf','application/pdf',case when n%10=0 then 'receipt' else 'invoice' end,d::timestamptz,d,(array['Sligro','Hanos','Bidfood','Heineken','Vattenfall','Makro'])[1+n%6],'N'||n,(n%500)+10,((n%500)+10)*0.17,500000
from (select ('10000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid o,('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid u,g from generate_series(0,49) g) x,
lateral (select n,(date '2026-12-31'-((n*case when x.g=0 then 1095 else 365 end)/case when x.g=0 then 5400 else 1800 end))::date d from generate_series(1,case when x.g=0 then 5400 else 1800 end) n) y;
analyze public.huos_pilot_documents;
perform set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000000',true);
perform set_config('request.jwt.claims','{"sub":"00000000-0000-4000-8000-000000000000","role":"authenticated"}',true);
set local role authenticated;
po := '10000000-0000-4000-8000-000000000000';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1)' using po into v; out:=out||E'\nINFO ronde 1 overzicht eerste pagina: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,null,null,null,null,null,null,50,2450)' using po into v; out:=out||E'\nINFO ronde 1 overzicht pagina 50: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-01-01'',''2026-12-31'',''Sligro'',array[''invoice''])' using po into v; out:=out||E'\nINFO ronde 1 boekjaar + leverancier + facturen: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-10-01'',''2026-12-31'',null,null,''pending'')' using po into v; out:=out||E'\nINFO ronde 1 kwartaal, nog aan te leveren: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1)' using po into v; out:=out||E'\nINFO ronde 2 overzicht eerste pagina: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,null,null,null,null,null,null,50,2450)' using po into v; out:=out||E'\nINFO ronde 2 overzicht pagina 50: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-01-01'',''2026-12-31'',''Sligro'',array[''invoice''])' using po into v; out:=out||E'\nINFO ronde 2 boekjaar + leverancier + facturen: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-10-01'',''2026-12-31'',null,null,''pending'')' using po into v; out:=out||E'\nINFO ronde 2 kwartaal, nog aan te leveren: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1)' using po into v; out:=out||E'\nINFO ronde 3 overzicht eerste pagina: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,null,null,null,null,null,null,50,2450)' using po into v; out:=out||E'\nINFO ronde 3 overzicht pagina 50: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-01-01'',''2026-12-31'',''Sligro'',array[''invoice''])' using po into v; out:=out||E'\nINFO ronde 3 boekjaar + leverancier + facturen: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-10-01'',''2026-12-31'',null,null,''pending'')' using po into v; out:=out||E'\nINFO ronde 3 kwartaal, nog aan te leveren: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
reset role;
raise exception 'PROEFRUN (teruggedraaid): %', out;
end $dry$;