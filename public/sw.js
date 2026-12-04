/* People Desk service worker: shows announcement notifications (Web Push) and opens the app when one is tapped.
   Registered by src/lib/push.ts with the app's base path as its scope (/ on Vercel, /desk/ on sproutbien.com). */

self.addEventListener('install', () => self.skipWaiting())
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()))

self.addEventListener('push', event => {
  let data = {}
  try { data = event.data ? event.data.json() : {} } catch { data = { title: event.data ? event.data.text() : '' } }
  const title = data.title || 'New message'
  const reminder = data.kind === 'reminder' || data.kind === 'alert'
  event.waitUntil((async () => {
    // Any open People Desk tab reloads its messages, so the pop-up and chime show straight away
    const tabs = await self.clients.matchAll({ type: 'window', includeUncontrolled: true })
    for (const tab of tabs) tab.postMessage({ type: 'announcement', id: data.id })
    await self.registration.showNotification(title, {
      body: data.body || '',
      tag: `${data.id || 'announcement'}-${data.kind || 'message'}`,
      renotify: true,
      requireInteraction: true,           // stays until they act on it (where the system allows)
      icon: data.icon || undefined,
      vibrate: reminder ? [300, 120, 300, 120, 300] : [200, 100, 200],
      data: { id: data.id, kind: data.kind, path: data.path },
    })
  })())
})

self.addEventListener('notificationclick', event => {
  event.notification.close()
  const { id, kind, path } = event.notification.data || {}
  // Admin alerts open their admin page (e.g. admin/leave); announcements open the dashboard pop-up
  const page = typeof path === 'string' && /^\/[A-Za-z0-9/_-]*$/.test(path) ? path.slice(1) : 'dashboard'
  const target = new URL(`${page}${id ? `?announcement=${encodeURIComponent(id)}${kind === 'reminder' ? '&reminder=1' : ''}` : ''}`, self.registration.scope).href
  event.waitUntil((async () => {
    const tabs = await self.clients.matchAll({ type: 'window', includeUncontrolled: true })
    for (const tab of tabs) {
      if (tab.url.startsWith(self.registration.scope) && 'focus' in tab) {
        tab.postMessage({ type: 'announcement-open', id, kind, path })
        return tab.focus()
      }
    }
    return self.clients.openWindow(target)
  })())
})
