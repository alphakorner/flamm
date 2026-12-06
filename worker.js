/**
 * Flamm — Cloudflare Worker (API sécurisée)
 * ------------------------------------------------------------------
 * Rôle : tout ce qui ne doit JAMAIS s'exécuter dans le navigateur.
 *   POST /stripe/webhook   Reçoit les événements Stripe, vérifie la signature,
 *                          enregistre l'achat et DÉBLOQUE automatiquement
 *                          les droits sur le compte du client.
 *   POST /checkout         Crée une session Stripe Checkout pour un produit
 *                          (utilisateur connecté, JWT Supabase obligatoire).
 *   POST /account/delete   Supprime définitivement le compte (RGPD).
 *   GET  /health           Vérification simple.
 *
 * Secrets (Cloudflare › Workers › Settings › Variables, type « Secret ») :
 *   STRIPE_SECRET_KEY          sk_live_… / sk_test_…
 *   STRIPE_WEBHOOK_SECRET      whsec_…
 *   SUPABASE_URL               https://xxxx.supabase.co
 *   SUPABASE_SERVICE_ROLE_KEY  clé service_role (JAMAIS dans index.html)
 *   ALLOWED_ORIGIN             https://alphakorner.github.io  (origine du site)
 *   SITE_URL                   https://alphakorner.github.io/apprencontre/
 *
 * Aucun secret n'est écrit dans ce fichier.
 */

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const enc = new TextEncoder();

export default {
  async fetch(req, env, ctx) {
    const url = new URL(req.url);
    const cors = corsHeaders(req, env);
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
    try {
      if (url.pathname === "/health") return json({ ok: true }, 200, cors);
      if (url.pathname === "/stripe/webhook" && req.method === "POST") return await stripeWebhook(req, env);
      if (!rateLimit(req, url.pathname)) return json({ error: "too_many_requests" }, 429, cors);
      if (url.pathname === "/checkout" && req.method === "POST") return await checkout(req, env, cors);
      if (url.pathname === "/account/delete" && req.method === "POST") return await deleteAccount(req, env, cors);
      return json({ error: "not_found" }, 404, cors);
    } catch (e) {
      console.error(e);
      return json({ error: "server_error" }, 500, cors);
    }
  }
};

/* ============================ Webhook Stripe ============================ */
async function stripeWebhook(req, env) {
  const body = await req.text(); // corps brut, indispensable pour la signature
  const ok = await verifyStripeSignature(body, req.headers.get("stripe-signature"), env.STRIPE_WEBHOOK_SECRET);
  if (!ok) return new Response("invalid signature", { status: 400 });
  const event = JSON.parse(body);
  const obj = event.data && event.data.object;

  switch (event.type) {
    case "checkout.session.completed":
    case "checkout.session.async_payment_succeeded":
      if (obj.payment_status === "paid" || obj.payment_status === "no_payment_required") await grantFromSession(obj, env);
      break;
    case "charge.refunded":
      if (obj.payment_intent) await revoke(env, "stripe_payment_intent", obj.payment_intent, "refunded");
      break;
    case "customer.subscription.deleted":
      await revoke(env, "stripe_subscription", obj.id, "canceled");
      break;
  }
  return new Response("ok", { status: 200 });
}

/** Rattache le paiement au compte et crée le droit (idempotent). */
async function grantFromSession(s, env) {
  // client_reference_id = "<uuid du compte>__<référence commande>" (posé par l'app)
  const [uid, orderRef] = String(s.client_reference_id || "").split("__");
  const userId = UUID.test(uid || "") ? uid : null;
  const email = (s.customer_details && s.customer_details.email) || s.customer_email || null;

  const product = await findProduct(env, s);
  if (!product) { console.warn("Produit introuvable pour la session", s.id); return; }

  // 1) Achat (unique par session Stripe → aucun double déblocage si Stripe renvoie l'événement)
  const ins = await sb(env, "POST", "/rest/v1/purchases?on_conflict=stripe_session_id", [{
    user_id: userId, email: email ? email.toLowerCase() : null, product_id: product.id,
    stripe_session_id: s.id, stripe_payment_intent: s.payment_intent || null, stripe_subscription: s.subscription || null,
    amount_cents: s.amount_total, currency: (s.currency || "eur").toUpperCase(), status: "paid", order_ref: orderRef || null
  }], { Prefer: "resolution=ignore-duplicates,return=representation" });
  const purchase = Array.isArray(ins) && ins[0];
  if (!purchase) return; // déjà traité

  // 2) Droit : seulement si le compte est connu ; sinon il sera réclamé à la connexion
  //    (fonction SQL claim_pending_purchases, même e-mail vérifié).
  if (userId) await createEntitlement(env, userId, product, purchase.id);
}

async function createEntitlement(env, userId, product, purchaseId) {
  const now = new Date();
  const expires = product.duration_days ? new Date(now.getTime() + product.duration_days * 86400000).toISOString() : null;
  await sb(env, "POST", "/rest/v1/entitlements?on_conflict=purchase_id", [{
    user_id: userId, product_id: product.id, purchase_id: purchaseId, grants: product.grants || [],
    status: "active", starts_at: now.toISOString(), expires_at: expires
  }], { Prefer: "resolution=ignore-duplicates" });
}

async function findProduct(env, s) {
  const q = [];
  if (s.payment_link) q.push("stripe_payment_link_id.eq." + encodeURIComponent(s.payment_link));
  if (s.metadata && s.metadata.product_id) q.push("id.eq." + encodeURIComponent(s.metadata.product_id));
  if (q.length) {
    const r = await sb(env, "GET", "/rest/v1/products?select=*&active=eq.true&or=(" + q.join(",") + ")&limit=1");
    if (r && r[0]) return r[0];
  }
  // Repli : montant exact, seulement s'il correspond à UN seul produit actif
  if (s.amount_total != null) {
    const r = await sb(env, "GET", "/rest/v1/products?select=*&active=eq.true&amount_cents=eq." + Number(s.amount_total) + "&currency=eq." + (s.currency || "eur").toUpperCase());
    if (r && r.length === 1) return r[0];
  }
  return null;
}

async function revoke(env, col, val, status) {
  const p = await sb(env, "PATCH", "/rest/v1/purchases?" + col + "=eq." + encodeURIComponent(val), { status }, { Prefer: "return=representation" });
  for (const row of p || []) await sb(env, "PATCH", "/rest/v1/entitlements?purchase_id=eq." + row.id, { status: "revoked" });
}

/** Signature Stripe : HMAC-SHA256("<t>.<corps>"), tolérance 5 min, comparaison à temps constant. */
async function verifyStripeSignature(payload, header, secret) {
  if (!header || !secret) return false;
  const parts = Object.fromEntries(header.split(",").map((kv) => kv.split("=")).filter((a) => a.length === 2 && a[0] === "t").map(([k, v]) => [k, v]));
  const sigs = header.split(",").filter((kv) => kv.startsWith("v1=")).map((kv) => kv.slice(3));
  const t = Number(parts.t);
  if (!t || !sigs.length || Math.abs(Date.now() / 1000 - t) > 300) return false;
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(t + "." + payload)));
  const hex = [...mac].map((b) => b.toString(16).padStart(2, "0")).join("");
  return sigs.some((s) => timingSafeEqual(s, hex));
}
function timingSafeEqual(a, b) {
  if (a.length !== b.length) return false;
  let r = 0; for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

/* ============================ Checkout (produits avec price_…) ============================ */
async function checkout(req, env, cors) {
  const user = await authUser(req, env);
  if (!user) return json({ error: "unauthorized" }, 401, cors);
  const { productId } = await req.json().catch(() => ({}));
  if (typeof productId !== "string" || !/^[a-z0-9_]{2,40}$/.test(productId)) return json({ error: "bad_request" }, 400, cors);
  const r = await sb(env, "GET", "/rest/v1/products?select=*&active=eq.true&id=eq." + productId + "&limit=1");
  const p = r && r[0];
  if (!p || !p.stripe_price_id) return json({ error: "unavailable" }, 404, cors);
  const site = env.SITE_URL.replace(/\/?$/, "/");
  const form = new URLSearchParams({
    mode: p.mode === "subscription" ? "subscription" : "payment",
    "line_items[0][price]": p.stripe_price_id, "line_items[0][quantity]": "1",
    client_reference_id: user.id + "__" + productId,
    customer_email: user.email || "",
    "metadata[product_id]": p.id,
    success_url: site + "#/shop/status/latest",
    cancel_url: site + "#/shop/offer/" + p.id,
    locale: "fr"
  });
  const res = await fetch("https://api.stripe.com/v1/checkout/sessions", {
    method: "POST", headers: { Authorization: "Bearer " + env.STRIPE_SECRET_KEY, "Content-Type": "application/x-www-form-urlencoded" }, body: form
  });
  const data = await res.json();
  if (!res.ok) { console.error("stripe", data); return json({ error: "stripe_error" }, 502, cors); }
  return json({ url: data.url }, 200, cors);
}

/* ============================ Suppression de compte ============================ */
async function deleteAccount(req, env, cors) {
  const user = await authUser(req, env);
  if (!user) return json({ error: "unauthorized" }, 401, cors);
  // Les tables liées sont supprimées en cascade (voir supabase-schema.sql).
  const res = await fetch(env.SUPABASE_URL + "/auth/v1/admin/users/" + user.id, { method: "DELETE", headers: srvHeaders(env) });
  if (!res.ok) return json({ error: "delete_failed" }, 502, cors);
  return json({ ok: true }, 200, cors);
}

/* ============================ Utilitaires ============================ */
async function authUser(req, env) {
  const h = req.headers.get("authorization") || "";
  if (!h.startsWith("Bearer ")) return null;
  const res = await fetch(env.SUPABASE_URL + "/auth/v1/user", { headers: { apikey: env.SUPABASE_SERVICE_ROLE_KEY, Authorization: h } });
  if (!res.ok) return null;
  const u = await res.json();
  return u && UUID.test(u.id) ? u : null;
}
function srvHeaders(env) { return { apikey: env.SUPABASE_SERVICE_ROLE_KEY, Authorization: "Bearer " + env.SUPABASE_SERVICE_ROLE_KEY }; }
async function sb(env, method, path, body, extra = {}) {
  const res = await fetch(env.SUPABASE_URL + path, {
    method, headers: { ...srvHeaders(env), "Content-Type": "application/json", ...extra }, body: body ? JSON.stringify(body) : undefined
  });
  if (!res.ok) { console.error("supabase", method, path, res.status, await res.text()); throw new Error("supabase " + res.status); }
  const t = await res.text();
  return t ? JSON.parse(t) : null;
}
function corsHeaders(req, env) {
  const origin = req.headers.get("origin");
  return {
    "Access-Control-Allow-Origin": origin && origin === env.ALLOWED_ORIGIN ? origin : env.ALLOWED_ORIGIN || "null",
    "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, Content-Type",
    "Access-Control-Max-Age": "86400", Vary: "Origin"
  };
}
function json(obj, status, headers) { return new Response(JSON.stringify(obj), { status, headers: { "Content-Type": "application/json", ...headers } }); }

/* Limitation simple par IP (par instance). En production, compléter par une
   règle « Rate limiting » Cloudflare sur /checkout et /account/delete. */
const hits = new Map();
function rateLimit(req, path) {
  const ip = req.headers.get("cf-connecting-ip") || "0";
  const k = ip + path, now = Date.now();
  const h = (hits.get(k) || []).filter((t) => now - t < 60000);
  h.push(now); hits.set(k, h);
  if (hits.size > 5000) hits.clear();
  return h.length <= 20;
}
