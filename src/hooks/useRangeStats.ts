import { useEffect, useMemo, useState } from 'react'
import { errorText } from '../lib/errors'
import { fetchAll, supabase } from '../lib/supabase'
import { localDate } from '../lib/calendar'
import { holidaysFor, loadHolidays } from '../lib/holidays'
import type { HolidayCalendar } from '../lib/holidays'
import { computeRangeStats } from '../lib/stats'
import type { MonthStats } from '../lib/stats'
import type { AttendanceRecord, Employee, EmployeeShift, LeaveRequest, Shift } from '../types'

type Raw = {
  start: string
  end: string
  records: AttendanceRecord[]
  holidays: HolidayCalendar
  leaves: LeaveRequest[]
  shifts: Shift[]
  assignments: EmployeeShift[]
  changes: { employee_id: string; date: string; shift_id: string }[]
}

function groupByEmployee<T extends { employee_id: string }>(rows: T[]) {
  const map = new Map<string, T[]>()
  for (const r of rows) {
    if (!map.has(r.employee_id)) map.set(r.employee_id, [])
    map.get(r.employee_id)!.push(r)
  }
  return map
}

/**
 * Admin: each employee's attendance statistics between two dates (both included),
 * worked out the same way as the Statistics and Team Stats screens.
 */
export function useRangeStats(start: string, end: string, employees: Pick<Employee, 'id' | 'joining_date' | 'last_working_day'>[]) {
  const [raw, setRaw] = useState<Raw | null>(null)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let cancelled = false
    setError(null)
    Promise.all([
      fetchAll<AttendanceRecord>((from, to) =>
        supabase.from('attendance_records').select('*').gte('date', start).lte('date', end).order('id').range(from, to)),
      loadHolidays(start, end),
      fetchAll<LeaveRequest>((from, to) =>
        supabase.from('leave_requests').select('*').eq('status', 'approved').lte('start_date', end).gte('end_date', start)
          .order('id').range(from, to)),
      supabase.from('shifts').select('*'),
      supabase.from('employee_shifts').select('employee_id, effective_from, shift_id').order('effective_from'),
      supabase.from('shift_changes').select('employee_id, date, shift_id').eq('status', 'approved').gte('date', start).lte('date', end),
    ]).then(([rec, hol, lv, sh, asg, chg]) => {
      if (cancelled) return
      const err = errorText(rec.error ?? lv.error ?? sh.error ?? asg.error ?? chg.error) ?? hol.error
      if (err) { setError(err); return }
      setRaw({
        start, end,
        records: rec.data ?? [], holidays: hol.holidays, leaves: lv.data ?? [],
        shifts: sh.data ?? [], assignments: (asg.data ?? []) as EmployeeShift[], changes: chg.data ?? [],
      })
    })
    return () => { cancelled = true }
  }, [start, end])

  const loading = !error && (!raw || raw.start !== start || raw.end !== end)

  const stats = useMemo(() => {
    if (!raw) return null
    const today = localDate()
    const recs = groupByEmployee(raw.records), leaves = groupByEmployee(raw.leaves)
    const asg = groupByEmployee(raw.assignments), chg = groupByEmployee(raw.changes)
    const out = new Map<string, MonthStats>()
    for (const e of employees) {
      out.set(e.id, computeRangeStats(raw.start, raw.end, {
        records: recs.get(e.id) ?? [], holidays: new Set(holidaysFor(raw.holidays, e.id).keys()), leaves: leaves.get(e.id) ?? [],
        shifts: raw.shifts, assignments: asg.get(e.id) ?? [], changes: chg.get(e.id) ?? [],
        activeFrom: e.joining_date, activeTo: e.last_working_day,
      }, today))
    }
    return out
  }, [raw, employees])

  return { stats: loading ? null : stats, loading, error }
}
