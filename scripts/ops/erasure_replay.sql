-- HUOS – verwijderingen opnieuw toepassen NA een herstel (alleen op de hersteldoel-database, nooit op productie).
-- Verwacht een tijdelijke tabel pg_temp.erasure(subject_type text, subject_id text) met alle regels uit
-- huos_erasure_log van de back-up én de nieuwste export daarvan uit productie.
-- Zo komen persoonsgegevens die na de back-up zijn verwijderd niet ongemerkt terug.
do $replay$
declare r record; t record; n int; total int := 0; pass int := 0; progress boolean;
  v_users uuid[]; v_orgs uuid[]; v_docs uuid[]; v_paths text[]; v_parts uuid[];
begin
  if current_database() ~ 'postgres$' and exists (select 1 from pg_roles where rolname = 'supabase_admin')
     and coalesce(current_setting('huos.restore_target', true), '') <> 'ja' then
    raise exception 'Zet eerst SET huos.restore_target = ''ja'' (beveiliging tegen uitvoeren op de verkeerde database)';
  end if;
  select array_agg(subject_id::uuid) into v_users from pg_temp.erasure where subject_type = 'user';
  select array_agg(subject_id::uuid) into v_orgs from pg_temp.erasure where subject_type = 'organization';
  select array_agg(subject_id::uuid) into v_docs from pg_temp.erasure where subject_type = 'document';
  select array_agg(subject_id::uuid) into v_parts from pg_temp.erasure where subject_type = 'participant';
  select array_agg(subject_id) into v_paths from pg_temp.erasure where subject_type = 'storage_object';
  v_users := coalesce(v_users, '{}'); v_orgs := coalesce(v_orgs, '{}'); v_docs := coalesce(v_docs, '{}');
  v_parts := coalesce(v_parts, '{}'); v_paths := coalesce(v_paths, '{}');
  -- organisaties van verwijderde gebruikers horen er ook bij
  v_orgs := v_orgs || coalesce((select array_agg(id) from public.huos_pilot_organizations where owner_id = any(v_users)), '{}');
  -- bestanden van verwijderde documenten/organisaties
  v_paths := v_paths || coalesce((select array_agg(storage_path) from public.huos_pilot_documents
                                   where id = any(v_docs) or organization_id = any(v_orgs) or uploaded_by = any(v_users)), '{}');
  -- herhaal tot er niets meer te verwijderen valt (volgorde van verwijzingen maakt dan niet uit)
  loop
    pass := pass + 1; progress := false;
    for t in select c.table_schema s, c.table_name tb, c.column_name col from information_schema.columns c
              join information_schema.tables x on x.table_schema = c.table_schema and x.table_name = c.table_name and x.table_type = 'BASE TABLE'
             where c.table_schema = 'public' and c.table_name <> 'huos_erasure_log'
               and c.column_name in ('organization_id','owner_id','user_id','uploaded_by','created_by','participant_id','document_id') loop
      begin
        execute format('delete from %I.%I where %I = any($1) or %I = any($2) or %I = any($3) or %I = any($4)',
                       t.s, t.tb, t.col, t.col, t.col, t.col)
          using case when t.col = 'organization_id' then v_orgs else '{}'::uuid[] end,
                case when t.col in ('owner_id','user_id','uploaded_by','created_by') then v_users else '{}'::uuid[] end,
                case when t.col = 'document_id' then v_docs else '{}'::uuid[] end,
                case when t.col = 'participant_id' then v_parts else '{}'::uuid[] end;
        get diagnostics n = row_count; total := total + n; progress := progress or n > 0;
      exception when foreign_key_violation or undefined_function or datatype_mismatch then null;  -- volgende ronde
      end;
    end loop;
    for t in select * from (values ('huos_pilot_documents', v_docs), ('huos_pilot_organizations', v_orgs), ('huos_pilot_participants', v_parts)) x(tb, ids) loop
      if to_regclass('public.' || t.tb) is not null then
        begin execute format('delete from public.%I where id = any($1)', t.tb) using t.ids;
          get diagnostics n = row_count; total := total + n; progress := progress or n > 0;
        exception when foreign_key_violation then null; end;
      end if;
    end loop;
    exit when not progress or pass >= 10;
  end loop;
  delete from storage.objects where bucket_id = 'huos-pilot-private' and name = any(v_paths);
  get diagnostics n = row_count; total := total + n;
  begin delete from auth.users where id = any(v_users); get diagnostics n = row_count; total := total + n;
  exception when others then raise warning 'auth.users kon niet worden opgeschoond: %', sqlerrm; end;
  raise notice 'verwijderingen opnieuw toegepast: % rijen in % ronde(n)', total, pass;
end $replay$;
