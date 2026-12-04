// HUOS — pilotdeelnemers uitnodigen en toegang beheren (alleen beheerder, alleen met tweede factor).
// Acties: invite, resend, revoke_invite, block, restore, end.
// - Nooit gegevens of accounts verwijderen: intrekken/blokkeren/beëindigen = account bannen + sessies intrekken.
// - Echte e-mails gaan alleen weg als HUOS_INVITE_SEND=on (anders 409, er verandert niets).
// - E-mailadres, organisatie en gebruiker worden server-side uit de deelnemer-rij gehaald, niet uit de aanvraag.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.57.4";

const ACCEPTED_ORIGINS = new Set([
  "https://beheer.horecaunited.nl",
  "https://huos-v2-prive-pilot.vercel.app",
]);
const API = Deno.env.get("SUPABASE_URL") ?? "";
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const SEND = (Deno.env.get("HUOS_INVITE_SEND") ?? "").trim().toLowerCase() === "on";
const REDIRECT = (Deno.env.get("HUOS_INVITE_REDIRECT") ?? "https://mijn.horecaunited.nl/").trim();
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const ACTIONS = new Set(["invite", "resend", "revoke_invite", "block", "restore", "end"]);
const BAN_FOREVER = "876000h"; // ~100 jaar; opheffen met "none"

const db = createClient(API, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const headers = (origin: string) => ({
  "Content-Type": "application/json; charset=utf-8",
  "Access-Control-Allow-Origin": origin,
  "Vary": "Origin",
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
});
const reply = (status: number, data: Record<string, unknown>, origin: string) =>
  new Response(JSON.stringify(data), { status, headers: headers(origin) });

function jwtClaim(token: string, key: string): unknown {
  try {
    const p = token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(p + "=".repeat((4 - (p.length % 4)) % 4)))[key];
  } catch { return undefined; }
}

async function findUserByEmail(email: string): Promise<{ id: string; confirmed: boolean } | null> {
  // Beperkte pilotomvang: pagina's doorlopen tot gevonden (max 10 × 200).
  for (let page = 1; page <= 10; page++) {
    const r = await db.auth.admin.listUsers({ page, perPage: 200 });
    if (r.error) throw Error("listUsers");
    const u = r.data.users.find((x) => (x.email ?? "").toLowerCase() === email);
    if (u) return { id: u.id, confirmed: !!u.email_confirmed_at };
    if (r.data.users.length < 200) break;
  }
  return null;
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin") ?? "";
  if (!ACCEPTED_ORIGINS.has(origin)) return reply(403, { error: "Ongeldige herkomst." }, "null");
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: {
      "Access-Control-Allow-Origin": origin, "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
      "Access-Control-Max-Age": "3600", "Vary": "Origin" } });
  }
  if (req.method !== "POST") return reply(405, { error: "Alleen POST toegestaan." }, origin);

  // 1. Aanroeper: ingelogd, admin, aal2
  const auth = req.headers.get("authorization") ?? "";
  if (!/^Bearer\s+\S+$/.test(auth)) return reply(401, { error: "Log opnieuw in." }, origin);
  const token = auth.replace(/^Bearer\s+/, "");
  const asUser = createClient(API, ANON, {
    global: { headers: { Authorization: auth } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: who, error: whoErr } = await asUser.auth.getUser(token);
  if (whoErr || !who?.user) return reply(401, { error: "Log opnieuw in." }, origin);
  if (jwtClaim(token, "aal") !== "aal2") return reply(403, { error: "Bevestig eerst met je tweede factor (authenticator-app)." }, origin);
  const isAdmin = await asUser.rpc("huos_staff_has", { p_min_role: "admin" });
  if (isAdmin.error || isAdmin.data !== true) return reply(403, { error: "Alleen beheerders." }, origin);
  const actor = who.user.id;

  // 2. Aanvraag
  let body: Record<string, unknown>;
  try {
    const raw = await req.text();
    if (raw.length > 2000) throw Error("too large");
    body = JSON.parse(raw);
  } catch { return reply(400, { error: "Ongeldige aanvraag." }, origin); }
  const id = typeof body?.participant_id === "string" ? body.participant_id.toLowerCase() : "";
  const action = typeof body?.action === "string" ? body.action : "";
  const reason = typeof body?.reason === "string" ? body.reason.trim().slice(0, 500) : "";
  if (!UUID.test(id) || !ACTIONS.has(action)) return reply(400, { error: "Ongeldige aanvraag." }, origin);

  // 3. Deelnemer server-side ophalen (zichtbaarheid volgens RLS van de beheerder)
  const p = await asUser.from("huos_pilot_participants").select("id,email,user_id,status").eq("id", id).maybeSingle();
  if (p.error) return reply(503, { error: "Tijdelijk niet beschikbaar." }, origin);
  if (!p.data) return reply(404, { error: "Deelnemer niet gevonden." }, origin);
  const email = String(p.data.email).toLowerCase();
  let userId: string | null = p.data.user_id ?? null;

  const sendsMail = action === "invite" || action === "resend";
  if (sendsMail && !SEND) {
    return reply(409, { error: "Uitnodigingen versturen staat nog uit (HUOS_INVITE_SEND). Er is niets gewijzigd.", sent: false }, origin);
  }

  try {
    // 4. E-mail / account (vóór de statuswijziging, zodat een mislukte mail geen 'uitgenodigd' oplevert)
    if (sendsMail) {
      if (!["draft", "revoked", "invited"].includes(p.data.status)) {
        return reply(409, { error: "Deze deelnemer kan nu niet worden uitgenodigd." }, origin);
      }
      const existing = userId ? { id: userId, confirmed: true } : await findUserByEmail(email);
      if (existing) {
        userId = existing.id;
        // Eerder ingetrokken uitnodiging: ban opheffen voordat er opnieuw wordt uitgenodigd
        await db.auth.admin.updateUserById(existing.id, { ban_duration: "none" });
      }
      if (existing && existing.confirmed) {
        // Bestaand, bevestigd account hergebruiken: inloglink, geen nieuw account
        const r = await db.auth.signInWithOtp({ email, options: { shouldCreateUser: false, emailRedirectTo: REDIRECT } });
        if (r.error) throw Error("inloglink: " + r.error.status);
      } else {
        const r = await db.auth.admin.inviteUserByEmail(email, { redirectTo: REDIRECT });
        if (r.error) throw Error("uitnodiging: " + r.error.status);
        userId = r.data.user?.id ?? userId;
      }
    }

    // 5. Statusovergang (database bewaakt de toegestane volgorde en logt)
    const t = await db.rpc("huos_participant_transition", {
      p_id: id, p_action: action, p_actor: actor, p_reason: reason || null, p_user: userId,
    });
    if (t.error) return reply(409, { error: t.error.message }, origin);
    userId = (t.data as { user_id?: string })?.user_id ?? userId;

    // 6. Toegang afsluiten of herstellen
    let sessions = 0;
    if (userId && (action === "block" || action === "end" || action === "revoke_invite")) {
      const b = await db.auth.admin.updateUserById(userId, { ban_duration: BAN_FOREVER });
      if (b.error) console.error("ban", b.error.status);
      const s = await db.rpc("huos_revoke_user_sessions", { p_user: userId });
      if (s.error) console.error("revoke sessions", s.error.code); else sessions = Number(s.data) || 0;
    }
    if (userId && action === "restore") {
      const b = await db.auth.admin.updateUserById(userId, { ban_duration: "none" });
      if (b.error) console.error("unban", b.error.status);
    }
    return reply(200, { ok: true, status: (t.data as { to?: string })?.to, sent: sendsMail, sessions_revoked: sessions }, origin);
  } catch (e) {
    console.error("huos-invite", action, (e as Error).message);
    return reply(502, { error: "De actie kon niet worden uitgevoerd. Probeer het later opnieuw." }, origin);
  }
});
