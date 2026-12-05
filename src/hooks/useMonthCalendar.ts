import { friendlyError } from '../lib/errors'
import { useCallback, useEffect, useMemo, useState } from 'react'
import { fetchAll, supabase } from '../lib/supabase'
import type { AttendanceRecord, HalfDaySession } from '../types'
import { daysInMonth, localDate, monthDates, resolveMark } from '../lib/calendar'
import type { DayMark } from '../lib/calendar'
import { NO_HOLIDAYS, holidayName, holidaysFor, isWeeklyOffFor, loadHolidays } from '../lib/holidays'
import type { HolidayCalendar } from '../lib/holidays'

type MonthData = {
  holidays: HolidayCalendar                                            // public + each employee's choice holidays
  attendance: Map<string, Map<string, AttendanceRecord['status']>>    // employee → date → status
  leave: Map<string, Map<string, 'approved' | 'pending'>>             // employee → date → status (full days, and pending half days)
  halfDay: Map<string, Map<string, HalfDaySession>>                   // employee → date → approved half-day session
}

const EMPTY: MonthData = { holidays: NO_HOLIDAYS, attendance: new Map(), leave: new Map(), halfDay: new Map() }

/**
 * Holidays, attendance and leave for one month.
 * Pass employeeId to limit to one employee; omit it (admin) for everyone RLS allows.
 */
export function useMonthCalendar(yearMonth: string, employeeId?: string) {
  const [data, setData] = useState<MonthData>(EMPTY)
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let cancelled = false

    async function load() {
      setLoading(true)
      setError(null)

      const start = `${yearMonth}-01`
      const end = `${yearMonth}-${String(daysInMonth(yearMonth)).padStart(2, '0')}`

      const attendancePage = (from: number, to: number) => {
        let q = supabase
          .from('attendance_records')
          .select('employee_id, date, status, half_day_session')
          .gte('date', start)
          .lte('date', end)
        if (employeeId) q = q.eq('employee_id', employeeId)
        return q.order('id').range(from, to)
      }
      let leaveQuery = supabase
        .from('leave_requests')
        .select('employee_id, start_date, end_date, status, duration, half_day_session')
        .in('status', ['approved', 'pending'])
        .lte('start_date', end)
        .gte('end_date', start)
      if (employeeId) {
        leaveQuery = leaveQuery.eq('employee_id', employeeId)
      }

      const [
        { holidays, error: holErr },
        { data: records, error: recErr },
        { data: leaves, error: leaveErr },
      ] = await Promise.all([
        loadHolidays(start, end),
        fetchAll(attendancePage),
        leaveQuery,
      ])

      if (cancelled) return
      if (holErr || recErr || leaveErr) {
        setError(holErr ?? friendlyError(recErr ?? leaveErr))
        setLoading(false)
        return
      }

      const attendance: MonthData['attendance'] = new Map()
      for (const r of records ?? []) {
        if (!attendance.has(r.employee_id)) attendance.set(r.employee_id, new Map())
        attendance.get(r.employee_id)!.set(r.date, r.status)
      }

      const leave: MonthData['leave'] = new Map()
      const halfDay: MonthData['halfDay'] = new Map()
      const dates = monthDates(yearMonth)
      for (const l of leaves ?? []) {
        if (l.duration === 'half' && l.status === 'approved') {
          if (!halfDay.has(l.employee_id)) halfDay.set(l.employee_id, new Map())
          halfDay.get(l.employee_id)!.set(l.start_date, l.half_day_session as HalfDaySession)
          continue
        }
        if (!leave.has(l.employee_id)) leave.set(l.employee_id, new Map())
        const byDate = leave.get(l.employee_id)!
        for (const d of dates) {
          if (d < l.start_date || d > l.end_date) continue
          // Approved wins if an approved and a pending request overlap
          if (byDate.get(d) !== 'approved') byDate.set(d, l.status as 'approved' | 'pending')
        }
      }

      // Late check-ins (after the shift's half-day time) become half days with no leave request behind them
      for (const r of records ?? []) {
        if (!r.half_day_session) continue
        if (!halfDay.has(r.employee_id)) halfDay.set(r.employee_id, new Map())
        halfDay.get(r.employee_id)!.set(r.date, r.half_day_session as HalfDaySession)
      }

      setData({
        holidays,
        attendance,
        leave,
        halfDay,
      })
      setLoading(false)
    }

    load()
    return () => { cancelled = true }
  }, [yearMonth, employeeId])

  const markFor = useCallback((empId: string, date: string): DayMark => {
    const weeklyOff = isWeeklyOffFor(data.holidays, empId, date)
    return resolveMark(date, localDate(), {
    holiday: !weeklyOff && holidayName(data.holidays, empId, date) !== undefined,
    weeklyOff,
    choice: !data.holidays.common.has(date),
    attendance: data.attendance.get(empId)?.get(date),
    leave: data.leave.get(empId)?.get(date),
    halfDay: data.halfDay.get(empId)?.has(date),
    })
  }, [data])

  const statusFor = useCallback(
    (empId: string, date: string) => data.attendance.get(empId)?.get(date),
    [data],
  )

  /** An employee's holiday on a date (public or their choice), if any */
  const holidayFor = useCallback((empId: string, date: string) => holidayName(data.holidays, empId, date), [data])

  // One employee: their holidays (public + their own choice dates). Everyone: public holidays only.
  const holidays = useMemo(() => employeeId ? holidaysFor(data.holidays, employeeId) : data.holidays.common, [data, employeeId])

  /** True when an employee's holiday on a date is their choice holiday, not a public one */
  const isChoiceHoliday = useCallback((date: string) => !data.holidays.common.has(date), [data])

  /** One of the employee's weekly days off (e.g. 2nd Saturday), not also a holiday */
  const isWeeklyOff = useCallback((empId: string, date: string) => isWeeklyOffFor(data.holidays, empId, date), [data])

  return { holidays, holidayFor, isChoiceHoliday, isWeeklyOff, leave: data.leave, halfDay: data.halfDay, markFor, statusFor, loading, error }
}
