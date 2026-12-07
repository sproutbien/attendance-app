import type { AttendanceRecord } from '../types'
import { DEMO_HISTORY_MONTHS } from './demo'

// ── Date helpers (local time, "YYYY-MM" / "YYYY-MM-DD" strings) ──

/**
 * First day attendance is tracked (data was reset before this). Earlier days with no
 * check-in show blank instead of Absent and don't count as absent in reports.
 * The demo's history rolls with the calendar, so it starts N months back.
 */
export const TRACKING_START = DEMO_HISTORY_MONTHS > 0 ? demoTrackingStart(DEMO_HISTORY_MONTHS) : '2026-10-01'

function demoTrackingStart(months: number) {
  const d = new Date()
  const first = new Date(d.getFullYear(), d.getMonth() - months, 1)
  return `${first.getFullYear()}-${String(first.getMonth() + 1).padStart(2, '0')}-01`
}

export function localDate(d = new Date()) {
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`
}

export function currentYearMonth() {
  return localDate().slice(0, 7)
}

export function daysInMonth(yearMonth: string) {
  const [year, month] = yearMonth.split('-').map(Number)
  return new Date(year, month, 0).getDate()
}

export function monthDates(yearMonth: string): string[] {
  return Array.from({ length: daysInMonth(yearMonth) }, (_, i) => `${yearMonth}-${String(i + 1).padStart(2, '0')}`)
}

/** Every date from start to end, both included. */
export function datesBetween(start: string, end: string): string[] {
  const out: string[] = []
  for (const d = new Date(start + 'T00:00:00'); localDate(d) <= end; d.setDate(d.getDate() + 1)) out.push(localDate(d))
  return out
}

export function weekday(date: string) {
  return new Date(date + 'T00:00:00').getDay() // 0 = Sunday
}

export function isSunday(date: string) {
  return weekday(date) === 0
}

// ── Weekly days off (migration 058) ───────────────────────────

/** An employee's working week: 1 = Monday … 6 = Saturday (Sunday is always off). */
export type WeekSchedule = { work_days?: number[] | null; saturdays_off?: number[] | null }

export const DEFAULT_WORK_DAYS = [1, 2, 3, 4, 5, 6]

/** Which Saturday of its month a date is: 1st … 5th */
export function weekOfMonth(date: string) {
  return Math.ceil(Number(date.slice(8)) / 7)
}

/**
 * True on an employee's weekly day off other than Sunday: a weekday they don't
 * work, or one of their Saturdays off (e.g. the 2nd). Mirrors is_weekly_off() in SQL.
 */
export function isWeeklyOff(date: string, s: WeekSchedule | null | undefined) {
  const day = weekday(date)
  if (day === 0 || !s) return false
  if (!(s.work_days ?? DEFAULT_WORK_DAYS).includes(day)) return true
  return day === 6 && (s.saturdays_off ?? []).includes(weekOfMonth(date))
}

/** Short summary, e.g. "Mon–Sat · 2nd & 4th Saturday off" */
export function describeWeek(s: WeekSchedule | null | undefined) {
  const days = [...(s?.work_days ?? DEFAULT_WORK_DAYS)].sort()
  const names = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat']
  const contiguous = days.every((d, i) => i === 0 || d === days[i - 1] + 1)
  const base = days.length > 2 && contiguous ? `${names[days[0]]}–${names[days[days.length - 1]]}` : days.map(d => names[d]).join(', ')
  const sats = days.includes(6) ? [...(s?.saturdays_off ?? [])].sort() : []
  if (!sats.length) return base
  const ord = sats.map(n => `${n}${n === 1 ? 'st' : n === 2 ? 'nd' : n === 3 ? 'rd' : 'th'}`)
  return `${base} · ${ord.length > 1 ? `${ord.slice(0, -1).join(', ')} & ${ord[ord.length - 1]}` : ord[0]} Saturday off`
}

export function shiftMonth(yearMonth: string, delta: number) {
  const [year, month] = yearMonth.split('-').map(Number)
  const d = new Date(year, month - 1 + delta, 1)
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}`
}

export function monthLabel(yearMonth: string) {
  const [year, month] = yearMonth.split('-').map(Number)
  return new Date(year, month - 1, 1).toLocaleDateString([], { month: 'long', year: 'numeric' })
}

/**
 * Days in month minus Sundays minus holidays that don't fall on a Sunday,
 * minus the days everyone takes for choice holidays (e.g. 1 for "Onam: 27 or 28 Aug").
 */
export function suggestedWorkingDays(yearMonth: string, holidayDates: Iterable<string>, choiceDays = 0) {
  const holidays = new Set(holidayDates)
  return monthDates(yearMonth).filter(d => !isSunday(d) && !holidays.has(d)).length - choiceDays
}

// ── Day marks ─────────────────────────────────────────────────

export type DayMark = 'holiday' | 'choice_holiday' | 'leave' | 'half_leave' | 'leave_pending' | 'present' | 'late' | 'absent' | 'sunday' | 'weekly_off' | 'none'

export const MARK_STYLES: Record<DayMark, { bg: string; text: string; border?: string; code: string; label: string }> = {
  holiday:       { bg: '#2563eb', text: '#fff',    code: 'H',  label: 'Public holiday' },
  choice_holiday: { bg: '#0d9488', text: '#fff',   code: 'CH', label: 'Choice holiday' },
  leave:         { bg: '#dc2626', text: '#fff',    code: 'LV', label: 'Leave' },
  half_leave:    { bg: '#fecaca', text: '#991b1b', code: 'HD', label: 'Half-day leave' },
  leave_pending: { bg: '#fee2e2', text: '#b91c1c', border: '1px dashed #dc2626', code: 'LV', label: 'Leave (pending)' },
  present:       { bg: '#dcfce7', text: '#166534', code: 'P',  label: 'Present' },
  late:          { bg: '#fef3c7', text: '#92400e', code: 'L',  label: 'Late' },
  absent:        { bg: '#e2e8f0', text: '#475569', code: 'A',  label: 'Absent' },
  sunday:        { bg: '#f8fafc', text: '#cbd5e1', code: 'S',  label: 'Sunday' },
  weekly_off:    { bg: '#f8fafc', text: '#94a3b8', code: 'WO', label: 'Weekly off' },
  none:          { bg: 'transparent', text: '#cbd5e1', code: '', label: '' },
}

/**
 * What a single employee-day shows. Precedence:
 * holiday → approved half-day leave → approved leave → pending leave → present/late/absent record → Sunday → weekly off → absent (past working days since TRACKING_START only)
 */
export function resolveMark(
  date: string,
  today: string,
  opts: {
    holiday: boolean
    choice?: boolean    // the holiday is the employee's choice holiday, not a public one
    attendance?: AttendanceRecord['status']
    leave?: 'approved' | 'pending'
    halfDay?: boolean   // approved half-day leave on this date
    weeklyOff?: boolean // one of the employee's weekly days off (e.g. 2nd Saturday)
  },
): DayMark {
  if (opts.holiday) return opts.choice ? 'choice_holiday' : 'holiday'
  if (opts.halfDay) return 'half_leave'
  if (opts.leave === 'approved' || opts.attendance === 'on_leave') return 'leave'
  if (opts.leave === 'pending') return 'leave_pending'
  if (opts.attendance === 'present') return 'present'
  if (opts.attendance === 'late') return 'late'
  if (opts.attendance === 'absent') return 'absent'
  if (isSunday(date)) return 'sunday'
  if (opts.weeklyOff) return 'weekly_off'
  if (date < today && date >= TRACKING_START) return 'absent'
  return 'none'
}
