-- ============================================================
-- Sproutbien — Corrections for nights worked (needs 056)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • A corrected check-out can be the next morning (e.g. in 10:00 PM,
--     out 6:00 AM), even when the person's shift for that day was a day
--     shift. Shifts can only be assigned from today on, so earlier nights
--     still show the old shift.
--   • The check-in still has to belong to that day (from 6 hours before the
--     shift starts to 18 hours after). The check-out has to be after the
--     check-in and within 20 hours of it.
-- ============================================================

CREATE OR REPLACE FUNCTION check_attendance_correction()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_rec   attendance_records;
  s       shifts := shift_for(NEW.employee_id, NEW.date);
BEGIN
  IF NEW.date > v_today OR NEW.date < v_today - 6 THEN
    RAISE EXCEPTION 'Corrections can only be requested for the last 7 days';
  END IF;
  -- The check-in belongs to that day's shift; the check-out may be the next morning (a night worked),
  -- even if that day's assigned shift was a day shift
  IF NEW.requested_check_in IS NOT NULL AND NOT in_shift_window(NEW.date, s, NEW.requested_check_in) THEN
    RAISE EXCEPTION 'The corrected check-in must be on that day';
  END IF;
  IF NEW.requested_check_in > now() OR NEW.requested_check_out > now() THEN
    RAISE EXCEPTION 'Corrected times can''t be in the future';
  END IF;

  SELECT * INTO v_rec FROM attendance_records
  WHERE employee_id = NEW.employee_id AND date = NEW.date;

  IF COALESCE(NEW.requested_check_in, v_rec.check_in_time) IS NULL THEN
    RAISE EXCEPTION 'There''s no check-in for this day, so please include your check-in time';
  END IF;
  IF COALESCE(NEW.requested_check_out, v_rec.check_out_time) <= COALESCE(NEW.requested_check_in, v_rec.check_in_time) THEN
    RAISE EXCEPTION 'Check-out must be after check-in';
  END IF;
  IF COALESCE(NEW.requested_check_out, v_rec.check_out_time) > COALESCE(NEW.requested_check_in, v_rec.check_in_time) + interval '20 hours' THEN
    RAISE EXCEPTION 'Check-out must be within 20 hours of check-in';
  END IF;

  -- Server decides these, whatever the client sent
  NEW.status             := 'pending';
  NEW.original_check_in  := v_rec.check_in_time;
  NEW.original_check_out := v_rec.check_out_time;
  NEW.approved_check_in  := NULL;
  NEW.approved_check_out := NULL;
  NEW.admin_note         := NULL;
  NEW.reviewed_by        := NULL;
  NEW.reviewed_at        := NULL;
  NEW.requested_at       := now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION approve_attendance_correction(
  p_id        uuid,
  p_check_in  timestamptz,
  p_check_out timestamptz,
  p_note      text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c          attendance_corrections;
  v_rec      attendance_records;
  v_in       timestamptz;
  v_out      timestamptz;
  v_leave    text;   -- session of an approved half-day leave on that date
  v_result   record;
  v_breaks   integer;
  s          shifts;
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Only admins can approve corrections';
  END IF;

  SELECT * INTO c FROM attendance_corrections WHERE id = p_id FOR UPDATE;
  IF c.id IS NULL THEN
    RAISE EXCEPTION 'Correction request not found';
  END IF;
  IF c.status <> 'pending' THEN
    RAISE EXCEPTION 'This request has already been %', c.status;
  END IF;

  SELECT * INTO v_rec FROM attendance_records
  WHERE employee_id = c.employee_id AND date = c.date FOR UPDATE;

  v_in  := COALESCE(p_check_in,  v_rec.check_in_time);
  v_out := COALESCE(p_check_out, v_rec.check_out_time);
  s     := shift_for(c.employee_id, c.date);

  IF v_in IS NULL THEN
    RAISE EXCEPTION 'A check-in time is needed';
  END IF;
  IF NOT in_shift_window(c.date, s, v_in) THEN
    RAISE EXCEPTION 'The check-in must be on that day';
  END IF;
  IF v_out IS NOT NULL AND v_out <= v_in THEN
    RAISE EXCEPTION 'Check-out must be after check-in';
  END IF;
  IF v_out IS NOT NULL AND v_out > v_in + interval '20 hours' THEN
    RAISE EXCEPTION 'Check-out must be within 20 hours of check-in';
  END IF;
  IF v_in > now() OR v_out > now() THEN
    RAISE EXCEPTION 'Times can''t be in the future';
  END IF;

  -- Re-derive late / half day from the corrected check-in. Only an approved
  -- half-day leave keeps its session; an automatic one (late check-in) is recomputed.
  SELECT half_day_session INTO v_leave FROM leave_requests
  WHERE employee_id = c.employee_id AND status = 'approved' AND duration = 'half'
    AND start_date = c.date
  LIMIT 1;
  SELECT * INTO v_result FROM check_in_status(c.employee_id, v_in, v_leave, c.date);

  -- A break still running at check-out ends at check-out
  v_breaks := COALESCE(v_rec.break_seconds, 0);
  IF v_rec.break_started_at IS NOT NULL AND v_out IS NOT NULL THEN
    v_breaks := v_breaks + GREATEST(0, floor(extract(epoch FROM v_out - v_rec.break_started_at)))::integer;
  END IF;

  INSERT INTO attendance_records
    (employee_id, date, check_in_time, check_out_time, status, half_day_session, break_seconds, break_started_at)
  VALUES
    (c.employee_id, c.date, v_in, v_out, v_result.status, v_result.session, v_breaks,
     CASE WHEN v_out IS NULL THEN v_rec.break_started_at END)
  ON CONFLICT (employee_id, date) DO UPDATE SET
    check_in_time    = EXCLUDED.check_in_time,
    check_out_time   = EXCLUDED.check_out_time,
    status           = EXCLUDED.status,
    half_day_session = EXCLUDED.half_day_session,
    break_seconds    = EXCLUDED.break_seconds,
    break_started_at = EXCLUDED.break_started_at;

  UPDATE attendance_corrections SET
    status             = 'approved',
    approved_check_in  = v_in,
    approved_check_out = v_out,
    admin_note         = NULLIF(trim(p_note), ''),
    reviewed_by        = auth.uid(),
    reviewed_at        = now()
  WHERE id = p_id;
END;
$$;
