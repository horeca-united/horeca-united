-- HUOS 2.0 – Systeemstatus, foutregistratie, back-uphartslag en verwijderlog
-- Vereist: 20261205010000_huos_pilot_readiness (huos_staff_has, huos_staff_mfa_ok).
-- Alleen toevoegingen. Geen bestaande gegevens worden gewijzigd.
-- Rollback: supabase/rollback/20261205030000_huos_ops_down.sql
--
-- Uitgangspunten
-- * Geen positieve status zonder echte controle: elke status heeft een tijdstip van de laatste controle;
--   is die te oud, dan is de status 'niet gecontroleerd'.
-- * Foutmeldingen worden op de server opgeschoond: geen e-mailadressen, tokens, lange nummers, URL-parameters
--   of documentinhoud. Maximaal 300 tekens. Bewaard 30 dagen.
-- * Geen externe dienst: waarschuwingen lopen via een geplande GitHub-workflow die faalt bij een storing
--   (GitHub mailt dan de eigenaar).

-- 1. Foutregistratie ---------------------------------------------------------------------------------------
create table if not exists public.huos_ops_events (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  occurrences int not null default 1,
  source text not null check (source in ('browser','upload','export','invite','email','mandate','backup','job','healthcheck','other')),
  severity text not null check (severity in ('info','warning','error','critical')),
  code text not null check (code ~ '^[a-z0-9_.-]{2,60}$'),
  message text check (length(message) <= 300),
  context jsonb not null default '{}'::jsonb check (length(context::text) <= 1000),
  organization_id uuid,
  reported_by uuid,
  fingerprint text not null,
  resolved_at timestamptz,
  resolved_by uuid
);
create index if not exists huos_ops_events_open_idx on public.huos_ops_events (resolved_at, severity, last_seen_at desc);
create index if not exists huos_ops_events_fp_idx on public.huos_ops_events (fingerprint, last_seen_at desc);
create index if not exists huos_ops_events_src_idx on public.huos_ops_events (source, created_at desc);
alter table public.huos_ops_events enable row level security;
revoke all on public.huos_ops_events from anon, authenticated;
grant select on public.huos_ops_events to authenticated;
drop policy if exists huos_ops_events_admin on public.huos_ops_events;
create policy huos_ops_events_admin on public.huos_ops_events for select to authenticated using (public.huos_staff_has('admin'));

-- Laatste uitkomst per gecontroleerd onderdeel (back-up, controle van buitenaf, e-mail)
create table if not exists public.huos_ops_heartbeats (
  component text primary key check (component in ('backup','backup_storage','healthcheck','auth','storage','email')),
  last_check_at timestamptz,
  last_ok_at timestamptz,
  last_fail_at timestamptz,
  last_status text check (last_status in ('ok','fail')),
  detail text check (length(detail) <= 300)
);
alter table public.huos_ops_heartbeats enable row level security;
revoke all on public.huos_ops_heartbeats from anon, authenticated;
grant select on public.huos_ops_heartbeats to authenticated;
drop policy if exists huos_ops_heartbeats_admin on public.huos_ops_heartbeats;
create policy huos_ops_heartbeats_admin on public.huos_ops_heartbeats for select to authenticated using (public.huos_staff_has('admin'));

-- Opschonen van vrije tekst: nooit persoonsgegevens, tokens of geheimen opslaan
create or replace function public.huos_ops_sanitize(p text)
returns text language sql immutable set search_path = '' as $$
  select left(
    regexp_replace(
    regexp_replace(
    regexp_replace(
    regexp_replace(
    regexp_replace(
    regexp_replace(
    regexp_replace(coalesce(p,''),
      '[[:cntrl:]]+', ' ', 'g'),
      '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[e-mail]', 'g'),
      'eyJ[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]+){0,2}', '[token]', 'g'),
      '(https?://[^\s?#]+)[?#][^\s]*', '\1?[…]', 'g'),
      '(?i)(bearer|token|apikey|api_key|password|wachtwoord|secret|key)(["''=: ]+)[^\s"'',;]+', '\1\2[verborgen]', 'g'),
      '[A-Za-z0-9+/_-]{32,}={0,2}', '[code]', 'g'),
      '[0-9][0-9 .-]{7,}[0-9]', '[nummer]', 'g'),
    300)
$$;

create or replace function public.huos_ops_sanitize_ctx(p jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  -- alleen vaste, niet-persoonlijke sleutels; waarden opgeschoond en ingekort
  select coalesce(jsonb_object_agg(k, to_jsonb(left(public.huos_ops_sanitize(v), 80))), '{}'::jsonb)
  from jsonb_each_text(coalesce(p, '{}'::jsonb)) as e(k, v)
  where k in ('page','step','format','count','size_kb','file_type','browser','status','function','attempt','component','line')
$$;

-- Interne registratie (niet direct aanroepbaar door gebruikers); voegt herhalingen binnen 1 uur samen
create or replace function public.huos_ops_record(p_source text, p_severity text, p_code text, p_message text,
  p_context jsonb default '{}'::jsonb, p_org uuid default null, p_user uuid default null)
returns bigint language plpgsql security definer set search_path = '' as $$
declare v_msg text := nullif(public.huos_ops_sanitize(p_message), ''); v_fp text; v_id bigint;
begin
  v_fp := md5(coalesce(p_source,'') || '|' || coalesce(p_code,'') || '|' || coalesce(left(v_msg, 120),'') || '|' || coalesce(p_org::text,''));
  update public.huos_ops_events set occurrences = occurrences + 1, last_seen_at = now(),
         severity = case when p_severity = 'critical' or severity = 'critical' then 'critical'
                         when p_severity = 'error' or severity = 'error' then 'error' else severity end
   where id = (select e.id from public.huos_ops_events e where e.fingerprint = v_fp and e.resolved_at is null
                and e.last_seen_at > now() - interval '1 hour' order by e.last_seen_at desc limit 1)
  returning id into v_id;
  if v_id is null then
    insert into public.huos_ops_events (source, severity, code, message, context, organization_id, reported_by, fingerprint)
    values (p_source, p_severity, lower(left(regexp_replace(coalesce(p_code,'onbekend'), '[^a-zA-Z0-9_.-]', '_', 'g'), 60)),
            v_msg, public.huos_ops_sanitize_ctx(p_context), p_org, p_user, v_fp)
    returning id into v_id;
  end if;
  -- bewaartermijn 30 dagen: af en toe opruimen (geen geplande taak nodig)
  if random() < 0.02 then
    delete from public.huos_ops_events where last_seen_at < now() - interval '30 days';
  end if;
  return v_id;
end $$;

-- Melding vanuit de browser of beheer (ingelogd). Maximaal 30 per gebruiker per uur.
create or replace function public.huos_ops_report(p_source text, p_severity text, p_code text, p_message text, p_context jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := (select auth.uid()); v_n int; v_org uuid;
begin
  if v_uid is null then return; end if;
  if p_source not in ('browser','upload','export','invite','mandate','other') or p_severity not in ('warning','error') then return; end if;
  select count(*) into v_n from public.huos_ops_events
   where reported_by = v_uid and last_seen_at > now() - interval '1 hour';
  if v_n >= 30 then return; end if;
  select o.id into v_org from public.huos_pilot_organizations o where o.owner_id = v_uid order by o.created_at limit 1;
  perform public.huos_ops_record(p_source, p_severity, p_code, p_message, p_context, v_org, v_uid);
end $$;

-- Uitkomst van een controle (back-up, controle van buitenaf, e-mailverzending)
create or replace function public.huos_ops_heartbeat(p_component text, p_ok boolean, p_detail text default null)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.huos_ops_heartbeats (component, last_check_at, last_ok_at, last_fail_at, last_status, detail)
  values (p_component, now(), case when p_ok then now() end, case when not p_ok then now() end,
          case when p_ok then 'ok' else 'fail' end, left(public.huos_ops_sanitize(p_detail), 300))
  on conflict (component) do update set last_check_at = now(),
    last_ok_at = case when p_ok then now() else public.huos_ops_heartbeats.last_ok_at end,
    last_fail_at = case when not p_ok then now() else public.huos_ops_heartbeats.last_fail_at end,
    last_status = case when p_ok then 'ok' else 'fail' end,
    detail = left(public.huos_ops_sanitize(p_detail), 300);
  if not p_ok then
    perform public.huos_ops_record(case when p_component like 'backup%' then 'backup' when p_component = 'email' then 'email' else 'healthcheck' end,
      case when p_component like 'backup%' then 'critical' else 'error' end, p_component || '_failed', p_detail, '{}'::jsonb, null, null);
  end if;
end $$;

create or replace function public.huos_ops_resolve(p_id bigint)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.huos_staff_has('admin') then raise exception 'Alleen beheerders'; end if;
  update public.huos_ops_events set resolved_at = now(), resolved_by = (select auth.uid()) where id = p_id and resolved_at is null;
end $$;

-- 2. Systeemstatus -----------------------------------------------------------------------------------------
-- status: 'actief' | 'waarschuwing' | 'storing' | 'niet gecontroleerd'
-- Alleen echte controles: database = deze query; opslag = bucket-check + downloadproef van buitenaf;
-- authenticatie = controle van buitenaf; e-mail = uitkomst van echte verzendingen; back-up = melding van de
-- back-uptaak zelf. Zonder recente meting is de status 'niet gecontroleerd'.
create or replace function public.huos_ops_hb_status(p_component text, p_max_age interval)
returns table (status text, detail text, checked_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select case when h.last_check_at is null or h.last_check_at < now() - p_max_age then 'niet gecontroleerd'
              when h.last_status = 'fail' then 'storing' else 'actief' end,
         case when h.last_check_at is null then 'Nog niet gecontroleerd'
              when h.last_check_at < now() - p_max_age then 'Laatste controle te oud'
              else coalesce(nullif(h.detail, ''), case when h.last_status = 'ok' then 'Controle geslaagd' else 'Controle mislukt' end) end,
         h.last_check_at
  from (select 1) d left join public.huos_ops_heartbeats h on h.component = p_component
$$;

create or replace function public.huos_ops_status_rows()
returns table (component text, label text, status text, detail text, checked_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
declare h record; r record; v_n int; v_c int; v_pub boolean; v_exists boolean;
  v_jobs int := 0; v_paused int := 0; v_jobfail int := 0; v_netfail int := 0; v_bg_known boolean := false;
begin
  -- Database: deze query zelf is de controle
  component := 'database'; label := 'Database'; status := 'actief'; detail := 'Bereikbaar (controle nu uitgevoerd)'; checked_at := now();
  return next;

  -- Documentopslag
  if to_regclass('storage.buckets') is not null then
    execute 'select true, b.public from storage.buckets b where b.id = $1' into v_exists, v_pub using 'huos-pilot-private';
  end if;
  select * into r from public.huos_ops_hb_status('storage', interval '3 hours');
  component := 'storage'; label := 'Documentopslag'; checked_at := r.checked_at;
  if to_regclass('storage.buckets') is not null and v_exists is null then status := 'storing'; detail := 'Bucket ontbreekt';
  elsif v_pub then status := 'storing'; detail := 'Bucket staat openbaar';
  else status := r.status; detail := r.detail; end if;
  return next;

  select * into r from public.huos_ops_hb_status('auth', interval '3 hours');
  component := 'auth'; label := 'Authenticatie'; status := r.status; detail := r.detail; checked_at := r.checked_at;
  return next;

  -- E-mailverificatie: echte verzendingen van inlogcodes (gemeld door de Edge Function)
  select * into h from public.huos_ops_heartbeats where huos_ops_heartbeats.component = 'email';
  select count(*), max(last_seen_at) into v_n, checked_at from public.huos_ops_events
   where source = 'email' and last_seen_at > now() - interval '24 hours';
  component := 'email'; label := 'E-mailverificatie';
  if v_n > 0 and (h.last_ok_at is null or h.last_ok_at < checked_at) then
    status := 'storing'; detail := 'Laatste verzending mislukt';
  elsif v_n > 0 then status := 'waarschuwing'; detail := 'Mislukte verzending(en) in 24 uur, daarna wel geslaagd';
  elsif h.last_ok_at is null or h.last_ok_at < now() - interval '14 days' then
    status := 'niet gecontroleerd'; detail := 'Geen recente verzending gezien';
  else status := 'actief'; detail := 'Laatste verzending geslaagd'; end if;
  checked_at := coalesce(checked_at, h.last_ok_at);
  return next;

  -- Back-ups: alleen de taak zelf meldt; geen melding = niet gecontroleerd
  for r in select c.comp, c.lbl, hb.last_ok_at, hb.last_fail_at, hb.detail
             from (values ('backup','Laatste back-up database'), ('backup_storage','Laatste back-up documenten')) c(comp, lbl)
             left join public.huos_ops_heartbeats hb on hb.component = c.comp loop
    component := r.comp; label := r.lbl; checked_at := coalesce(greatest(r.last_ok_at, r.last_fail_at), r.last_ok_at, r.last_fail_at);
    if r.last_ok_at is null and r.last_fail_at is null then status := 'niet gecontroleerd'; detail := 'Nog geen back-up gemeld';
    elsif r.last_fail_at is not null and (r.last_ok_at is null or r.last_fail_at > r.last_ok_at) then status := 'storing'; detail := coalesce(r.detail, 'Laatste back-up mislukt');
    elsif r.last_ok_at < now() - interval '50 hours' then status := 'storing'; detail := 'Laatste geslaagde back-up ouder dan 2 dagen';
    elsif r.last_ok_at < now() - interval '26 hours' then status := 'waarschuwing'; detail := 'Laatste geslaagde back-up ouder dan 26 uur';
    else status := 'actief'; detail := coalesce(r.detail, 'Geslaagd'); end if;
    return next;
  end loop;

  -- Mislukte uploads en exports (gemeld door de browser)
  for r in select x.src, x.lbl from (values ('upload','Mislukte uploads'), ('export','Mislukte exports')) x(src, lbl) loop
    select coalesce(sum(occurrences), 0) into v_c from public.huos_ops_events e
     where e.source = r.src and e.last_seen_at > now() - interval '24 hours';
    component := r.src || 's'; label := r.lbl; checked_at := now();
    status := case when v_c = 0 then 'actief' when v_c < 5 then 'waarschuwing' else 'storing' end;
    detail := v_c || ' in de laatste 24 uur (gemeld door de browser)';
    return next;
  end loop;

  -- Achtergrondprocessen: geplande taken én hun werkelijke uitgaande verzoeken
  if to_regclass('cron.job') is not null then
    v_bg_known := true;
    execute 'select count(*) filter (where active), count(*) filter (where not active) from cron.job' into v_jobs, v_paused;
    execute $q$select count(*) from cron.job_run_details where status <> 'succeeded' and start_time > now() - interval '24 hours'$q$ into v_jobfail;
  end if;
  if to_regclass('net._http_response') is not null then
    v_bg_known := true;
    execute $q$select count(*) from net._http_response where created > now() - interval '24 hours'
               and (timed_out or status_code is null or status_code >= 400)$q$ into v_netfail;
  end if;
  select coalesce(sum(occurrences), 0) into v_c from public.huos_ops_events
   where source = 'job' and resolved_at is null and last_seen_at > now() - interval '24 hours';
  component := 'jobs'; label := 'Achtergrondprocessen'; checked_at := now();
  if not v_bg_known then status := 'niet gecontroleerd'; detail := 'Geen planner aanwezig';
  else
    status := case when v_jobfail + v_netfail + v_c > 0 then 'storing' else 'actief' end;
    detail := v_jobs || ' actief, ' || v_paused || ' gepauzeerd; ' || (v_jobfail + v_netfail + v_c) || ' mislukt in 24 uur';
  end if;
  return next;

  -- Openstaande technische fouten
  select count(*), count(*) filter (where severity = 'critical') into v_n, v_c
    from public.huos_ops_events where resolved_at is null and severity in ('error','critical');
  component := 'errors'; label := 'Openstaande technische fouten'; checked_at := now();
  status := case when v_c > 0 then 'storing' when v_n > 0 then 'waarschuwing' else 'actief' end;
  detail := v_n || ' open' || case when v_c > 0 then ', waarvan ' || v_c || ' kritiek' else '' end;
  return next;

  select * into r from public.huos_ops_hb_status('healthcheck', interval '3 hours');
  component := 'healthcheck'; label := 'Controle van buitenaf'; status := r.status; checked_at := r.checked_at;
  detail := case when r.checked_at is null then 'Geplande controle draait nog niet' else r.detail end;
  return next;
end $$;

-- Voor beheer (admin + MFA): status + laatste 50 open meldingen
create or replace function public.huos_system_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.huos_staff_has('admin') then raise exception 'Alleen beheerders' using errcode = '42501'; end if;
  return jsonb_build_object(
    'checked_at', now(),
    'items', (select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) from public.huos_ops_status_rows() s),
    'events', (select coalesce(jsonb_agg(to_jsonb(e) order by e.last_seen_at desc), '[]'::jsonb) from (
       select id, source, severity, code, message, occurrences, created_at, last_seen_at
         from public.huos_ops_events where resolved_at is null order by last_seen_at desc limit 50) e));
end $$;

-- Voor de geplande controle van buitenaf (alleen service_role): samenvatting zonder details
create or replace function public.huos_ops_overall()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'storing', coalesce(jsonb_agg(s.component) filter (where s.status = 'storing'), '[]'::jsonb),
    'waarschuwing', coalesce(jsonb_agg(s.component) filter (where s.status = 'waarschuwing'), '[]'::jsonb),
    'niet_gecontroleerd', coalesce(jsonb_agg(s.component) filter (where s.status = 'niet gecontroleerd'), '[]'::jsonb))
  from public.huos_ops_status_rows() s
$$;

-- 3. Verwijderlog (zodat verwijderde persoonsgegevens na herstel niet terugkomen) ------------------------
-- Alleen technische sleutels; geen namen, e-mailadressen of inhoud.
create table if not exists public.huos_erasure_log (
  id bigint generated always as identity primary key,
  erased_at timestamptz not null default now(),
  subject_type text not null check (subject_type in ('user','organization','document','storage_object','participant')),
  subject_id text not null check (length(subject_id) <= 300),
  reason text not null check (reason in ('account_deletion','retention_expired','user_request','admin')),
  requested_by uuid
);
create index if not exists huos_erasure_log_at_idx on public.huos_erasure_log (erased_at);
alter table public.huos_erasure_log enable row level security;
revoke all on public.huos_erasure_log from anon, authenticated;
grant select on public.huos_erasure_log to authenticated;
drop policy if exists huos_erasure_log_admin on public.huos_erasure_log;
create policy huos_erasure_log_admin on public.huos_erasure_log for select to authenticated using (public.huos_staff_has('admin'));
-- Append-only: ook beheerders kunnen niet wijzigen of verwijderen
create or replace function public.huos_erasure_log_immutable() returns trigger language plpgsql set search_path = '' as $$
begin raise exception 'huos_erasure_log is append-only'; end $$;
drop trigger if exists huos_erasure_log_no_change on public.huos_erasure_log;
create trigger huos_erasure_log_no_change before update or delete on public.huos_erasure_log
  for each row execute function public.huos_erasure_log_immutable();
drop trigger if exists huos_erasure_log_no_truncate on public.huos_erasure_log;
create trigger huos_erasure_log_no_truncate before truncate on public.huos_erasure_log
  for each statement execute function public.huos_erasure_log_immutable();

-- 4. Rechten ------------------------------------------------------------------------------------------------
revoke all on function public.huos_ops_sanitize(text) from public;
revoke all on function public.huos_ops_sanitize_ctx(jsonb) from public;
revoke all on function public.huos_ops_record(text,text,text,text,jsonb,uuid,uuid) from public, anon, authenticated;
revoke all on function public.huos_ops_report(text,text,text,text,jsonb) from public, anon;
revoke all on function public.huos_ops_heartbeat(text,boolean,text) from public, anon, authenticated;
revoke all on function public.huos_ops_resolve(bigint) from public, anon;
revoke all on function public.huos_ops_hb_status(text,interval) from public, anon, authenticated;
revoke all on function public.huos_ops_status_rows() from public, anon, authenticated;
revoke all on function public.huos_system_status() from public, anon;
revoke all on function public.huos_ops_overall() from public, anon, authenticated;
revoke all on function public.huos_erasure_log_immutable() from public, anon, authenticated;
grant execute on function public.huos_ops_report(text,text,text,text,jsonb) to authenticated;
grant execute on function public.huos_ops_resolve(bigint) to authenticated;
grant execute on function public.huos_system_status() to authenticated;
grant execute on function public.huos_ops_heartbeat(text,boolean,text) to service_role;
grant execute on function public.huos_ops_overall() to service_role;
grant execute on function public.huos_ops_record(text,text,text,text,jsonb,uuid,uuid) to service_role;

-- 5. Leesrol voor de back-up (NOLOGIN; wachtwoord en LOGIN zet de eigenaar zelf handmatig) ---------------
-- Leest alles (ook auth en storage-metadata), kan niets wijzigen. Geen service_role nodig in GitHub.
do $r$ begin
  if not exists (select 1 from pg_roles where rolname = 'huos_backup') then
    create role huos_backup nologin bypassrls;
  end if;
end $r$;
grant pg_read_all_data to huos_backup;
grant execute on function public.huos_ops_heartbeat(text,boolean,text) to huos_backup;
grant execute on function public.huos_ops_overall() to huos_backup;

-- 6. Lijst van opgeslagen originelen voor de back-up-Edge-Function (alleen service_role) -----------------
create or replace function public.huos_ops_backup_objects(p_after text default '', p_limit int default 200)
returns table (name text, size bigint, updated_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select o.name, coalesce((o.metadata->>'size')::bigint, 0), coalesce(o.updated_at, o.created_at)
    from storage.objects o
   where o.bucket_id = 'huos-pilot-private' and o.name > coalesce(p_after, '')
   order by o.name limit least(greatest(coalesce(p_limit, 200), 1), 200)
$$;
revoke all on function public.huos_ops_backup_objects(text, int) from public, anon, authenticated;
grant execute on function public.huos_ops_backup_objects(text, int) to service_role;
