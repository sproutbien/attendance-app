import { friendlyError, errorText } from '../lib/errors'
import { useCallback, useEffect, useRef, useState } from 'react'
import { supabase } from '../lib/supabase'
import type { AttendanceRecord, Shift } from '../types'
import { useAuth } from '../contexts/AuthContext'
import { totalBreakSeconds } from '../lib/breaks'
import { currentYearMonth, daysInMonth, localDate } from '../lib/calendar'
import { addDays } from '../lib/leave'
import { isOvernight, onShift } from '../lib/shifts'

// Present / late / automatic morning half day is worked out by the server from
// the employee's shift when check_in_time is first set (migrations 020, 056).

/** How long after a night shift's end an open check-in can still be checked out on that shift. */
const NIGHT_CHECKOUT_GRACE_MS = 4 * 3600_000

/**
 * The attendance day "today" belongs to. Normally the local calendar date. A night shift belongs to
 * the day it starts, so after midnight it's still yesterday while they're checked in on last night's
 * shift (until 4 hours after it ends), or before that shift ends if they haven't checked in on it yet.
 */
async function resolveWorkDate(employeeId: string): Promise<string> {
  const today = localDate()
  const yesterday = addDays(today, -1)
  const [{ data: shift }, { data: rec }] = await Promise.all([
    supabase.rpc('shift_for', { p_employee: employeeId, p_date: yesterday }),
    supabase.from('attendance_records').select('check_in_time, check_out_time')
      .eq('employee_id', employeeId).eq('date', yesterday).maybeSingle(),
  ])
  const s = shift as Shift | null
  if (!s?.start_time || !isOvernight(s)) return today
  const end = onShift(yesterday, s, s.end_time).getTime()
  const now = Date.now()
  const open = !!rec?.check_in_time && !rec.check_out_time
  if (open && now < end + NIGHT_CHECKOUT_GRACE_MS) return yesterday
  if (!rec?.check_in_time && now < end) return yesterday
  return today
}

/** Today's record plus every record in `yearMonth` ("YYYY-MM", defaults to this month). */
export function useAttendance(yearMonth = currentYearMonth()) {
  const { employee } = useAuth()
  const [todayRecord, setTodayRecord] = useState<AttendanceRecord | null | undefined>(undefined)
  const [monthRecords, setMonthRecords] = useState<AttendanceRecord[]>([])
  const [isSubmitting, setIsSubmitting] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const checkingIn = useRef(false)  // blocks a double-tap from inserting twice
  // The attendance day check-in / check-out go to (a night shift's day after midnight: see resolveWorkDate)
  const [workDate, setWorkDate] = useState(localDate)
  const workDateRef = useRef(workDate)

  const fetchToday = useCallback(async () => {
    if (!employee) return
    const date = await resolveWorkDate(employee.id).catch(() => localDate())
    workDateRef.current = date
    setWorkDate(date)
    const { data } = await supabase
      .from('attendance_records')
      .select('*')
      .eq('employee_id', employee.id)
      .eq('date', date)
      .maybeSingle()
    setTodayRecord(data ?? null)
  }, [employee])

  // Which day "today" is can change while the page stays open (midnight, a night shift ending)
  useEffect(() => {
    const onVisible = () => { if (document.visibilityState === 'visible') fetchToday() }
    const id = setInterval(onVisible, 5 * 60_000)
    document.addEventListener('visibilitychange', onVisible)
    return () => { clearInterval(id); document.removeEventListener('visibilitychange', onVisible) }
  }, [fetchToday])

  const fetchMonth = useCallback(async () => {
    if (!employee) return
    const { data } = await supabase
      .from('attendance_records')
      .select('*')
      .eq('employee_id', employee.id)
      .gte('date', `${yearMonth}-01`)
      .lte('date', `${yearMonth}-${String(daysInMonth(yearMonth)).padStart(2, '0')}`)
      .order('date', { ascending: false })
    setMonthRecords(data ?? [])
  }, [employee, yearMonth])

  useEffect(() => {
    fetchToday()
    fetchMonth()
  }, [fetchToday, fetchMonth])

  /**
   * `extra`: the check-in selfie or why there isn't one (migration 032), and the
   * location reading or why there isn't one (migration 037).
   */
  async function checkIn(extra?: Partial<AttendanceRecord>) {
    if (!employee || checkingIn.current) return { record: null, error: null }
    checkingIn.current = true
    setIsSubmitting(true)
    setError(null)
    const fields = { check_in_time: new Date().toISOString(), ...extra }

    // A row for today may already exist (approved leave, admin entry, another tab),
    // so fill that row in instead of inserting a duplicate.
    const fillExisting = async () => {
      const { data: existing, error } = await supabase
        .from('attendance_records')
        .select('*')
        .eq('employee_id', employee.id)
        .eq('date', workDateRef.current)
        .maybeSingle()
      if (error || !existing) return { data: existing, error }
      if (existing.check_in_time) return { data: existing, error: null }
      return supabase
        .from('attendance_records')
        .update(fields)
        .eq('id', existing.id)
        .select()
        .single()
    }

    let result = await fillExisting()
    if (!result.error && !result.data) {
      result = await supabase
        .from('attendance_records')
        .insert({ employee_id: employee.id, date: workDateRef.current, ...fields })
        .select()
        .single()
      // Lost a race with another insert for today — use that row instead
      if (result.error?.code === '23505') result = await fillExisting()
    }

    if (result.error) setError(friendlyError(result.error))
    else {
      setTodayRecord(result.data)
      await fetchMonth()
    }
    checkingIn.current = false
    setIsSubmitting(false)
    return { record: (result.data ?? null) as AttendanceRecord | null, error: errorText(result.error) ?? null }
  }

  async function updateToday(changes: Partial<AttendanceRecord>) {
    if (!employee || !todayRecord) return
    setIsSubmitting(true)
    setError(null)
    const { data, error } = await supabase
      .from('attendance_records')
      .update(changes)
      .eq('id', todayRecord.id)
      .select()
      .single()
    if (error) setError(friendlyError(error))
    else {
      setTodayRecord(data)
      await fetchMonth()
    }
    setIsSubmitting(false)
  }

  // Folds a running break into break_seconds and clears break_started_at
  function endBreakChanges(now: Date): Partial<AttendanceRecord> {
    if (!todayRecord?.break_started_at) return {}
    return {
      break_started_at: null,
      break_seconds: totalBreakSeconds(todayRecord, now.getTime()),
    }
  }

  /** `at` back-dates the check-out, e.g. to the shift's split for an afternoon half day. */
  function checkOut(at = new Date()) {
    return updateToday({ ...endBreakChanges(at), check_out_time: at.toISOString() })
  }

  function pauseBreak() {
    if (todayRecord?.break_started_at) return Promise.resolve()
    return updateToday({ break_started_at: new Date().toISOString() })
  }

  function resumeBreak() {
    return updateToday(endBreakChanges(new Date()))
  }

  return { todayRecord, workDate, monthRecords, isSubmitting, error, checkIn, checkOut, pauseBreak, resumeBreak }
}
