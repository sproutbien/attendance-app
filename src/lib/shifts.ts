import type { HalfDaySession, Shift } from '../types'

// Shift time helpers. Times are "HH:MM[:SS]" strings in local (IST) time.

/** The original fixed rules — used only until the employee's real shift has loaded. */
export const FALLBACK_SHIFT: Shift = {
  id: '', name: 'General', is_default: true,
  start_time: '09:30:00', end_time: '17:30:00', late_after: '09:40:00', half_day_after: '11:30:00', split_time: '13:30:00', min_break_minutes: 40,
}

/** Minutes since midnight. */
export function minutesOf(time: string) {
  const [h, m] = time.split(':').map(Number)
  return h * 60 + m
}

/** That time on a local calendar date ("YYYY-MM-DD"). */
export function at(date: string, time: string) {
  const d = new Date(date + 'T00:00:00')
  d.setHours(0, minutesOf(time), 0, 0)
  return d
}

/** "13:30:00" → "1:30 PM" */
export function fmtClock(time: string) {
  const m = minutesOf(time)
  const h = Math.floor(m / 60)
  return `${h % 12 || 12}:${String(m % 60).padStart(2, '0')} ${h < 12 ? 'AM' : 'PM'}`
}

/** "9:30 AM – 5:30 PM"; a night shift says where it ends: "10:00 PM – 6:00 AM (next day)" */
export function shiftHours(s: Shift) {
  return `${fmtClock(s.start_time)} – ${fmtClock(s.end_time)}${isOvernight(s) ? ' (next day)' : ''}`
}

/** "Morning (9:30 AM – 1:30 PM)" */
export function sessionLabel(s: Shift, session: HalfDaySession) {
  return session === 'morning'
    ? `Morning (${fmtClock(s.start_time)} – ${fmtClock(s.split_time)})`
    : `Afternoon (${fmtClock(s.split_time)} – ${fmtClock(s.end_time)})`
}

/** "HH:MM" for <input type="time"> */
export function toInput(time: string) {
  return time.slice(0, 5)
}

// ── Night shifts (migration 056) ─────────────────────────────
// A shift may end the next morning (end before start, e.g. 10 PM – 6 AM). Rules measure time from the
// shift's start, and a shift belongs to the calendar day it starts on. Must match migration 056.

/** Minutes from the shift start to `time`, going forward (0–1439): 1:00 AM on a 10 PM shift → 180. */
export function offsetMin(time: string, start: string) {
  return ((minutesOf(time) - minutesOf(start)) % 1440 + 1440) % 1440
}

/** Minutes from the shift start to a minute of the day, -360 (6 h early) to 1079 (18 h later). */
export function relMin(minuteOfDay: number, start: string) {
  return ((minuteOfDay - minutesOf(start) + 360) % 1440 + 1440) % 1440 - 360
}

/** True when the shift ends the next morning. */
export function isOvernight(s: Pick<Shift, 'start_time' | 'end_time'>) {
  return minutesOf(s.end_time) <= minutesOf(s.start_time)
}

/** Length of the shift in minutes. */
export function shiftMinutes(s: Pick<Shift, 'start_time' | 'end_time'>) {
  return offsetMin(s.end_time, s.start_time) || 1440
}

/** When a shift time happens on the shift that starts on `date`: the split of a 10 PM shift is the next day. */
export function onShift(date: string, s: Pick<Shift, 'start_time'>, time: string) {
  const d = at(date, s.start_time)
  d.setMinutes(d.getMinutes() + offsetMin(time, s.start_time))
  return d
}

/** "HH:MM" plus minutes, wrapping past midnight. */
export function addMinutesToTime(time: string, minutes: number) {
  const m = ((minutesOf(time) + minutes) % 1440 + 1440) % 1440
  return `${String(Math.floor(m / 60)).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`
}

/** Shift times in order through the shift (may cross midnight). Must match shifts_times_in_order. */
export function shiftTimesInOrder(f: Pick<Shift, 'start_time' | 'late_after' | 'half_day_after' | 'split_time' | 'end_time'>) {
  const o = (t: string) => offsetMin(t, f.start_time)
  return minutesOf(f.end_time) !== minutesOf(f.start_time)
    && o(f.late_after) <= o(f.half_day_after) && o(f.half_day_after) <= o(f.split_time)
    && o(f.split_time) > 0 && o(f.split_time) < o(f.end_time)
    && o(f.half_day_after) < 18 * 60
}
