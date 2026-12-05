-- Rollback van 20261205020000_huos_document_delivery
-- Verwijdert de aanleverfuncties en -tabellen (aanleverhistorie en auditregels gaan daarbij verloren: maak eerst
-- een export als die bewaard moet blijven). Documenten en bestanden blijven onaangetast.
-- De extra metadatakolommen op huos_pilot_documents en de documentsoort 'receipt' blijven bewust staan:
-- ze zijn onschadelijk voor de oude code en bevatten mogelijk invoer van ondernemers. Zie het optionele blok onderaan.
begin;

drop function if exists public.huos_delivery_files(uuid);
drop function if exists public.huos_delivery_history(uuid,integer,integer);
drop function if exists public.huos_delivery_stats(uuid,text,date,date,text[]);
drop function if exists public.huos_delivery_set_status(uuid,text,text);
drop function if exists public.huos_doc_refresh_delivery(uuid[]);
drop function if exists public.huos_delivery_create(uuid,uuid[],text,text,jsonb,boolean);
drop function if exists public.huos_doc_suppliers(uuid);
drop function if exists public.huos_docs_select_ids(uuid,date,date,text,text[],boolean);
drop function if exists public.huos_docs_page(uuid,date,date,text,text[],text,text,integer,integer);
drop function if exists public.huos_doc_meta_set(uuid,date,text,numeric,numeric,text,text,bigint,boolean);

drop table if exists public.huos_document_events;
drop table if exists public.huos_document_delivery_items;
drop table if exists public.huos_document_deliveries;

-- Oorspronkelijke versies (zoals live op 2026-12-05) van de twee bestaande RPC's
create or replace function public.huos_set_document_supplier(p_doc uuid, p_supplier text)
returns void language plpgsql security definer set search_path to '' as $function$
declare v_org uuid; v_uid uuid := (select auth.uid()); v_sup text := nullif(btrim(left(coalesce(p_supplier,''), 120)), '');
begin
  select d.organization_id into v_org from public.huos_pilot_documents d where d.id = p_doc;
  if v_org is null then raise exception 'Document niet gevonden'; end if;
  if not (exists (select 1 from public.huos_pilot_organizations o where o.id = v_org and o.owner_id = v_uid)
          or (public.huos_staff_has('reviewer') and public.huos_staff_can_access_org(v_org))) then
    raise exception 'Geen rechten';
  end if;
  if v_sup is not null and length(v_sup) < 2 then v_sup := null; end if;
  update public.huos_pilot_documents set supplier_hint = v_sup where id = p_doc;
end $function$;
create or replace function public.huos_set_document_hash(p_doc uuid, p_hash text)
returns void language plpgsql security definer set search_path to '' as $function$
declare v_org uuid; v_uid uuid := (select auth.uid()); v_hash text := lower(btrim(coalesce(p_hash, '')));
begin
  if v_hash !~ '^[0-9a-f]{64}$' then raise exception 'Ongeldige code'; end if;
  select d.organization_id into v_org from public.huos_pilot_documents d where d.id = p_doc;
  if v_org is null then raise exception 'Document niet gevonden'; end if;
  if not (exists (select 1 from public.huos_pilot_organizations o where o.id = v_org and o.owner_id = v_uid)
          or (public.huos_staff_has('reviewer') and public.huos_staff_can_access_org(v_org))) then
    raise exception 'Geen rechten';
  end if;
  update public.huos_pilot_documents set content_hash = v_hash where id = p_doc and content_hash is null;
end $function$;
drop function if exists public.huos_owner_ok(uuid);

drop trigger if exists huos_doc_set_date on public.huos_pilot_documents;
drop function if exists public.huos_doc_set_date();
drop index if exists public.huos_docs_org_date_idx;
drop index if exists public.huos_docs_org_state_idx;
drop index if exists public.huos_docs_org_supplier_idx;
drop index if exists public.huos_docs_dup_invoice_idx;

commit;

-- OPTIONEEL (alleen na aparte toestemming; verwijdert ingevoerde factuurgegevens):
-- alter table public.huos_pilot_documents drop column invoice_date, drop column invoice_number, drop column amount_incl_vat,
--   drop column vat_amount, drop column meta_source, drop column file_size, drop column doc_date, drop column delivery_state,
--   drop column last_delivered_at, drop column delivered_count, drop column last_exported_at, drop column booked_at,
--   drop column booking_ref, drop column booking_source;
-- Documentsoort 'receipt' terugdraaien kan alleen als er geen bonnen meer zijn:
-- alter table public.huos_pilot_documents drop constraint huos_pilot_documents_category_check;
-- alter table public.huos_pilot_documents add constraint huos_pilot_documents_category_check
--   check (category in ('contract','invoice','overview','other','annual','mandate'));
