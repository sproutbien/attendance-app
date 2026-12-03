import { useCallback, useEffect, useState } from 'react'
import { supabase } from './supabase'
import { IS_DEMO } from './demo'

// Phone / desktop notifications for announcements (Web Push). The service worker is public/sw.js.

const BASE = import.meta.env.BASE_URL

export type PushState =
  | 'unsupported'      // this browser can't do it
  | 'ios-install'      // iPhone / iPad: only works after "Add to Home Screen"
  | 'denied'           // blocked in the browser's site settings
  | 'off'              // can be turned on
  | 'on'
  | 'not-ready'        // the server side isn't set up yet

export const isIos = () =>
  /iphone|ipad|ipod/i.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)

export const isStandalone = () =>
  window.matchMedia('(display-mode: standalone)').matches || (navigator as unknown as { standalone?: boolean }).standalone === true

const supported = () => 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window

/** Registers the service worker (needed for notifications and for "Add to Home Screen"). */
export function registerServiceWorker() {
  if (!('serviceWorker' in navigator) || IS_DEMO) return
  navigator.serviceWorker.register(`${BASE}sw.js`, { scope: BASE }).catch(() => {})
}

async function registration() {
  return navigator.serviceWorker.getRegistration(BASE)
}

async function publicKey(): Promise<string | null> {
  const { data, error } = await supabase.functions.invoke('announce-push', { body: { action: 'key' } })
  if (error || !data?.key) return null
  return data.key as string
}

function keyBytes(b64u: string) {
  const b64 = b64u.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((b64u.length + 3) % 4)
  return Uint8Array.from(atob(b64), c => c.charCodeAt(0))
}

async function save(sub: PushSubscription) {
  const json = sub.toJSON() as { endpoint: string; keys: { p256dh: string; auth: string } }
  const { error } = await supabase.rpc('save_push_subscription', {
    p_endpoint: json.endpoint, p_p256dh: json.keys.p256dh, p_auth: json.keys.auth, p_user_agent: navigator.userAgent,
  })
  if (error) throw error
}

export async function currentPushState(): Promise<PushState> {
  if (IS_DEMO) return 'unsupported'
  if (isIos() && !isStandalone()) return 'ios-install'
  if (!supported()) return 'unsupported'
  if (Notification.permission === 'denied') return 'denied'
  const reg = await registration()
  const sub = await reg?.pushManager.getSubscription()
  if (sub && Notification.permission === 'granted') {
    save(sub).catch(() => {})   // keeps the server's copy matched to whoever is signed in now
    return 'on'
  }
  return 'off'
}

/** Asks permission (must run from a tap/click) and saves this device. */
export async function enablePush(): Promise<PushState> {
  if (!supported()) return 'unsupported'
  const permission = await Notification.requestPermission()
  if (permission !== 'granted') return permission === 'denied' ? 'denied' : 'off'
  const key = await publicKey()
  if (!key) return 'not-ready'
  const reg = (await registration()) ?? (await navigator.serviceWorker.register(`${BASE}sw.js`, { scope: BASE }))
  await navigator.serviceWorker.ready
  let sub = await reg.pushManager.getSubscription()
  // A subscription made with a different key can't receive our pushes: replace it
  const existingKey = sub?.options.applicationServerKey
  if (sub && existingKey && b64(existingKey) !== key) { await sub.unsubscribe(); sub = null }
  sub ??= await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: keyBytes(key) })
  await save(sub)
  return 'on'
}

export async function disablePush(): Promise<PushState> {
  const sub = await (await registration())?.pushManager.getSubscription()
  if (sub) {
    await supabase.rpc('delete_push_subscription', { p_endpoint: sub.endpoint })
    await sub.unsubscribe()
  }
  return 'off'
}

function b64(buf: ArrayBuffer) {
  let s = ''
  for (const b of new Uint8Array(buf)) s += String.fromCharCode(b)
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

/** Sends a notification to this device only, to check it works. */
export async function testNotification() {
  const reg = await registration()
  await reg?.showNotification('Notifications are on', {
    body: 'Important messages from HR will appear like this, even when People Desk is closed.',
    tag: 'test',
  })
}

export function usePushState() {
  const [state, setState] = useState<PushState | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  useEffect(() => { currentPushState().then(setState).catch(() => setState('unsupported')) }, [])
  const run = useCallback(async (fn: () => Promise<PushState>) => {
    setBusy(true); setError(null)
    try { setState(await fn()) } catch (e) { setError(e instanceof Error ? e.message : String(e)) }
    setBusy(false)
  }, [])
  return {
    state, busy, error,
    enable: () => run(async () => { const s = await enablePush(); if (s === 'on') testNotification().catch(() => {}); return s }),
    disable: () => run(disablePush),
  }
}
