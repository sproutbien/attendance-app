import { errorText } from './errors'
import { supabase } from './supabase'
import type { HolidayChoice } from '../types'
import { isWeeklyOff, localDate } from './calendar'
import type { WeekSchedule } from './calendar'

/**
 * Holidays between two dates: company-wide public holidays, plus each employee's
 * choice holidays (e.g. the Onam date they chose). See migration 027.
 * Each employee's weekly days off other than Sunday (e.g. 2nd Saturday, migration 058)
 * come along too: holidaysFor() and holidayName() treat them as days off.
 */
export type HolidayCalendar = {
  common: Map<string, string>                     // date → name, for everyone
  personal: Map<string, Map<string, string>>      // employee → date → name
  weeklyOff: Map<string, Set<string>>             // employee → their weekly days off
}

export const NO_HOLIDAYS: HolidayCalendar = { common: new Map(), personal: new Map(), weeklyOff: new Map() }

export const WEEKLY_OFF = 'Weekly off'

function datesBetween(start: string, end: string) {
  const out: string[] = []
  for (const d = new Date(start + 'T00:00:00'); localDate(d) <= end; d.setDate(d.getDate() + 1)) out.push(localDate(d))
  return out
}

/** Admins get everyone's choice holidays; employees get their own. */
export async function loadHolidays(start: string, end: string): Promise<{ holidays: HolidayCalendar; error: string | null }> {
  const [pub, choice, week] = await Promise.all([
    supabase.from('public_holidays').select('date, name').gte('date', start).lte('date', end),
    supabase.rpc('choice_holidays_between', { p_from: start, p_to: end }),
    // Admins get everyone's working week; employees their own (migration 058)
    supabase.from('employees').select('id, work_days, saturdays_off'),
  ])
  const personal: HolidayCalendar['personal'] = new Map()
  for (const r of (choice.data ?? []) as { employee_id: string; date: string; name: string }[]) {
    if (!personal.has(r.employee_id)) personal.set(r.employee_id, new Map())
    personal.get(r.employee_id)!.set(r.date, r.name)
  }
  const weeklyOff: HolidayCalendar['weeklyOff'] = new Map()
  const range = datesBetween(start, end)
  for (const e of (week.data ?? []) as ({ id: string } & WeekSchedule)[]) {
    const off = range.filter(d => isWeeklyOff(d, e))
    if (off.length) weeklyOff.set(e.id, new Set(off))
  }
  return {
    holidays: { common: new Map((pub.data ?? []).map(h => [h.date, h.name])), personal, weeklyOff },
    error: errorText(pub.error ?? choice.error ?? week.error) ?? null,
  }
}

/** One employee's days off: public holidays, their own choice dates and their weekly days off. */
export function holidaysFor(h: HolidayCalendar, employeeId: string | undefined): Map<string, string> {
  const own = employeeId ? h.personal.get(employeeId) : undefined
  const off = employeeId ? h.weeklyOff.get(employeeId) : undefined
  if (!own && !off) return h.common
  // A holiday's own name wins over "Weekly off" on the same date
  return new Map([...[...(off ?? [])].map(d => [d, WEEKLY_OFF] as const), ...h.common, ...(own ?? [])])
}

export function holidayName(h: HolidayCalendar, employeeId: string, date: string) {
  return h.common.get(date) ?? h.personal.get(employeeId)?.get(date) ?? (h.weeklyOff.get(employeeId)?.has(date) ? WEEKLY_OFF : undefined)
}

/** A weekly day off that isn't also a public or choice holiday */
export function isWeeklyOffFor(h: HolidayCalendar, employeeId: string, date: string) {
  return !!h.weeklyOff.get(employeeId)?.has(date) && !h.common.has(date) && !h.personal.get(employeeId)?.has(date)
}

/**
 * An employee's dates for a choice holiday right now. Mirrors choice_holiday_on() in migration 027:
 * their own complete choice, else the default dates.
 */
export function effectiveChoice(choice: HolidayChoice, picked: string[]) {
  if (picked.length === choice.pick_count) return { dates: [...picked].sort(), source: 'picked' as const }
  return { dates: choice.dates.filter(d => d.is_default).map(d => d.date), source: 'default' as const }
}

/** "Thu 27 Aug" */
export function fmtHolidayDay(iso: string) {
  return new Date(iso + 'T00:00:00').toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' })
}

/** Downloads holidays as an .ics file the phone's calendar app can import (all-day events). */
export function downloadHolidayCalendar(holidays: { date: string; name: string }[], fileName: string, calendarName: string) {
  const ymd = (d: string) => d.replace(/-/g, '')
  const nextDay = (d: string) => { const x = new Date(`${d}T00:00:00Z`); x.setUTCDate(x.getUTCDate() + 1); return x.toISOString().slice(0, 10) }
  const esc = (t: string) => t.replace(/\\/g, '\\\\').replace(/;/g, '\\;').replace(/,/g, '\\,').replace(/\n/g, '\\n')
  const stamp = new Date().toISOString().replace(/[-:]/g, '').slice(0, 15) + 'Z'
  const lines = [
    'BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//Sproutbien//Holidays//EN', 'CALSCALE:GREGORIAN', `X-WR-CALNAME:${esc(calendarName)}`,
    ...holidays.flatMap(h => [
      'BEGIN:VEVENT',
      `UID:holiday-${ymd(h.date)}-${esc(h.name).replace(/[^A-Za-z0-9]/g, '')}@sproutbien`,
      `DTSTAMP:${stamp}`,
      `DTSTART;VALUE=DATE:${ymd(h.date)}`,
      `DTEND;VALUE=DATE:${ymd(nextDay(h.date))}`,
      `SUMMARY:${esc(h.name)}`,
      'TRANSP:TRANSPARENT',
      'END:VEVENT',
    ]),
    'END:VCALENDAR',
  ]
  const url = URL.createObjectURL(new Blob([lines.join('\r\n')], { type: 'text/calendar;charset=utf-8' }))
  const a = document.createElement('a')
  a.href = url
  a.download = fileName
  document.body.appendChild(a)
  a.click()
  a.remove()
  setTimeout(() => URL.revokeObjectURL(url), 1000)
}
