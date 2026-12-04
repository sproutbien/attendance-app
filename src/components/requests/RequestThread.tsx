import { useEffect, useState } from 'react'
import type { CSSProperties } from 'react'
import { ChevronDown, ChevronRight, Lock, MessageSquare, Send } from 'lucide-react'
import { addComment, useRequestThread, waitingOn } from '../../lib/requestComments'
import type { RequestComment, RequestType } from '../../lib/requestComments'

function fmtWhen(iso: string) {
  const d = new Date(iso)
  return d.toLocaleString('en-IN', { day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit', hour12: true })
}

/**
 * The comment thread under a request, for admins and for the employee whose request it is.
 * Admins can comment any time, as a note the employee sees or an internal note. The employee
 * can reply while the request is pending. Approve / reject notes appear here with the decision.
 */
export default function RequestThread({ type, id, status, viewer, compact = false, fallbackNote }: {
  type: RequestType
  id: string
  status: string
  viewer: 'admin' | 'employee'
  compact?: boolean
  fallbackNote?: string | null   // the old single admin note, shown until migration 055 is run
}) {
  const { comments, unavailable } = useRequestThread(type, id)
  const admin = viewer === 'admin'
  const canPost = admin || status === 'pending'
  const talk = (comments ?? []).filter(c => !c.decision || c.body.trim())   // a decision without a note is just the status badge
  const waiting = status === 'pending' ? waitingOn(comments) : null
  const [open, setOpen] = useState(false)

  // Open by itself when there's something to read
  useEffect(() => { if (talk.length > 0 && !compact) setOpen(true) }, [talk.length, compact])

  if (unavailable) return fallbackNote ? <div style={{ ...hint, color: 'var(--text-muted, #64748b)' }}><b>HR:</b> {fallbackNote}</div> : null
  if (comments == null) return null
  if (talk.length === 0 && !canPost) return null

  const tag = waiting === 'admin' && admin ? { text: 'Employee replied', amber: true }
    : waiting === 'employee' && admin ? { text: 'Waiting for employee', amber: false }
    : waiting === 'employee' && !admin ? { text: 'HR is waiting for your reply', amber: true }
    : null

  return (
    <div style={wrap}>
      <button type="button" onClick={() => setOpen(o => !o)} aria-expanded={open} style={toggle}>
        {open ? <ChevronDown size={14} aria-hidden="true" /> : <ChevronRight size={14} aria-hidden="true" />}
        <MessageSquare size={14} aria-hidden="true" />
        {talk.length > 0 ? `Comments (${talk.length})` : admin ? 'Add a comment' : 'Reply to HR'}
        {tag && <span style={{ ...pill, ...(tag.amber ? amberPill : greyPill) }}>{tag.text}</span>}
      </button>
      {open && (
        <div style={{ marginTop: 6 }}>
          {talk.length > 0 && (
            <ul style={list}>
              {talk.map(c => <Comment key={c.id} c={c} admin={admin} />)}
            </ul>
          )}
          {canPost && <Composer type={type} id={id} admin={admin} />}
        </div>
      )}
    </div>
  )
}

function Comment({ c, admin }: { c: RequestComment; admin: boolean }) {
  const who = c.by_admin ? (admin ? c.author_name : `${c.author_name} (HR)`) : c.author_name
  return (
    <li style={{ ...bubble, ...(c.internal ? internalBubble : c.by_admin ? adminBubble : employeeBubble) }}>
      <div style={meta}>
        <b style={{ color: 'var(--text-strong, #1e293b)' }}>{who}</b>
        {c.decision && (
          <span style={{ ...pill, ...(c.decision === 'approved' ? greenPill : redPill) }}>
            {c.decision === 'approved' ? 'Approved' : 'Rejected'}
          </span>
        )}
        {c.internal && <span style={{ ...pill, ...amberPill }}><Lock size={10} aria-hidden="true" style={{ verticalAlign: '-1px' }} /> Internal: admins only</span>}
        <span style={{ marginLeft: 'auto', whiteSpace: 'nowrap' }}>{fmtWhen(c.created_at)}</span>
      </div>
      {c.body.trim() && <div style={text}>{c.body}</div>}
    </li>
  )
}

function Composer({ type, id, admin }: { type: RequestType; id: string; admin: boolean }) {
  const [body, setBody] = useState('')
  const [internal, setInternal] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)

  async function send() {
    if (!body.trim()) return
    setBusy(true); setError(null)
    const err = await addComment(type, id, body, admin && internal)
    setBusy(false)
    if (err) setError(err)
    else { setBody(''); setInternal(false) }
  }

  return (
    <div>
      {admin && (
        <div role="radiogroup" aria-label="Who sees this comment" style={{ display: 'flex', gap: 6, marginBottom: 6, flexWrap: 'wrap' }}>
          <button type="button" role="radio" aria-checked={!internal} onClick={() => setInternal(false)} style={choice(!internal, false)}>
            <MessageSquare size={12} aria-hidden="true" /> Visible to employee
          </button>
          <button type="button" role="radio" aria-checked={internal} onClick={() => setInternal(true)} style={choice(internal, true)}>
            <Lock size={12} aria-hidden="true" /> Internal note
          </button>
        </div>
      )}
      <div style={{ display: 'flex', gap: 6, alignItems: 'flex-end' }}>
        <textarea
          value={body}
          onChange={e => setBody(e.target.value)}
          onKeyDown={e => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) send() }}
          maxLength={1000}
          rows={2}
          placeholder={!admin ? 'Reply to HR…' : internal ? 'Note for admins only…' : 'Ask or tell the employee something…'}
          aria-label="Comment"
          style={{ ...textarea, ...(internal ? { background: '#fffbeb', borderColor: '#fcd34d' } : {}) }}
        />
        <button type="button" onClick={send} disabled={busy || !body.trim()} style={{ ...sendBtn, opacity: busy || !body.trim() ? 0.5 : 1 }}>
          <Send size={14} aria-hidden="true" /> {busy ? 'Sending…' : 'Send'}
        </button>
      </div>
      {admin && (
        <p style={hint}>{internal ? 'Only admins see internal notes.' : 'The employee is notified and can reply while the request is pending.'}</p>
      )}
      {error && <p style={{ ...hint, color: '#dc2626' }}>{error}</p>}
    </div>
  )
}

const wrap: CSSProperties = { marginTop: '0.5rem' }
const toggle: CSSProperties = {
  display: 'inline-flex', alignItems: 'center', gap: 5, padding: 0, border: 'none', background: 'none', cursor: 'pointer',
  color: 'var(--brand-700, #15803d)', fontWeight: 600, fontSize: '0.8125rem', fontFamily: 'inherit', flexWrap: 'wrap',
}
const pill: CSSProperties = { padding: '1px 8px', borderRadius: 99, fontSize: '0.6875rem', fontWeight: 600, whiteSpace: 'nowrap' }
const amberPill: CSSProperties = { background: '#fef3c7', color: '#92400e' }
const greyPill: CSSProperties = { background: '#f1f5f9', color: '#475569' }
const greenPill: CSSProperties = { background: '#dcfce7', color: '#166534' }
const redPill: CSSProperties = { background: '#fee2e2', color: '#991b1b' }
const list: CSSProperties = { listStyle: 'none', margin: '0 0 8px', padding: 0, display: 'flex', flexDirection: 'column', gap: 6 }
const bubble: CSSProperties = { borderRadius: 10, padding: '0.5rem 0.75rem', fontSize: '0.8125rem', border: '1px solid transparent' }
const adminBubble: CSSProperties = { background: '#f0fdf4', borderColor: '#dcfce7' }
const employeeBubble: CSSProperties = { background: '#f8fafc', borderColor: '#e2e8f0' }
const internalBubble: CSSProperties = { background: '#fffbeb', borderColor: '#fde68a' }
const meta: CSSProperties = { display: 'flex', alignItems: 'center', gap: 6, flexWrap: 'wrap', color: '#94a3b8', fontSize: '0.75rem', marginBottom: 2 }
const text: CSSProperties = { color: 'var(--text, #334155)', whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', lineHeight: 1.45 }
const textarea: CSSProperties = {
  flex: 1, minWidth: 0, boxSizing: 'border-box', padding: '0.5rem 0.625rem', border: '1px solid #d1d5db', borderRadius: 8,
  fontSize: '0.875rem', fontFamily: 'inherit', resize: 'vertical', color: '#1e293b', background: '#fff',
}
const sendBtn: CSSProperties = {
  display: 'inline-flex', alignItems: 'center', gap: 5, padding: '0.5rem 0.875rem', borderRadius: 8, border: 'none',
  background: 'var(--brand-600, #16a34a)', color: '#fff', fontWeight: 600, fontSize: '0.8125rem', cursor: 'pointer', fontFamily: 'inherit', flexShrink: 0,
}
const hint: CSSProperties = { margin: '4px 0 0', fontSize: '0.75rem', color: '#94a3b8' }
function choice(on: boolean, amber: boolean): CSSProperties {
  return {
    display: 'inline-flex', alignItems: 'center', gap: 4, padding: '3px 10px', borderRadius: 99, fontSize: '0.75rem', fontWeight: 600,
    cursor: 'pointer', fontFamily: 'inherit',
    border: `1px solid ${on ? (amber ? '#f59e0b' : 'var(--brand-600, #16a34a)') : '#e2e8f0'}`,
    background: on ? (amber ? '#fef3c7' : 'var(--brand-50, #f0fdf4)') : '#fff',
    color: on ? (amber ? '#92400e' : 'var(--brand-700, #15803d)') : '#64748b',
  }
}
