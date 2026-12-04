import { localDate } from './calendar'
import { at, minutesOf, relMin } from './shifts'
import type { Shift } from '../types'

// Must match check_attendance_correction() in migration 013
export const CORRECTION_WINDOW_DAYS = 7

/** Oldest date a correction can be requested for (today counts as day 1). */
export function oldestCorrectableDate() {
  const d = new Date()
  d.setDate(d.getDate() - (CORRECTION_WINDOW_DAYS - 1))
  return localDate(d)
}

export function isCorrectable(date: string) {
  return date >= oldestCorrectableDate() && date <= localDate()
}

/** ISO timestamp → "HH:MM" in local time, for <input type="time"> */
export function toTimeInput(iso: string | null | undefined) {
  if (!iso) return ''
  const d = new Date(iso)
  return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`
}

/** "YYYY-MM-DD" + "HH:MM" (local) → ISO timestamp, or null when the time is empty */
export function fromTimeInput(date: string, time: string) {
  return time ? new Date(`${date}T${time}:00`).toISOString() : null
}

/**
 * Check-in / check-out times for the attendance day `date` (migrations 056, 057).
 * The check-in sits on the shift that starts that day: from 6 hours before its start to 18 hours after,
 * so a night shift's 12:30 AM late check-in is the next morning. The check-out is the first time after
 * the check-in: 6:00 AM after a 10:00 PM check-in is the next morning, even when the person's shift for
 * that day was a day shift (shifts can only be assigned from today on, so past nights may show the old one).
 */
export function shiftTimes(date: string, checkIn: string, checkOut: string, shift?: Pick<Shift, 'start_time'> | null) {
  const place = (time: string) => {
    if (!time) return null
    if (!shift) return new Date(`${date}T${time}:00`)
    const d = at(date, shift.start_time)
    d.setMinutes(d.getMinutes() + relMin(minutesOf(time), shift.start_time))
    return d
  }
  const inAt = place(checkIn)
  let outAt = place(checkOut)
  if (inAt && checkOut) {
    // The first moment at that clock time after the check-in
    outAt = new Date(inAt)
    outAt.setHours(0, minutesOf(checkOut), 0, 0)
    if (outAt <= inAt) outAt.setDate(outAt.getDate() + 1)
  }
  return { checkIn: inAt?.toISOString() ?? null, checkOut: outAt?.toISOString() ?? null }
}

/** "9:32 AM", or "—" */
export function fmtClockTime(iso: string | null | undefined) {
  return iso ? new Date(iso).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' }) : '—'
}
