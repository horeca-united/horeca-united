// HUOS — lijst van originele bestanden voor de nachtelijke versleutelde back-up (alleen de back-uptaak).
// POST {after?: string, limit?: number}  met header  Authorization: Bearer <HUOS_BACKUP_TOKEN>
// - Geen gebruikerslogin (verify_jwt uit); alleen het eigen back-uptoken (min. 40 tekens, tijd-constante vergelijking).
// - Geeft per pagina (max. 200) pad, grootte, wijzigdatum en een ondertekende downloadlink van 120 seconden.
// - Geeft nooit de service_role-sleutel of S3-sleutels uit; GitHub bewaart alleen HUOS_BACKUP_TOKEN.
// - Alleen lezen. Geen bestandsinhoud in logs; geen paden in foutmeldingen.
// - Zonder HUOS_BACKUP_TOKEN staat de functie uit (503).
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.57.4";

const API = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const TOKEN = (Deno.env.get("HUOS_BACKUP_TOKEN") ?? "").trim();
const BUCKET = "huos-pilot-private";
const db = createClient(API, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });

function sameSecret(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

Deno.serve(async (req) => {
  if (TOKEN.length < 40) return json(503, { error: "uitgeschakeld" });
  if (req.method !== "POST") return json(405, { error: "alleen POST" });
  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ") || !sameSecret(auth.slice(7).trim(), TOKEN)) return json(401, { error: "geen toegang" });
  let after = "", limit = 200;
  try {
    const b = await req.json();
    if (typeof b?.after === "string" && b.after.length <= 1024) after = b.after;
    if (Number.isInteger(b?.limit)) limit = Math.min(200, Math.max(1, b.limit));
  } catch { /* lege body is toegestaan */ }
  try {
    const r = await db.rpc("huos_ops_backup_objects", { p_after: after, p_limit: limit });
    if (r.error) throw Error("lijst " + r.error.code);
    const rows = (r.data ?? []) as { name: string; size: number; updated_at: string }[];
    let urls: { path: string | null; signedUrl: string; error: string | null }[] = [];
    if (rows.length) {
      const s = await db.storage.from(BUCKET).createSignedUrls(rows.map((x) => x.name), 120);
      if (s.error) throw Error("links");
      urls = s.data as typeof urls;
    }
    const byPath = new Map(urls.map((u) => [u.path, u]));
    return json(200, {
      bucket: BUCKET,
      items: rows.map((x) => ({ path: x.name, size: x.size, updated_at: x.updated_at, url: byPath.get(x.name)?.signedUrl ?? null })),
      next: rows.length === limit ? rows[rows.length - 1].name : null,
    });
  } catch (e) {
    console.error("huos-ops-backup-export", (e as Error).message);
    return json(502, { error: "export mislukt" });
  }
});
