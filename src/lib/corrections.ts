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
 * A check-in / check-out time on the shift that starts on `date` (migration 056): from 6 hours
 * before the start to 18 hours after it, so a night shift's 6:00 AM check-out is the next morning.
 * Without the shift, a check-out at or before the check-in is taken as the next day.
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
  const outAt = place(checkOut)
  if (!shift && inAt && outAt && outAt <= inAt) outAt.setDate(outAt.getDate() + 1)
  return { checkIn: inAt?.toISOString() ?? null, checkOut: outAt?.toISOString() ?? null }
}

/** "9:32 AM", or "—" */
export function fmtClockTime(iso: string | null | undefined) {
  return iso ? new Date(iso).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' }) : '—'
}
