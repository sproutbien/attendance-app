import { isSunday } from './calendar'
import { fmtClockTime } from './corrections'
import { BLOCKED_STATUSES, fmtDate } from './employees'
import { holidayName } from './holidays'
import type { TeamNow } from '../hooks/useTeamNow'
import type { Employee } from '../types'

export type TodayTone = 'in' | 'late' | 'leave' | 'off' | 'out'

export const TODAY_TONES: Record<TodayTone, { bg: string; text: string; dot: string }> = {
  in:    { bg: '#dcfce7', text: '#166534', dot: '#16a34a' },
  late:  { bg: '#ffedd5', text: '#9a3412', dot: '#ea580c' },
  leave: { bg: '#dbeafe', text: '#1e40af', dot: '#2563eb' },
  off:   { bg: '#f1f5f9', text: '#475569', dot: '#94a3b8' },
  out:   { bg: '#f8fafc', text: '#475569', dot: '#cbd5e1' },
}

/** Where someone is today: checked in (on time / late), on leave, off, or not in yet. Null for former staff. */
export function todayStatus(
  e: Pick<Employee, 'id' | 'status' | 'joining_date'>,
  now: TeamNow | null,
): { label: string; tone: TodayTone } | null {
  if (!now || BLOCKED_STATUSES.includes(e.status)) return null
  const { today } = now
  if (e.joining_date && e.joining_date > today) return { label: `Joins ${fmtDate(e.joining_date)}`, tone: 'off' }

  const rec = now.checkedIn.get(e.id)
  if (rec?.check_in_time) {
    return rec.status === 'late'
      ? { label: `Late · ${fmtClockTime(rec.check_in_time)}`, tone: 'late' }
      : { label: `In · ${fmtClockTime(rec.check_in_time)}`, tone: 'in' }
  }

  const leave = now.leaves.find(l => l.employee_id === e.id && l.start_date <= today && l.end_date >= today)
  if (leave) {
    const what = leave.duration === 'half' ? 'Half-day leave' : 'On leave'
    return { label: leave.status === 'pending' ? `${what} (pending)` : what, tone: 'leave' }
  }

  const holiday = holidayName(now.holidays, e.id, today)
  if (holiday || isSunday(today)) return { label: holiday ?? 'Sunday off', tone: 'off' }

  return { label: 'Not checked in', tone: 'out' }
}
