-- Rollback van 20261205030000_huos_ops. Verwijdert alleen wat die migratie toevoegde.
-- LET OP: huos_erasure_log bevat het bewijs van verwijderingen. Bewaar eerst een export
-- (pg_dump -t public.huos_erasure_log) voordat u deze rollback uitvoert.
drop function if exists public.huos_ops_backup_objects(text, int);
drop function if exists public.huos_system_status();
drop function if exists public.huos_ops_overall();
drop function if exists public.huos_ops_status_rows();
drop function if exists public.huos_ops_hb_status(text, interval);
drop function if exists public.huos_ops_resolve(bigint);
drop function if exists public.huos_ops_heartbeat(text, boolean, text);
drop function if exists public.huos_ops_report(text, text, text, text, jsonb);
drop function if exists public.huos_ops_record(text, text, text, text, jsonb, uuid, uuid);
drop function if exists public.huos_ops_sanitize_ctx(jsonb);
drop function if exists public.huos_ops_sanitize(text);
drop table if exists public.huos_ops_events;
drop table if exists public.huos_ops_heartbeats;
drop table if exists public.huos_erasure_log;
drop function if exists public.huos_erasure_log_immutable();
-- functies zijn hierboven al verwijderd, dus hun grants aan huos_backup ook
do $r$ begin
  if exists (select 1 from pg_roles where rolname = 'huos_backup') then
    revoke pg_read_all_data from huos_backup;
    drop role huos_backup;
  end if;
end $r$;
