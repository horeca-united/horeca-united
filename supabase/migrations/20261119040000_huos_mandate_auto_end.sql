-- HUOS — machtiging zonder leveranciers vervalt automatisch.
-- Wijzigt alleen huos_my_mandate_supplier_revoke: na het intrekken van de laatste actieve leverancier
-- wordt de hele machtiging ingetrokken (zelfde afhandeling als huos_my_mandate_revoke).
-- Geen tabellen, kolommen of gegevens verwijderd.
create or replace function public.huos_my_mandate_supplier_revoke(p_supplier uuid)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare s record; v_m record;
begin
  select s0.*, m.organization_id into s from public.huos_beer_mandate_suppliers s0
  join public.huos_beer_mandates m on m.id = s0.mandate_id where s0.id = p_supplier for update of s0;
  if s.id is null or s.organization_id is distinct from public.huos_my_org_id() then raise exception 'Onbekende leverancier'; end if;
  if s.status = 'revoked' then return; end if;
  update public.huos_beer_mandate_suppliers set status = 'revoked', revoked_at = now(), revoked_reason = 'Ingetrokken door klant in HUOS', updated_at = now()
  where id = p_supplier;
  update public.huos_beer_mandate_requests set status = 'cancelled' where supplier_id = p_supplier and status in ('draft','approved');
  perform public.huos_mandate_log(s.mandate_id, 'mandate_supplier_revoked', p_supplier::text,
    jsonb_build_object('supplier', s.supplier_name, 'reason', 'Ingetrokken door klant in HUOS'));
  -- Laatste leverancier ingetrokken: de machtiging heeft geen functie meer en vervalt.
  if not exists (select 1 from public.huos_beer_mandate_suppliers where mandate_id = s.mandate_id and status <> 'revoked') then
    select * into v_m from public.huos_beer_mandates where id = s.mandate_id and status in ('pending','verified') for update;
    if v_m.id is not null then
      update public.huos_beer_mandates set status = 'revoked', revoked_at = now(), revoked_via = 'portal',
        revoked_reason = 'Laatste leverancier ingetrokken door klant in HUOS' where id = v_m.id;
      update public.huos_beer_mandate_requests set status = 'cancelled' where mandate_id = v_m.id and status in ('draft','approved');
      perform public.huos_mandate_log(v_m.id, 'mandate_revoked', null,
        jsonb_build_object('from', v_m.status, 'to', 'revoked', 'via', 'portal', 'reason', 'laatste leverancier ingetrokken'));
    end if;
  end if;
end $function$;
