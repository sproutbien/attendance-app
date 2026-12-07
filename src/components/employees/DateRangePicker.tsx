import { CalendarRange } from 'lucide-react'
import { localDate } from '../../lib/calendar'
import { RANGE_PRESETS, fmtRange, presetDates } from '../../lib/dateRange'
import type { DateRange, RangePreset } from '../../lib/dateRange'

const field = {
  height: 40, padding: '0 0.625rem', border: '1px solid #d5ddd8', borderRadius: 10, background: '#fff',
  fontSize: '0.875rem', color: '#1e293b', fontFamily: 'inherit', boxSizing: 'border-box',
} as const

/** Preset drop-down (Today, This month, All time…) plus From / To dates when "Custom dates" is picked. */
export default function DateRangePicker({ value, onChange }: { value: DateRange; onChange: (r: DateRange) => void }) {
  const today = localDate()

  function pick(preset: RangePreset) {
    // Custom starts from whatever was showing, so the dates can be nudged
    onChange(preset === 'custom' ? { preset, start: value.start, end: value.end } : { preset, ...presetDates(preset, today) })
  }

  function setDate(which: 'start' | 'end', date: string) {
    if (!date) return
    let { start, end } = value
    if (which === 'start') start = date; else end = date > today ? today : date
    if (start > end) which === 'start' ? (end = start) : (start = end)
    onChange({ preset: 'custom', start, end })
  }

  return (
    <div style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: '0.5rem' }}>
      <label style={{ position: 'relative', display: 'inline-flex', alignItems: 'center' }}>
        <CalendarRange size={16} aria-hidden="true" style={{ position: 'absolute', left: 10, color: '#475569', pointerEvents: 'none' }} />
        <select
          aria-label="Date range" value={value.preset} onChange={e => pick(e.target.value as RangePreset)}
          style={{ ...field, paddingLeft: 32, fontWeight: 600, cursor: 'pointer' }}
        >
          {RANGE_PRESETS.map(p => <option key={p.value} value={p.value}>{p.label}</option>)}
        </select>
      </label>
      {value.preset === 'custom' ? (
        <>
          <input type="date" aria-label="From" value={value.start} max={today} onChange={e => setDate('start', e.target.value)} style={field} />
          <span style={{ color: '#64748b', fontSize: '0.875rem' }}>to</span>
          <input type="date" aria-label="To" value={value.end} min={value.start} max={today} onChange={e => setDate('end', e.target.value)} style={field} />
        </>
      ) : (
        <span style={{ fontSize: '0.875rem', color: '#475569' }}>{fmtRange(value.start, value.end)}</span>
      )}
    </div>
  )
}
