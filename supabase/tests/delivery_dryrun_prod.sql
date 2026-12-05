do $dry$
declare v int; b boolean; j jsonb; pid uuid; did uuid; t text; fid uuid; out text := ''; dl uuid; ids uuid[]; t0 timestamptz; po uuid;
begin
execute $mig$create or replace function public.huos_customer_access_ok() returns boolean language sql stable security definer set search_path = '' as $$ select coalesce(current_setting('zz.block', true),'') <> 'on' $$;
grant execute on function public.huos_customer_access_ok() to authenticated;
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
alter table public.huos_pilot_documents drop constraint if exists huos_pilot_documents_category_check;
alter table public.huos_pilot_documents add constraint huos_pilot_documents_category_check
check (category in ('contract','invoice','overview','other','annual','mandate','receipt'));
create or replace function public.huos_doc_set_date()
returns trigger language plpgsql set search_path = '' as $$
begin
new.doc_date := coalesce(new.invoice_date, (coalesce(new.uploaded_at, now()) at time zone 'Europe/Amsterdam')::date);
return new;
end $$;
drop trigger if exists huos_doc_set_date on public.huos_pilot_documents;
create trigger huos_doc_set_date before insert or update of invoice_date, uploaded_at on public.huos_pilot_documents
for each row execute function public.huos_doc_set_date();
update public.huos_pilot_documents set doc_date = coalesce(invoice_date, (uploaded_at at time zone 'Europe/Amsterdam')::date)
where doc_date is null;
update public.huos_pilot_documents d set file_size = (o.metadata->>'size')::bigint
from storage.objects o where o.bucket_id = 'huos-pilot-private' and o.name = d.storage_path and d.file_size is null
and (o.metadata->>'size') ~ '^\d+$';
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
create table if not exists public.huos_document_events (
id bigint generated always as identity primary key,
organization_id uuid not null references public.huos_pilot_organizations(id) on delete cascade,
actor_id uuid,
action text not null check (action in ('delivery_created','delivery_sent','delivery_confirmed','delivery_cancelled','meta_updated')),
delivery_id uuid references public.huos_document_deliveries(id) on delete set null,
details jsonb not null default '{}'::jsonb,
created_at timestamptz not null default now()
);
create index if not exists huos_document_events_org_idx on public.huos_document_events (organization_id, created_at desc);
alter table public.huos_document_deliveries enable row level security;
alter table public.huos_document_delivery_items enable row level security;
alter table public.huos_document_events enable row level security;
revoke all on public.huos_document_deliveries, public.huos_document_delivery_items, public.huos_document_events from anon, authenticated;
grant select on public.huos_document_deliveries, public.huos_document_delivery_items, public.huos_document_events to authenticated;
create policy huos_deliveries_owner on public.huos_document_deliveries for select to authenticated
using (exists (select 1 from public.huos_pilot_organizations o where o.id = organization_id and o.owner_id = (select auth.uid())));
create policy huos_deliveries_staff on public.huos_document_deliveries for select to authenticated
using (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(organization_id));
create policy huos_delivery_items_owner on public.huos_document_delivery_items for select to authenticated
using (exists (select 1 from public.huos_pilot_organizations o where o.id = organization_id and o.owner_id = (select auth.uid())));
create policy huos_delivery_items_staff on public.huos_document_delivery_items for select to authenticated
using (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(organization_id));
create policy huos_document_events_owner on public.huos_document_events for select to authenticated
using (exists (select 1 from public.huos_pilot_organizations o where o.id = organization_id and o.owner_id = (select auth.uid())));
create policy huos_document_events_staff on public.huos_document_events for select to authenticated
using (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(organization_id));
do $$
declare t text;
begin
foreach t in array array['huos_document_deliveries','huos_document_delivery_items','huos_document_events'] loop
execute format('drop policy if exists huos_access_gate on public.%I', t);
execute format('create policy huos_access_gate on public.%I as restrictive for all to authenticated
using (public.huos_customer_access_ok()) with check (public.huos_customer_access_ok())', t);
end loop;
end $$;
create or replace function public.huos_owner_ok(p_org uuid)
returns boolean language sql stable security definer set search_path = '' as $$
select (select auth.uid()) is not null
and exists (select 1 from public.huos_pilot_organizations o where o.id = p_org and o.owner_id = (select auth.uid()))
and public.huos_customer_access_ok()
$$;
create or replace function public.huos_set_document_supplier(p_doc uuid, p_supplier text)
returns void language plpgsql security definer set search_path = '' as $function$
declare v_org uuid; v_sup text := nullif(btrim(left(coalesce(p_supplier,''), 120)), '');
begin
select d.organization_id into v_org from public.huos_pilot_documents d where d.id = p_doc;
if v_org is null then raise exception 'Document niet gevonden'; end if;
if not (public.huos_owner_ok(v_org)
or (public.huos_staff_has('reviewer') and public.huos_staff_can_access_org(v_org))) then
raise exception 'Geen rechten';
end if;
if v_sup is not null and length(v_sup) < 2 then v_sup := null; end if;
update public.huos_pilot_documents set supplier_hint = v_sup where id = p_doc;
end $function$;
create or replace function public.huos_set_document_hash(p_doc uuid, p_hash text)
returns void language plpgsql security definer set search_path = '' as $function$
declare v_org uuid; v_hash text := lower(btrim(coalesce(p_hash, '')));
begin
if v_hash !~ '^[0-9a-f]{64}$' then raise exception 'Ongeldige code'; end if;
select d.organization_id into v_org from public.huos_pilot_documents d where d.id = p_doc;
if v_org is null then raise exception 'Document niet gevonden'; end if;
if not (public.huos_owner_ok(v_org)
or (public.huos_staff_has('reviewer') and public.huos_staff_can_access_org(v_org))) then
raise exception 'Geen rechten';
end if;
update public.huos_pilot_documents set content_hash = v_hash where id = p_doc and content_hash is null;
end $function$;
create or replace function public.huos_doc_meta_set(
p_doc uuid, p_invoice_date date, p_invoice_number text, p_amount_incl numeric, p_vat numeric,
p_supplier text, p_category text default null, p_file_size bigint default null, p_only_empty boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare d record; v_staff boolean; v_src text; v_sup text := nullif(btrim(left(coalesce(p_supplier,''),120)),'');
v_nr text := nullif(btrim(left(coalesce(p_invoice_number,''),60)),''); v_dup int;
begin
select * into d from public.huos_pilot_documents where id = p_doc for update;
if d.id is null then raise exception 'Document niet gevonden'; end if;
v_staff := public.huos_staff_has('reviewer') and public.huos_staff_can_access_org(d.organization_id);
if not (public.huos_owner_ok(d.organization_id) or v_staff) then raise exception 'Geen rechten'; end if;
if d.category = 'mandate' then raise exception 'Dit document kan niet worden aangepast'; end if;
if p_invoice_date is not null and (p_invoice_date < date '2000-01-01' or p_invoice_date > current_date + 366) then
raise exception 'Controleer de factuurdatum';
end if;
if p_amount_incl is not null and p_vat is not null and abs(p_vat) > abs(p_amount_incl) then
raise exception 'Het btw-bedrag kan niet hoger zijn dan het totaalbedrag';
end if;
if p_category is not null and p_category not in ('contract','invoice','overview','other','annual','receipt') then
raise exception 'Onbekende documentsoort';
end if;
v_src := case when p_only_empty then 'auto' when v_staff and not public.huos_owner_ok(d.organization_id) then 'staff' else 'customer' end;
if p_only_empty then
update public.huos_pilot_documents set
invoice_date = coalesce(invoice_date, p_invoice_date), invoice_number = coalesce(invoice_number, v_nr),
amount_incl_vat = coalesce(amount_incl_vat, round(p_amount_incl,2)), vat_amount = coalesce(vat_amount, round(p_vat,2)),
supplier_hint = coalesce(supplier_hint, v_sup), file_size = coalesce(file_size, p_file_size),
meta_source = coalesce(meta_source, 'auto')
where id = p_doc;
else
update public.huos_pilot_documents set
invoice_date = p_invoice_date, invoice_number = v_nr, amount_incl_vat = round(p_amount_incl,2), vat_amount = round(p_vat,2),
supplier_hint = v_sup, category = coalesce(p_category, category), file_size = coalesce(p_file_size, file_size), meta_source = v_src
where id = p_doc;
insert into public.huos_document_events (organization_id, actor_id, action, details)
values (d.organization_id, (select auth.uid()), 'meta_updated', jsonb_build_object('document_id', p_doc, 'by', v_src));
end if;
select count(*) into v_dup from public.huos_pilot_documents x
where x.organization_id = d.organization_id and x.id <> p_doc and x.invoice_number is not null
and lower(x.invoice_number) = lower(coalesce(v_nr, d.invoice_number))
and lower(coalesce(x.supplier_hint,'')) = lower(coalesce(v_sup, d.supplier_hint, ''));
return jsonb_build_object('ok', true, 'possible_duplicates', v_dup);
end $$;
create or replace function public.huos_docs_page(
p_org uuid, p_from date default null, p_to date default null, p_supplier text default null,
p_categories text[] default null, p_state text default null, p_search text default null,
p_limit int default 50, p_offset int default 0)
returns table (id uuid, file_name text, file_type text, category text, uploaded_at timestamptz, doc_date date,
invoice_date date, invoice_number text, supplier text, amount_incl_vat numeric, vat_amount numeric, file_size bigint,
meta_source text, delivery_state text, last_delivered_at timestamptz, delivered_count int, last_exported_at timestamptz,
last_recipient text, possible_duplicate boolean, total_count bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
if not (public.huos_owner_ok(p_org) or (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(p_org))) then
raise exception 'Geen rechten';
end if;
return query
with f as (
select d.* from public.huos_pilot_documents d
where d.organization_id = p_org and d.category <> 'mandate'
and (p_from is null or d.doc_date >= p_from) and (p_to is null or d.doc_date <= p_to)
and (p_supplier is null or lower(d.supplier_hint) = lower(btrim(p_supplier)))
and (p_categories is null or d.category = any (p_categories))
and (p_state is null or d.delivery_state = p_state)
and (p_search is null or d.file_name ilike '%' || replace(replace(left(p_search,60),'%','\%'),'_','\_') || '%'
or d.invoice_number ilike '%' || replace(replace(left(p_search,60),'%','\%'),'_','\_') || '%')),
n as (select count(*) as total from f),
pg as (select * from f order by f.doc_date desc, f.id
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
from pg, n
order by pg.doc_date desc, pg.id;
end $$;
create or replace function public.huos_docs_select_ids(
p_org uuid, p_from date default null, p_to date default null, p_supplier text default null,
p_categories text[] default null, p_only_pending boolean default false)
returns uuid[] language plpgsql stable security definer set search_path = '' as $$
declare v uuid[];
begin
if not public.huos_owner_ok(p_org) then raise exception 'Geen rechten'; end if;
select coalesce(array_agg(x.id order by x.doc_date, x.id), '{}') into v from (
select d.id, d.doc_date from public.huos_pilot_documents d
where d.organization_id = p_org and d.category <> 'mandate'
and (p_from is null or d.doc_date >= p_from) and (p_to is null or d.doc_date <= p_to)
and (p_supplier is null or lower(d.supplier_hint) = lower(btrim(p_supplier)))
and (p_categories is null or d.category = any (p_categories))
and (not coalesce(p_only_pending,false) or d.delivery_state = 'pending')
order by d.doc_date, d.id limit 2000) x;
return v;
end $$;
create or replace function public.huos_doc_suppliers(p_org uuid)
returns table (supplier text, docs bigint) language plpgsql stable security definer set search_path = '' as $$
begin
if not (public.huos_owner_ok(p_org) or (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(p_org))) then
raise exception 'Geen rechten';
end if;
return query select min(d.supplier_hint), count(*) from public.huos_pilot_documents d
where d.organization_id = p_org and d.supplier_hint is not null and d.category <> 'mandate'
group by lower(d.supplier_hint) order by 1 limit 500;
end $$;
create or replace function public.huos_delivery_create(
p_org uuid, p_doc_ids uuid[], p_format text, p_recipient text, p_filter jsonb default '{}'::jsonb,
p_allow_redeliver boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := (select auth.uid()); v_ids uuid[]; v_n int; v_found int; v_already int; v_open int; v_id uuid;
v_rec text := nullif(lower(btrim(coalesce(p_recipient,''))),''); v_bytes bigint; v_recent int;
begin
if not public.huos_owner_ok(p_org) then raise exception 'Geen rechten'; end if;
perform pg_advisory_xact_lock(hashtextextended('huos_delivery:' || p_org::text, 0));
if p_format not in ('pdf_files','pdf_merged','zip') then raise exception 'Onbekend formaat'; end if;
if v_rec is not null and v_rec !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Het e-mailadres van de ontvanger lijkt niet geldig'; end if;
select array_agg(distinct x) into v_ids from unnest(coalesce(p_doc_ids,'{}'::uuid[])) x where x is not null;
v_n := coalesce(cardinality(v_ids),0);
if v_n = 0 then raise exception 'Kies minimaal één document'; end if;
if v_n > 2000 then raise exception 'Maximaal 2000 documenten per aanlevering; maak een kleinere selectie'; end if;
select count(*) into v_recent from public.huos_document_deliveries where organization_id = p_org and created_at > now() - interval '1 hour';
if v_recent >= 60 then raise exception 'Te veel exports in korte tijd. Probeer het later opnieuw.'; end if;
select count(*), coalesce(sum(d.file_size),0),
count(*) filter (where d.delivery_state <> 'pending'),
count(*) filter (where d.delivery_state = 'pending' and exists (
select 1 from public.huos_document_delivery_items it join public.huos_document_deliveries dl on dl.id = it.delivery_id
where it.document_id = d.id and dl.status = 'exported'))
into v_found, v_bytes, v_already, v_open
from public.huos_pilot_documents d where d.id = any (v_ids) and d.organization_id = p_org and d.category <> 'mandate';
if v_found <> v_n then raise exception 'Een of meer documenten horen niet bij deze onderneming'; end if;
if (v_already > 0 or v_open > 0) and not coalesce(p_allow_redeliver,false) then
return jsonb_build_object('ok', false, 'reason', 'already', 'already_delivered', v_already, 'already_exported', v_open, 'total', v_n);
end if;
insert into public.huos_document_deliveries (organization_id, created_by, recipient_email, format, is_resend, doc_count, total_bytes, filter)
values (p_org, v_uid, v_rec, p_format, (v_already > 0 or v_open > 0), v_n, v_bytes, coalesce(p_filter,'{}'::jsonb))
returning id into v_id;
insert into public.huos_document_delivery_items (delivery_id, document_id, organization_id)
select v_id, x, p_org from unnest(v_ids) x;
update public.huos_pilot_documents set last_exported_at = now() where id = any (v_ids);
insert into public.huos_document_events (organization_id, actor_id, action, delivery_id, details)
values (p_org, v_uid, 'delivery_created', v_id, jsonb_build_object('documents', v_n, 'format', p_format, 'recipient', v_rec,
'resend', (v_already > 0 or v_open > 0), 'bytes', v_bytes));
return jsonb_build_object('ok', true, 'delivery_id', v_id, 'documents', v_n, 'bytes', v_bytes, 'resend', (v_already > 0 or v_open > 0));
end $$;
create or replace function public.huos_doc_refresh_delivery(p_docs uuid[])
returns void language sql security definer set search_path = '' as $$
update public.huos_pilot_documents d set
delivered_count = s.n, last_delivered_at = s.last_at,
delivery_state = case when d.booked_at is not null then 'booked' when s.n > 0 then 'delivered' else 'pending' end
from (select x.id, count(dl.id) filter (where dl.status in ('sent','confirmed')) as n,
max(coalesce(dl.confirmed_at, dl.sent_at)) filter (where dl.status in ('sent','confirmed')) as last_at
from unnest(p_docs) x(id)
left join public.huos_document_delivery_items it on it.document_id = x.id
left join public.huos_document_deliveries dl on dl.id = it.delivery_id
group by x.id) s
where d.id = s.id
$$;
create or replace function public.huos_delivery_set_status(p_delivery uuid, p_status text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare dl record; v_ok boolean; v_docs uuid[];
begin
select * into dl from public.huos_document_deliveries where id = p_delivery for update;
if dl.id is null or not public.huos_owner_ok(dl.organization_id) then raise exception 'Aanlevering niet gevonden'; end if;
v_ok := (dl.status = 'exported' and p_status in ('sent','cancelled'))
or (dl.status = 'sent' and p_status in ('confirmed','cancelled'));
if not v_ok then raise exception 'Deze stap kan niet vanuit de huidige status'; end if;
update public.huos_document_deliveries set status = p_status,
sent_at = case when p_status = 'sent' then now() else sent_at end,
confirmed_at = case when p_status = 'confirmed' then now() else confirmed_at end,
cancelled_at = case when p_status = 'cancelled' then now() else cancelled_at end,
note = coalesce(nullif(btrim(left(p_note,500)),''), note)
where id = p_delivery;
select array_agg(document_id) into v_docs from public.huos_document_delivery_items where delivery_id = p_delivery;
perform public.huos_doc_refresh_delivery(v_docs);
insert into public.huos_document_events (organization_id, actor_id, action, delivery_id, details)
values (dl.organization_id, (select auth.uid()), 'delivery_' || p_status, p_delivery,
jsonb_build_object('documents', dl.doc_count, 'from', dl.status));
return jsonb_build_object('ok', true, 'status', p_status);
end $$;
create or replace function public.huos_delivery_stats(p_org uuid, p_group text default 'month', p_from date default null,
p_to date default null, p_categories text[] default null)
returns table (period text, period_start date, received bigint, delivered bigint, pending bigint, pct numeric,
amount_incl_vat numeric, vat_amount numeric, with_amount bigint, last_delivered_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
declare v_fy int;
begin
if not (public.huos_owner_ok(p_org) or (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(p_org))) then
raise exception 'Geen rechten';
end if;
if p_group not in ('month','quarter','year') then raise exception 'Onbekende indeling'; end if;
select coalesce(o.fiscal_year_start_month,1) into v_fy from public.huos_pilot_organizations o where o.id = p_org;
return query
with b as (
select case p_group
when 'month' then date_trunc('month', d.doc_date)::date
when 'quarter' then date_trunc('quarter', d.doc_date)::date
else (date_trunc('year', d.doc_date - make_interval(months => v_fy - 1)) + make_interval(months => v_fy - 1))::date end as ps,
d.delivery_state, d.amount_incl_vat, d.vat_amount, d.last_delivered_at
from public.huos_pilot_documents d
where d.organization_id = p_org and d.category <> 'mandate'
and (p_from is null or d.doc_date >= p_from) and (p_to is null or d.doc_date <= p_to)
and (p_categories is null or d.category = any (p_categories)))
select case p_group when 'month' then to_char(b.ps,'YYYY-MM')
when 'quarter' then to_char(b.ps,'YYYY') || '-K' || extract(quarter from b.ps)::int
else case when v_fy = 1 then to_char(b.ps,'YYYY') else to_char(b.ps,'YYYY') || '/' || to_char(b.ps + interval '1 year','YY') end end,
b.ps, count(*), count(*) filter (where b.delivery_state <> 'pending'), count(*) filter (where b.delivery_state = 'pending'),
round(100.0 * count(*) filter (where b.delivery_state <> 'pending') / nullif(count(*),0), 1),
sum(b.amount_incl_vat), sum(b.vat_amount), count(b.amount_incl_vat), max(b.last_delivered_at)
from b group by b.ps order by b.ps desc limit 120;
end $$;
create or replace function public.huos_delivery_history(p_org uuid, p_limit int default 20, p_offset int default 0)
returns table (id uuid, created_at timestamptz, status text, format text, recipient_email text, doc_count int, total_bytes bigint,
is_resend boolean, sent_at timestamptz, confirmed_at timestamptz, cancelled_at timestamptz, filter jsonb, total_count bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
if not (public.huos_owner_ok(p_org) or (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(p_org))) then
raise exception 'Geen rechten';
end if;
return query select dl.id, dl.created_at, dl.status, dl.format, dl.recipient_email, dl.doc_count, dl.total_bytes, dl.is_resend,
dl.sent_at, dl.confirmed_at, dl.cancelled_at, dl.filter, count(*) over ()
from public.huos_document_deliveries dl where dl.organization_id = p_org
order by dl.created_at desc limit least(greatest(coalesce(p_limit,20),1),100) offset greatest(coalesce(p_offset,0),0);
end $$;
create or replace function public.huos_delivery_files(p_delivery uuid)
returns table (document_id uuid, storage_path text, file_name text, file_type text, category text, doc_date date,
invoice_number text, supplier text, file_size bigint)
language plpgsql stable security definer set search_path = '' as $$
declare v_org uuid;
begin
select organization_id into v_org from public.huos_document_deliveries where id = p_delivery;
if v_org is null or not public.huos_owner_ok(v_org) then raise exception 'Aanlevering niet gevonden'; end if;
return query select d.id, d.storage_path, d.file_name, d.file_type, d.category, d.doc_date, d.invoice_number, d.supplier_hint, d.file_size
from public.huos_document_delivery_items it join public.huos_pilot_documents d on d.id = it.document_id and d.organization_id = v_org
where it.delivery_id = p_delivery order by d.doc_date, d.id;
end $$;
do $$
declare f text;
begin
foreach f in array array[
'huos_owner_ok(uuid)','huos_doc_set_date()','huos_doc_refresh_delivery(uuid[])',
'huos_doc_meta_set(uuid,date,text,numeric,numeric,text,text,bigint,boolean)',
'huos_docs_page(uuid,date,date,text,text[],text,text,integer,integer)',
'huos_docs_select_ids(uuid,date,date,text,text[],boolean)','huos_doc_suppliers(uuid)',
'huos_delivery_create(uuid,uuid[],text,text,jsonb,boolean)','huos_delivery_set_status(uuid,text,text)',
'huos_delivery_stats(uuid,text,date,date,text[])','huos_delivery_history(uuid,integer,integer)','huos_delivery_files(uuid)'] loop
execute format('revoke all on function public.%s from public, anon, authenticated', f);
end loop;
foreach f in array array[
'huos_owner_ok(uuid)',
'huos_doc_meta_set(uuid,date,text,numeric,numeric,text,text,bigint,boolean)',
'huos_docs_page(uuid,date,date,text,text[],text,text,integer,integer)',
'huos_docs_select_ids(uuid,date,date,text,text[],boolean)','huos_doc_suppliers(uuid)',
'huos_delivery_create(uuid,uuid[],text,text,jsonb,boolean)','huos_delivery_set_status(uuid,text,text)',
'huos_delivery_stats(uuid,text,date,date,text[])','huos_delivery_history(uuid,integer,integer)','huos_delivery_files(uuid)'] loop
execute format('grant execute on function public.%s to authenticated', f);
end loop;
end $$;
create function public.zz_su(u uuid, aal text default 'aal1') returns void language plpgsql as $f$ begin
perform set_config('request.jwt.claim.sub', coalesce(u::text,''), true);
perform set_config('request.jwt.claims', case when u is null then '{"role":"anon"}' else json_build_object('sub',u,'role','authenticated','aal',aal)::text end, true);
execute case when u is null then 'set local role anon' else 'set local role authenticated' end; end $f$;
create function public.zz_ok(name text, expr text) returns text language plpgsql as $f$ declare b boolean; begin
execute 'select ('||expr||')::boolean' into b; return case when b then 'OK   ' else 'FAIL ' end||name;
exception when others then return 'ERR  '||name||' :: '||left(sqlerrm,90); end $f$;
create function public.zz_none(name text, sqlq text) returns text language plpgsql as $f$ declare n bigint; begin
execute 'select count(*) from ('||sqlq||') z' into n; return case when n=0 then 'OK   '||name||' -> 0' else 'FAIL '||name||' ('||n||')' end;
exception when others then return 'OK   '||name||' -> '||left(sqlerrm,60); end $f$;
create function public.zz_err(name text, stmt text) returns text language plpgsql as $f$ declare n bigint; begin
execute stmt; get diagnostics n = row_count;
return case when n = 0 and stmt ~* '^\s*(update|delete)' then 'OK   '||name||' -> 0 rijen' else 'FAIL '||name||' (geen fout, '||n||' rijen)' end;
exception when others then return 'OK   '||name||' -> '||left(sqlerrm,70); end $f$;
grant execute on function public.zz_su(uuid,text), public.zz_ok(text,text), public.zz_err(text,text), public.zz_none(text,text) to anon, authenticated;
$mig$;
perform set_config('zz.ea',(select email from auth.users where id='6d60467b-dbe8-462d-8216-227d65ab2d90'),true); perform set_config('zz.eadm',(select email from auth.users where id='bf03f295-9572-4101-b0e9-a7cc321e2ed6'),true);
out:=out||E'\n## Boekhouder-aanlevering (op echte productierijen, teruggedraaid)';
execute 'reset role';
out:=out||E'\n'||public.zz_ok('P: documentdatum ingevuld voor alle bestaande documenten','not exists(select 1 from public.huos_pilot_documents where doc_date is null)');
out:=out||E'\n'||public.zz_ok('P: bestandsgrootte overgenomen uit opslag (alleen metadata)','(select count(*) from public.huos_pilot_documents where file_size is not null)=(select count(*) from public.huos_pilot_documents d join storage.objects o on o.bucket_id=''huos-pilot-private'' and o.name=d.storage_path)');
out:=out||E'\n'||public.zz_ok('P: bestaande documenten staan op nog aan te leveren','not exists(select 1 from public.huos_pilot_documents where delivery_state<>''pending'')');
out:=out||E'\n'||public.zz_ok('P: RLS aan op nieuwe tabellen','(select bool_and(relrowsecurity) from pg_class where relname in (''huos_document_deliveries'',''huos_document_delivery_items'',''huos_document_events''))');
out:=out||E'\n'||public.zz_ok('P: anon geen aanleverfuncties','not has_function_privilege(''anon'',''public.huos_delivery_create(uuid,uuid[],text,text,jsonb,boolean)'',''execute'') and not has_function_privilege(''anon'',''public.huos_docs_page(uuid,date,date,text,text[],text,text,integer,integer)'',''execute'')');
did := (select id from public.huos_pilot_documents where organization_id='cdad7852-990b-49f7-a71f-60aa9deb1f75' and category<>'mandate' limit 1);
execute 'reset role'; perform public.zz_su('97bbe279-9346-4a0c-94e8-44969da58124'::uuid,'aal1');
out:=out||E'\n'||public.zz_ok('P: B ziet eigen documenten in overzicht','(select count(*) from public.huos_docs_page(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',null,null,null,null,null,null,200,0))=(select count(*) from public.huos_pilot_documents where organization_id=''aab54fda-a288-4a16-a326-1e9c0f6db7e9'' and category<>''mandate'')');
out:=out||E'\n'||public.zz_err('P: B kan overzicht van A niet opvragen','select * from public.huos_docs_page(''cdad7852-990b-49f7-a71f-60aa9deb1f75'')');
perform public.huos_doc_meta_set('b401f637-49bc-465d-b4f8-1853e18b678b','2026-02-01','T-1',121,21,'Testleverancier',null,null,false);
out:=out||E'\n'||public.zz_ok('P: B legt factuurgegevens vast op eigen document','(select invoice_number=''T-1'' and doc_date=''2026-02-01'' and meta_source=''customer'' from public.huos_pilot_documents where id=''b401f637-49bc-465d-b4f8-1853e18b678b'')');
ids := array(select id from public.huos_pilot_documents where organization_id='aab54fda-a288-4a16-a326-1e9c0f6db7e9' and category<>'mandate' order by uploaded_at limit 3);
out:=out||E'\n'||public.zz_err('P: document van A mengen in aanlevering B geweigerd',format('select public.huos_delivery_create(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',array[%L,%L]::uuid[],''zip'',null)',did,ids[1]));
j := public.huos_delivery_create('aab54fda-a288-4a16-a326-1e9c0f6db7e9',ids,'pdf_files','boekhouder@example.com','{}',false); dl := (j->>'delivery_id')::uuid;
out:=out||E'\n'||public.zz_ok('P: export gemaakt, nog niet aangeleverd','(select count(*) from public.huos_pilot_documents where id=any(ids) and delivery_state=''pending'' and last_exported_at is not null)=3');
out:=out||E'\n'||public.zz_ok('P: nogmaals zonder toestemming -> waarschuwing','(public.huos_delivery_create(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',ids,''zip'',null)->>''reason'')=''already''');
out:=out||E'\nINFO export B: '||coalesce(j::text,'null');
perform public.huos_delivery_set_status(dl,'sent');
out:=out||E'\n'||public.zz_ok('P: na verzonden -> aangeleverd','(select count(*) from public.huos_pilot_documents where id=any(ids) and delivery_state=''delivered'' and delivered_count=1)=3');
out:=out||E'\n'||public.zz_ok('P: dashboard telt aangeleverd','(select sum(delivered) from public.huos_delivery_stats(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',''month''))=3');
out:=out||E'\n'||public.zz_err('P: B kan auditlog niet zelf schrijven','insert into public.huos_document_events(organization_id,action) values (''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',''delivery_sent'')');
out:=out||E'\n'||public.zz_err('P: B kan aanlevering niet rechtstreeks wijzigen','update public.huos_document_deliveries set status=''confirmed''');
execute 'reset role'; perform public.zz_su('6d60467b-dbe8-462d-8216-227d65ab2d90'::uuid,'aal1');
out:=out||E'\n'||public.zz_ok('P: A ziet niets van aanleveringen B','(select count(*) from public.huos_document_deliveries)+(select count(*) from public.huos_document_delivery_items)+(select count(*) from public.huos_document_events)=0');
out:=out||E'\n'||public.zz_err('P: A kan status aanlevering B niet wijzigen','select public.huos_delivery_set_status((select id from public.huos_document_deliveries limit 1),''cancelled'')');
perform 1;
out:=out||E'\n'||public.zz_err('P: A kan document B niet aanpassen','select public.huos_doc_meta_set(''b401f637-49bc-465d-b4f8-1853e18b678b'',null,null,null,null,null)');
execute 'reset role'; perform public.zz_su('25236ede-a126-45fa-85de-04bab6d286d1'::uuid,'aal1');
out:=out||E'\n'||public.zz_ok('P: viewer ziet aanleveroverzicht B (lezen)','(select count(*) from public.huos_delivery_history(''aab54fda-a288-4a16-a326-1e9c0f6db7e9''))=1');
out:=out||E'\n'||public.zz_err('P: viewer kan geen aanlevering maken','select public.huos_delivery_create(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',array[''b401f637-49bc-465d-b4f8-1853e18b678b'']::uuid[],''zip'',null)');
execute 'reset role';
perform set_config('zz.block','on',true);
execute 'reset role'; perform public.zz_su('97bbe279-9346-4a0c-94e8-44969da58124'::uuid,'aal1');
out:=out||E'\n'||public.zz_err('P: geblokkeerd: geen overzicht','select * from public.huos_docs_page(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'')');
out:=out||E'\n'||public.zz_err('P: geblokkeerd: geen aanlevering','select public.huos_delivery_create(''aab54fda-a288-4a16-a326-1e9c0f6db7e9'',array[''b401f637-49bc-465d-b4f8-1853e18b678b'']::uuid[],''zip'',null)');
out:=out||E'\n'||public.zz_err('P: geblokkeerd: bestaande leveranciers-RPC geweigerd','select public.huos_set_document_supplier(''b401f637-49bc-465d-b4f8-1853e18b678b'',''X'')');
out:=out||E'\n'||public.zz_ok('P: geblokkeerd: historie onzichtbaar','(select count(*) from public.huos_document_deliveries)=0');
execute 'reset role';
perform set_config('zz.block','',true);
out:=out||E'\n## Prestaties (testgegevens in de transactie, daarna teruggedraaid)';
execute 'reset role';
insert into auth.users(id,instance_id,aud,role,email,created_at,updated_at) select ('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid,'00000000-0000-0000-0000-000000000000','authenticated','authenticated','perf'||g||'@example.com',now(),now() from generate_series(0,49) g;
insert into public.huos_pilot_organizations(id,owner_id,name) select ('10000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid,('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid,'Perf '||g from generate_series(0,49) g;
t0 := clock_timestamp();
insert into public.huos_pilot_documents(organization_id,uploaded_by,storage_path,file_name,file_type,category,uploaded_at,invoice_date,supplier_hint,invoice_number,amount_incl_vat,vat_amount,file_size)
select o,u,u||'/'||o||'/'||gen_random_uuid()||'.pdf','f.pdf','application/pdf',case when n%10=0 then 'receipt' else 'invoice' end,d::timestamptz,d,(array['Sligro','Hanos','Bidfood','Heineken','Vattenfall','Makro'])[1+n%6],'N'||n,(n%500)+10,((n%500)+10)*0.17,500000
from (select ('10000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid o,('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid u,g from generate_series(0,49) g) x,
lateral (select n,(date '2026-12-31'-((n*case when x.g=0 then 1095 else 365 end)/case when x.g=0 then 5400 else 1800 end))::date d from generate_series(1,case when x.g=0 then 5400 else 1800 end) n) y;
out:=out||E'\nINFO 93.600 testdocumenten ingevoegd (50 ondernemers; P0 met 3 jaar = 5.400) in '||round(extract(epoch from clock_timestamp()-t0)*1000)||' ms';
analyze public.huos_pilot_documents;
execute 'reset role'; perform public.zz_su('00000000-0000-4000-8000-000000000000'::uuid,'aal1');
po := '10000000-0000-4000-8000-000000000000';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1)' using po into v; out:=out||E'\nINFO overzicht eerste pagina: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,null,null,null,null,null,null,50,2450)' using po into v; out:=out||E'\nINFO overzicht pagina 50: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_docs_page($1,''2026-01-01'',''2026-12-31'',''Sligro'',array[''invoice''])' using po into v; out:=out||E'\nINFO boekjaar + leverancier + facturen: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_delivery_stats($1,''month'')' using po into v; out:=out||E'\nINFO dashboard per maand (3 jaar): '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select count(*) from public.huos_delivery_stats($1,''year'')' using po into v; out:=out||E'\nINFO dashboard per boekjaar: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); execute 'select cardinality(public.huos_docs_select_ids($1,null,null,null,null,true))' using po into v; out:=out||E'\nINFO selecteer 2.000 nog niet aangeleverd: '||v||' rijen in '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
ids := public.huos_docs_select_ids(po,null,null,null,null,true); t0 := clock_timestamp(); j := public.huos_delivery_create(po,ids,'zip','boekhouder@example.com','{}',false); out:=out||E'\nINFO aanlevering met 2.000 documenten maken: '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
t0 := clock_timestamp(); perform public.huos_delivery_set_status((j->>'delivery_id')::uuid,'sent'); out:=out||E'\nINFO 2.000 documenten als verzonden markeren: '||round(extract(epoch from clock_timestamp()-t0)*1000,1)||' ms';
out:=out||E'\n'||public.zz_ok('P: na aanlevering 2.000 aangeleverd in dashboard','(select sum(delivered) from public.huos_delivery_stats(''10000000-0000-4000-8000-000000000000'',''month''))=2000');
execute 'reset role';
raise exception 'PROEFRUN (teruggedraaid): %', out;
end $dry$;