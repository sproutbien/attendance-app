// Supabase Edge Function: announce-push
//   POST {}                 sends every announcement notification that is due (new messages + reminders)
//                           to each recipient's phones / browsers (Web Push). Safe for anyone to call:
//                           it only delivers what's due, once. Called by the app right after sending,
//                           and every minute by the pg_cron job in docs/ANNOUNCEMENTS_SETUP.md.
//   POST { action: 'key' }  returns the public VAPID key the app needs to subscribe a device.
// Secrets: VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY (base64url, from `npx web-push generate-vapid-keys`),
//          VAPID_SUBJECT (optional, e.g. mailto:hr@sproutbien.com).
// Verify JWT: OFF (the cron job calls it without a login).
// Web Push encryption (RFC 8291, aes128gcm) and VAPID (RFC 8292) are done with WebCrypto, no libraries.

import { createClient } from 'npm:@supabase/supabase-js@2'

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!
const VAPID_PUBLIC_KEY = Deno.env.get('VAPID_PUBLIC_KEY') ?? ''
const VAPID_PRIVATE_KEY = Deno.env.get('VAPID_PRIVATE_KEY') ?? ''
const VAPID_SUBJECT = Deno.env.get('VAPID_SUBJECT') ?? 'mailto:info@sproutbien.com'

/** The project's secret key (new-style sb_secret_…), else the legacy service-role key. */
function secretKey() {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}') as Record<string, string>
    const key = keys.default ?? Object.values(keys)[0]
    if (key) return key
  } catch { /* not set */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
}

const admin = createClient(SUPABASE_URL, secretKey())

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } })
}

// ── base64url ────────────────────────────────────────────────

function b64uDecode(s: string): Uint8Array {
  const b64 = s.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((s.length + 3) % 4)
  return Uint8Array.from(atob(b64), c => c.charCodeAt(0))
}

function b64uEncode(bytes: Uint8Array | ArrayBuffer): string {
  const u = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes)
  let s = ''
  for (const b of u) s += String.fromCharCode(b)
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

const utf8 = (s: string) => new TextEncoder().encode(s)

function concat(...parts: Uint8Array[]) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0))
  let i = 0
  for (const p of parts) { out.set(p, i); i += p.length }
  return out
}

// ── VAPID (RFC 8292) ─────────────────────────────────────────

let signingKey: CryptoKey | null = null

async function vapidKey() {
  if (signingKey) return signingKey
  const pub = b64uDecode(VAPID_PUBLIC_KEY)   // 65 bytes: 0x04 || x || y
  signingKey = await crypto.subtle.importKey('jwk', {
    kty: 'EC', crv: 'P-256', ext: true,
    x: b64uEncode(pub.slice(1, 33)), y: b64uEncode(pub.slice(33, 65)), d: VAPID_PRIVATE_KEY,
  }, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign'])
  return signingKey
}

const jwtCache = new Map<string, { jwt: string; exp: number }>()

async function vapidAuth(endpoint: string) {
  const aud = new URL(endpoint).origin
  const now = Math.floor(Date.now() / 1000)
  const cached = jwtCache.get(aud)
  if (cached && cached.exp - now > 600) return `vapid t=${cached.jwt}, k=${VAPID_PUBLIC_KEY}`
  const exp = now + 12 * 3600
  const unsigned = `${b64uEncode(utf8(JSON.stringify({ typ: 'JWT', alg: 'ES256' })))}.${b64uEncode(utf8(JSON.stringify({ aud, exp, sub: VAPID_SUBJECT })))}`
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, await vapidKey(), utf8(unsigned))
  const jwt = `${unsigned}.${b64uEncode(sig)}`   // WebCrypto gives raw r||s, which is what JWS wants
  jwtCache.set(aud, { jwt, exp })
  return `vapid t=${jwt}, k=${VAPID_PUBLIC_KEY}`
}

// ── Payload encryption (RFC 8291, aes128gcm) ─────────────────

async function hkdf(salt: Uint8Array, ikm: Uint8Array, info: Uint8Array, bytes: number) {
  const key = await crypto.subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits'])
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info }, key, bytes * 8))
}

async function encrypt(payload: string, p256dh: string, authSecret: string) {
  const uaPublic = b64uDecode(p256dh)
  const auth = b64uDecode(authSecret)
  const uaKey = await crypto.subtle.importKey('raw', uaPublic, { name: 'ECDH', namedCurve: 'P-256' }, false, [])
  const local = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']) as CryptoKeyPair
  const asPublic = new Uint8Array(await crypto.subtle.exportKey('raw', local.publicKey))
  const ecdhSecret = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, local.privateKey, 256))

  const ikm = await hkdf(auth, ecdhSecret, concat(utf8('WebPush: info\0'), uaPublic, asPublic), 32)
  const salt = crypto.getRandomValues(new Uint8Array(16))
  const cek = await hkdf(salt, ikm, utf8('Content-Encoding: aes128gcm\0'), 16)
  const nonce = await hkdf(salt, ikm, utf8('Content-Encoding: nonce\0'), 12)

  const aes = await crypto.subtle.importKey('raw', cek, 'AES-GCM', false, ['encrypt'])
  const plain = concat(utf8(payload), new Uint8Array([2]))   // 0x02 = last (only) record, no padding
  const cipher = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, aes, plain))

  const header = new Uint8Array(16 + 4 + 1 + asPublic.length)
  header.set(salt, 0)
  new DataView(header.buffer).setUint32(16, 4096)
  header[20] = asPublic.length
  header.set(asPublic, 21)
  return concat(header, cipher)
}

async function push(sub: { endpoint: string; p256dh: string; auth: string }, payload: string) {
  const res = await fetch(sub.endpoint, {
    method: 'POST',
    headers: {
      Authorization: await vapidAuth(sub.endpoint),
      'Content-Encoding': 'aes128gcm',
      'Content-Type': 'application/octet-stream',
      TTL: '86400',
      Urgency: 'high',
    },
    body: await encrypt(payload, sub.p256dh, sub.auth),
  })
  return { status: res.status, text: res.ok ? '' : (await res.text()).slice(0, 300) }
}

// ── Message text ─────────────────────────────────────────────

function istTime(iso: string) {
  return new Date(iso).toLocaleTimeString('en-IN', { hour: 'numeric', minute: '2-digit', hour12: true, timeZone: 'Asia/Kolkata' })
}

type Claimed = {
  kind: 'message' | 'reminder' | 'alert'; announcement_id: string; employee_id: string; title: string; body: string
  link_url: string | null; event_at: string | null; remind_minutes: number | null; sender_name: string
  endpoint: string; p256dh: string; auth: string
  app_path?: string | null   // admin alerts (migration 053): the page to open
}

function notification(c: Claimed, icon: string | null) {
  const short = (s: string, n: number) => (s.length > n ? s.slice(0, n - 1).trimEnd() + '…' : s)
  if (c.kind === 'reminder') {
    const mins = Math.max(1, Math.round((new Date(c.event_at!).getTime() - Date.now()) / 60000))
    return {
      title: `Starting in ${mins} min: ${short(c.title, 80)}`,
      body: c.link_url ? `At ${istTime(c.event_at!)}. Tap to open the link.` : `At ${istTime(c.event_at!)}.`,
      id: c.announcement_id, kind: c.kind, icon,
    }
  }
  if (c.kind === 'alert') {
    // e.g. "Leave request: Priya" / "Casual Leave · Mon 08 Dec (1 day)" + the reason on the next line
    return { title: short(c.title, 100), body: short(c.body, 180), id: c.announcement_id, kind: c.kind, path: c.app_path ?? null, icon }
  }
  const when = c.event_at ? `${istTime(c.event_at)} · ` : ''
  return {
    title: short(c.title, 100),
    body: short(`${when}${c.body || (c.link_url ? 'Tap to open.' : '')}`.trim(), 180) + `\n— ${c.sender_name}`,
    id: c.announcement_id, kind: c.kind, icon,
  }
}

async function brandIcon() {
  const { data } = await admin.from('branding').select('icon_path').maybeSingle()
  const path = (data as { icon_path?: string | null } | null)?.icon_path
  return path ? admin.storage.from('branding').getPublicUrl(path).data.publicUrl : null
}

// ── Handler ──────────────────────────────────────────────────

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS })
  if (req.method !== 'POST') return json({ ok: false, error: 'POST only' }, 405)
  if (!VAPID_PUBLIC_KEY || !VAPID_PRIVATE_KEY) return json({ ok: false, error: 'VAPID keys are not set (see docs/ANNOUNCEMENTS_SETUP.md).' }, 500)

  const body = await req.json().catch(() => ({})) as { action?: string }
  if (body.action === 'key') return json({ ok: true, key: VAPID_PUBLIC_KEY })

  const { data, error } = await admin.rpc('claim_announcement_pushes')
  if (error) return json({ ok: false, error: error.message }, 500)
  const rows = (data ?? []) as Claimed[]
  if (rows.length === 0) return json({ ok: true, sent: 0, failed: 0, removed: 0 })

  const icon = await brandIcon().catch(() => null)
  let sent = 0, failed = 0
  const gone: string[] = []
  const errors: string[] = []
  // A few at a time: push services answer quickly
  for (let i = 0; i < rows.length; i += 10) {
    await Promise.all(rows.slice(i, i + 10).map(async c => {
      try {
        const r = await push(c, JSON.stringify(notification(c, icon)))
        if (r.status >= 200 && r.status < 300) sent++
        else {
          failed++
          if (r.status === 404 || r.status === 410) gone.push(c.endpoint)   // unsubscribed / expired
          else errors.push(`${r.status} ${r.text}`)
        }
      } catch (e) {
        failed++
        errors.push(String(e))
      }
    }))
  }
  if (gone.length) await admin.from('push_subscriptions').delete().in('endpoint', gone)
  if (errors.length) console.error('announce-push failures', errors.slice(0, 5))
  return json({ ok: true, sent, failed, removed: gone.length })
})
