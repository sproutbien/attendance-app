import { friendlyError, errorText } from '../../lib/errors'
import { useCallback, useMemo, useState } from 'react'
import { useNavigate, useSearchParams } from 'react-router-dom'
import { ChevronRight, Search } from 'lucide-react'
import { useAuth } from '../../contexts/AuthContext'
import { useEmployeeManagement, useEmployeeOptions } from '../../hooks/useEmployeeManagement'
import { useShifts } from '../../hooks/useShifts'
import { useRangeStats } from '../../hooks/useRangeStats'
import { useTeamNow } from '../../hooks/useTeamNow'
import type { EmployeeFormData } from '../../hooks/useEmployeeManagement'
import {
  BLOCKED_STATUSES, TRACKED_STATUSES, fmtDate,
} from '../../lib/employees'
import { rangeFromParams, rangeToParams } from '../../lib/dateRange'
import type { DateRange } from '../../lib/dateRange'
import { fmtDays, fmtPct, teamTotals } from '../../lib/stats'
import type { MonthStats } from '../../lib/stats'
import { TODAY_TONES, todayStatus } from '../../lib/todayStatus'
import EmployeeAvatar from '../../components/employees/EmployeeAvatar'
import StatusBadge from '../../components/employees/StatusBadge'
import EmployeeFormModal from '../../components/employees/EmployeeFormModal'
import EmployeeListsModal from '../../components/employees/EmployeeListsModal'
import ShiftsModal from '../../components/employees/ShiftsModal'
import DateRangePicker from '../../components/employees/DateRangePicker'
import EmployeePreview from '../../components/employees/EmployeePreview'
import ChecklistTemplateModal from '../../components/onboarding/ChecklistTemplateModal'
import OnboardingOverview from '../../components/onboarding/OnboardingOverview'
import { useOnboardingOverview } from '../../hooks/useOnboarding'
import { supabase } from '../../lib/supabase'
import {
  card, dangerBtn, errorBox, ghostBtn, hintStyle, modalStyle, overlayStyle, primaryBtn,
  sectionHeading, successBox, tableStyle, tdStyle, thStyle,
} from '../../components/employees/styles'
import type { Employee, EmployeeStatus, Shift } from '../../types'

/** Binned employees are permanently deleted this long after deletion (see migration 018) */
const BIN_MONTHS = 6

function purgeDate(deletedAt: string) {
  const d = new Date(deletedAt)
  d.setMonth(d.getMonth() + BIN_MONTHS)
  return d
}

type Tab = 'current' | 'active' | 'probation' | 'on_notice' | 'on_long_leave' | 'former' | 'bin'

const TAB_LABELS: Record<Tab, string> = {
  current: 'Current', active: 'Active', probation: 'Probation', on_notice: 'On notice',
  on_long_leave: 'Long leave', former: 'Former', bin: 'Bin',
}

function inTab(e: Employee, tab: Tab) {
  if (tab === 'current') return TRACKED_STATUSES.includes(e.status)
  if (tab === 'former') return BLOCKED_STATUSES.includes(e.status)
  return e.status === (tab as EmployeeStatus)
}

const headBtn = { ...ghostBtn, height: 40, padding: '0 0.875rem', fontSize: '0.875rem' }
const field = {
  height: 40, padding: '0 0.625rem', border: '1px solid #d5ddd8', borderRadius: 10, background: '#fff',
  fontSize: '0.875rem', color: '#334155', fontFamily: 'inherit', boxSizing: 'border-box',
} as const

// ── Page ─────────────────────────────────────────────────────

export default function AdminEmployeesPage() {
  const { employee: me } = useAuth()
  const navigate = useNavigate()
  const mgmt = useEmployeeManagement()
  const { employees, loading, saving, error, setError, addEmployee, binEmployee, restoreEmployee, purgeEmployee } = mgmt
  const lists = useEmployeeOptions()
  const shifts = useShifts()
  const [showShifts, setShowShifts] = useState(false)
  const [showChecklist, setShowChecklist] = useState(false)
  const onboarding = useOnboardingOverview()
  const { now: teamNow } = useTeamNow()

  const [params, setParams] = useSearchParams()
  const range = rangeFromParams(params)
  const setRange = (r: DateRange) => setParams(rangeToParams(params, r), { replace: true })

  const [adding, setAdding] = useState(false)
  const [showLists, setShowLists] = useState(false)
  const [confirm, setConfirm] = useState<{ type: 'bin' | 'purge'; employee: Employee } | null>(null)
  const [confirmError, setConfirmError] = useState<string | null>(null)
  const [successMsg, setSuccessMsg] = useState<string | null>(null)
  const [selectedId, setSelectedId] = useState<string | null>(null)
  const closePreview = useCallback(() => setSelectedId(null), [])

  const [query, setQuery] = useState('')
  const [tab, setTab] = useState<Tab>('current')
  const [deptFilter, setDeptFilter] = useState('')

  const binned  = employees.filter(e => e.deleted_at)
  const present = useMemo(() => employees.filter(e => !e.deleted_at), [employees])
  const current = present.filter(e => TRACKED_STATUSES.includes(e.status))
  const designations = [...new Set(employees.map(e => e.designation).filter((d): d is string => !!d))].sort()
  const departments = [...new Set(present.map(e => e.department).filter((d): d is string => !!d))].sort()
  const byId = useMemo(() => new Map(employees.map(e => [e.id, e])), [employees])
  const range$ = useRangeStats(range.start, range.end, present)

  const tabs = (Object.keys(TAB_LABELS) as Tab[])
    .map(t => ({ t, n: t === 'bin' ? binned.length : present.filter(e => inTab(e, t)).length }))
    // Always offer Current, Former and Bin; the single statuses only when someone has them
    .filter(({ t, n }) => t === 'current' || t === 'former' || t === 'bin' || n > 0)

  const q = query.trim().toLowerCase()
  const visible = tab === 'bin' ? [] : present.filter(e =>
    inTab(e, tab)
    && (!deptFilter || e.department === deptFilter)
    && (!q || [e.full_name, e.email, e.employee_code, e.designation ?? '', e.phone ?? '', e.department ?? ''].some(v => v.toLowerCase().includes(q))))

  const selected = selectedId ? byId.get(selectedId) ?? null : null

  function flash(msg: string) {
    setSuccessMsg(msg)
    setTimeout(() => setSuccessMsg(null), 4000)
  }

  async function handleAdd(data: EmployeeFormData) {
    const id = await addEmployee(data)
    if (!id) return
    setAdding(false)
    const err = data.shift ? await shifts.assign(id, data.shift.id, data.shift.from) : null
    const onbErr = data.startOnboarding ? errorText((await supabase.rpc('start_onboarding', { p_employee: id })).error) : null
    if (data.startOnboarding) onboarding.refresh()
    flash(err ? `${data.full_name} added, but the shift wasn't set: ${err}`
      : onbErr ? `${data.full_name} added, but the onboarding checklist wasn't started: ${onbErr}`
      : `${data.full_name} added.`)
  }

  async function handleConfirmProbation(e: Employee) {
    const { error } = await supabase.rpc('confirm_probation', { p_employee: e.id })
    if (error) return friendlyError(error)
    await mgmt.refetch()
    flash(`${e.full_name} is now Active. Noted in their HR notes.`)
    return null
  }

  async function handleConfirm() {
    if (!confirm) return
    const { type, employee } = confirm
    const err = type === 'bin' ? await binEmployee(employee.id) : await purgeEmployee(employee.id)
    if (err) { setConfirmError(err); return }
    setConfirm(null)
    if (type === 'bin' && selectedId === employee.id) setSelectedId(null)
    flash(type === 'bin' ? `${employee.full_name} moved to the bin.` : `${employee.full_name} permanently deleted.`)
  }

  async function handleRestore(employee: Employee) {
    const err = await restoreEmployee(employee.id)
    flash(err ?? `${employee.full_name} restored.`)
  }

  const todayLabel = new Date().toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long' })

  return (
    <div>
      {/* Header */}
      <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', flexWrap: 'wrap', gap: '0.75rem', marginBottom: '1.25rem' }}>
        <div>
          <h1 style={{ margin: 0, fontSize: '1.375rem', fontWeight: 700, color: '#0f172a', letterSpacing: '-0.01em' }}>Employees</h1>
          <p style={{ margin: '0.25rem 0 0', fontSize: '0.875rem', color: '#475569' }}>
            {todayLabel}{!loading && <> · {current.length} current staff</>}
          </p>
        </div>
        <div style={{ display: 'flex', flexWrap: 'wrap', gap: '0.5rem' }}>
          <button onClick={() => setShowChecklist(true)} style={headBtn}>Checklist</button>
          <button onClick={() => setShowShifts(true)} style={headBtn}>Shifts</button>
          <button onClick={() => setShowLists(true)} style={headBtn}>Lists</button>
          <button onClick={() => { setError(null); setAdding(true) }} style={{ ...primaryBtn, height: 40, padding: '0 1rem' }}>+ Add employee</button>
        </div>
      </div>

      {successMsg && <div style={successBox}>{successMsg}</div>}

      {loading ? (
        <div style={{ ...card, color: '#64748b', padding: '2rem' }}>Loading…</div>
      ) : (
        <>
          {tab !== 'bin' && (
            <>
              <div style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', justifyContent: 'space-between', gap: '0.5rem', marginBottom: '0.75rem' }}>
                <DateRangePicker value={range} onChange={setRange} />
                {range$.error && <span style={{ color: '#b91c1c', fontSize: '0.8125rem' }}>Couldn't load attendance: {range$.error}</span>}
              </div>
              <SummaryTiles people={visible} stats={range$.stats} teamNow={teamNow} />
              <OnboardingOverview employees={current} progress={onboarding.byEmployee} onConfirm={handleConfirmProbation} />
            </>
          )}

          <div style={{ ...card, padding: 0, overflow: 'hidden' }}>
            {/* Tabs + filters */}
            <div style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: '0.5rem', padding: '0.5rem 1rem', borderBottom: '1px solid #edf1ee' }}>
              <div role="tablist" aria-label="Employee status" style={{ display: 'flex', flexWrap: 'wrap' }}>
                {tabs.map(({ t, n }) => (
                  <button key={t} role="tab" aria-selected={tab === t} className="emp-tab" onClick={() => { setTab(t); setSelectedId(null) }}>
                    {TAB_LABELS[t]}<span className="n">{n}</span>
                  </button>
                ))}
              </div>
              {tab !== 'bin' && (
                <div style={{ marginLeft: 'auto', display: 'flex', flexWrap: 'wrap', gap: '0.5rem', flex: '1 1 320px', justifyContent: 'flex-end' }}>
                  <label style={{ ...field, flex: '1 1 200px', maxWidth: 300, display: 'flex', alignItems: 'center', gap: 8 }}>
                    <Search size={16} color="#64748b" aria-hidden="true" />
                    <input
                      type="search" value={query} onChange={e => setQuery(e.target.value)}
                      placeholder="Search name, ID, email, phone…" aria-label="Search employees"
                      style={{ border: 'none', outline: 'none', flex: 1, minWidth: 0, font: 'inherit', background: 'transparent' }}
                    />
                  </label>
                  <select value={deptFilter} onChange={e => setDeptFilter(e.target.value)} aria-label="Department" style={field}>
                    <option value="">All departments</option>
                    {departments.map(d => <option key={d} value={d}>{d}</option>)}
                  </select>
                </div>
              )}
            </div>

            {tab === 'bin' ? (
              <div style={{ padding: '1.25rem 1.5rem' }}>
                <BinList employees={binned} saving={saving} onRestore={handleRestore} onPurge={e => { setConfirmError(null); setConfirm({ type: 'purge', employee: e }) }} />
              </div>
            ) : visible.length === 0 ? (
              <p style={{ color: '#64748b', margin: 0, padding: '1.5rem' }}>
                {present.length === 0 ? 'No employees yet.' : 'No employees match these filters.'}
              </p>
            ) : (
              <div style={{ overflowX: 'auto' }}>
                <table className="rt" style={{ ...tableStyle, minWidth: 980 }}>
                  <thead>
                    <tr style={{ background: '#f8faf9', borderBottom: '1px solid #e2e8f0' }}>
                      {['Employee', 'Job', 'Today', 'Attendance', 'Late', 'Leave', 'Absent', 'Status'].map(h => <th key={h} style={thStyle}>{h}</th>)}
                      <th style={thStyle}><span style={{ position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)' }}>Open</span></th>
                    </tr>
                  </thead>
                  <tbody>
                    {visible.map(e => (
                      <EmployeeRow
                        key={e.id}
                        employee={e}
                        manager={e.reporting_manager_id ? byId.get(e.reporting_manager_id) ?? null : null}
                        shift={shifts.shiftOn(e.id)}
                        today={todayStatus(e, teamNow)}
                        stats={range$.stats?.get(e.id) ?? null}
                        selected={e.id === selectedId}
                        onPreview={() => setSelectedId(e.id)}
                        onOpen={() => navigate(`/admin/employees/${e.id}`)}
                        onDelete={e.id === me?.id ? undefined : () => { setConfirmError(null); setConfirm({ type: 'bin', employee: e }) }}
                      />
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </>
      )}

      {selected && (
        <EmployeePreview
          employee={selected}
          manager={selected.reporting_manager_id ? byId.get(selected.reporting_manager_id) ?? null : null}
          shift={shifts.shiftOn(selected.id)}
          today={todayStatus(selected, teamNow)}
          stats={range$.stats?.get(selected.id) ?? null}
          range={range}
          onClose={closePreview}
        />
      )}

      {showChecklist && <ChecklistTemplateModal onClose={() => setShowChecklist(false)} />}

      {adding && (
        <EmployeeFormModal
          existing={null}
          isSelf={false}
          employees={employees}
          options={{ department: lists.byKind('department'), work_location: lists.byKind('work_location'), employment_type: lists.byKind('employment_type') }}
          shifts={shifts.shifts}
          currentShift={shifts.defaultShift}
          upcomingShift={null}
          designations={designations}
          saving={saving}
          error={error}
          onSave={handleAdd}
          onClose={() => { setAdding(false); setError(null) }}
        />
      )}

      {showShifts && (
        <ShiftsModal shifts={shifts} employeeIds={current.map(e => e.id)} onClose={() => setShowShifts(false)} />
      )}

      {showLists && (
        <EmployeeListsModal lists={lists} employees={present} onChanged={mgmt.refetch} onClose={() => setShowLists(false)} />
      )}

      {confirm && (
        <ConfirmModal
          title={confirm.type === 'bin' ? 'Delete employee?' : 'Delete permanently?'}
          confirmLabel={confirm.type === 'bin' ? 'Move to bin' : 'Delete forever'}
          saving={saving}
          error={confirmError}
          onConfirm={handleConfirm}
          onClose={() => setConfirm(null)}
        >
          {confirm.type === 'bin' ? (
            <>
              <strong>{confirm.employee.full_name}</strong> will be moved to the bin and can no longer log in.
              You can restore them from the bin within {BIN_MONTHS} months; after that they are deleted permanently.
              To record that someone left, set their status to Resigned or Terminated instead.
            </>
          ) : (
            <>
              <strong>{confirm.employee.full_name}</strong> and all of their attendance, leave and correction
              records will be deleted permanently. This cannot be undone.
            </>
          )}
        </ConfirmModal>
      )}
    </div>
  )
}

// ── Summary tiles ─────────────────────────────────────────────

function SummaryTiles({ people, stats, teamNow }: {
  people: Employee[]
  stats: Map<string, MonthStats> | null
  teamNow: ReturnType<typeof useTeamNow>['now']
}) {
  const totals = stats ? teamTotals(people.map(e => stats.get(e.id)).filter((m): m is MonthStats => !!m)) : null
  const today = people.map(e => todayStatus(e, teamNow)).filter(s => !!s)
  const inToday = today.filter(s => s.tone === 'in' || s.tone === 'late').length
  const due = today.filter(s => s.tone !== 'off' && s.tone !== 'leave').length
  const lateToday = today.filter(s => s.tone === 'late').length
  const leaveToday = today.filter(s => s.tone === 'leave').length

  // Who was absent most, for the Absent tile
  let topAbsent: { name: string; n: number } | null = null
  if (stats) for (const e of people) {
    const n = stats.get(e.id)?.absent ?? 0
    if (n > 0 && (!topAbsent || n > topAbsent.n)) topAbsent = { name: e.full_name.split(' ')[0], n }
  }
  const dash = '—'
  const days = (n: number) => `${fmtDays(n)} day${n === 1 ? '' : 's'}`

  return (
    <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(170px, 1fr))', gap: '0.75rem', marginBottom: '1rem' }}>
      <Tile label="Today" value={teamNow ? `${inToday}` : dash} unit={teamNow ? `of ${due} in` : undefined}
        sub={teamNow ? [lateToday && `${lateToday} late`, leaveToday && `${leaveToday} on leave`].filter(Boolean).join(' · ') || 'Nobody late or on leave' : 'Loading…'}>
        {teamNow && due > 0 && (
          <div style={{ display: 'flex', gap: 3, height: 6, marginTop: 8 }} aria-hidden="true">
            <span style={{ flex: inToday - lateToday, background: '#16a34a', borderRadius: 3 }} />
            <span style={{ flex: lateToday, background: '#ea580c', borderRadius: 3 }} />
            <span style={{ flex: due - inToday, background: '#e2e8f0', borderRadius: 3 }} />
          </div>
        )}
      </Tile>
      <Tile label="Attendance" value={totals ? fmtPct(totals.attendanceRate) : dash}
        sub={totals ? `${fmtDays(totals.present)} of ${fmtDays(totals.workingDays - totals.leave)} days present` : 'Loading…'} />
      <Tile label="On time" value={totals ? fmtPct(totals.onTimeRate) : dash} color={totals?.late ? '#c2410c' : undefined}
        sub={totals ? `${days(totals.late)} late` : 'Loading…'} />
      <Tile label="Leave taken" value={totals ? fmtDays(totals.leave) : dash} unit={totals ? (totals.leave === 1 ? 'day' : 'days') : undefined} color="#1d4ed8"
        sub={totals ? `${people.filter(e => (stats?.get(e.id)?.leave ?? 0) > 0).length} people` : 'Loading…'} />
      <Tile label="Absent" value={totals ? fmtDays(totals.absent) : dash} unit={totals ? (totals.absent === 1 ? 'day' : 'days') : undefined} color={totals?.absent ? '#b91c1c' : undefined}
        sub={totals ? (topAbsent ? `Most: ${topAbsent.name} (${days(topAbsent.n)})` : 'No absences') : 'Loading…'} />
    </div>
  )
}

function Tile({ label, value, unit, sub, color = '#0f172a', children }: {
  label: string; value: string; unit?: string; sub: string; color?: string; children?: React.ReactNode
}) {
  return (
    <div style={{ background: '#fff', border: '1px solid #e2e8e4', borderRadius: 14, padding: '0.875rem 1rem' }}>
      <div style={{ fontSize: '0.8125rem', color: '#475569' }}>{label}</div>
      <div style={{ display: 'flex', alignItems: 'baseline', gap: 6, marginTop: 4 }}>
        <span style={{ fontSize: '1.625rem', fontWeight: 700, color, lineHeight: 1.2 }}>{value}</span>
        {unit && <span style={{ fontSize: '0.875rem', color: '#64748b' }}>{unit}</span>}
      </div>
      <div style={{ fontSize: '0.8125rem', color: '#64748b', marginTop: 2 }}>{sub}</div>
      {children}
    </div>
  )
}

// ── Employee table row ────────────────────────────────────────

function EmployeeRow({ employee: e, manager, shift, today, stats, selected, onPreview, onOpen, onDelete }: {
  employee: Employee
  manager: Employee | null
  shift: Shift | null
  today: ReturnType<typeof todayStatus>
  stats: MonthStats | null          // for the chosen dates; null while loading
  selected: boolean
  onPreview: () => void
  onOpen: () => void
  onDelete?: () => void             // absent for the signed-in admin's own row
}) {
  const former = BLOCKED_STATUSES.includes(e.status)
  const tone = today ? TODAY_TONES[today.tone] : null
  const stop = (fn: () => void) => (ev: React.MouseEvent) => { ev.stopPropagation(); fn() }
  const num = (n: number | undefined, warn?: string) => stats == null ? '…'
    : stats.workingDays === 0 ? '—'
    : <span style={{ fontWeight: 600, color: n && warn ? warn : n ? '#0f172a' : '#94a3b8' }}>{fmtDays(n ?? 0)}</span>
  const due = stats ? stats.workingDays - stats.leave : 0

  return (
    <tr className={`emp-row${selected ? ' is-selected' : ''}`} onClick={onPreview} style={{ opacity: former ? 0.7 : 1 }}>
      <td style={tdStyle} className="emp-cell">
        <div style={{ display: 'flex', alignItems: 'center', gap: '0.75rem' }}>
          <EmployeeAvatar employee={e} dim={former} />
          <div style={{ minWidth: 0 }}>
            <button onClick={stop(onPreview)} style={nameBtn} aria-label={`Preview ${e.full_name}`}>
              {e.full_name}
              {e.role === 'admin' && <span style={{ marginLeft: 6, padding: '1px 7px', borderRadius: 99, background: '#ede9fe', color: '#5b21b6', fontSize: '0.6875rem', fontWeight: 600 }}>Admin</span>}
            </button>
            <div style={{ color: '#64748b', fontSize: '0.75rem' }}>
              <span style={{ fontWeight: 600, color: '#475569' }}>{e.employee_code}</span>
              {manager && <> · reports to {manager.full_name}</>}
            </div>
          </div>
        </div>
        {/* Shown on hover (mouse) or always (touch) — see .emp-actions in index.css */}
        <div className="emp-actions">
          <button type="button" onClick={stop(onOpen)} className="emp-action">View profile</button>
          {onDelete && <>
            <span aria-hidden="true">·</span>
            <button type="button" onClick={stop(onDelete)} className="emp-action is-danger">Delete</button>
          </>}
        </div>
      </td>
      <td style={tdStyle}>
        <div style={{ color: '#1e293b', fontWeight: 500 }}>{e.designation ?? <span style={{ color: '#b45309' }}>No designation</span>}</div>
        <div style={{ color: '#64748b', fontSize: '0.75rem' }}>{[e.department, shift && `${shift.name} shift`].filter(Boolean).join(' · ') || '—'}</div>
      </td>
      <td style={tdStyle}>
        {today && tone ? (
          <span style={{ display: 'inline-flex', alignItems: 'center', gap: 6, padding: '3px 10px', borderRadius: 99, background: tone.bg, color: tone.text, fontSize: '0.8125rem', fontWeight: 600, whiteSpace: 'nowrap' }}>
            <span style={{ width: 7, height: 7, borderRadius: '50%', background: tone.dot }} />{today.label}
          </span>
        ) : <span style={{ color: '#94a3b8' }}>—</span>}
      </td>
      <td style={{ ...tdStyle, minWidth: 130 }}>
        {stats == null ? '…' : due <= 0 ? <span style={{ color: '#94a3b8' }}>—</span> : (
          <>
            <div style={{ display: 'flex', alignItems: 'baseline', gap: 6 }}>
              <b style={{ color: '#0f172a' }}>{fmtPct(stats.attendanceRate)}</b>
              <span style={{ color: '#64748b', fontSize: '0.75rem', whiteSpace: 'nowrap' }}>{fmtDays(stats.present)}/{fmtDays(due)} days</span>
            </div>
            <div style={{ display: 'flex', gap: 2, height: 5, marginTop: 5, maxWidth: 120 }} aria-hidden="true">
              <span style={{ flex: stats.onTime, background: '#16a34a', borderRadius: 3 }} />
              <span style={{ flex: stats.late, background: '#ea580c', borderRadius: 3 }} />
              <span style={{ flex: stats.absent, background: '#dc2626', borderRadius: 3 }} />
            </div>
          </>
        )}
      </td>
      <td style={tdStyle}>{num(stats?.late, '#c2410c')}</td>
      <td style={tdStyle}>{num(stats?.leave, '#1d4ed8')}</td>
      <td style={tdStyle}>{num(stats?.absent, '#b91c1c')}</td>
      <td style={tdStyle}>
        <StatusBadge status={e.status} />
        {e.last_working_day && (
          <div style={{ color: '#64748b', fontSize: '0.75rem', marginTop: 4 }}>Last day {fmtDate(e.last_working_day)}</div>
        )}
      </td>
      <td style={{ ...tdStyle, textAlign: 'right', color: '#64748b' }}><ChevronRight size={18} aria-hidden="true" /></td>
    </tr>
  )
}

const nameBtn = {
  padding: 0, border: 'none', background: 'none', cursor: 'pointer', font: 'inherit', textAlign: 'left',
  fontWeight: 600, color: '#0f172a', fontSize: '0.9375rem', display: 'inline-flex', alignItems: 'center',
} as const

// ── Bin ───────────────────────────────────────────────────────

function BinList({ employees, saving, onRestore, onPurge }: {
  employees: Employee[]
  saving: boolean
  onRestore: (e: Employee) => void
  onPurge: (e: Employee) => void
}) {
  return (
    <div>
      <h2 style={{ ...sectionHeading, marginBottom: '0.25rem' }}>Bin ({employees.length})</h2>
      <p style={{ ...hintStyle, margin: '0 0 1.25rem', fontSize: '0.8125rem' }}>
        Deleted employees stay here for {BIN_MONTHS} months, then are deleted permanently with all their records.
      </p>
      {employees.length === 0 ? (
        <p style={{ color: '#94a3b8', margin: 0 }}>The bin is empty.</p>
      ) : (
        <table className="rt" style={tableStyle}>
          <thead>
            <tr style={{ borderBottom: '2px solid #e2e8f0' }}>
              {['Employee', 'Deleted on', 'Deleted permanently on', ''].map(h => <th key={h} style={thStyle}>{h}</th>)}
            </tr>
          </thead>
          <tbody>
            {employees.map(e => {
              const purge = purgeDate(e.deleted_at!)
              const daysLeft = Math.max(0, Math.ceil((purge.getTime() - Date.now()) / 86_400_000))
              return (
                <tr key={e.id} style={{ borderBottom: '1px solid #f1f5f9' }}>
                  <td style={tdStyle}>
                    <div style={{ fontWeight: 600, color: '#1e293b', fontSize: '0.9375rem' }}>{e.full_name}</div>
                    <div style={{ color: '#94a3b8', fontSize: '0.8125rem' }}>{e.employee_code} · {e.email}</div>
                  </td>
                  <td style={{ ...tdStyle, color: '#64748b' }}>{fmtDate(new Date(e.deleted_at!))}</td>
                  <td style={{ ...tdStyle, color: '#64748b' }}>
                    {fmtDate(purge)} <span style={{ color: '#94a3b8' }}>({daysLeft} day{daysLeft === 1 ? '' : 's'} left)</span>
                  </td>
                  <td style={{ ...tdStyle, textAlign: 'right', whiteSpace: 'nowrap' }}>
                    <button onClick={() => onRestore(e)} disabled={saving} style={{ ...ghostBtn, color: 'var(--brand-600)', borderColor: 'var(--brand-200)' }}>Restore</button>
                    <button onClick={() => onPurge(e)} disabled={saving} style={{ ...dangerBtn, marginLeft: '0.5rem' }}>Delete forever</button>
                  </td>
                </tr>
              )
            })}
          </tbody>
        </table>
      )}
    </div>
  )
}

function ConfirmModal({ title, confirmLabel, saving, error, onConfirm, onClose, children }: {
  title: string
  confirmLabel: string
  saving: boolean
  error: string | null
  onConfirm: () => void
  onClose: () => void
  children: React.ReactNode
}) {
  return (
    <div style={overlayStyle} onClick={e => { if (e.target === e.currentTarget) onClose() }}>
      <div style={{ ...modalStyle, maxWidth: 420 }}>
        <h2 style={{ margin: '0 0 0.75rem', fontSize: '1.125rem', fontWeight: 700, color: '#1e293b' }}>{title}</h2>
        <p style={{ margin: '0 0 1.25rem', fontSize: '0.875rem', color: '#475569', lineHeight: 1.5 }}>{children}</p>
        {error && <div style={errorBox}>{error}</div>}
        <div style={{ display: 'flex', justifyContent: 'flex-end', gap: '0.5rem' }}>
          <button type="button" onClick={onClose} style={{ ...ghostBtn, padding: '0.625rem 1.25rem' }}>Cancel</button>
          <button
            type="button" onClick={onConfirm} disabled={saving}
            style={{ ...primaryBtn, background: '#dc2626', opacity: saving ? 0.6 : 1, cursor: saving ? 'not-allowed' : 'pointer' }}
          >
            {saving ? 'Deleting…' : confirmLabel}
          </button>
        </div>
      </div>
    </div>
  )
}
