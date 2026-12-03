import { useCallback, useEffect, useMemo, useState } from 'react'
import { ChevronDown, ChevronRight, Search, Send } from 'lucide-react'
import { useAuth } from '../../contexts/AuthContext'
import {
  ANNOUNCEMENTS_CHANGED, REMINDER_CHOICES, cancelAnnouncement, defaultLinkLabel, fmtWhen, loadAudience, loadSent,
  loadStatus, sendAnnouncement,
} from '../../lib/announcements'
import type { AudiencePerson, RecipientStatus, SentAnnouncement } from '../../lib/announcements'
import { friendlyError } from '../../lib/errors'
import { AnnouncementCard } from './AnnouncementPopup'
import { PushPrompt } from './MyMessages'
import '../../styles/announcements.css'

const pad = (n: number) => String(n).padStart(2, '0')
/** Date → value for <input type="datetime-local"> in local time */
const toLocalInput = (d: Date) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`
const fromLocalInput = (v: string) => (v ? new Date(v).toISOString() : null)

/** Send page for admins and for employees allowed to send (admin /admin/announcements, employee /announcements). */
export default function SendAnnouncements() {
  const { employee } = useAuth()
  const [people, setPeople] = useState<AudiencePerson[] | null>(null)
  const [title, setTitle] = useState('')
  const [body, setBody] = useState('')
  const [link, setLink] = useState('')
  const [linkLabel, setLinkLabel] = useState('')
  const [eventAt, setEventAt] = useState('')
  const [remind, setRemind] = useState<number | ''>('')
  const [later, setLater] = useState(false)
  const [sendAt, setSendAt] = useState('')
  const [picked, setPicked] = useState<Set<string>>(new Set())
  const [confirming, setConfirming] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [ok, setOk] = useState<string | null>(null)

  useEffect(() => { loadAudience().then(setPeople).catch(e => { setPeople([]); setError(friendlyError(e)) }) }, [])

  const linkOk = !link.trim() || /^https?:\/\/\S+$/i.test(link.trim())
  const when = later ? fromLocalInput(sendAt) : null
  const eventIso = fromLocalInput(eventAt)
  const problems: string[] = []
  if (!title.trim()) problems.push('Add a title.')
  if (!linkOk) problems.push('The link has to start with https://')
  if (later && !sendAt) problems.push('Pick when to send it.')
  if (later && when && Date.parse(when) < Date.now() - 60_000) problems.push('The send time has already passed.')
  if (eventIso && Date.parse(eventIso) <= Date.parse(when ?? new Date().toISOString())) problems.push('The meeting time has to be after the message goes out.')
  if (remind && eventIso && Date.parse(eventIso) - remind * 60_000 <= Date.parse(when ?? new Date().toISOString()))
    problems.push('The reminder would go out before the message. Pick a shorter reminder.')
  if (picked.size === 0) problems.push('Pick who gets it.')

  function reset() {
    setTitle(''); setBody(''); setLink(''); setLinkLabel(''); setEventAt(''); setRemind(''); setLater(false); setSendAt('')
    setPicked(new Set()); setConfirming(false)
  }

  async function send() {
    setBusy(true); setError(null); setOk(null)
    try {
      await sendAnnouncement({
        title: title.trim(),
        body: body.trim(),
        link_url: link.trim() || null,
        link_label: linkLabel.trim() || null,
        send_at: when,
        event_at: eventIso,
        remind_minutes: eventIso && remind ? remind : null,
        employee_ids: [...picked],
      })
      setOk(when
        ? `Scheduled for ${fmtWhen(when)}. It goes to ${picked.size} ${picked.size === 1 ? 'person' : 'people'}.`
        : `Sent to ${picked.size} ${picked.size === 1 ? 'person' : 'people'}.`)
      reset()
    } catch (e) {
      setError(friendlyError(e))
      setConfirming(false)
    }
    setBusy(false)
  }

  const preview = {
    title: title.trim(), body, link_url: linkOk && link.trim() ? link.trim() : null, link_label: linkLabel.trim() || null,
    event_at: eventIso, sender_name: employee?.full_name ?? 'HR', send_at: when ?? new Date().toISOString(),
  }

  return (
    <div className="an an-page">
      <div>
        <h1>Announcements</h1>
        <p className="an-page-sub">Important messages pop up with a sound for everyone you pick, and go to their phones as notifications.</p>
      </div>
      <PushPrompt />

      {error && <p className="an-msg is-error" role="alert">{error}</p>}
      {ok && <p className="an-msg is-ok" role="status">{ok}</p>}

      <div className="an-compose">
        <section className="an-card" aria-label="Message">
          <h2>1. Message</h2>
          <label className="an-field">Title
            <input className="an-input" value={title} maxLength={120} onChange={e => setTitle(e.target.value)} placeholder="e.g. Team meeting at 3 PM today" />
          </label>
          <label className="an-field">Message <small>Optional. Links in the text can be tapped.</small>
            <textarea className="an-input" value={body} maxLength={4000} onChange={e => setBody(e.target.value)}
              placeholder="What it's about, what to prepare…" />
          </label>
          <div className="an-row">
            <label className="an-field">Link <small>Optional, e.g. the meeting link</small>
              <input className="an-input" value={link} onChange={e => setLink(e.target.value)} placeholder="https://meet.google.com/…" inputMode="url" />
            </label>
            <label className="an-field">Button text <small>Optional</small>
              <input className="an-input" value={linkLabel} maxLength={40} onChange={e => setLinkLabel(e.target.value)} placeholder={defaultLinkLabel(link.trim() || null)} disabled={!link.trim()} />
            </label>
          </div>
          <div className="an-row">
            <label className="an-field">Meeting time <small>Optional. Shown on the message.</small>
              <input className="an-input" type="datetime-local" value={eventAt} min={toLocalInput(new Date())} onChange={e => setEventAt(e.target.value)} />
            </label>
            <label className="an-field">Reminder <small>A second pop-up and notification</small>
              <select className="an-input" value={remind} disabled={!eventAt} onChange={e => setRemind(e.target.value ? Number(e.target.value) : '')}>
                <option value="">No reminder</option>
                {REMINDER_CHOICES.map(m => <option key={m} value={m}>{m < 60 ? `${m} minutes before` : '1 hour before'}</option>)}
              </select>
            </label>
          </div>

          <h2 style={{ marginTop: 6 }}>2. When</h2>
          <div className="an-seg" role="group" aria-label="When">
            <button type="button" aria-pressed={!later} onClick={() => setLater(false)}>Send now</button>
            <button type="button" aria-pressed={later} onClick={() => { setLater(true); if (!sendAt) setSendAt(toLocalInput(new Date(Date.now() + 3600_000))) }}>Schedule</button>
          </div>
          {later && (
            <label className="an-field">Send at
              <input className="an-input" type="datetime-local" value={sendAt} min={toLocalInput(new Date())} onChange={e => setSendAt(e.target.value)} />
            </label>
          )}
        </section>

        <div style={{ display: 'grid', gap: '1.25rem' }}>
          <Audience people={people} picked={picked} setPicked={setPicked} me={employee?.id ?? null} />
          <section className="an-card" aria-label="Preview">
            <h2>Preview</h2>
            <div className="an-preview">
              <AnnouncementCard a={preview} reminder={false} now={Date.now()}
                actions={<button type="button" className={`an-btn${preview.link_url ? '' : ' an-btn-primary'}`} tabIndex={-1}>Got it</button>} />
            </div>
          </section>
        </div>
      </div>

      <section className="an-card">
        <div className="an-send-bar">
          <span>{problems[0] ?? (later
            ? `Goes to ${picked.size} ${picked.size === 1 ? 'person' : 'people'} on ${fmtWhen(when!)}.`
            : `Goes to ${picked.size} ${picked.size === 1 ? 'person' : 'people'} straight away.`)}</span>
          {confirming ? <>
            <button type="button" className="an-btn" onClick={() => setConfirming(false)} disabled={busy}>Back</button>
            <button type="button" className="an-btn an-btn-primary" onClick={send} disabled={busy}>
              <Send size={17} aria-hidden="true" /> {busy ? 'Sending…' : later ? 'Yes, schedule it' : `Yes, send to ${picked.size}`}
            </button>
          </> : (
            <button type="button" className="an-btn an-btn-primary" disabled={problems.length > 0} onClick={() => setConfirming(true)}>
              <Send size={17} aria-hidden="true" /> {later ? 'Schedule…' : 'Send…'}
            </button>
          )}
        </div>
      </section>

      <History />
    </div>
  )
}

function Audience({ people, picked, setPicked, me }: {
  people: AudiencePerson[] | null; picked: Set<string>; setPicked: (s: Set<string>) => void; me: string | null
}) {
  const [q, setQ] = useState('')
  const list = people ?? []
  const departments = useMemo(() => [...new Set(list.map(p => p.department).filter((d): d is string => !!d))].sort(), [list])
  const others = list.filter(p => p.id !== me)
  const needle = q.trim().toLowerCase()
  const shown = list.filter(p => !needle || [p.full_name, p.designation, p.department].some(v => v?.toLowerCase().includes(needle)))
  const sameSet = (ids: string[]) => ids.length > 0 && ids.length === picked.size && ids.every(id => picked.has(id))
  const toggle = (id: string) => { const s = new Set(picked); if (s.has(id)) s.delete(id); else s.add(id); setPicked(s) }

  return (
    <section className="an-card" aria-label="Who gets it">
      <h2>3. Who gets it <span style={{ fontWeight: 400, color: 'var(--an-muted)', fontSize: 14 }}>· {picked.size} picked</span></h2>
      <div className="an-chips">
        <button type="button" className="an-chip" aria-pressed={sameSet(others.map(p => p.id))} onClick={() => setPicked(new Set(others.map(p => p.id)))}>
          Everyone ({others.length})
        </button>
        {departments.map(d => {
          const ids = others.filter(p => p.department === d).map(p => p.id)
          return <button key={d} type="button" className="an-chip" aria-pressed={sameSet(ids)} onClick={() => setPicked(new Set(ids))}>{d} ({ids.length})</button>
        })}
        {picked.size > 0 && <button type="button" className="an-chip" onClick={() => setPicked(new Set())}>Clear</button>}
      </div>
      <div style={{ position: 'relative', marginBottom: 10 }}>
        <Search size={16} aria-hidden="true" style={{ position: 'absolute', left: 10, top: '50%', transform: 'translateY(-50%)', color: 'var(--an-faint)' }} />
        <input className="an-input" style={{ paddingLeft: 32, fontSize: 14 }} value={q} onChange={e => setQ(e.target.value)} placeholder="Search name, role, department…" aria-label="Search people" />
      </div>
      {people === null ? <p className="an-page-sub">Loading…</p> : (
        <div className="an-people">
          {shown.map(p => (
            <label key={p.id} className="an-person">
              <input type="checkbox" checked={picked.has(p.id)} onChange={() => toggle(p.id)} />
              <span>
                {p.full_name}{p.id === me ? ' (you)' : ''}
                <small>{[p.designation, p.department].filter(Boolean).join(' · ') || ' '}</small>
              </span>
            </label>
          ))}
          {shown.length === 0 && <p className="an-page-sub" style={{ padding: 12 }}>Nobody matches.</p>}
        </div>
      )}
    </section>
  )
}

function History() {
  const { employee } = useAuth()
  const [list, setList] = useState<SentAnnouncement[] | null>(null)
  const [open, setOpen] = useState<string | null>(null)
  const [status, setStatus] = useState<RecipientStatus[] | null>(null)
  const [withdrawing, setWithdrawing] = useState<string | null>(null)
  const [error, setError] = useState<string | null>(null)

  const load = useCallback(() => { loadSent().then(setList).catch(e => { setList([]); setError(friendlyError(e)) }) }, [])
  useEffect(() => {
    load()
    window.addEventListener(ANNOUNCEMENTS_CHANGED, load)
    const id = setInterval(() => { if (document.visibilityState === 'visible') load() }, 30_000)
    return () => { window.removeEventListener(ANNOUNCEMENTS_CHANGED, load); clearInterval(id) }
  }, [load])

  useEffect(() => {
    setStatus(null)
    if (open) loadStatus(open).then(setStatus).catch(e => setError(friendlyError(e)))
  }, [open, list])

  async function withdraw(id: string) {
    setError(null)
    try { await cancelAnnouncement(id); setWithdrawing(null) } catch (e) { setError(friendlyError(e)) }
  }

  const now = Date.now()
  return (
    <section className="an-card" aria-label="Sent">
      <h2>Sent and scheduled</h2>
      {error && <p className="an-msg is-error">{error}</p>}
      {list === null ? <p className="an-page-sub">Loading…</p> : list.length === 0 ? <p className="an-page-sub">Nothing sent yet.</p> : (
        <div className="an-history">
          {list.map(a => {
            const scheduled = Date.parse(a.send_at) > now
            const pct = a.total ? Math.round((a.seen / a.total) * 100) : 0
            const isOpen = open === a.id
            return (
              <div key={a.id} className="an-hrow">
                <div className="an-hrow-head">
                  <button type="button" className="an-btn an-btn-small" style={{ marginLeft: 0, padding: 4, border: 'none' }}
                    aria-expanded={isOpen} aria-label={isOpen ? 'Hide who has seen it' : 'Show who has seen it'}
                    onClick={() => setOpen(isOpen ? null : a.id)}>
                    {isOpen ? <ChevronDown size={18} /> : <ChevronRight size={18} />}
                  </button>
                  <strong>{a.title}</strong>
                  {a.cancelled_at ? <span className="an-tag is-red">Withdrawn</span>
                    : scheduled ? <span className="an-tag is-amber">Scheduled · {fmtWhen(a.send_at)}</span>
                    : <>
                      <span className="an-meter" aria-hidden="true"><span style={{ width: `${pct}%` }} /></span>
                      <span className="an-item-meta">Seen by {a.seen} of {a.total}</span>
                    </>}
                  {!a.cancelled_at && (withdrawing === a.id ? (
                    <span style={{ marginLeft: 'auto', display: 'flex', gap: 6 }}>
                      <button type="button" className="an-btn an-btn-small" onClick={() => setWithdrawing(null)}>Keep</button>
                      <button type="button" className="an-btn an-btn-small an-btn-danger" onClick={() => withdraw(a.id)}>
                        {scheduled ? 'Yes, don’t send' : 'Yes, withdraw'}
                      </button>
                    </span>
                  ) : (
                    <button type="button" className="an-btn an-btn-small an-btn-danger" onClick={() => setWithdrawing(a.id)}>
                      {scheduled ? 'Cancel' : 'Withdraw'}
                    </button>
                  ))}
                </div>
                <p className="an-item-meta" style={{ margin: '4px 0 0 32px' }}>
                  {scheduled ? 'Will be sent' : 'Sent'} {fmtWhen(a.send_at)}{a.sent_by !== employee?.id ? ` by ${a.sender_name}` : ''}
                  {a.event_at && ` · Meeting ${fmtWhen(a.event_at)}`}
                  {a.remind_minutes && ` · reminder ${a.remind_minutes} min before`}
                </p>
                {isOpen && (
                  <div style={{ margin: '10px 0 0 32px' }}>
                    {a.body && <p className="an-body" style={{ fontSize: 14, margin: '0 0 8px' }}>{a.body}</p>}
                    {a.link_url && <p className="an-item-meta" style={{ margin: '0 0 8px', overflowWrap: 'anywhere' }}>Link: {a.link_url}</p>}
                    {status === null ? <p className="an-page-sub">Loading…</p> : (
                      <ul className="an-who" style={{ listStyle: 'none', padding: 0 }}>
                        {status.map(s => (
                          <li key={s.employee_id}>
                            {s.full_name}
                            <span>{s.seen_at ? `Seen ${fmtWhen(s.seen_at)}` : scheduled || a.cancelled_at ? '' : s.has_push ? 'Not seen yet' : 'Not seen · no phone alerts'}</span>
                          </li>
                        ))}
                      </ul>
                    )}
                  </div>
                )}
              </div>
            )
          })}
        </div>
      )}
    </section>
  )
}
