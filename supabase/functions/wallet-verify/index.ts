import {readLimited,requestBudget} from '../_shared/safety.ts';
// $MAIGA wallet-verify
const SITE = "geopolcoins.xyz";
const ORIGINS = ["https://geopolcoins.xyz", "https://www.geopolcoins.xyz"];
const NAME_RE = /^[A-Za-z0-9 _-]{2,12}$/;
const WALLET_RE = /^[1-9A-HJ-NP-Za-km-z]{32,44}$/;
const ISSUED_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;
const AB = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

export function b58decode(s: string): Uint8Array {
  const o: number[] = [0];
  for (const ch of s) {
    let c = AB.indexOf(ch);
    if (c < 0) throw new Error("b58");
    for (let i = 0; i < o.length; i++) { c += o[i] * 58; o[i] = c & 255; c >>= 8; }
    while (c > 0) { o.push(c & 255); c >>= 8; }
  }
  for (const ch of s) { if (ch === "1") o.push(0); else break; }
  return new Uint8Array(o.reverse());
}

async function verify(m: Uint8Array, sig: Uint8Array, pub: Uint8Array): Promise<boolean> {
  try {
    const k = await crypto.subtle.importKey("raw", pub, { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "Ed25519" }, k, sig, m);
  } catch (e) {
    if (e instanceof Error && /unsupported|not supported|algorithm/i.test(e.name + e.message)) {
      const n = (await import("npm:tweetnacl@1.0.3")).default;
      return n.sign.detached.verify(m, sig, pub);
    }
    return false;
  }
}

export function buildMessage(p: string, w: string, i: string): string {
  return ["MAIGA Arcade wallet check", "Pilot: " + p, "Wallet: " + w, "Issued: " + i, "Domain: " + SITE,
    "Free signature: not a transaction, no cost, no access to your funds."].join("\n");
}

function reply(req: Request, status: number, body: unknown): Response {
  const h: Record<string, string> = {
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
    "Vary": "Origin", "Content-Type": "application/json", "Cache-Control": "no-store",
  };
  const o = req.headers.get("origin") || "";
  if (ORIGINS.includes(o)) h["Access-Control-Allow-Origin"] = o;
  return new Response(body === null ? null : JSON.stringify(body), { status, headers: h });
}

async function sb(path: string, init: RequestInit = {}): Promise<Response> {
  const u = Deno.env.get("SUPABASE_URL");
  const k = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || Deno.env.get("WV_SERVICE_KEY");
  if (!u || !k) throw new Error("config");
  return await fetch(u + "/rest/v1/" + path, {
    ...init,
    redirect:'error',signal:AbortSignal.timeout(10000),
    headers: { apikey: k, Authorization: "Bearer " + k, "Content-Type": "application/json", ...(init.headers || {}) },
  });
}

export async function handler(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") return reply(req, 204, null);
  if (req.method !== "POST") return reply(req, 405, { error: "post_only" });
  let raw = "";
  try { raw = await readLimited(req,2000); } catch(e) { return reply(req, e.status===413?413:400, { error: e.status===413?"too_big":"bad_request" }); }
  if (raw.length > 2000) return reply(req, 413, { error: "too_big" });
  let b: any;
  try { b = JSON.parse(raw); } catch { return reply(req, 400, { error: "bad_json" }); }
  const pilot = typeof b?.pilot === "string" ? b.pilot.trim() : "";
  const wallet = typeof b?.wallet === "string" ? b.wallet : "";
  const issued = typeof b?.issued === "string" ? b.issued : "";
  const sg = typeof b?.signature === "string" ? b.signature : "";
  if (!NAME_RE.test(pilot) || pilot.toLowerCase() === "anonymous") return reply(req, 400, { error: "bad_name" });
  if (!WALLET_RE.test(wallet)) return reply(req, 400, { error: "bad_wallet" });
  if (!ISSUED_RE.test(issued)) return reply(req, 400, { error: "bad_time" });
  const t = Date.parse(issued), now = Date.now();
  if (!isFinite(t) || now - t > 600000 || t - now > 120000) return reply(req, 400, { error: "expired" });

  let ok = false;
  try {
    const pub = b58decode(wallet);
    const bin = atob(sg);
    const sig = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) sig[i] = bin.charCodeAt(i);
    if (pub.length === 32 && sig.length === 64) ok = await verify(new TextEncoder().encode(buildMessage(pilot, wallet, issued)), sig, pub);
  } catch { ok = false; }
  if (!ok) return reply(req, 401, { error: "bad_signature" });

  try {
    if(!await requestBudget("wallet-verify"))return reply(req,429,{error:"busy"});
    const since = new Date(now - 3600000).toISOString();
    const c = await sb("verified_pilots?select=id&verified_at=gt." + encodeURIComponent(since) + "&limit=1", { headers: { Prefer: "count=exact" } });
    const total = parseInt((c.headers.get("content-range") || "").split("/")[1] || "0", 10);
    if (isFinite(total) && total >= 300) return reply(req, 429, { error: "busy" });
    const q = await sb("verified_pilots?select=wallet&pilot_key=eq." + encodeURIComponent(pilot.toLowerCase()) + "&limit=1");
    if (!q.ok) throw new Error("db");
    const rows = await q.json();
    if (rows.length && rows[0].wallet !== wallet) return reply(req, 409, { error: "name_taken" });
    const w = await sb("verified_pilots?select=id&wallet=eq." + encodeURIComponent(wallet) + "&limit=1");
    if (!w.ok) throw new Error("db");
    const has = (await w.json()).length > 0;
    const res = has
      ? await sb("verified_pilots?wallet=eq." + encodeURIComponent(wallet), { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ pilot_name: pilot, verified_at: new Date().toISOString() }) })
      : await sb("verified_pilots", { method: "POST", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ pilot_name: pilot, wallet }) });
    if (res.status === 409) return reply(req, 409, { error: "name_taken" });
    if (!res.ok) throw new Error("db");
    return reply(req, 200, { ok: true, pilot });
  } catch (_e) {
    return reply(req, 500, { error: "server_error" });
  }
}

Deno.serve(handler);
// END
