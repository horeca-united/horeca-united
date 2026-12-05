-- HUOS 2.0 pilot readiness (fase A + naar voren gehaalde fase B-onderdelen)
-- Additief: nieuwe tabellen/functies/policies. Bestaande gegevens blijven ongemoeid.
-- Raakt NIET aan migratie harden_database_permissions_and_functions.
--
-- Inhoud
--  1. Instellingen + MFA-plicht voor medewerkers (server-side, met veilige overgang)
--  2. Pilotdeelnemers + gebeurtenissenlog (uitnodigen/blokkeren/beëindigen, nooit verwijderen)
--  3. Accountstatus-check: geblokkeerde/beëindigde klant heeft geen toegang, ook niet met geldig JWT
--  4. Feedback vanuit klantomgeving
--  5. Juridische documenten + acceptaties (concepten; poort pas actief na publicatie)
--  6. Overzicht-RPC voor beheer (tab Pilotdeelnemers)
--  7. v1: anon-schrijfrechten intrekken op 5 oude tabellen
--  8. Persoonlijke pilotuitnodigingen (7 dagen, eenmalig, gekoppeld aan één deelnemer, intrekbaar)
--
-- Terugdraaien: zie supabase/rollback/20261205010000_huos_pilot_readiness_down.sql

------------------------------------------------------------------------------
-- 1. Instellingen + MFA
------------------------------------------------------------------------------
create table if not exists public.huos_settings (
  key text primary key,
  value jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  updated_by uuid
);
alter table public.huos_settings enable row level security;
revoke all on public.huos_settings from anon, authenticated;
insert into public.huos_settings (key, value) values ('staff_mfa', '{"required": false}')
  on conflict (key) do nothing;

-- MFA is verplicht als (a) de globale vlag aan staat, of (b) de medewerker zelf al een
-- geverifieerde factor heeft. (b) zorgt dat inschakelen per persoon direct effect heeft,
-- (a) pas aanzetten nadat iedereen een factor heeft -> geen buitensluiting.
create or replace function public.huos_staff_mfa_ok()
returns boolean language sql stable security definer set search_path = '' as $$
  select case
    when coalesce((select (value->>'required')::boolean from public.huos_settings where key = 'staff_mfa'), false)
      or exists (select 1 from auth.mfa_factors f where f.user_id = (select auth.uid()) and f.status = 'verified')
    then coalesce((select auth.jwt()) ->> 'aal', 'aal1') = 'aal2'
    else true end
$$;

create or replace function public.huos_staff_has(p_min_role text)
returns boolean language sql stable security definer set search_path = '' as $function$
 select coalesce(
 (select case p_min_role
 when 'viewer'   then s.role in ('viewer','reviewer','admin')
 when 'reviewer' then s.role in ('reviewer','admin')
 when 'admin'    then s.role = 'admin'
 else false end
 from public.huos_staff s
 where s.user_id = (select auth.uid()) and s.active),
 false) and public.huos_staff_mfa_ok()
$function$;

create or replace function public.huos_staff_can_access_org(p_org uuid)
returns boolean language sql stable security definer set search_path = '' as $function$
  select coalesce((
    select case
      when p_org is null then false
      when s.role = 'admin' or s.scope = 'all' then true
      when s.scope = 'organization' then p_org::text = any (s.scope_values)
      when s.scope = 'assigned' then exists (select 1 from public.huos_beer_leads l
                                              where l.organization_id = p_org and l.assigned_to = s.user_id)
      when s.scope = 'region'   then exists (select 1 from public.huos_beer_leads l
                                              where l.organization_id = p_org and l.region = any (s.scope_values))
      else false end
    from public.huos_staff s
    where s.user_id = (select auth.uid()) and s.active), false) and public.huos_staff_mfa_ok()
$function$;

create or replace function public.huos_staff_can_access_lead(p_lead uuid)
returns boolean language sql stable security definer set search_path = '' as $function$
 select coalesce((
 select case
 when s.role = 'admin' or s.scope = 'all' then true
 when s.scope = 'assigned'     then l.assigned_to = s.user_id
 when s.scope = 'region'       then l.region = any (s.scope_values)
 when s.scope = 'organization' then l.organization_id::text = any (s.scope_values)
 else false end
 from public.huos_staff s, public.huos_beer_leads l
 where s.user_id = (select auth.uid()) and s.active and l.id = p_lead), false) and public.huos_staff_mfa_ok()
$function$;

-- Status voor beheer-UI (geen rechten, alleen informatie over de eigen sessie)
create or replace function public.huos_staff_mfa_status()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'is_staff', exists (select 1 from public.huos_staff s where s.user_id = (select auth.uid()) and s.active),
    'required_global', coalesce((select (value->>'required')::boolean from public.huos_settings where key = 'staff_mfa'), false),
    'has_factor', exists (select 1 from auth.mfa_factors f where f.user_id = (select auth.uid()) and f.status = 'verified'),
    'aal', coalesce((select auth.jwt()) ->> 'aal', 'aal1'),
    'ok', public.huos_staff_mfa_ok())
$$;

-- Globale vlag: alleen admin in een aal2-sessie, en alleen aanzetten als alle actieve
-- admins al een geverifieerde factor hebben (voorkomt buitensluiten).
create or replace function public.huos_staff_mfa_set_required(p_required boolean)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.huos_staff_has('admin') then raise exception 'Alleen beheerders'; end if;
  if coalesce((select auth.jwt()) ->> 'aal', 'aal1') <> 'aal2' then raise exception 'Verifieer eerst met je tweede factor'; end if;
  if p_required and exists (
      select 1 from public.huos_staff s where s.active and s.role = 'admin'
      and not exists (select 1 from auth.mfa_factors f where f.user_id = s.user_id and f.status = 'verified')) then
    raise exception 'Niet alle actieve beheerders hebben een tweede factor';
  end if;
  update public.huos_settings set value = jsonb_build_object('required', p_required),
         updated_at = now(), updated_by = (select auth.uid()) where key = 'staff_mfa';
end $$;

------------------------------------------------------------------------------
-- 2. Pilotdeelnemers
------------------------------------------------------------------------------
create table if not exists public.huos_pilot_participants (
  id uuid primary key default gen_random_uuid(),
  email text not null check (email = lower(btrim(email)) and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  user_id uuid unique references auth.users(id) on delete set null,
  organization_id uuid references public.huos_pilot_organizations(id) on delete set null,
  company_name text check (length(company_name) <= 200),
  contact_name text check (length(contact_name) <= 200),
  phone text check (length(phone) <= 40),
  status text not null default 'draft'
    check (status in ('draft','invited','active','blocked','ended','revoked')),
  status_before_block text,
  status_reason text check (length(status_reason) <= 500),
  internal_notes text check (length(internal_notes) <= 5000),
  invite_count int not null default 0,
  invited_at timestamptz,
  last_invite_at timestamptz,
  activated_at timestamptz,
  blocked_at timestamptz,
  ended_at timestamptz,
  last_seen_at timestamptz,
  renew_requested_at timestamptz,
  renew_count int not null default 0,
  source text not null default 'beheer' check (source in ('beheer','backfill')),
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists huos_pilot_participants_email_uq on public.huos_pilot_participants (email);
create index if not exists huos_pilot_participants_org_idx on public.huos_pilot_participants (organization_id);
alter table public.huos_pilot_participants enable row level security;
revoke all on public.huos_pilot_participants from anon, authenticated;
grant select on public.huos_pilot_participants to authenticated;
create policy huos_participants_staff_read on public.huos_pilot_participants
  for select to authenticated
  using (public.huos_staff_has('viewer') and (
          (organization_id is null and public.huos_staff_has('admin'))
          or public.huos_staff_can_access_org(organization_id)));

create table if not exists public.huos_participant_events (
  id bigint generated always as identity primary key,
  participant_id uuid not null references public.huos_pilot_participants(id) on delete cascade,
  actor_id uuid,
  event text not null,
  from_status text,
  to_status text,
  note text check (length(note) <= 1000),
  created_at timestamptz not null default now()
);
create index if not exists huos_participant_events_p_idx on public.huos_participant_events (participant_id, created_at desc);
alter table public.huos_participant_events enable row level security;
revoke all on public.huos_participant_events from anon, authenticated;
grant select on public.huos_participant_events to authenticated;
create policy huos_participant_events_staff_read on public.huos_participant_events
  for select to authenticated
  using (exists (select 1 from public.huos_pilot_participants p where p.id = participant_id));
-- (rij in participants is zelf al door RLS beperkt)

-- Persoonlijke uitnodigingen (tabel hier, omdat huos_customer_access_ok ernaar verwijst; functies in sectie 8)
create table if not exists public.huos_pilot_invitations (
  id uuid primary key default gen_random_uuid(),
  participant_id uuid not null references public.huos_pilot_participants(id) on delete cascade,
  token_hash text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz,
  revoked_at timestamptz,
  revoked_reason text check (length(revoked_reason) <= 100),
  created_by uuid,
  delivery text not null default 'link' check (delivery in ('email','link')),
  verification_sent_at timestamptz,
  verification_count int not null default 0,
  accepted_user uuid,
  check (expires_at > created_at and expires_at <= created_at + interval '8 days')
);
create unique index if not exists huos_pilot_invitations_one_open on public.huos_pilot_invitations (participant_id)
  where used_at is null and revoked_at is null;
alter table public.huos_pilot_invitations enable row level security;
revoke all on public.huos_pilot_invitations from anon, authenticated;
grant select (id, participant_id, created_at, expires_at, used_at, revoked_at, revoked_reason, delivery, verification_sent_at, verification_count) on public.huos_pilot_invitations to authenticated;
create policy huos_invitations_staff_read on public.huos_pilot_invitations for select to authenticated
  using (exists (select 1 from public.huos_pilot_participants p where p.id = participant_id));

create or replace function public.huos_participant_touch_updated()
returns trigger language plpgsql set search_path = '' as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists huos_participant_updated on public.huos_pilot_participants;
create trigger huos_participant_updated before update on public.huos_pilot_participants
  for each row execute function public.huos_participant_touch_updated();

-- Koppel nieuwe organisatie automatisch aan de deelnemer van de eigenaar
create or replace function public.huos_participant_link_org()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.huos_pilot_participants set organization_id = new.id
   where user_id = new.owner_id and organization_id is null;
  return new;
end $$;
drop trigger if exists huos_participant_link_org on public.huos_pilot_organizations;
create trigger huos_participant_link_org after insert on public.huos_pilot_organizations
  for each row execute function public.huos_participant_link_org();

-- Bestaande klanten (niet-medewerkers met een organisatie) als actieve deelnemer opnemen.
-- Alleen toevoegen, nooit wijzigen; dubbele e-mail wordt overgeslagen.
insert into public.huos_pilot_participants (email, user_id, organization_id, company_name, status, activated_at, source)
select lower(u.email), o.owner_id, o.id, o.name, 'active', coalesce(u.last_sign_in_at, o.created_at), 'backfill'
from public.huos_pilot_organizations o
join auth.users u on u.id = o.owner_id
where u.email is not null
  and not exists (select 1 from public.huos_staff s where s.user_id = o.owner_id and s.active)
on conflict do nothing;

-- Opslaan door admin (geen e-mail; uitnodigen loopt via Edge Function huos-invite)
create or replace function public.huos_participant_save(
  p_id uuid, p_email text, p_company text, p_contact text, p_phone text, p_notes text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_email text := lower(btrim(coalesce(p_email,''))); v_old record; v_uid uuid; v_org uuid;
begin
  if not public.huos_staff_has('admin') then raise exception 'Alleen beheerders'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Ongeldig e-mailadres'; end if;
  if exists (select 1 from public.huos_staff s join auth.users u on u.id = s.user_id
             where lower(u.email) = v_email and s.active) then
    raise exception 'Dit adres hoort bij een medewerker';
  end if;
  select u.id into v_uid from auth.users u where lower(u.email) = v_email limit 1;
  if v_uid is not null then
    select o.id into v_org from public.huos_pilot_organizations o where o.owner_id = v_uid order by o.created_at limit 1;
  end if;
  if p_id is null then
    if exists (select 1 from public.huos_pilot_participants where email = v_email) then
      raise exception 'Er bestaat al een deelnemer met dit e-mailadres';
    end if;
    insert into public.huos_pilot_participants (email, user_id, organization_id, company_name, contact_name, phone, internal_notes, created_by)
    values (v_email, v_uid, v_org, nullif(btrim(p_company),''), nullif(btrim(p_contact),''), nullif(btrim(p_phone),''),
            nullif(btrim(p_notes),''), (select auth.uid()))
    returning id into v_id;
    insert into public.huos_participant_events (participant_id, actor_id, event, to_status)
    values (v_id, (select auth.uid()), 'created', 'draft');
  else
    select * into v_old from public.huos_pilot_participants where id = p_id for update;
    if v_old.id is null then raise exception 'Onbekende deelnemer'; end if;
    if v_old.email <> v_email then
      if v_old.status <> 'draft' then raise exception 'E-mailadres kan alleen worden gewijzigd zolang er nog niet is uitgenodigd'; end if;
      if exists (select 1 from public.huos_pilot_participants where email = v_email and id <> p_id) then
        raise exception 'Er bestaat al een deelnemer met dit e-mailadres';
      end if;
    end if;
    update public.huos_pilot_participants set email = v_email,
      user_id = coalesce(user_id, v_uid), organization_id = coalesce(organization_id, v_org),
      company_name = nullif(btrim(p_company),''), contact_name = nullif(btrim(p_contact),''),
      phone = nullif(btrim(p_phone),''), internal_notes = nullif(btrim(p_notes),'')
    where id = p_id;
    v_id := p_id;
    insert into public.huos_participant_events (participant_id, actor_id, event) values (v_id, (select auth.uid()), 'updated');
  end if;
  return v_id;
end $$;

-- Statusovergang: alleen service_role (Edge Function huos-invite controleert admin + aal2)
create or replace function public.huos_participant_transition(
  p_id uuid, p_action text, p_actor uuid, p_reason text default null, p_user uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p record; v_to text;
begin
  select * into p from public.huos_pilot_participants where id = p_id for update;
  if p.id is null then raise exception 'Onbekende deelnemer'; end if;
  v_to := case p_action
    when 'invite'        then case when p.status in ('draft','revoked') then 'invited' end
    when 'resend'        then case when p.status = 'invited' then 'invited' end
    when 'revoke_invite' then case when p.status = 'invited' then 'revoked' end
    when 'block'         then case when p.status in ('invited','active') then 'blocked' end
    when 'restore'       then case when p.status = 'blocked' then coalesce(p.status_before_block, 'active') end
    when 'end'           then case when p.status in ('invited','active','blocked') then 'ended' end
  end;
  if v_to is null then raise exception 'Actie % kan niet vanuit status %', p_action, p.status; end if;
  if p_action in ('block','end') and length(btrim(coalesce(p_reason,''))) < 3 then
    raise exception 'Geef een reden';
  end if;
  update public.huos_pilot_participants set
    status = v_to,
    user_id = coalesce(p_user, user_id),
    status_before_block = case when p_action = 'block' then p.status when p_action = 'restore' then null else status_before_block end,
    status_reason = case when p_action in ('block','end','revoke_invite') then nullif(btrim(p_reason),'') else status_reason end,
    invite_count = invite_count + case when p_action in ('invite','resend') then 1 else 0 end,
    invited_at = case when p_action = 'invite' then now() else invited_at end,
    last_invite_at = case when p_action in ('invite','resend') then now() else last_invite_at end,
    blocked_at = case when p_action = 'block' then now() when p_action = 'restore' then null else blocked_at end,
    ended_at = case when p_action = 'end' then now() else ended_at end
  where id = p_id;
  if p_action in ('revoke_invite','block','end') then
    update public.huos_pilot_invitations set revoked_at = now(), revoked_reason = p_action
     where participant_id = p_id and used_at is null and revoked_at is null;
  end if;
  if p_action in ('invite','resend') then
    update public.huos_pilot_participants set renew_requested_at = null where id = p_id;
  end if;
  insert into public.huos_participant_events (participant_id, actor_id, event, from_status, to_status, note)
  values (p_id, p_actor, p_action, p.status, v_to, nullif(btrim(p_reason),''));
  return jsonb_build_object('id', p_id, 'from', p.status, 'to', v_to, 'user_id', coalesce(p_user, p.user_id), 'email', p.email);
end $$;

-- Sessies intrekken (refresh tokens + sessies). Alleen service_role.
create or replace function public.huos_revoke_user_sessions(p_user uuid)
returns int language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  delete from auth.refresh_tokens where user_id = p_user::text;
  delete from auth.sessions where user_id = p_user;
  get diagnostics n = row_count;
  return n;
end $$;

------------------------------------------------------------------------------
-- 3. Accountstatus + juridische poort (server-side)
------------------------------------------------------------------------------
create table if not exists public.huos_legal_documents (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('terms','privacy') or kind like 'consent\_%'),
  version text not null check (length(version) between 1 and 20),
  title text not null check (length(title) <= 200),
  body_md text not null check (length(body_md) <= 100000),
  status text not null default 'draft' check (status in ('draft','published','retired')),
  required boolean not null default true,
  created_by uuid,
  created_at timestamptz not null default now(),
  published_at timestamptz,
  published_by uuid,
  unique (kind, version)
);
create unique index if not exists huos_legal_one_published on public.huos_legal_documents (kind) where status = 'published';
alter table public.huos_legal_documents enable row level security;
revoke all on public.huos_legal_documents from anon, authenticated;
grant select on public.huos_legal_documents to authenticated;
create policy huos_legal_read_published on public.huos_legal_documents
  for select to authenticated using (status = 'published' or public.huos_staff_has('admin'));

create table if not exists public.huos_legal_acceptances (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  organization_id uuid references public.huos_pilot_organizations(id) on delete set null,
  document_id uuid not null references public.huos_legal_documents(id),
  kind text not null,
  version text not null,
  action text not null check (action in ('accepted','acknowledged','consent_given','consent_withdrawn')),
  user_agent text check (length(user_agent) <= 300),
  created_at timestamptz not null default now()
);
create index if not exists huos_legal_acc_user_idx on public.huos_legal_acceptances (user_id, kind, created_at desc);
alter table public.huos_legal_acceptances enable row level security;
revoke all on public.huos_legal_acceptances from anon, authenticated;
grant select on public.huos_legal_acceptances to authenticated;
create policy huos_legal_acc_own on public.huos_legal_acceptances
  for select to authenticated using (user_id = (select auth.uid()));
create policy huos_legal_acc_staff on public.huos_legal_acceptances
  for select to authenticated using (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(organization_id));

create or replace function public.huos_legal_missing(p_user uuid)
returns text[] language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(d.kind order by d.kind), '{}')
  from public.huos_legal_documents d
  where d.status = 'published' and d.required
    and not exists (select 1 from public.huos_legal_acceptances a
                    where a.user_id = p_user and a.document_id = d.id
                      and a.action in ('accepted','acknowledged'))
$$;

-- Kern: mag deze (niet-medewerker) gebruiker bij klantgegevens?
create or replace function public.huos_customer_access_ok()
returns boolean language sql stable security definer set search_path = '' as $$
  select case
    when (select auth.uid()) is null then true
    when exists (select 1 from public.huos_staff s where s.user_id = (select auth.uid()) and s.active) then true
    when exists (select 1 from public.huos_pilot_participants p
                 where p.user_id = (select auth.uid()) and p.status in ('blocked','ended','revoked')) then false
    when exists (select 1 from public.huos_pilot_participants p
                 where p.user_id = (select auth.uid()) and p.status = 'invited'
                   and not exists (select 1 from public.huos_pilot_invitations i where i.participant_id = p.id
                                   and i.used_at is null and i.revoked_at is null and i.expires_at > now())) then false
    when cardinality(public.huos_legal_missing((select auth.uid()))) > 0 then false
    else true end
$$;

create or replace function public.huos_my_org_id()
returns uuid language sql stable security definer set search_path = '' as $function$
  select o.id from public.huos_pilot_organizations o
  where o.owner_id = (select auth.uid()) and public.huos_customer_access_ok()
  order by o.created_at limit 1
$function$;

-- Klant-RPC's die eigenaarschap zelf controleren: poort toevoegen (body verder ongewijzigd)
create or replace function public.huos_my_document_suppliers()
returns table(document_id uuid, supplier text) language sql stable security definer set search_path = '' as $function$
  select d.id, coalesce(s.suppliers, d.supplier_hint)
  from public.huos_pilot_documents d
  join public.huos_pilot_organizations o on o.id = d.organization_id and o.owner_id = (select auth.uid())
  left join lateral (
    select string_agg(distinct x.supplier, ', ' order by x.supplier) as suppliers from (
      select btrim(l.supplier) as supplier from public.huos_cost_lines l where l.document_id = d.id
      union
      select btrim(c.supplier) from public.huos_pilot_contracts c where c.document_id = d.id and c.organization_id = d.organization_id
    ) x where x.supplier is not null and x.supplier <> ''
  ) s on true
  where coalesce(s.suppliers, d.supplier_hint) is not null and public.huos_customer_access_ok();
$function$;

create or replace function public.huos_notice_mark_read(p_org uuid)
returns integer language plpgsql security definer set search_path = '' as $function$
declare n integer;
begin
  if not public.huos_customer_access_ok() or not exists (select 1 from public.huos_pilot_organizations o where o.id = p_org and o.owner_id = (select auth.uid())) then
    raise exception 'Geen rechten';
  end if;
  update public.huos_customer_notices set read_at = now()
  where organization_id = p_org and status = 'published' and read_at is null;
  get diagnostics n = row_count;
  return n;
end $function$;

create or replace function public.huos_request_proposal(p_org uuid, p_notice uuid, p_contract uuid, p_message text)
returns uuid language plpgsql security definer set search_path = '' as $function$
declare v_id uuid; v_subject text; v_origin text; v_uid uuid := (select auth.uid());
begin
  if not public.huos_customer_access_ok() or not exists (select 1 from public.huos_pilot_organizations o where o.id = p_org and o.owner_id = v_uid) then
    raise exception 'Geen rechten';
  end if;
  if p_message is not null and length(p_message) > 1000 then raise exception 'Bericht is te lang (max. 1000 tekens)'; end if;
  if p_notice is not null then
    select n.title into v_subject from public.huos_customer_notices n
      where n.id = p_notice and n.organization_id = p_org and n.status = 'published';
    if v_subject is null then raise exception 'Melding niet gevonden'; end if;
    select id into v_id from public.huos_proposal_requests where notice_id = p_notice and status <> 'closed';
    v_origin := 'notice';
  elsif p_contract is not null then
    select coalesce(nullif(c.supplier,''),'Contract') || coalesce(' — ' || nullif(c.description,''), '') into v_subject
      from public.huos_pilot_contracts c where c.id = p_contract and c.organization_id = p_org;
    if v_subject is null then raise exception 'Contract niet gevonden'; end if;
    select id into v_id from public.huos_proposal_requests where contract_id = p_contract and status <> 'closed';
    v_origin := 'contract';
    update public.huos_pilot_contracts set proposal_requested_at = coalesce(proposal_requested_at, now()) where id = p_contract;
  else
    v_subject := 'Algemene vraag om een voorstel';
    v_origin := 'general';
  end if;
  if v_id is not null then return v_id; end if;
  insert into public.huos_proposal_requests (organization_id, notice_id, contract_id, origin, subject, customer_message, requested_by)
  values (p_org, p_notice, p_contract, v_origin, left(v_subject, 200), nullif(btrim(p_message),''), v_uid)
  returning id into v_id;
  insert into public.huos_proposal_request_events (request_id, organization_id, actor_id, actor_role, event, to_status, note)
  values (v_id, p_org, v_uid, 'klant', 'created', 'new', nullif(btrim(p_message),''));
  return v_id;
end $function$;

-- RESTRICTIVE poort op alle tabellen met klant-policies + privébucket
do $$
declare t text;
begin
  foreach t in array array['huos_pilot_organizations','huos_pilot_documents','huos_pilot_contracts','huos_pilot_entries',
                           'huos_pilot_beer_scans','huos_investments','huos_customer_notices','huos_proposal_requests'] loop
    execute format('drop policy if exists huos_access_gate on public.%I', t);
    execute format('create policy huos_access_gate on public.%I as restrictive for all to authenticated
                    using (public.huos_customer_access_ok()) with check (public.huos_customer_access_ok())', t);
  end loop;
end $$;
drop policy if exists huos_access_gate_files on storage.objects;
create policy huos_access_gate_files on storage.objects as restrictive for all to authenticated
  using (bucket_id <> 'huos-pilot-private' or public.huos_customer_access_ok())
  with check (bucket_id <> 'huos-pilot-private' or public.huos_customer_access_ok());

-- Klant: eigen status bij inloggen (geeft geen data, wel reden voor melding)
create or replace function public.huos_my_access()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p record; v_uid uuid := (select auth.uid());
begin
  if v_uid is null then raise exception 'Niet ingelogd'; end if;
  select * into p from public.huos_pilot_participants where user_id = v_uid;
  if p.id is not null and p.status = 'invited' then
    -- Rij vergrendelen en opnieuw lezen: bij gelijktijdige tabbladen accepteert er precies één en zien de
    -- andere daarna 'active' (in plaats van onterecht 'verlopen').
    select * into p from public.huos_pilot_participants where id = p.id for update;
  end if;
  if p.id is not null and p.status = 'invited' then
    -- Ingelogd via een code/link naar het uitgenodigde adres = e-mailadres geverifieerd. Alleen accepteren als er
    -- een geldige open uitnodiging is; die wordt hierbij eenmalig verbruikt.
    update public.huos_pilot_invitations set used_at = now(), accepted_user = v_uid
     where participant_id = p.id and used_at is null and revoked_at is null and expires_at > now();
    if found then
      update public.huos_pilot_participants set status = 'active', activated_at = coalesce(activated_at, now()), last_seen_at = now(),
             renew_requested_at = null where id = p.id;
      insert into public.huos_participant_events (participant_id, actor_id, event, from_status, to_status)
      values (p.id, v_uid, 'invite_accepted', 'invited', 'active');
      p.status := 'active';
    else
      return jsonb_build_object('status', 'invited', 'blocked', true, 'invite_expired', true, 'legal_missing', '{}'::text[]);
    end if;
  elsif p.id is not null and p.status = 'active' then
    update public.huos_pilot_participants set last_seen_at = now()
     where id = p.id and (last_seen_at is null or last_seen_at < now() - interval '10 minutes');
  end if;
  return jsonb_build_object(
    'status', coalesce(p.status, 'unknown'),
    'blocked', coalesce(p.status in ('blocked','ended','revoked'), false),
    'legal_missing', public.huos_legal_missing(v_uid));
end $$;

-- Klant: acceptatie/kennisname/toestemming vastleggen
create or replace function public.huos_legal_accept(p_document uuid, p_action text, p_user_agent text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare d record; v_uid uuid := (select auth.uid());
begin
  if v_uid is null then raise exception 'Niet ingelogd'; end if;
  if exists (select 1 from public.huos_pilot_participants p where p.user_id = v_uid and p.status in ('blocked','ended','revoked')) then
    raise exception 'Geen toegang';
  end if;
  select * into d from public.huos_legal_documents where id = p_document and status = 'published';
  if d.id is null then raise exception 'Document niet gevonden'; end if;
  if not ((d.kind = 'terms' and p_action = 'accepted')
       or (d.kind = 'privacy' and p_action = 'acknowledged')
       or (d.kind like 'consent\_%' and p_action in ('consent_given','consent_withdrawn'))) then
    raise exception 'Ongeldige actie voor dit document';
  end if;
  insert into public.huos_legal_acceptances (user_id, organization_id, document_id, kind, version, action, user_agent)
  values (v_uid, (select o.id from public.huos_pilot_organizations o where o.owner_id = v_uid order by o.created_at limit 1),
          d.id, d.kind, d.version, p_action, left(p_user_agent, 300));
end $$;

-- Admin: concept opslaan / publiceren (publiceren pas na akkoord eigenaar op de tekst)
create or replace function public.huos_legal_save_draft(p_kind text, p_version text, p_title text, p_body text, p_required boolean default true)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if not public.huos_staff_has('admin') then raise exception 'Alleen beheerders'; end if;
  insert into public.huos_legal_documents (kind, version, title, body_md, required, created_by)
  values (p_kind, btrim(p_version), btrim(p_title), p_body, coalesce(p_required, true), (select auth.uid()))
  on conflict (kind, version) do update set title = excluded.title, body_md = excluded.body_md, required = excluded.required
    where public.huos_legal_documents.status = 'draft'
  returning id into v_id;
  if v_id is null then raise exception 'Gepubliceerde versie kan niet worden gewijzigd; maak een nieuwe versie'; end if;
  return v_id;
end $$;

create or replace function public.huos_legal_publish(p_document uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare d record;
begin
  if not public.huos_staff_has('admin') then raise exception 'Alleen beheerders'; end if;
  if coalesce((select auth.jwt()) ->> 'aal', 'aal1') <> 'aal2' then raise exception 'Verifieer eerst met je tweede factor'; end if;
  select * into d from public.huos_legal_documents where id = p_document for update;
  if d.id is null or d.status <> 'draft' then raise exception 'Alleen een concept kan worden gepubliceerd'; end if;
  update public.huos_legal_documents set status = 'retired' where kind = d.kind and status = 'published';
  update public.huos_legal_documents set status = 'published', published_at = now(), published_by = (select auth.uid()) where id = d.id;
end $$;

------------------------------------------------------------------------------
-- 4. Feedback
------------------------------------------------------------------------------
create table if not exists public.huos_feedback (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid references public.huos_pilot_organizations(id) on delete set null,
  user_id uuid not null references auth.users(id) on delete cascade,
  category text not null default 'algemeen' check (category in ('algemeen','fout','idee','vraag')),
  page text check (length(page) <= 100),
  message text not null check (length(btrim(message)) between 3 and 4000),
  status text not null default 'new' check (status in ('new','seen','done')),
  staff_note text check (length(staff_note) <= 2000),
  handled_by uuid,
  handled_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists huos_feedback_org_idx on public.huos_feedback (organization_id, created_at desc);
alter table public.huos_feedback enable row level security;
revoke all on public.huos_feedback from anon, authenticated;
grant select on public.huos_feedback to authenticated;
create policy huos_feedback_own on public.huos_feedback for select to authenticated
  using (user_id = (select auth.uid()) and public.huos_customer_access_ok());
create policy huos_feedback_staff on public.huos_feedback for select to authenticated
  using (public.huos_staff_has('viewer') and public.huos_staff_can_access_org(organization_id));

create or replace function public.huos_feedback_submit(p_category text, p_page text, p_message text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_uid uuid := (select auth.uid());
begin
  if v_uid is null or not public.huos_customer_access_ok() then raise exception 'Geen toegang'; end if;
  if (select count(*) from public.huos_feedback where user_id = v_uid and created_at > now() - interval '1 day') >= 20 then
    raise exception 'Je hebt vandaag al veel feedback gestuurd. Probeer het morgen opnieuw.';
  end if;
  insert into public.huos_feedback (organization_id, user_id, category, page, message)
  values (public.huos_my_org_id(), v_uid, coalesce(nullif(p_category,''),'algemeen'), left(p_page,100), btrim(p_message))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.huos_feedback_set(p_id uuid, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare f record;
begin
  select * into f from public.huos_feedback where id = p_id;
  if f.id is null or not public.huos_staff_has('reviewer') or not public.huos_staff_can_access_org(f.organization_id) then
    raise exception 'Niet bevoegd'; end if;
  if p_status not in ('new','seen','done') then raise exception 'Ongeldige status'; end if;
  update public.huos_feedback set status = p_status, staff_note = coalesce(nullif(btrim(p_note),''), staff_note),
    handled_by = (select auth.uid()), handled_at = now() where id = p_id;
end $$;

------------------------------------------------------------------------------
-- 6. Overzicht voor beheer
------------------------------------------------------------------------------
create or replace function public.huos_participants_overview()
returns table (
  id uuid, email text, company_name text, contact_name text, phone text, status text, status_reason text,
  organization_id uuid, organization_name text, invite_count int, invited_at timestamptz, last_invite_at timestamptz,
  activated_at timestamptz, last_sign_in_at timestamptz, last_seen_at timestamptz, email_confirmed boolean,
  profile_pct int, documents int, contracts int, mandate_status text, feedback_open int, internal_notes text,
  legal_missing text[], created_at timestamptz, renew_requested_at timestamptz, invite_expires_at timestamptz,
  invite_state text, invite_verification_sent_at timestamptz, invite_created_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.huos_staff_has('viewer') then raise exception 'Niet bevoegd'; end if;
  return query
  select p.id, p.email, p.company_name, p.contact_name, p.phone, p.status, p.status_reason,
         p.organization_id, o.name, p.invite_count, p.invited_at, p.last_invite_at,
         p.activated_at, u.last_sign_in_at, p.last_seen_at, (u.email_confirmed_at is not null),
         case when o.id is null then 0 else (
           ((o.name is not null)::int + (o.kvk_number is not null)::int + (o.city is not null)::int
           + (o.business_type is not null)::int + (o.contact_role is not null)::int + (o.location_count is not null)::int
           + (o.seats is not null)::int + (o.open_days_per_week is not null)::int + (o.fiscal_year_start_month is not null)::int
           + (o.accountant_email is not null)::int) * 10) end,
         (select count(*)::int from public.huos_pilot_documents d where d.organization_id = p.organization_id),
         (select count(*)::int from public.huos_pilot_contracts c where c.organization_id = p.organization_id),
         (select m.status from public.huos_beer_mandates m where m.organization_id = p.organization_id order by m.created_at desc limit 1),
         (select count(*)::int from public.huos_feedback f where f.organization_id = p.organization_id and f.status = 'new'),
         p.internal_notes,
         case when p.user_id is null then '{}'::text[] else public.huos_legal_missing(p.user_id) end,
         p.created_at, p.renew_requested_at,
         li.expires_at,
         case when li.id is null then null
              when li.used_at is not null then 'accepted'
              when li.revoked_at is not null then 'revoked'
              when li.expires_at < now() then 'expired'
              else 'open' end,
         li.verification_sent_at, li.created_at
  from public.huos_pilot_participants p
  left join public.huos_pilot_organizations o on o.id = p.organization_id
  left join auth.users u on u.id = p.user_id
  left join lateral (select i.* from public.huos_pilot_invitations i where i.participant_id = p.id
                     order by i.created_at desc limit 1) li on true
  where (p.organization_id is null and public.huos_staff_has('admin'))
     or public.huos_staff_can_access_org(p.organization_id)
  order by case p.status when 'invited' then 0 when 'active' then 1 when 'draft' then 2 when 'blocked' then 3 else 4 end,
           coalesce(p.company_name, p.email);
end $$;


------------------------------------------------------------------------------
-- 8. Persoonlijke pilotuitnodigingen
--    Supabase kent maar één geldigheidsduur voor álle e-maillinks (Email OTP expiration).
--    Daarom: eigen uitnodiging van 7 dagen (alleen de SHA-256-hash staat in de database),
--    eenmalig in te wisselen. Bij inwisselen maakt de server pas een korte Supabase-inloglink
--    (volgens de algemene instelling) en geeft die direct aan de browser: er gaat geen tweede mail uit.
------------------------------------------------------------------------------
-- Nieuwe uitnodiging (service_role, na admin+aal2-controle in de Edge Function). Oude open uitnodiging vervalt.
create or replace function public.huos_invitation_create(p_participant uuid, p_actor uuid, p_token_hash text, p_delivery text default 'link')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_exp timestamptz := now() + interval '7 days';
begin
  -- Vergrendelen: twee gelijktijdige 'nieuwe link'-acties lopen na elkaar; de laatste link is de geldige.
  perform 1 from public.huos_pilot_participants where id = p_participant for update;
  if not exists (select 1 from public.huos_pilot_participants where id = p_participant and status in ('draft','revoked','invited')) then
    raise exception 'Deze deelnemer kan nu niet worden uitgenodigd';
  end if;
  update public.huos_pilot_invitations set revoked_at = now(), revoked_reason = 'replaced'
   where participant_id = p_participant and used_at is null and revoked_at is null;
  insert into public.huos_pilot_invitations (participant_id, token_hash, expires_at, created_by, delivery)
  values (p_participant, lower(p_token_hash), v_exp, p_actor, coalesce(p_delivery,'link')) returning id into v_id;
  return jsonb_build_object('invitation_id', v_id, 'expires_at', v_exp);
end $$;

-- Inwisselen (service_role, vanuit huos-invite-redeem). Eenmalig: de rij wordt in dezelfde transactie gemarkeerd.
-- Controleren (geen bijwerkingen): status + gemaskeerd e-mailadres voor het scherm.
create or replace function public.huos_invitation_check(p_token_hash text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare i record; p record; v_mask text;
begin
  select * into i from public.huos_pilot_invitations where token_hash = lower(p_token_hash);
  if i.id is null then return jsonb_build_object('ok', false, 'reason', 'invalid'); end if;
  select * into p from public.huos_pilot_participants where id = i.participant_id;
  if i.used_at is not null then return jsonb_build_object('ok', false, 'reason', 'used'); end if;
  if i.revoked_at is not null or p.status <> 'invited' then return jsonb_build_object('ok', false, 'reason', 'revoked'); end if;
  if i.expires_at < now() then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  v_mask := left(split_part(p.email,'@',1),1) || repeat('•', greatest(length(split_part(p.email,'@',1))-1,2)) || '@' || split_part(p.email,'@',2);
  return jsonb_build_object('ok', true, 'email_masked', v_mask, 'company', p.company_name, 'expires_at', i.expires_at);
end $$;

-- Verificatie starten: geeft het (vastgelegde) e-mailadres terug aan de Edge Function, die er een korte
-- Supabase-code/-link naartoe stuurt. Max. 5 keer per uitnodiging en 1 keer per minuut.
create or replace function public.huos_invitation_start(p_token_hash text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare i record; p record;
begin
  select * into i from public.huos_pilot_invitations where token_hash = lower(p_token_hash) for update;
  if i.id is null then return jsonb_build_object('ok', false, 'reason', 'invalid'); end if;
  select * into p from public.huos_pilot_participants where id = i.participant_id;
  if i.used_at is not null then return jsonb_build_object('ok', false, 'reason', 'used'); end if;
  if i.revoked_at is not null or p.status <> 'invited' then return jsonb_build_object('ok', false, 'reason', 'revoked'); end if;
  if i.expires_at < now() then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  if i.verification_count >= 5 then return jsonb_build_object('ok', false, 'reason', 'too_many'); end if;
  if i.verification_sent_at is not null and i.verification_sent_at > now() - interval '60 seconds' then
    return jsonb_build_object('ok', false, 'reason', 'wait');
  end if;
  update public.huos_pilot_invitations set verification_sent_at = now(), verification_count = verification_count + 1 where id = i.id;
  insert into public.huos_participant_events (participant_id, event, note) values (p.id, 'verification_sent', 'code naar uitgenodigd adres');
  return jsonb_build_object('ok', true, 'participant_id', p.id, 'email', p.email, 'user_id', p.user_id);
end $$;

create or replace function public.huos_invitation_bind_user(p_participant uuid, p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.huos_pilot_participants set user_id = p_user where id = p_participant and (user_id is null or user_id = p_user);
  if not found then raise exception 'Deelnemer is al aan een ander account gekoppeld'; end if;
end $$;

-- Verlopen uitnodiging: nieuwe aanvragen. Alleen met het (verlopen) eigen token, dus geen openbare registratie.
-- Max. 3 keer per deelnemer en 1 keer per 24 uur. Geeft terug of automatisch opnieuw versturen mag.
create or replace function public.huos_invitation_renew_request(p_token_hash text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare i record; p record;
begin
  select * into i from public.huos_pilot_invitations where token_hash = lower(p_token_hash);
  if i.id is null or i.used_at is not null or i.revoked_at is not null or i.expires_at >= now() then
    return jsonb_build_object('ok', false);
  end if;
  select * into p from public.huos_pilot_participants where id = i.participant_id for update;
  if p.status <> 'invited' or p.renew_count >= 3 or (p.renew_requested_at is not null and p.renew_requested_at > now() - interval '24 hours') then
    return jsonb_build_object('ok', false);
  end if;
  update public.huos_pilot_participants set renew_requested_at = now(), renew_count = renew_count + 1 where id = p.id;
  insert into public.huos_participant_events (participant_id, event, note) values (p.id, 'renew_requested', 'via verlopen uitnodiging');
  return jsonb_build_object('ok', true, 'participant_id', p.id, 'email', p.email);
end $$;

------------------------------------------------------------------------------
-- Rechten op nieuwe functies: standaard dicht, dan expliciet open
------------------------------------------------------------------------------
do $$
declare f text;
begin
  foreach f in array array[
    'huos_staff_mfa_ok()','huos_staff_mfa_status()','huos_staff_mfa_set_required(boolean)',
    'huos_participant_save(uuid,text,text,text,text,text)',
    'huos_participant_transition(uuid,text,uuid,text,uuid)','huos_revoke_user_sessions(uuid)',
    'huos_legal_missing(uuid)','huos_customer_access_ok()','huos_my_access()',
    'huos_legal_accept(uuid,text,text)','huos_legal_save_draft(text,text,text,text,boolean)','huos_legal_publish(uuid)',
    'huos_feedback_submit(text,text,text)','huos_feedback_set(uuid,text,text)','huos_participants_overview()',
    'huos_participant_link_org()','huos_participant_touch_updated()',
    'huos_invitation_create(uuid,uuid,text,text)','huos_invitation_check(text)','huos_invitation_start(text)','huos_invitation_bind_user(uuid,uuid)','huos_invitation_renew_request(text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  foreach f in array array[
    'huos_staff_mfa_ok()','huos_staff_mfa_status()','huos_staff_mfa_set_required(boolean)',
    'huos_participant_save(uuid,text,text,text,text,text)','huos_customer_access_ok()','huos_my_access()',
    'huos_legal_accept(uuid,text,text)','huos_legal_save_draft(text,text,text,text,boolean)','huos_legal_publish(uuid)',
    'huos_feedback_submit(text,text,text)','huos_feedback_set(uuid,text,text)','huos_participants_overview()'] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['huos_participant_transition(uuid,text,uuid,text,uuid)','huos_revoke_user_sessions(uuid)','huos_legal_missing(uuid)',
    'huos_invitation_create(uuid,uuid,text,text)','huos_invitation_check(text)','huos_invitation_start(text)','huos_invitation_bind_user(uuid,uuid)','huos_invitation_renew_request(text)'] loop
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;

------------------------------------------------------------------------------
-- 7. v1-tabellen: anon mag niet schrijven (lezen blijft zoals het was)
------------------------------------------------------------------------------
revoke insert, update, delete, truncate, references, trigger
  on public.benchmark_data, public.categories, public.category_keywords, public.data_sources, public.suppliers
  from anon;
