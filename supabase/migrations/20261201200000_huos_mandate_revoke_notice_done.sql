-- HUOS — beheer: vastleggen dat een leverancier is ingelicht over een intrekking.
-- Als een klant een leverancier (of de hele machtiging) intrekt terwijl er al een verzoek is verstuurd,
-- zet de bestaande trigger needs_revoke_notice = true. Met deze functie legt een medewerker
-- (beoordelaar of beheerder) vast dat de leverancier is ingelicht. Wordt gelogd in de tijdlijn.
-- Nieuwe functie; geen bestaande functies, tabellen of gegevens gewijzigd of verwijderd.
create or replace function public.huos_mandate_revoke_notice_done(p_request uuid, p_note text default null)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare r record;
begin
  select * into r from public.huos_beer_mandate_requests where id = p_request for update;
  if r.id is null or not public.huos_staff_has('reviewer') or not public.huos_mandate_can_access(r.mandate_id) then
    raise exception 'Niet bevoegd'; end if;
  if not coalesce(r.needs_revoke_notice, false) then return; end if;
  update public.huos_beer_mandate_requests set needs_revoke_notice = false where id = p_request;
  perform public.huos_mandate_log(r.mandate_id, 'mandate_revoke_notice_sent', p_request::text,
    jsonb_build_object('supplier', r.supplier_name, 'note', nullif(left(btrim(coalesce(p_note, '')), 500), '')));
end $function$;
revoke all on function public.huos_mandate_revoke_notice_done(uuid, text) from public, anon;
grant execute on function public.huos_mandate_revoke_notice_done(uuid, text) to authenticated, service_role;
