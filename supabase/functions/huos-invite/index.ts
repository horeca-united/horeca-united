// HUOS — pilotdeelnemers uitnodigen en toegang beheren (alleen beheerder, alleen met tweede factor).
// Acties: invite, resend, revoke_invite, block, restore, end.
// - Nooit gegevens of accounts verwijderen: intrekken/blokkeren/beëindigen = account bannen + sessies intrekken.
// - Uitnodiging = eigen token van 7 dagen (alleen de hash in de database), eenmalig in te wisselen via
//   huos-invite-redeem. Supabase-inloglinks blijven kort (algemene instelling); die worden pas bij inwisselen gemaakt.
// - Echte e-mail alleen als HUOS_INVITE_SEND=on én RESEND_API_KEY + HUOS_MAIL_FROM gezet zijn. Anders krijgt de
//   beheerder de persoonlijke link één keer te zien om zelf te versturen (er gaat dan niets automatisch de deur uit).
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
const RESEND_KEY = (Deno.env.get("RESEND_API_KEY") ?? "").trim();
const MAIL_FROM = (Deno.env.get("HUOS_MAIL_FROM") ?? "").trim(); // bijv. "Horeca United <pilot@horecaunited.nl>"
const APP_URL = (Deno.env.get("HUOS_APP_URL") ?? "https://mijn.horecaunited.nl/").trim();
const MAIL_ON = SEND && !!RESEND_KEY && !!MAIL_FROM;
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

export function newToken(): string {
  const b = crypto.getRandomValues(new Uint8Array(32));
  return btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
export async function sha256Hex(s: string) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(d), (x) => x.toString(16).padStart(2, "0")).join("");
}
export const inviteLink = (token: string) => APP_URL.replace(/\/?$/, "/") + "#uitnodiging=" + token;
export async function sendInviteMail(to: string, link: string, company: string) {
  const text = `Beste ondernemer,\n\nJe bent uitgenodigd voor de besloten pilot van HUOS, de digitale bedrijfsmanager van Horeca United${company ? " (voor " + company + ")" : ""}.\n\nOpen deze persoonlijke link om je account te activeren:\n${link}\n\nDe link is 7 dagen geldig en werkt één keer. Daarna kies je een eigen wachtwoord.\nIs de link verlopen? Open hem toch: je kunt dan met één klik een nieuwe uitnodiging aanvragen.\n\nHeb je deze uitnodiging niet verwacht? Dan kun je deze e-mail negeren.\n\nMet vriendelijke groet,\nHoreca United`;
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { "Authorization": "Bearer " + RESEND_KEY, "Content-Type": "application/json" },
    body: JSON.stringify({ from: MAIL_FROM, to: [to], subject: "Je persoonlijke uitnodiging voor de HUOS-pilot", text }),
    signal: AbortSignal.timeout(10000),
  });
  if (!r.ok) throw Error("mail " + r.status);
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

  const invites = action === "invite" || action === "resend";

  try {
    // 4. Uitnodiging: nieuw token van 7 dagen; oude open uitnodiging vervalt. Een eerder ingetrokken account weer toelaten.
    let link = "";
    if (invites) {
      if (!["draft", "revoked", "invited"].includes(p.data.status)) {
        return reply(409, { error: "Deze deelnemer kan nu niet worden uitgenodigd." }, origin);
      }
      if (!userId) { const ex = await findUserByEmail(email); if (ex) userId = ex.id; }
      if (userId) { const u = await db.auth.admin.updateUserById(userId, { ban_duration: "none" }); if (u.error) console.error("unban", u.error.status); }
      const token = newToken();
      const c = await db.rpc("huos_invitation_create", { p_participant: id, p_actor: actor, p_token_hash: await sha256Hex(token), p_delivery: MAIL_ON ? "email" : "link" });
      if (c.error) return reply(409, { error: c.error.message }, origin);
      link = inviteLink(token);
      if (MAIL_ON) await sendInviteMail(email, link, String(body?.company ?? "").slice(0, 120));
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
    // De link alleen teruggeven als er geen mail is verstuurd (handmatig versturen door de beheerder; één keer zichtbaar)
    return reply(200, { ok: true, status: (t.data as { to?: string })?.to, sent: invites && MAIL_ON, link: invites && !MAIL_ON ? link : undefined, valid_days: invites ? 7 : undefined, sessions_revoked: sessions }, origin);
  } catch (e) {
    console.error("huos-invite", action, (e as Error).message);
    return reply(502, { error: "De actie kon niet worden uitgevoerd. Probeer het later opnieuw." }, origin);
  }
});
