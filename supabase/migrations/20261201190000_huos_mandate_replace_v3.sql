-- HUOS — oude machtiging (bierscan v1 / v2) vervangen door een nieuwe machtiging (v3) in één stap.
-- Nieuwe functie huos_my_mandate_replace_v3: trekt de lopende oude machtiging in en tekent direct de nieuwe.
-- Beide stappen in één transactie: mislukt het tekenen, dan blijft de oude machtiging gewoon staan.
-- Geen bestaande functies, tabellen of gegevens gewijzigd of verwijderd.
create or replace function public.huos_my_mandate_replace_v3(
  p_name text, p_function text, p_authority boolean, p_version text, p_suppliers jsonb,
  p_period_choice text, p_custom jsonb default null)
 returns uuid
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_org uuid := public.huos_my_org_id(); v_old record;
begin
  if v_org is null then raise exception 'Maak eerst je bedrijfsprofiel aan'; end if;
  select * into v_old from public.huos_beer_mandates
   where organization_id = v_org and status in ('pending','verified') for update;
  if v_old.id is null then raise exception 'Er is geen lopende machtiging om te vervangen'; end if;
  if coalesce(v_old.consent_text_version, '') like 'huos-mandate-v3%' then
    raise exception 'Je hebt al een machtiging volgens de nieuwe versie'; end if;
  update public.huos_beer_mandates set status = 'revoked', revoked_at = now(), revoked_via = 'portal',
    revoked_reason = 'Vervangen door nieuwe machtiging (versie 3)' where id = v_old.id;
  update public.huos_beer_mandate_requests set status = 'cancelled' where mandate_id = v_old.id and status in ('draft','approved');
  update public.huos_beer_mandate_suppliers set status = 'revoked', revoked_at = now(), updated_at = now(),
    revoked_reason = 'Machtiging vervangen door versie 3'
   where mandate_id = v_old.id and status <> 'revoked';
  perform public.huos_mandate_log(v_old.id, 'mandate_revoked', null,
    jsonb_build_object('from', v_old.status, 'to', 'revoked', 'via', 'portal', 'reason', 'vervangen door versie 3'));
  return public.huos_my_mandate_sign_v3(p_name, p_function, p_authority, p_version, p_suppliers, p_period_choice, p_custom);
end $function$;
revoke all on function public.huos_my_mandate_replace_v3(text, text, boolean, text, jsonb, text, jsonb) from public, anon;
grant execute on function public.huos_my_mandate_replace_v3(text, text, boolean, text, jsonb, text, jsonb) to authenticated, service_role;
