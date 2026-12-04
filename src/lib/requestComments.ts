import { useCallback, useEffect, useState } from 'react'
import { supabase } from './supabase'
import { errorText } from './errors'

/** Comment threads on leave, corrections, shift changes and permissions (migration 055). */
export type RequestType = 'leave' | 'correction' | 'shift_change' | 'permission'

export type RequestComment = {
  id: string
  request_id: string
  author_id: string | null
  author_name: string
  by_admin: boolean
  internal: boolean                          // admins only
  decision: 'approved' | 'rejected' | null   // the approve / reject entry
  body: string
  created_at: string
}

/** Fired after a comment is added (detail: { type, id }), or with no detail to reload every thread. */
export const COMMENTS_CHANGED = 'sb:request-comments-changed'

// ── Batched loading: every thread on a page asks for itself, one request per type goes out ──

type Waiter = { resolve: (c: RequestComment[]) => void; reject: (e: unknown) => void }
const queues = new Map<RequestType, Map<string, Waiter[]>>()

function flush(type: RequestType) {
  const queue = queues.get(type)
  queues.delete(type)
  if (!queue) return
  const ids = [...queue.keys()]
  supabase.rpc('request_comments_for', { p_type: type, p_ids: ids }).then(({ data, error }) => {
    if (error) { for (const ws of queue.values()) ws.forEach(w => w.reject(error)); return }
    const byId = new Map<string, RequestComment[]>()
    for (const c of (data ?? []) as RequestComment[]) byId.set(c.request_id, [...(byId.get(c.request_id) ?? []), c])
    for (const [id, ws] of queue) ws.forEach(w => w.resolve(byId.get(id) ?? []))
  })
}

export function loadThread(type: RequestType, id: string): Promise<RequestComment[]> {
  return new Promise((resolve, reject) => {
    let queue = queues.get(type)
    if (!queue) { queue = new Map(); queues.set(type, queue); setTimeout(() => flush(type), 0) }
    queue.set(id, [...(queue.get(id) ?? []), { resolve, reject }])
  })
}

export async function addComment(type: RequestType, id: string, body: string, internal = false): Promise<string | null> {
  const { error } = await supabase.rpc('add_request_comment', { p_type: type, p_id: id, p_body: body, p_internal: internal })
  if (error) return errorText(error) ?? 'Could not send the comment.'
  window.dispatchEvent(new CustomEvent(COMMENTS_CHANGED, { detail: { type, id } }))
  return null
}

/** Reload every open thread, e.g. after a request was approved or rejected. */
export function commentsChanged() {
  window.dispatchEvent(new Event(COMMENTS_CHANGED))
}

/** One request's thread; reloads when it (or everything) changes. `comments` is null until loaded. */
export function useRequestThread(type: RequestType, id: string) {
  const [comments, setComments] = useState<RequestComment[] | null>(null)
  const [unavailable, setUnavailable] = useState(false)   // migration 055 not run yet

  const load = useCallback(() => {
    loadThread(type, id).then(c => { setComments(c); setUnavailable(false) }).catch(() => setUnavailable(true))
  }, [type, id])

  useEffect(() => {
    load()
    const onChange = (e: Event) => {
      const d = (e as CustomEvent<{ type: RequestType; id: string } | undefined>).detail
      if (!d || (d.type === type && d.id === id)) load()
    }
    window.addEventListener(COMMENTS_CHANGED, onChange)
    return () => window.removeEventListener(COMMENTS_CHANGED, onChange)
  }, [load, type, id])

  return { comments, unavailable, reload: load }
}

/**
 * Who the conversation is waiting on, from the visible back-and-forth (internal notes and decisions
 * don't count): 'employee' after an admin's question, 'admin' after the employee's reply.
 */
export function waitingOn(comments: RequestComment[] | null): 'employee' | 'admin' | null {
  const talk = (comments ?? []).filter(c => !c.internal && !c.decision)
  const last = talk[talk.length - 1]
  return last ? (last.by_admin ? 'employee' : 'admin') : null
}
