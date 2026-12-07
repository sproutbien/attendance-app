import { useEffect, useRef, useState } from 'react'
import { Link } from 'react-router-dom'
import { ChartColumn, UserRound, X } from 'lucide-react'
import { useMonthCalendar } from '../../hooks/useMonthCalendar'
import { useLeaveBalances } from '../../hooks/useLeaveBalances'
import { localDate } from '../../lib/calendar'
import { fmtRange } from '../../lib/dateRange'
import { fmtPhone } from '../../lib/employees'
import { LEAVE_TYPE_LABELS } from '../../lib/leave'
import { fmtDays, fmtMinutes, fmtPct } from '../../lib/stats'
import type { MonthStats } from '../../lib/stats'
import { TODAY_TONES } from '../../lib/todayStatus'
import type { TodayTone } from '../../lib/todayStatus'
import { CalendarLegend, MonthGrid, MonthPicker } from '../MonthCalendar'
import EmployeeAvatar from './EmployeeAvatar'
import StatusBadge from './StatusBadge'
import type { Employee, LeaveTypeCode, Shift } from '../../types'

const BAR_COLORS: Partial<Record<LeaveTypeCode, string>> = { casual: '#16a34a', sick: '#2563eb', earned: '#7c3aed' }

/** Admin Employees page: a side panel with one person's details, their calendar and leave, for the chosen dates. */
export default function EmployeePreview({ employee: e, manager, shift, today, stats, range, onClose }: {
  employee: Employee
  manager: Employee | null
  shift: Shift | null
  today: { label: string; tone: TodayTone } | null
  stats: MonthStats | null           // for the chosen dates; null while loading
  range: { start: string; end: string }
  onClose: () => void
}) {
  const [yearMonth, setYearMonth] = useState(range.end.slice(0, 7))
  useEffect(() => { setYearMonth(range.end.slice(0, 7)) }, [range.end, e.id])
  const calendar = useMonthCalendar(yearMonth, e.id)
  const balances = useLeaveBalances(e.id)
  const closeRef = useRef<HTMLButtonElement>(null)

  useEffect(() => {
    closeRef.current?.focus()
    const onKey = (ev: KeyboardEvent) => { if (ev.key === 'Escape') onClose() }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [onClose])

  const tone = today ? TODAY_TONES[today.tone] : null
  const leaveTaken = stats ? (Object.entries(stats.leaveByType) as [LeaveTypeCode, number][]).filter(([, n]) => n > 0) : []

  return (
    <div className="emp-preview-backdrop" onClick={ev => { if (ev.target === ev.currentTarget) onClose() }}>
      <aside className="emp-preview" role="dialog" aria-modal="true" aria-label={`${e.full_name} — preview`}>
        {/* Header */}
        <div style={{ display: 'flex', gap: '0.875rem', alignItems: 'flex-start' }}>
          <EmployeeAvatar employee={e} size={56} />
          <div style={{ flex: 1, minWidth: 0 }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: '0.5rem', flexWrap: 'wrap' }}>
              <h2 style={{ margin: 0, fontSize: '1.1875rem', fontWeight: 700, color: '#0f172a' }}>{e.full_name}</h2>
              <StatusBadge status={e.status} />
            </div>
            <div style={{ fontSize: '0.875rem', color: '#475569', marginTop: 4 }}>
              {[e.designation, e.department, e.employee_code].filter(Boolean).join(' · ')}
            </div>
            <div style={{ fontSize: '0.8125rem', color: '#64748b', marginTop: 2 }}>
              {[shift && `${shift.name} shift`, manager && `reports to ${manager.full_name}`].filter(Boolean).join(' · ') || '—'}
            </div>
            <div style={{ fontSize: '0.8125rem', color: '#64748b', marginTop: 2, wordBreak: 'break-all' }}>
              {e.email}{e.phone && <> · {fmtPhone(e.phone)}</>}
            </div>
          </div>
          <button ref={closeRef} onClick={onClose} aria-label="Close preview" className="emp-preview-close"><X size={18} /></button>
        </div>

        <div style={{ display: 'flex', flexWrap: 'wrap', gap: '0.5rem', alignItems: 'center' }}>
          <Link to={`/admin/employees/${e.id}`} className="emp-preview-btn"><UserRound size={16} /> Full profile</Link>
          <Link to={`/admin/employees/${e.id}/stats`} className="emp-preview-btn is-primary"><ChartColumn size={16} /> Statistics</Link>
          {today && tone && (
            <span style={{ marginLeft: 'auto', padding: '4px 10px', borderRadius: 99, background: tone.bg, color: tone.text, fontSize: '0.8125rem', fontWeight: 600 }}>
              Today: {today.label}
            </span>
          )}
        </div>

        {/* The chosen dates */}
        <section className="emp-preview-card">
          <h3 className="emp-preview-h">{fmtRange(range.start, range.end)}</h3>
          {!stats ? (
            <p style={{ margin: 0, color: '#64748b', fontSize: '0.875rem' }}>Loading…</p>
          ) : stats.workingDays === 0 ? (
            <p style={{ margin: 0, color: '#64748b', fontSize: '0.875rem' }}>No working days in these dates.</p>
          ) : (
            <>
              <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4, minmax(0, 1fr))', gap: '0.5rem' }}>
                <Figure label="Attendance" value={fmtPct(stats.attendanceRate)} sub={`${fmtDays(stats.present)} of ${fmtDays(stats.workingDays - stats.leave)} days`} />
                <Figure label="On time" value={fmtPct(stats.onTimeRate)} sub={`${fmtDays(stats.late)} late`} />
                <Figure label="Leave" value={fmtDays(stats.leave)} sub={stats.leave === 1 ? 'day' : 'days'} />
                <Figure label="Absent" value={fmtDays(stats.absent)} sub={stats.absent === 1 ? 'day' : 'days'} warn={stats.absent > 0} />
              </div>
              <div style={{ display: 'flex', flexWrap: 'wrap', gap: '0.25rem 1rem', marginTop: '0.75rem', fontSize: '0.8125rem', color: '#475569' }}>
                {stats.avgCheckIn != null && <span>Avg check-in <b style={{ color: '#0f172a' }}>{fmtMinutes(stats.avgCheckIn)}</b></span>}
                {stats.avgCheckOut != null && <span>Avg check-out <b style={{ color: '#0f172a' }}>{fmtMinutes(stats.avgCheckOut)}</b></span>}
                {leaveTaken.length > 0 && <span>Leave: {leaveTaken.map(([t, n]) => `${LEAVE_TYPE_LABELS[t]} ${fmtDays(n)}`).join(', ')}</span>}
              </div>
            </>
          )}
        </section>

        {/* Calendar */}
        <section className="emp-preview-card">
          <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: '0.5rem', marginBottom: '0.625rem' }}>
            <h3 className="emp-preview-h" style={{ margin: 0 }}>Calendar</h3>
            <MonthPicker yearMonth={yearMonth} onChange={setYearMonth} max={localDate().slice(0, 7)} compact />
          </div>
          {calendar.error ? (
            <p style={{ margin: 0, color: '#b91c1c', fontSize: '0.875rem' }}>{calendar.error}</p>
          ) : (
            <div style={{ opacity: calendar.loading ? 0.5 : 1 }}>
              <MonthGrid yearMonth={yearMonth} markFor={d => calendar.loading ? 'none' : calendar.markFor(e.id, d)} noteFor={d => calendar.holidayFor(e.id, d)} compact />
            </div>
          )}
          <div style={{ marginTop: '0.625rem' }}>
            <CalendarLegend marks={['present', 'late', 'absent', 'leave', 'half_leave', 'leave_pending', 'holiday', 'weekly_off']} compact />
          </div>
        </section>

        {/* Leave balance */}
        <section className="emp-preview-card">
          <h3 className="emp-preview-h">Leave balance today</h3>
          {balances.loading ? (
            <p style={{ margin: 0, color: '#64748b', fontSize: '0.875rem' }}>Loading…</p>
          ) : (
            <div style={{ display: 'flex', flexDirection: 'column', gap: '0.75rem' }}>
              {balances.balances.filter(b => b.available != null).map(b => {
                const total = b.available! + b.used + b.pending
                const pct = total > 0 ? Math.max(0, Math.min(100, (b.available! / total) * 100)) : 0
                return (
                  <div key={b.leave_type}>
                    <div style={{ display: 'flex', justifyContent: 'space-between', gap: '0.5rem', fontSize: '0.8125rem' }}>
                      <span style={{ color: '#334155' }}>{b.name}</span>
                      <span><b style={{ color: '#0f172a' }}>{fmtDays(b.available!)} left</b>
                        <span style={{ color: '#64748b' }}> · {fmtDays(b.used)} used{b.pending > 0 ? ` · ${fmtDays(b.pending)} pending` : ''}</span></span>
                    </div>
                    <div style={{ height: 8, borderRadius: 4, background: '#e2e8f0', marginTop: 6 }}>
                      <div style={{ width: `${pct}%`, height: 8, borderRadius: 4, background: BAR_COLORS[b.leave_type] ?? '#16a34a' }} />
                    </div>
                  </div>
                )
              })}
              {balances.balances.length === 0 && <p style={{ margin: 0, color: '#64748b', fontSize: '0.875rem' }}>No leave balances.</p>}
            </div>
          )}
        </section>
      </aside>
    </div>
  )
}

function Figure({ label, value, sub, warn = false }: { label: string; value: string; sub: string; warn?: boolean }) {
  return (
    <div style={{ padding: '0.625rem', borderRadius: 10, background: '#f8faf9' }}>
      <div style={{ fontSize: '0.75rem', color: '#475569' }}>{label}</div>
      <div style={{ fontSize: '1.25rem', fontWeight: 700, color: warn ? '#b91c1c' : '#0f172a', marginTop: 2 }}>{value}</div>
      <div style={{ fontSize: '0.6875rem', color: '#64748b' }}>{sub}</div>
    </div>
  )
}
