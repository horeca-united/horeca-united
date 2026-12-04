-- VOORBEREID, NIET UITGEVOERD. Alleen uitvoeren na expliciet akkoord van de eigenaar
-- (wijziging van bestaande medewerkersrechten).
--
-- Nu: Paul = viewer, scope 'all' (ziet alle organisaties en documentlijsten, geen bestanden/verzoeken).
-- Doel: least privilege — Paul ziet alleen bedrijven die hem expliciet zijn toegewezen.
--
-- Optie 1 (aanbevolen voor de pilot): scope 'organization' met een vaste lijst organisatie-ID's.
--   Uitvoeren als ingelogde beheerder met tweede factor (beheer > Medewerkers), of in de SQL-editor
--   na het zetten van de JWT-claims. De functie logt de wijziging met reden in huos_staff_audit.
select public.huos_staff_set_role(
  '25236ede-a126-45fa-85de-04bab6d286d1',      -- Paul
  'viewer',
  'organization',
  array[ /* 'org-uuid-1', 'org-uuid-2' */ ]::text[],
  'Least privilege pilot: alleen toegewezen bedrijven'
);
-- Optie 2: scope 'assigned' (ziet bedrijven waarvan een bierlead aan hem is toegewezen).
-- Terugdraaien: dezelfde aanroep met scope 'all' en een reden.
