import { useCallback, useEffect, useState } from 'react'
import { Bell, BellOff, CalendarClock, ExternalLink, Megaphone, Share } from 'lucide-react'
import {
  ANNOUNCEMENTS_CHANGED, defaultLinkLabel, fmtWhen, isAlert, loadMyAnnouncements, markAnnouncementSeen,
} from '../../lib/announcements'
import type { MyAnnouncement } from '../../lib/announcements'
import { usePushState } from '../../lib/push'
import { MessageBody } from './AnnouncementPopup'
import '../../styles/announcements.css'

const DISMISS_KEY = 'sb.pushPromptDismissed'
const SHOW = 4

/** Turn-on-notifications prompt for this device. `always` keeps it visible (Profile page). */
export function PushPrompt({ always = false }: { always?: boolean }) {
  const push = usePushState()
  const [dismissed, setDismissed] = useState(() => localStorage.getItem(DISMISS_KEY) === '1')
  if (!push.state) return null
  if (push.state === 'unsupported') {
    return always ? <div className="an"><div className="an-push"><BellOff size={20} aria-hidden="true" /><p>This browser can’t show notifications. Important messages still pop up with a sound while People Desk is open.</p></div></div> : null
  }
  if (!always && (dismissed || push.state === 'on')) return null

  const dismiss = always ? null : (
    <button type="button" className="an-btn an-btn-small" onClick={() => { localStorage.setItem(DISMISS_KEY, '1'); setDismissed(true) }}>Not now</button>
  )

  let content: React.ReactNode
  switch (push.state) {
    case 'on':
      content = <>
        <Bell size={20} aria-hidden="true" />
        <p><strong>Notifications are on</strong> on this device.</p>
        <button type="button" className="an-btn an-btn-small" disabled={push.busy} onClick={push.disable}>Turn off</button>
      </>
      break
    case 'ios-install':
      content = <>
        <Share size={20} aria-hidden="true" />
        <p><strong>Get important messages on your iPhone.</strong> In Safari, tap Share, then <em>Add to Home Screen</em>.
          Open People Desk from the new icon and turn notifications on there.</p>
        {dismiss}
      </>
      break
    case 'denied':
      content = <>
        <BellOff size={20} aria-hidden="true" />
        <p><strong>Notifications are blocked</strong> for this site. To get important messages when the app is closed,
          allow notifications in your browser’s site settings (the icon next to the web address).</p>
        {dismiss}
      </>
      break
    case 'not-ready':
      content = <>
        <BellOff size={20} aria-hidden="true" />
        <p>Notifications aren’t available yet. Your HR team still has to finish setting them up.</p>
        {dismiss}
      </>
      break
    default:
      content = <>
        <Bell size={20} aria-hidden="true" />
        <p><strong>Don’t miss important messages.</strong> Turn on notifications to hear about meetings and updates
          even when People Desk is closed.</p>
        <button type="button" className="an-btn an-btn-primary an-btn-small" disabled={push.busy} onClick={push.enable}>
          {push.busy ? 'Turning on…' : 'Turn on'}
        </button>
        {dismiss}
      </>
  }
  return (
    <div className="an">
      <div className="an-push">{content}</div>
      {push.error && <p className="an-push-error">{push.error}</p>}
    </div>
  )
}

/** Dashboard card: recent messages from HR, so a meeting link can be found again after the pop-up. */
export default function MyMessages() {
  const [list, setList] = useState<MyAnnouncement[] | null>(null)
  const [all, setAll] = useState(false)
  // Request alerts (HR commented on / decided a request) live in the request's thread, not here
  const load = useCallback(() => { loadMyAnnouncements().then(l => setList(l.filter(a => !isAlert(a)))).catch(() => setList([])) }, [])
  useEffect(() => {
    load()
    window.addEventListener(ANNOUNCEMENTS_CHANGED, load)
    const id = setInterval(() => { if (document.visibilityState === 'visible') load() }, 60_000)
    return () => { window.removeEventListener(ANNOUNCEMENTS_CHANGED, load); clearInterval(id) }
  }, [load])

  const now = Date.now()
  // Upcoming meetings first, then newest
  const sorted = (list ?? []).slice().sort((a, b) => {
    const au = a.event_at && Date.parse(a.event_at) > now ? Date.parse(a.event_at) : null
    const bu = b.event_at && Date.parse(b.event_at) > now ? Date.parse(b.event_at) : null
    if (au != null && bu != null) return au - bu
    if (au != null) return -1
    if (bu != null) return 1
    return Date.parse(b.send_at) - Date.parse(a.send_at)
  })
  const shown = all ? sorted : sorted.slice(0, SHOW)

  if (list && list.length === 0) return <PushPrompt />
  if (!list) return null

  return (
    <section className="sb-card an" aria-label="Messages" style={{ marginBottom: '1rem' }}>
      <div className="sb-card-head">
        <Megaphone size={20} aria-hidden="true" />
        <h2>Messages</h2>
        {list.some(a => !a.seen_at) && <span className="an-tag">{list.filter(a => !a.seen_at).length} new</span>}
      </div>
      <PushPrompt />
      <ul className="an-list">
        {shown.map(a => {
          const upcoming = a.event_at && Date.parse(a.event_at) > now
          return (
            <li key={a.id} className={`an-item${a.seen_at ? '' : ' is-new'}`}>
              <div className="an-item-head">
                <strong>{a.title}</strong>
                {!a.seen_at && <span className="an-tag">New</span>}
                <span className="an-item-meta">{a.sender_name} · {fmtWhen(a.send_at)}</span>
              </div>
              <MessageBody text={a.body} />
              {(a.event_at || a.link_url || !a.seen_at) && (
                <div className="an-item-foot">
                  {a.event_at && (
                    <span className={`an-tag${upcoming ? ' is-amber' : ' is-grey'}`}>
                      <CalendarClock size={12} aria-hidden="true" style={{ verticalAlign: '-1px' }} /> {fmtWhen(a.event_at)}
                    </span>
                  )}
                  {a.link_url && (upcoming || !a.event_at) && (
                    <a className="an-btn an-btn-primary an-btn-small" href={a.link_url} target="_blank" rel="noopener noreferrer"
                      onClick={() => { if (!a.seen_at) markAnnouncementSeen(a.id).catch(() => {}) }}>
                      <ExternalLink size={15} aria-hidden="true" /> {a.link_label || defaultLinkLabel(a.link_url)}
                    </a>
                  )}
                  {!a.seen_at && (
                    <button type="button" className="an-btn an-btn-small" onClick={() => markAnnouncementSeen(a.id).catch(() => {})}>Got it</button>
                  )}
                </div>
              )}
            </li>
          )
        })}
      </ul>
      {sorted.length > SHOW && (
        <button type="button" className="an-btn an-btn-small" style={{ marginTop: 10 }} onClick={() => setAll(v => !v)}>
          {all ? 'Show fewer' : `Show all ${sorted.length}`}
        </button>
      )}
    </section>
  )
}
