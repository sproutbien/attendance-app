import { useEffect, useRef } from 'react'
import { useNavigate } from 'react-router-dom'
import { BellRing, CalendarClock, ClipboardCheck, ExternalLink, Megaphone } from 'lucide-react'
import { defaultLinkLabel, fmtWhen, isAlert, linkify, minutesUntil } from '../../lib/announcements'
import type { MyAnnouncement } from '../../lib/announcements'
import '../../styles/announcements.css'

type Shown = Pick<MyAnnouncement, 'title' | 'body' | 'link_url' | 'link_label' | 'event_at' | 'sender_name' | 'send_at' | 'kind'>

export function MessageBody({ text }: { text: string }) {
  if (!text.trim()) return null
  return (
    <p className="an-body">
      {linkify(text).map((p, i) => p.href
        ? <a key={i} href={p.href} target="_blank" rel="noopener noreferrer">{p.text}</a>
        : <span key={i}>{p.text}</span>)}
    </p>
  )
}

/** The card itself; also used as the preview on the send page. */
export function AnnouncementCard({ a, reminder, now, actions, more }: {
  a: Shown; reminder: boolean; now: number; actions?: React.ReactNode; more?: number
}) {
  const mins = a.event_at ? minutesUntil(a.event_at, now) : null
  const soon = mins != null && mins <= 60 && new Date(a.event_at!).getTime() > now
  const alert = isAlert(a)
  return (
    <div className="an-pop" role="document">
      <div className={`an-pop-band${reminder || alert ? ' is-reminder' : ''}`}>
        <span className="an-pop-bell" aria-hidden="true">
          {alert ? <ClipboardCheck size={22} /> : reminder ? <BellRing size={22} /> : <Megaphone size={22} />}
        </span>
        <div>
          <p className="an-pop-kicker">{a.kind === 'admin_alert' ? 'Needs your action' : alert ? 'Update on your request' : reminder ? 'Reminder' : 'Important message'}</p>
          <p className="an-pop-from">{alert ? '' : 'From '}{a.sender_name}{!reminder && a.send_at ? ` · ${fmtWhen(a.send_at, new Date(now))}` : ''}</p>
        </div>
      </div>
      <div className="an-pop-inner">
        <h2 id="an-pop-title">{a.title || 'Your title'}</h2>
        {a.event_at && (
          <p className={`an-pop-when${soon || reminder ? ' is-soon' : ''}`}>
            <CalendarClock size={16} aria-hidden="true" />
            {reminder || soon ? `Starts in ${mins} min · ` : ''}{fmtWhen(a.event_at, new Date(now))}
          </p>
        )}
        <MessageBody text={a.body} />
        <div className="an-pop-actions">
          {a.link_url && (
            <a className="an-btn an-btn-primary" href={a.link_url} target="_blank" rel="noopener noreferrer">
              <ExternalLink size={17} aria-hidden="true" /> {a.link_label || defaultLinkLabel(a.link_url)}
            </a>
          )}
          {actions}
        </div>
        {!!more && <p className="an-pop-more">{more} more message{more === 1 ? '' : 's'} after this one</p>}
      </div>
    </div>
  )
}

/** Full-screen pop-up for a new message or a reminder. "Got it" is the only way out (one-way messages). */
export default function AnnouncementPopup({ a, reminder, more, onDone }: {
  a: MyAnnouncement; reminder: boolean; more: number; onDone: () => void
}) {
  const btn = useRef<HTMLButtonElement>(null)
  const navigate = useNavigate()
  const alert = isAlert(a) && !!a.app_path
  useEffect(() => {
    btn.current?.focus({ preventScroll: true })
    const prev = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    const key = (e: KeyboardEvent) => { if (e.key === 'Escape') onDone() }
    window.addEventListener('keydown', key)
    return () => { document.body.style.overflow = prev; window.removeEventListener('keydown', key) }
  }, [onDone])

  return (
    <div className="an an-backdrop" role="alertdialog" aria-modal="true" aria-labelledby="an-pop-title">
      <AnnouncementCard
        a={a}
        reminder={reminder}
        now={Date.now()}
        more={more}
        actions={alert ? (
          <>
            <button ref={btn} type="button" className="an-btn an-btn-primary" onClick={() => { onDone(); navigate(a.app_path!) }}>
              <ClipboardCheck size={17} aria-hidden="true" /> {a.kind === 'admin_alert' ? 'Review' : 'View request'}
            </button>
            <button type="button" className="an-btn" onClick={onDone}>Later</button>
          </>
        ) : (
          <button ref={btn} type="button" className={`an-btn${a.link_url ? '' : ' an-btn-primary'}`} onClick={onDone}>Got it</button>
        )}
      />
    </div>
  )
}
