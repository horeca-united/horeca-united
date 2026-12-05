-- Lokale nabootsing van Supabase (alleen wat de migratie nodig heeft). Geen productiedata.
create extension if not exists pgcrypto;
do $$ begin
  create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
exception when duplicate_object then null; end $$;
grant anon, authenticated, service_role to postgres;
create schema auth; create schema storage;
grant usage on schema auth, storage, public to anon, authenticated, service_role;
create table auth.users (id uuid primary key default gen_random_uuid(), instance_id uuid, aud text, role text, email text, email_confirmed_at timestamptz, last_sign_in_at timestamptz, created_at timestamptz default now(), updated_at timestamptz default now());
create table auth.mfa_factors (id uuid primary key, user_id uuid, friendly_name text, factor_type text, status text, created_at timestamptz, updated_at timestamptz);
create table auth.sessions (id uuid primary key default gen_random_uuid(), user_id uuid);
create table auth.refresh_tokens (id bigserial primary key, user_id text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select coalesce(nullif(current_setting('request.jwt.claims', true),''),'{}')::jsonb $$;
grant execute on function auth.uid(), auth.jwt() to anon, authenticated, service_role;
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text, owner uuid, metadata jsonb, created_at timestamptz default now(), updated_at timestamptz default now());
create function storage.foldername(name text) returns text[] language sql immutable as $$ select (string_to_array(name,'/'))[1:array_length(string_to_array(name,'/'),1)-1] $$;
alter table storage.objects enable row level security;
grant select, insert, update, delete on storage.objects to authenticated;

create table public.huos_staff (user_id uuid primary key, role text, active boolean default true, scope text default 'assigned', scope_values text[] default '{}', note text, created_at timestamptz default now(), created_by uuid, updated_at timestamptz default now(), deactivated_at timestamptz);
create table public.huos_beer_leads (id uuid primary key default gen_random_uuid(), assigned_to uuid, region text, organization_id uuid);
create table public.huos_pilot_organizations (id uuid primary key default gen_random_uuid(), owner_id uuid references auth.users(id), name text, business_type text default 'restaurant', city text, setup_version text, created_at timestamptz default now(), updated_at timestamptz default now(), kvk_number text, contact_role text, location_count smallint, seats smallint, open_days_per_week smallint, profile_updated_at timestamptz, accountant_email text, fiscal_year_start_month smallint default 1);
create table public.huos_pilot_documents (id uuid primary key default gen_random_uuid(), organization_id uuid references public.huos_pilot_organizations(id), uploaded_by uuid, storage_path text unique, file_name text, file_type text, category text check (category in ('contract','invoice','overview','other','annual','mandate')), status text default 'received', uploaded_at timestamptz default now(), created_at timestamptz default now(), supplier_hint text, content_hash text);
create index huos_pilot_docs_org_idx on public.huos_pilot_documents (organization_id, uploaded_at desc);
create index huos_pilot_documents_hash_idx on public.huos_pilot_documents (organization_id, content_hash);
create table public.huos_pilot_contracts (id uuid primary key default gen_random_uuid(), organization_id uuid, created_by uuid, category text, supplier text, description text, document_id uuid, proposal_requested_at timestamptz, created_at timestamptz default now());
create table public.huos_pilot_entries (id uuid primary key default gen_random_uuid(), organization_id uuid, created_by uuid, created_at timestamptz default now());
create table public.huos_pilot_beer_scans (id uuid primary key default gen_random_uuid(), organization_id uuid, owner_id uuid);
create table public.huos_investments (id uuid primary key default gen_random_uuid(), organization_id uuid, document_id uuid, description text, amount_excl_vat numeric, invested_on date);
create table public.huos_customer_notices (id uuid primary key default gen_random_uuid(), organization_id uuid, status text default 'published', title text, read_at timestamptz);
create table public.huos_proposal_requests (id uuid primary key default gen_random_uuid(), organization_id uuid, notice_id uuid, contract_id uuid, origin text, subject text, customer_message text, status text default 'new', requested_by uuid);
create table public.huos_proposal_request_events (id bigserial primary key, request_id uuid, organization_id uuid, actor_id uuid, actor_role text, event text, to_status text, note text);
create table public.huos_cost_lines (id uuid primary key default gen_random_uuid(), organization_id uuid, category text, supplier text, invoice_number text, invoice_date date, amount_excl_vat numeric, document_id uuid);
create index on public.huos_cost_lines(document_id);
create table public.huos_beer_mandates (id uuid primary key default gen_random_uuid(), organization_id uuid, status text, created_at timestamptz default now());
create table public.benchmark_data (id uuid primary key); create table public.categories (id uuid primary key); create table public.category_keywords (id uuid primary key); create table public.data_sources (id text primary key); create table public.suppliers (id uuid primary key);
grant select on public.benchmark_data, public.categories, public.category_keywords, public.data_sources, public.suppliers to anon;
grant insert, update, delete on public.benchmark_data, public.categories, public.category_keywords, public.data_sources, public.suppliers to anon;
-- bestaande klant-RLS zoals in productie (relevant deel)
do $$ declare t text; begin foreach t in array array['huos_pilot_organizations','huos_pilot_documents','huos_pilot_contracts','huos_pilot_entries','huos_pilot_beer_scans','huos_investments','huos_customer_notices','huos_proposal_requests','huos_cost_lines','huos_staff'] loop
 execute format('alter table public.%I enable row level security',t); execute format('grant select, insert, update, delete on public.%I to authenticated',t); end loop; end $$;
revoke insert, update, delete on public.huos_staff from authenticated;
create policy org_owner on public.huos_pilot_organizations for all to authenticated using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy "pilot doc owner read" on public.huos_pilot_documents for select to authenticated using (uploaded_by = (select auth.uid()) and exists (select 1 from public.huos_pilot_organizations o where o.id = organization_id and o.owner_id = (select auth.uid())));
create policy "pilot doc owner insert" on public.huos_pilot_documents for insert to authenticated with check (uploaded_by = (select auth.uid()) and storage_path like (select auth.uid())::text||'/'||organization_id::text||'/%' and exists (select 1 from public.huos_pilot_organizations o where o.id = organization_id and o.owner_id = (select auth.uid())));
create policy staff_self on public.huos_staff for select to authenticated using (user_id = (select auth.uid()));
create policy "pilot private file read" on storage.objects for select to authenticated using (bucket_id = 'huos-pilot-private' and (storage.foldername(name))[1] = (select auth.uid())::text);
create function public.zz_su(u uuid, aal text default 'aal1') returns void language plpgsql as $f$ begin
 perform set_config('request.jwt.claim.sub', coalesce(u::text,''), false);
 perform set_config('request.jwt.claims', case when u is null then '{"role":"anon"}' else json_build_object('sub',u,'role','authenticated','aal',aal)::text end, false);
 execute case when u is null then 'set role anon' else 'set role authenticated' end; end $f$;
grant execute on function public.zz_su(uuid,text) to anon, authenticated;
