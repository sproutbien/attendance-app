import { supabase } from './supabase'

/** Fired after this browser sends, withdraws or marks a message seen, so open lists reload. */
export const ANNOUNCEMENTS_CHANGED = 'sb:announcements-changed'
const changed = () => window.dispatchEvent(new Event(ANNOUNCEMENTS_CHANGED))

export type MyAnnouncement = {
  id: string
  title: string
  body: string
  link_url: string | null
  link_label: string | null
  send_at: string
  event_at: string | null
  remind_minutes: number | null
  sender_name: string
  seen_at: string | null
  reminder_seen_at: string | null
  // Made by the app, not sent by a person: admin_alert = a request needs an admin (053),
  // employee_alert = HR commented on or decided the employee's request (055)
  kind?: 'announcement' | 'admin_alert' | 'employee_alert'
  app_path?: string | null                // admin page an alert opens, e.g. /admin/leave
}

/** An app-made alert (opens a page) rather than an announcement someone sent. */
export const isAlert = (a: Pick<MyAnnouncement, 'kind'>) => a.kind === 'admin_alert' || a.kind === 'employee_alert'

export type SentAnnouncement = Omit<MyAnnouncement, 'seen_at' | 'reminder_seen_at'> & {
  sent_by: string | null
  created_at: string
  cancelled_at: string | null
  total: number
  seen: number
}

export type AudiencePerson = {
  id: string
  full_name: string
  designation: string | null
  department: string | null
  photo_path: string | null
  role: string
}

export type RecipientStatus = {
  employee_id: string
  full_name: string
  seen_at: string | null
  reminder_seen_at: string | null
  has_push: boolean
}

export type NewAnnouncement = {
  title: string
  body: string
  link_url: string | null
  link_label: string | null
  send_at: string | null        // ISO; null = now
  event_at: string | null
  remind_minutes: number | null
  employee_ids: string[]
}

export const REMINDER_CHOICES = [5, 10, 15, 30, 60] as const

export async function loadMyAnnouncements(): Promise<MyAnnouncement[]> {
  const { data, error } = await supabase.rpc('my_announcements')
  if (error) throw error
  return data ?? []
}

export async function markAnnouncementSeen(id: string, reminder = false) {
  const { error } = await supabase.rpc('mark_announcement_seen', { p_id: id, p_reminder: reminder })
  if (error) throw error
  changed()
}

export async function loadAudience(): Promise<AudiencePerson[]> {
  const { data, error } = await supabase.rpc('announce_audience')
  if (error) throw error
  return data ?? []
}

export async function loadSent(limit = 50): Promise<SentAnnouncement[]> {
  const { data, error } = await supabase.rpc('sent_announcements', { p_limit: limit })
  if (error) throw error
  return data ?? []
}

export async function loadStatus(id: string): Promise<RecipientStatus[]> {
  const { data, error } = await supabase.rpc('announcement_status', { p_id: id })
  if (error) throw error
  return data ?? []
}

export async function cancelAnnouncement(id: string) {
  const { error } = await supabase.rpc('cancel_announcement', { p_id: id })
  if (error) throw error
  changed()
}

export async function sendAnnouncement(a: NewAnnouncement): Promise<string> {
  const { data, error } = await supabase.rpc('send_announcement', {
    p_title: a.title,
    p_body: a.body,
    p_link_url: a.link_url,
    p_link_label: a.link_label,
    p_send_at: a.send_at,
    p_event_at: a.event_at,
    p_remind_minutes: a.remind_minutes,
    p_employee_ids: a.employee_ids,
  })
  if (error) throw error
  changed()
  // Phone notifications go out now; scheduled ones and reminders are picked up by the every-minute job.
  // Not awaited: the message is saved either way, and the in-app pop-up doesn't depend on it.
  if (!a.send_at) deliverPushes()
  return data as string
}

/** Asks the announce-push function to send whatever is due. Harmless if it isn't set up yet. */
export function deliverPushes() {
  supabase.functions.invoke('announce-push', { body: {} }).catch(() => {})
}

// ── What's due for the signed-in person ─────────────────────

const ms = (iso: string) => new Date(iso).getTime()

/** When the reminder pop-up should show, or null. */
export function reminderAt(a: Pick<MyAnnouncement, 'event_at' | 'remind_minutes'>) {
  return a.event_at && a.remind_minutes ? ms(a.event_at) - a.remind_minutes * 60_000 : null
}

/** The next pop-up to show: an unseen message (oldest first), else a reminder whose time has come. */
export function nextPopup(list: MyAnnouncement[], now = Date.now()): { item: MyAnnouncement; reminder: boolean } | null {
  // Reminders first: they're time-critical, and they also mean the message itself was already shown
  const reminder = list
    .filter(a => !a.reminder_seen_at && reminderAt(a) != null && reminderAt(a)! <= now && ms(a.event_at!) > now)
    .sort((a, b) => ms(a.event_at!) - ms(b.event_at!))[0]
  if (reminder) return { item: reminder, reminder: true }
  // Messages older than a day (or whose meeting is over) just sit in the list instead of popping up
  const unseen = list
    .filter(a => !a.seen_at && ms(a.send_at) > now - 86_400_000 && (!a.event_at || ms(a.event_at) > now))
    .sort((a, b) => ms(a.send_at) - ms(b.send_at))[0]
  return unseen ? { item: unseen, reminder: false } : null
}

/** Earliest future moment something new becomes due (a reminder time), so a timer can wake up for it. */
export function nextWake(list: MyAnnouncement[], now = Date.now()) {
  const times = list
    .filter(a => !a.reminder_seen_at)
    .map(reminderAt)
    .filter((t): t is number => t != null && t > now)
  return times.length ? Math.min(...times) : null
}

// ── Formatting ───────────────────────────────────────────────

export function fmtWhen(iso: string, now = new Date()) {
  const d = new Date(iso)
  const time = d.toLocaleTimeString('en-IN', { hour: 'numeric', minute: '2-digit', hour12: true })
  const day = (x: Date) => x.toDateString()
  const tomorrow = new Date(now); tomorrow.setDate(now.getDate() + 1)
  const yesterday = new Date(now); yesterday.setDate(now.getDate() - 1)
  if (day(d) === day(now)) return `today, ${time}`
  if (day(d) === day(tomorrow)) return `tomorrow, ${time}`
  if (day(d) === day(yesterday)) return `yesterday, ${time}`
  return `${d.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' })}, ${time}`
}

export function minutesUntil(iso: string, now = Date.now()) {
  return Math.max(0, Math.round((ms(iso) - now) / 60_000))
}

/** Splits text into plain parts and links, so URLs in a message can be tapped. */
export function linkify(text: string): Array<{ text: string; href?: string }> {
  const out: Array<{ text: string; href?: string }> = []
  const re = /https?:\/\/[^\s<>"']+[^\s<>"'.,;:!?)\]]/g
  let last = 0
  for (let m = re.exec(text); m; m = re.exec(text)) {
    if (m.index > last) out.push({ text: text.slice(last, m.index) })
    out.push({ text: m[0], href: m[0] })
    last = m.index + m[0].length
  }
  if (last < text.length) out.push({ text: text.slice(last) })
  return out
}

/** "Join meeting" for known meeting links, else "Open link". */
export function defaultLinkLabel(url: string | null) {
  if (!url) return 'Open link'
  return /meet\.google\.com|zoom\.us|teams\.microsoft\.com|teams\.live\.com|webex\.com|whereby\.com/i.test(url) ? 'Join meeting' : 'Open link'
}

// ── Sound ────────────────────────────────────────────────────
// Browsers only allow sound after the person has clicked or typed on the page once,
// so the audio is unlocked on the first interaction and the chime is played through it.

let audio: AudioContext | null = null

function context() {
  if (!audio) {
    const Ctx = window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext
    if (!Ctx) return null
    audio = new Ctx()
  }
  return audio
}

/** Call once at start-up: keeps the audio ready after the first click / tap / key press. */
export function unlockSoundOnInteraction() {
  const unlock = () => {
    const ctx = context()
    if (ctx && ctx.state === 'suspended') ctx.resume().catch(() => {})
    if (ctx?.state === 'running') {
      window.removeEventListener('pointerdown', unlock)
      window.removeEventListener('keydown', unlock)
    }
  }
  window.addEventListener('pointerdown', unlock)
  window.addEventListener('keydown', unlock)
}

/** A bright three-note chime; louder and repeated for reminders. */
export function playChime(urgent = false) {
  const ctx = context()
  if (!ctx) return
  if (ctx.state === 'suspended') ctx.resume().catch(() => {})
  const notes = [880, 1108.73, 1318.51]   // A5, C#6, E6
  const rounds = urgent ? 2 : 1
  const start = ctx.currentTime + 0.05
  for (let r = 0; r < rounds; r++) {
    notes.forEach((f, i) => {
      const t = start + r * 0.9 + i * 0.16
      const osc = ctx.createOscillator()
      const gain = ctx.createGain()
      osc.type = 'sine'
      osc.frequency.value = f
      gain.gain.setValueAtTime(0.0001, t)
      gain.gain.exponentialRampToValueAtTime(urgent ? 0.35 : 0.25, t + 0.02)
      gain.gain.exponentialRampToValueAtTime(0.0001, t + 0.7)
      osc.connect(gain).connect(ctx.destination)
      osc.start(t)
      osc.stop(t + 0.75)
    })
  }
  if ('vibrate' in navigator) navigator.vibrate?.(urgent ? [300, 120, 300] : [200])
}
