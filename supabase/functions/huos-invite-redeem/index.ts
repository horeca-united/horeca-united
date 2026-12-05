// HUOS — persoonlijke pilotuitnodiging gebruiken of (na verlopen) een nieuwe aanvragen.
// POST {action:"check"|"start"|"renew", token, email?}
// - Geen inlog nodig (verify_jwt uit): het geheime token is stap 1. Alleen de SHA-256 ervan wordt opgezocht.
// - check: status + gemaskeerd e-mailadres (geen bijwerkingen).
// - start: de ontvanger typt zijn e-mailadres; alleen als dat exact het uitgenodigde adres is, stuurt Supabase
//   daar een korte inlogcode/-link naartoe (algemene termijn, 30 min). Pas na inloggen met die code is het
//   e-mailadres geverifieerd; dan verbruikt de database de uitnodiging eenmalig (huos_my_access).
//   Iemand die alleen de link heeft (doorgestuurd, WhatsApp) komt dus niet binnen zonder toegang tot de mailbox.
// - renew: alleen met het eigen, verlopen token; max. 3× en 1× per 24 uur. Neutraal antwoord, nooit registratie.
// - Rate limit per IP: 20 pogingen per uur.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.57.4";

const ACCEPTED_ORIGINS = new Set([
  "https://mijn.horecaunited.nl",
  "https://app.horecaunited.nl",
  "https://huos-v2-prive-pilot.vercel.app",
]);
const API = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const SEND = (Deno.env.get("HUOS_INVITE_SEND") ?? "").trim().toLowerCase() === "on";
const RESEND_KEY = (Deno.env.get("RESEND_API_KEY") ?? "").trim();
const MAIL_FROM = (Deno.env.get("HUOS_MAIL_FROM") ?? "").trim();
const APP_URL = (Deno.env.get("HUOS_APP_URL") ?? "https://mijn.horecaunited.nl/").trim();
const MAIL_ON = SEND && !!RESEND_KEY && !!MAIL_FROM;
const TOKEN = /^[A-Za-z0-9_-]{40,64}$/;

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

async function sha256Hex(s: string) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(d), (x) => x.toString(16).padStart(2, "0")).join("");
}
function newToken(): string {
  const b = crypto.getRandomValues(new Uint8Array(32));
  return btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
async function findUserByEmail(email: string): Promise<string | null> {
  for (let page = 1; page <= 10; page++) {
    const r = await db.auth.admin.listUsers({ page, perPage: 200 });
    if (r.error) throw Error("listUsers");
    const u = r.data.users.find((x) => (x.email ?? "").toLowerCase() === email);
    if (u) return u.id;
    if (r.data.users.length < 200) break;
  }
  return null;
}
const RENEW_MSG = "Als je uitnodiging kan worden vernieuwd, ontvang je een nieuwe e-mail of neemt Horeca United contact met je op.";

Deno.serve(async (req) => {
  const origin = req.headers.get("origin") ?? "";
  if (!ACCEPTED_ORIGINS.has(origin)) return reply(403, { error: "Ongeldige herkomst." }, "null");
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: {
      "Access-Control-Allow-Origin": origin, "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "apikey, content-type, x-client-info, authorization",
      "Access-Control-Max-Age": "3600", "Vary": "Origin" } });
  }
  if (req.method !== "POST") return reply(405, { error: "Alleen POST toegestaan." }, origin);

  let body: Record<string, unknown>;
  try {
    const raw = await req.text();
    if (raw.length > 500) throw Error("too large");
    body = JSON.parse(raw);
  } catch { return reply(400, { error: "Ongeldige aanvraag." }, origin); }
  const action = ["check", "start", "renew"].includes(String(body?.action)) ? String(body.action) : "";
  const token = typeof body?.token === "string" ? body.token : "";
  if (!action || !TOKEN.test(token)) return reply(400, { error: "Deze uitnodigingslink is niet geldig.", reason: "invalid" }, origin);

  // Rate limit per IP (hash, nooit het IP zelf opslaan)
  const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() || "onbekend";
  const rl = await db.rpc("huos_beer_intake_claim_rate_limit", { p_key_hash: await sha256Hex("invite|" + SERVICE_KEY.slice(-32) + "|" + ip), p_max_hits: 20 });
  if (rl.error || rl.data !== true) return reply(429, { error: "Te veel pogingen. Probeer het over een uur opnieuw." }, origin);

  const hash = await sha256Hex(token);
  try {
    if (action === "renew") {
      const r = await db.rpc("huos_invitation_renew_request", { p_token_hash: hash });
      if (r.error) { console.error("renew", r.error.code); return reply(200, { ok: true, message: RENEW_MSG }, origin); }
      const d = r.data as { ok?: boolean; participant_id?: string; email?: string };
      if (d?.ok && MAIL_ON && d.participant_id && d.email) {
        // Automatisch een nieuwe uitnodiging naar hetzelfde, vooraf vastgelegde adres
        const t = newToken();
        const c = await db.rpc("huos_invitation_create", { p_participant: d.participant_id, p_actor: null, p_token_hash: await sha256Hex(t), p_delivery: "email" });
        if (!c.error) {
          await db.rpc("huos_participant_transition", { p_id: d.participant_id, p_action: "resend", p_actor: null, p_reason: "automatisch na verlopen uitnodiging", p_user: null });
          const link = APP_URL.replace(/\/?$/, "/") + "#uitnodiging=" + t;
          await fetch("https://api.resend.com/emails", {
            method: "POST", headers: { "Authorization": "Bearer " + RESEND_KEY, "Content-Type": "application/json" },
            body: JSON.stringify({ from: MAIL_FROM, to: [d.email], subject: "Je nieuwe uitnodiging voor de HUOS-pilot",
              text: `Beste ondernemer,\n\nJe vroeg een nieuwe uitnodiging aan voor de HUOS-pilot. Open deze persoonlijke link:\n${link}\n\nDe link is 7 dagen geldig en werkt één keer.\n\nMet vriendelijke groet,\nHoreca United` }),
            signal: AbortSignal.timeout(10000),
          }).catch((e) => console.error("renew mail", (e as Error).message));
        }
      }
      return reply(200, { ok: true, message: RENEW_MSG }, origin); // altijd hetzelfde antwoord
    }

    const reasonMsg = (r?: string) => r === "expired" ? "Deze uitnodiging is verlopen." : r === "used" ? "Deze uitnodiging is al gebruikt. Log in met je e-mailadres en wachtwoord." : r === "too_many" ? "Er zijn te veel codes aangevraagd met deze uitnodiging. Vraag Horeca United om een nieuwe link." : r === "wait" ? "Er is net een code verstuurd. Wacht een minuut voordat je een nieuwe aanvraagt." : "Deze uitnodigingslink is niet (meer) geldig.";
    if (action === "check") {
      const c = await db.rpc("huos_invitation_check", { p_token_hash: hash });
      if (c.error) { console.error("check", c.error.code); return reply(503, { error: "Tijdelijk niet beschikbaar." }, origin); }
      const d = c.data as { ok: boolean; reason?: string; email_masked?: string; company?: string; expires_at?: string };
      if (!d.ok) return reply(410, { error: reasonMsg(d.reason), reason: d.reason }, origin);
      return reply(200, { ok: true, email_masked: d.email_masked, company: d.company ?? null, expires_at: d.expires_at }, origin);
    }

    // start: e-mailadres moet exact overeenkomen met het uitgenodigde adres
    const typed = typeof body?.email === "string" ? body.email.trim().toLowerCase() : "";
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(typed)) return reply(400, { error: "Vul je e-mailadres in." }, origin);
    const chk = await db.rpc("huos_invitation_check", { p_token_hash: hash });
    const cd = chk.data as { ok: boolean; reason?: string } | null;
    if (chk.error || !cd?.ok) return reply(410, { error: reasonMsg(cd?.reason), reason: cd?.reason }, origin);
    const st = await db.rpc("huos_invitation_start", { p_token_hash: hash });
    if (st.error) { console.error("start", st.error.code); return reply(503, { error: "Tijdelijk niet beschikbaar." }, origin); }
    const d = st.data as { ok: boolean; reason?: string; participant_id?: string; email?: string; user_id?: string | null };
    if (!d.ok) return reply(d.reason === "wait" ? 429 : 410, { error: reasonMsg(d.reason), reason: d.reason }, origin);
    const email = String(d.email).toLowerCase();
    // Zelfde antwoord bij een verkeerd adres (geen bevestiging welk adres hoort bij de link); de poging telt wel mee.
    if (typed !== email) return reply(200, { ok: true, sent: true }, origin);
    let userId = d.user_id ?? null;
    if (!userId) userId = await findUserByEmail(email);
    if (!userId) {
      // Account zonder wachtwoord; inloggen kan alleen met de code die naar dit adres gaat.
      const cu = await db.auth.admin.createUser({ email, email_confirm: true });
      if (cu.error || !cu.data.user) throw Error("createUser " + (cu.error?.status ?? ""));
      userId = cu.data.user.id;
    } else {
      const uu = await db.auth.admin.updateUserById(userId, { ban_duration: "none" });
      if (uu.error) console.error("unban", uu.error.status);
    }
    const bd = await db.rpc("huos_invitation_bind_user", { p_participant: d.participant_id, p_user: userId });
    if (bd.error) throw Error("bind " + bd.error.code);
    // Korte code/link via de normale Supabase-mail (eigen SMTP). Geen nieuw account mogelijk.
    const otp = await db.auth.signInWithOtp({ email, options: { shouldCreateUser: false, emailRedirectTo: APP_URL } });
    // Systeemstatus: uitkomst van een echte verzending (geen adres, alleen statuscode). Mag de flow nooit breken.
    try {
      await db.rpc("huos_ops_heartbeat", { p_component: "email", p_ok: !otp.error,
        p_detail: otp.error ? "inlogcode niet verstuurd (status " + (otp.error.status ?? "?") + ")" : null });
    } catch { /* status is best-effort */ }
    if (otp.error) throw Error("otp " + (otp.error.status ?? ""));
    return reply(200, { ok: true, sent: true }, origin);
  } catch (e) {
    console.error("huos-invite-redeem", action, (e as Error).message);
    return reply(502, { error: "Inloggen via de uitnodiging lukte niet. Neem contact op met Horeca United." }, origin);
  }
});
