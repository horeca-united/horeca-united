-- Terugdraaien van 20261205010000_huos_pilot_readiness.sql
-- LET OP: verwijdert de NIEUWE tabellen (deelnemers, feedback, juridische documenten/acceptaties, instellingen)
-- inclusief hun inhoud. Exporteer die eerst als er al echte gegevens in staan. Bestaande klantgegevens
-- worden niet geraakt. Alleen uitvoeren na expliciet akkoord.

-- 1. Poortpolicies weg
do $$
declare t text;
begin
  foreach t in array array['huos_pilot_organizations','huos_pilot_documents','huos_pilot_contracts','huos_pilot_entries',
                           'huos_pilot_beer_scans','huos_investments','huos_customer_notices','huos_proposal_requests'] loop
    execute format('drop policy if exists huos_access_gate on public.%I', t);
  end loop;
end $$;
drop policy if exists huos_access_gate_files on storage.objects;
drop trigger if exists huos_participant_link_org on public.huos_pilot_organizations;

-- 2. Oorspronkelijke helperfuncties terugzetten (zonder MFA / zonder accountstatus)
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
 false)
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
    where s.user_id = (select auth.uid()) and s.active), false)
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
 where s.user_id = (select auth.uid()) and s.active and l.id = p_lead), false)
$function$;

create or replace function public.huos_my_org_id()
returns uuid language sql stable security definer set search_path = '' as $function$
  select o.id from public.huos_pilot_organizations o where o.owner_id = (select auth.uid()) order by o.created_at limit 1
$function$;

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
  where coalesce(s.suppliers, d.supplier_hint) is not null;
$function$;
create or replace function public.huos_notice_mark_read(p_org uuid)
returns integer language plpgsql security definer set search_path = '' as $function$
declare n integer;
begin
  if not exists (select 1 from public.huos_pilot_organizations o where o.id = p_org and o.owner_id = (select auth.uid())) then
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
  if not exists (select 1 from public.huos_pilot_organizations o where o.id = p_org and o.owner_id = v_uid) then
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

-- 3. Nieuwe functies en tabellen
drop function if exists public.huos_invitation_renew_request(text);
drop function if exists public.huos_invitation_bind_user(uuid,uuid);
drop function if exists public.huos_invitation_check(text);
drop function if exists public.huos_invitation_start(text);
drop function if exists public.huos_invitation_create(uuid,uuid,text,text);
drop table if exists public.huos_pilot_invitations;
drop function if exists public.huos_participants_overview();
drop function if exists public.huos_feedback_set(uuid,text,text);
drop function if exists public.huos_feedback_submit(text,text,text);
drop function if exists public.huos_legal_publish(uuid);
drop function if exists public.huos_legal_save_draft(text,text,text,text,boolean);
drop function if exists public.huos_legal_accept(uuid,text,text);
drop function if exists public.huos_my_access();
drop function if exists public.huos_participant_transition(uuid,text,uuid,text,uuid);
drop function if exists public.huos_participant_save(uuid,text,text,text,text,text);
drop function if exists public.huos_revoke_user_sessions(uuid);
drop function if exists public.huos_staff_mfa_set_required(boolean);
drop function if exists public.huos_staff_mfa_status();
drop table if exists public.huos_feedback;
drop table if exists public.huos_legal_acceptances;
drop table if exists public.huos_legal_documents;
drop table if exists public.huos_participant_events;
drop table if exists public.huos_pilot_participants;
drop function if exists public.huos_participant_link_org();
drop function if exists public.huos_participant_touch_updated();
-- huos_customer_access_ok / huos_legal_missing / huos_staff_mfa_ok pas droppen nadat stap 2 klaar is
drop function if exists public.huos_customer_access_ok();
drop function if exists public.huos_legal_missing(uuid);
drop function if exists public.huos_staff_mfa_ok();
drop table if exists public.huos_settings;

-- 4. v1 anon-rechten terug (alleen als iets in v1 ze echt nodig blijkt te hebben)
-- grant insert, update, delete, truncate, references, trigger
--   on public.benchmark_data, public.categories, public.category_keywords, public.data_sources, public.suppliers to anon;

