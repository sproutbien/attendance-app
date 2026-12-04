import { useCallback, useEffect, useRef, useState } from 'react'
import { useNavigate, useSearchParams } from 'react-router-dom'
import { useAuth } from '../../contexts/AuthContext'
import { supabase } from '../../lib/supabase'
import {
  ANNOUNCEMENTS_CHANGED, isAlert, loadMyAnnouncements, markAnnouncementSeen, nextPopup, nextWake, playChime, unlockSoundOnInteraction,
} from '../../lib/announcements'
import type { MyAnnouncement } from '../../lib/announcements'
import { registerServiceWorker } from '../../lib/push'
import AnnouncementPopup from './AnnouncementPopup'
import { commentsChanged } from '../../lib/requestComments'
import { LEAVE_CHANGED } from '../../hooks/useLeaveQueue'

const POLL_MS = 30_000

let started = false
function startOnce() {
  if (started) return
  started = true
  unlockSoundOnInteraction()
  registerServiceWorker()
}

/**
 * Watches for new announcements and reminders and shows them as a pop-up with a chime.
 * New ones arrive by realtime, by a message from the service worker when a push comes in, and by a
 * 30-second check while the page is visible (which also catches scheduled ones going out).
 * Mounted once in AppLayout and AdminLayout.
 */
export default function AnnouncementHost() {
  const { employee } = useAuth()
  const [list, setList] = useState<MyAnnouncement[]>([])
  const [forced, setForced] = useState<{ id: string; reminder: boolean } | null>(null)
  const [params, setParams] = useSearchParams()
  const navigate = useNavigate()
  const [tick, setTick] = useState(0)          // re-evaluates what's due when a reminder time arrives
  const chimed = useRef(new Set<string>())
  const knownAlerts = useRef<Set<string> | null>(null)
  const loading = useRef(false)

  useEffect(startOnce, [])

  const load = useCallback(async () => {
    if (!employee || loading.current) return
    loading.current = true
    try {
      const fresh = await loadMyAnnouncements()
      setList(fresh)
      // A new request alert: open comment threads and the nav badges catch up straight away
      const ids = fresh.filter(isAlert).map(a => a.id)
      if (knownAlerts.current && ids.some(id => !knownAlerts.current!.has(id))) {
        commentsChanged()
        window.dispatchEvent(new Event(LEAVE_CHANGED))
      }
      knownAlerts.current = new Set(ids)
    } catch { /* migration 051 not run yet, or offline: try again later */ }
    loading.current = false
  }, [employee])

  // First load, polling while visible, and reloading when the tab comes back
  useEffect(() => {
    if (!employee) return
    load()
    const id = setInterval(() => { if (document.visibilityState === 'visible') load() }, POLL_MS)
    const onVisible = () => { if (document.visibilityState === 'visible') load() }
    document.addEventListener('visibilitychange', onVisible)
    window.addEventListener('focus', onVisible)
    window.addEventListener(ANNOUNCEMENTS_CHANGED, load)
    return () => {
      clearInterval(id)
      document.removeEventListener('visibilitychange', onVisible)
      window.removeEventListener('focus', onVisible)
      window.removeEventListener(ANNOUNCEMENTS_CHANGED, load)
    }
  }, [employee, load])

  // Realtime: a row for me was added
  useEffect(() => {
    if (!employee) return
    const channel = supabase
      .channel(`announcements-${employee.id}`)
      .on('postgres_changes',
        { event: 'INSERT', schema: 'public', table: 'announcement_recipients', filter: `employee_id=eq.${employee.id}` },
        () => { load(); setTimeout(load, 1500) })   // second look in case it was scheduled a moment ahead
      .subscribe()
    return () => { supabase.removeChannel(channel) }
  }, [employee, load])

  // The service worker tells open tabs when a push arrives, or when its notification was tapped
  useEffect(() => {
    if (!('serviceWorker' in navigator)) return
    const onMessage = (e: MessageEvent) => {
      const d = e.data as { type?: string; id?: string; kind?: string; path?: string } | null
      if (d?.type === 'announcement') load()
      if (d?.type === 'announcement-open' && d.id) {
        // Admin alert tapped: go straight to the page it's about
        if (d.kind === 'alert' && d.path && /^\/[A-Za-z0-9/_-]*$/.test(d.path)) {
          navigate(d.path)
          markAnnouncementSeen(d.id).catch(() => {})
          setList(l => l.map(a => a.id === d.id ? { ...a, seen_at: a.seen_at ?? new Date().toISOString() } : a))
          return
        }
        setForced({ id: d.id, reminder: d.kind === 'reminder' }); load()
      }
    }
    navigator.serviceWorker.addEventListener('message', onMessage)
    return () => navigator.serviceWorker.removeEventListener('message', onMessage)
  }, [load, navigate])

  // Opened from a notification: /dashboard?announcement=<id>[&reminder=1]
  useEffect(() => {
    const id = params.get('announcement')
    if (!id) return
    setForced({ id, reminder: params.get('reminder') === '1' })
    const next = new URLSearchParams(params)
    next.delete('announcement'); next.delete('reminder')
    setParams(next, { replace: true })
  }, [params, setParams])

  // Wake up exactly when the next reminder is due
  useEffect(() => {
    const at = nextWake(list)
    if (at == null) return
    const id = setTimeout(() => setTick(t => t + 1), Math.min(at - Date.now() + 200, 2 ** 31 - 1))
    return () => clearTimeout(id)
  }, [list, tick])

  // Opened from an admin alert's notification: the page is already open, so just mark it seen
  const forcedAlert = forced ? list.find(a => a.id === forced.id && isAlert(a)) : undefined
  useEffect(() => {
    if (!forcedAlert) return
    setForced(null)
    setList(l => l.map(a => a.id === forcedAlert.id ? { ...a, seen_at: a.seen_at ?? new Date().toISOString() } : a))
    markAnnouncementSeen(forcedAlert.id).catch(() => {})
  }, [forcedAlert])

  const forcedItem = forced && !forcedAlert ? list.find(a => a.id === forced.id) : undefined
  const due = forcedItem ? { item: forcedItem, reminder: forced!.reminder } : nextPopup(list)
  const key = due ? `${due.item.id}:${due.reminder ? 'r' : 'm'}` : null
  const waiting = due ? list.filter(a => !a.seen_at && a.id !== due.item.id && nextPopup([a]) != null).length : 0

  // Chime once per pop-up; a reminder is louder. The tab title flashes if the page is in the background.
  useEffect(() => {
    if (!key || !due || forcedItem || chimed.current.has(key)) return
    chimed.current.add(key)
    playChime(due.reminder || isAlert(due.item))   // alerts use the louder chime
    if (document.visibilityState === 'hidden') {
      const original = document.title
      let on = false
      const id = setInterval(() => { on = !on; document.title = on ? `🔔 ${due.item.title}` : original }, 1000)
      const stop = () => { if (document.visibilityState === 'visible') { clearInterval(id); document.title = original; document.removeEventListener('visibilitychange', stop) } }
      document.addEventListener('visibilitychange', stop)
    }
  }, [key])  // eslint-disable-line react-hooks/exhaustive-deps

  const done = useCallback(() => {
    if (!due) return
    const { item, reminder } = due
    const at = new Date().toISOString()
    setList(l => l.map(a => a.id !== item.id ? a : { ...a, seen_at: a.seen_at ?? at, reminder_seen_at: reminder ? at : a.reminder_seen_at }))
    setForced(null)
    markAnnouncementSeen(item.id, reminder).catch(() => {})
  }, [due])

  if (!employee || !due) return null
  return <AnnouncementPopup key={key} a={due.item} reminder={due.reminder} more={waiting} onDone={done} />
}
