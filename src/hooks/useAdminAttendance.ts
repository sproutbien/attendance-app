import { friendlyError } from '../lib/errors'
import { useEffect, useState } from 'react'
import { supabase } from '../lib/supabase'
import { TRACKED_STATUSES } from '../lib/employees'
import { fetchSuperadminIds } from '../lib/superadmins'
import type { Employee, AttendanceRecord } from '../types'

export type AdminAttendanceRow = {
  employee: Pick<Employee, 'id' | 'full_name' | 'department' | 'photo_path'>
  record: AttendanceRecord | null
  effectiveStatus: AttendanceRecord['status']
}

export function useAdminAttendance(selectedDate: string) {
  const [rows, setRows] = useState<AdminAttendanceRow[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let cancelled = false

    async function fetch() {
      setLoading(true)
      setError(null)

      const [{ data: employees, error: empErr }, { data: records, error: recErr }, superadmins] = await Promise.all([
        supabase
          .from('employees')
          .select('id, full_name, department, photo_path, status, joining_date, role')
          .in('status', TRACKED_STATUSES)
          .order('full_name'),
        supabase
          .from('attendance_records')
          .select('*')
          .eq('date', selectedDate),
        fetchSuperadminIds(),
      ])

      if (cancelled) return

      if (empErr || recErr) {
        setError(friendlyError(empErr ?? recErr))
        setLoading(false)
        return
      }

      const recordMap = new Map((records ?? []).map(r => [r.employee_id, r]))

      // People who haven't joined yet aren't expected in; admins and the superadmin don't check in
      const joined = (employees ?? []).filter(e => (!e.joining_date || e.joining_date <= selectedDate) && e.role !== 'admin' && !superadmins.has(e.id))
      const combined: AdminAttendanceRow[] = joined.map(({ status, joining_date: _joining, role: _role, ...emp }) => {
        const record = recordMap.get(emp.id) ?? null
        return {
          employee: emp,
          record,
          // Staff on long leave aren't marked absent
          effectiveStatus: record?.status ?? (status === 'on_long_leave' ? 'on_leave' : 'absent'),
        }
      })

      setRows(combined)
      setLoading(false)
    }

    fetch()
    return () => { cancelled = true }
  }, [selectedDate])

  return { rows, loading, error }
}
