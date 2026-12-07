import { TRACKING_START, daysInMonth, localDate, shiftMonth } from './calendar'
import { addDays } from './leave'

// ── Date ranges for admin screens (Employees page) ──

export type RangePreset =
  | 'today' | 'yesterday' | 'this_week' | 'last_week' | 'last_7' | 'this_month' | 'last_month'
  | 'last_30' | 'last_3_months' | 'this_year' | 'all' | 'custom'

export type DateRange = { preset: RangePreset; start: string; end: string }

export const RANGE_PRESETS: { value: RangePreset; label: string }[] = [
  { value: 'today', label: 'Today' },
  { value: 'yesterday', label: 'Yesterday' },
  { value: 'this_week', label: 'This week' },
  { value: 'last_week', label: 'Last week' },
  { value: 'last_7', label: 'Last 7 days' },
  { value: 'this_month', label: 'This month' },
  { value: 'last_month', label: 'Last month' },
  { value: 'last_30', label: 'Last 30 days' },
  { value: 'last_3_months', label: 'Last 3 months' },
  { value: 'this_year', label: 'This year' },
  { value: 'all', label: 'All time' },
  { value: 'custom', label: 'Custom dates…' },
]

const isPreset = (v: string | null): v is RangePreset => RANGE_PRESETS.some(p => p.value === v)

/** Start and end dates of a preset (weeks run Monday to Sunday). Custom returns `today` for both. */
export function presetDates(preset: RangePreset, today = localDate()): { start: string; end: string } {
  const ym = today.slice(0, 7)
  const monday = addDays(today, -((new Date(today + 'T00:00:00').getDay() + 6) % 7))
  switch (preset) {
    case 'today': return { start: today, end: today }
    case 'yesterday': { const y = addDays(today, -1); return { start: y, end: y } }
    case 'this_week': return { start: monday, end: today }
    case 'last_week': return { start: addDays(monday, -7), end: addDays(monday, -1) }
    case 'last_7': return { start: addDays(today, -6), end: today }
    case 'this_month': return { start: `${ym}-01`, end: today }
    case 'last_month': {
      const prev = shiftMonth(ym, -1)
      return { start: `${prev}-01`, end: `${prev}-${String(daysInMonth(prev)).padStart(2, '0')}` }
    }
    case 'last_30': return { start: addDays(today, -29), end: today }
    case 'last_3_months': return { start: `${shiftMonth(ym, -2)}-01`, end: today }
    case 'this_year': return { start: `${today.slice(0, 4)}-01-01`, end: today }
    case 'all': return { start: TRACKING_START, end: today }
    case 'custom': return { start: today, end: today }
  }
}

/** Reads ?range=…&from=…&to=… (defaults to this month). */
export function rangeFromParams(params: URLSearchParams, fallback: RangePreset = 'this_month'): DateRange {
  const raw = params.get('range')
  const preset = isPreset(raw) ? raw : fallback
  if (preset === 'custom') {
    const today = localDate()
    const valid = (d: string | null) => !!d && /^\d{4}-\d{2}-\d{2}$/.test(d)
    let start = valid(params.get('from')) ? params.get('from')! : today
    let end = valid(params.get('to')) ? params.get('to')! : today
    if (end > today) end = today
    if (start > end) [start, end] = [end, start]
    return { preset, start, end }
  }
  return { preset, ...presetDates(preset) }
}

/** Writes a range into URL params (keeps the other params). */
export function rangeToParams(params: URLSearchParams, range: DateRange): URLSearchParams {
  const next = new URLSearchParams(params)
  next.set('range', range.preset)
  if (range.preset === 'custom') { next.set('from', range.start); next.set('to', range.end) }
  else { next.delete('from'); next.delete('to') }
  return next
}

/** "7 Dec 2026", "1 – 7 Dec 2026", "28 Nov – 7 Dec 2026", "1 Oct 2025 – 7 Dec 2026" */
export function fmtRange(start: string, end: string) {
  const d = (iso: string, opts: Intl.DateTimeFormatOptions) => new Date(iso + 'T00:00:00').toLocaleDateString('en-GB', opts)
  if (start === end) return d(end, { day: 'numeric', month: 'short', year: 'numeric' })
  const sameYear = start.slice(0, 4) === end.slice(0, 4)
  const sameMonth = sameYear && start.slice(0, 7) === end.slice(0, 7)
  const first = sameMonth ? d(start, { day: 'numeric' })
    : d(start, sameYear ? { day: 'numeric', month: 'short' } : { day: 'numeric', month: 'short', year: 'numeric' })
  return `${first} – ${d(end, { day: 'numeric', month: 'short', year: 'numeric' })}`
}
