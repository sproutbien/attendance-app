-- ============================================================
-- Sproutbien — Overnight (night) shifts
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • A shift can now end the next morning, e.g. 10:00 PM – 6:00 AM: set End
--     earlier than Start. Late after, Half day after and Split can fall
--     after midnight too. The times just have to follow each other through
--     the shift: Start → Late after → Half day after → Split → End.
--   • A night shift belongs to the day it starts. Checking in at 10 PM on
--     Monday and out at 6 AM on Tuesday is one attendance day: Monday. The app
--     files the record under that day (see useAttendance).
--   • Every rule that compared clock times now measures from the shift's
--     start instead: late / half-day on check-in, corrections, the afternoon
--     half-day auto check-out, leave start and cancel times, same-day leave
--     limits and permissions. Day shifts work exactly as before.
--   • A check-in up to 6 hours before the shift starts counts as early for
--     that shift, so Late after and Half day after must be within 18 hours
--     of the start.
-- ============================================================

-- ── Measuring from the shift start ──────────────────────────

/** Minutes from the shift start to t, going forward (0 – 1439). 1:00 AM on a 10 PM shift → 180. */
CREATE OR REPLACE FUNCTION shift_offset_min(t time, p_start time)
RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT ((extract(epoch FROM (t - p_start))::integer / 60) % 1440 + 1440) % 1440
$$;

/** Minutes from the shift start to a moment of day, -360 (6 h early) to 1079 (18 h later). */
CREATE OR REPLACE FUNCTION shift_rel_min(t time, p_start time)
RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT ((extract(epoch FROM (t - p_start))::integer / 60 + 360) % 1440 + 1440) % 1440 - 360
$$;

/** Length of the shift in minutes (end may be the next morning). */
CREATE OR REPLACE FUNCTION shift_length_min(s shifts)
RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN s.end_time = s.start_time THEN 1440 ELSE shift_offset_min(s.end_time, s.start_time) END
$$;

/** The moment a shift time happens on the shift that starts on p_date (IST). */
CREATE OR REPLACE FUNCTION shift_moment(p_date date, s shifts, t time)
RETURNS timestamptz LANGUAGE sql STABLE AS $$
  SELECT (p_date + s.start_time + make_interval(mins => shift_offset_min(t, s.start_time))) AT TIME ZONE 'Asia/Kolkata'
$$;

/** True when ts falls in the window that belongs to the shift starting on p_date: 6 h before it to 18 h after. */
CREATE OR REPLACE FUNCTION in_shift_window(p_date date, s shifts, ts timestamptz)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT ts >= ((p_date + s.start_time) AT TIME ZONE 'Asia/Kolkata') - interval '6 hours'
     AND ts <  ((p_date + s.start_time) AT TIME ZONE 'Asia/Kolkata') + interval '18 hours'
$$;

-- ── Shift times: in order through the shift, may cross midnight ──

ALTER TABLE shifts DROP CONSTRAINT IF EXISTS shifts_times_in_order;
ALTER TABLE shifts ADD CONSTRAINT shifts_times_in_order CHECK (
  end_time <> start_time
  AND shift_offset_min(late_after, start_time) <= shift_offset_min(half_day_after, start_time)
  AND shift_offset_min(half_day_after, start_time) <= shift_offset_min(split_time, start_time)
  AND shift_offset_min(split_time, start_time) > 0
  AND shift_offset_min(split_time, start_time) < shift_offset_min(end_time, start_time)
  AND shift_offset_min(half_day_after, start_time) < 1080
);

-- ── Check-in: late / half day, measured from the shift start ──

DROP FUNCTION IF EXISTS check_in_status(uuid, timestamptz, text);
CREATE OR REPLACE FUNCTION check_in_status(
  p_employee uuid, p_check_in timestamptz, p_session text, p_date date DEFAULT NULL,
  OUT status text, OUT session text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_local timestamp := p_check_in AT TIME ZONE 'Asia/Kolkata';
  v_time  time      := date_trunc('minute', v_local)::time;   -- 9:40:59 still counts as 9:40
  -- The attendance day (a night shift's check-in after midnight belongs to the day before)
  s       shifts    := shift_for(p_employee, coalesce(p_date, v_local::date));
  v_rel   integer;
BEGIN
  v_rel := shift_rel_min(v_time, s.start_time);
  session := COALESCE(p_session, CASE WHEN v_rel > shift_offset_min(s.half_day_after, s.start_time) THEN 'morning' END);
  IF session = 'morning' THEN
    status := CASE WHEN v_rel <= shift_offset_min(s.split_time, s.start_time) THEN 'present' ELSE 'late' END;
  ELSE
    status := CASE WHEN v_rel <= shift_offset_min(s.late_after, s.start_time) THEN 'present' ELSE 'late' END;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION set_check_in_status()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r record;
BEGIN
  IF NEW.check_in_time IS NOT NULL AND (TG_OP = 'INSERT' OR OLD.check_in_time IS NULL) THEN
    SELECT * INTO r FROM check_in_status(NEW.employee_id, NEW.check_in_time, NEW.half_day_session, NEW.date);
    NEW.status := r.status;
    NEW.half_day_session := r.session;
  END IF;
  RETURN NEW;
END;
$$;

-- ── Corrections: times belong to that day's shift (may run past midnight) ──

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
  IF (NEW.requested_check_in  IS NOT NULL AND NOT in_shift_window(NEW.date, s, NEW.requested_check_in))
  OR (NEW.requested_check_out IS NOT NULL AND NOT in_shift_window(NEW.date, s, NEW.requested_check_out)) THEN
    RAISE EXCEPTION 'Corrected times must be during that day''s shift';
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
  IF NOT in_shift_window(c.date, s, v_in) OR (v_out IS NOT NULL AND NOT in_shift_window(c.date, s, v_out)) THEN
    RAISE EXCEPTION 'Times must be during that day''s shift';
  END IF;
  IF v_out IS NOT NULL AND v_out <= v_in THEN
    RAISE EXCEPTION 'Check-out must be after check-in';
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

-- ── Afternoon half days: auto check-out at the split (maybe after midnight) ──

CREATE OR REPLACE FUNCTION auto_checkout_afternoon_half_days()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  closed integer;
BEGIN
  UPDATE attendance_records ar SET
    break_seconds = ar.break_seconds + CASE
      WHEN ar.break_started_at IS NULL THEN 0
      ELSE GREATEST(0, floor(extract(epoch FROM c.cutoff - ar.break_started_at)))::integer
    END,
    break_started_at = NULL,
    check_out_time   = c.cutoff
  FROM (
    SELECT r.id, shift_moment(r.date, s, s.split_time) AS cutoff
    FROM attendance_records r
    CROSS JOIN LATERAL shift_for(r.employee_id, r.date) s
    WHERE r.half_day_session = 'afternoon'
      AND r.check_in_time IS NOT NULL
      AND r.check_out_time IS NULL
  ) c
  WHERE ar.id = c.id
    AND now() >= c.cutoff
    AND ar.check_in_time < c.cutoff;

  GET DIAGNOSTICS closed = ROW_COUNT;
  RETURN closed;
END;
$$;

REVOKE EXECUTE ON FUNCTION auto_checkout_afternoon_half_days() FROM PUBLIC, anon, authenticated;

-- ── When a leave starts: shift start, or the split (maybe after midnight) ──

CREATE OR REPLACE FUNCTION leave_starts_at(p_employee uuid, p_start date, p_session text)
RETURNS timestamptz
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s shifts := shift_for(p_employee, p_start);
BEGIN
  RETURN shift_moment(p_start, s, CASE WHEN p_session = 'afternoon' THEN s.split_time ELSE s.start_time END);
END;
$$;

-- ── Same-day leave limits, measured from the shift start ────

CREATE OR REPLACE FUNCTION check_leave_request_timing()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_local      timestamp := now() AT TIME ZONE 'Asia/Kolkata';
  v_today      date      := v_local::date;
  v_time       time      := date_trunc('minute', v_local)::time;  -- 10:30 counts as 10:30
  v_checked_in boolean;
  v_worked     date;
  s            shifts;
  v_rel        integer;
BEGIN
  IF NEW.start_date < v_today - leave_backdate_days() THEN
    RAISE EXCEPTION 'Leave can only be requested for the last % days (from % onwards)',
      leave_backdate_days(), to_char(v_today - leave_backdate_days(), 'FMDD Mon');
  END IF;

  -- A past day they checked in on was worked: full-day leave can't cover it
  IF NEW.start_date < v_today AND NEW.duration = 'full' THEN
    SELECT a.date INTO v_worked
    FROM attendance_records a
    WHERE a.employee_id = NEW.employee_id
      AND a.date BETWEEN NEW.start_date AND least(NEW.end_date, v_today - 1)
      AND a.check_in_time IS NOT NULL
    ORDER BY a.date LIMIT 1;
    IF FOUND THEN
      RAISE EXCEPTION 'You checked in on %, so full-day leave can''t cover that day. Leave it out, or request a half day for it',
        to_char(v_worked, 'FMDD Mon');
    END IF;
  END IF;

  -- Only leave that covers today has today's limits
  IF NEW.start_date > v_today OR NEW.end_date < v_today THEN
    RETURN NEW;
  END IF;

  s := shift_for(NEW.employee_id, v_today);
  v_rel := shift_rel_min(v_time, s.start_time);

  SELECT EXISTS (
    SELECT 1 FROM attendance_records
    WHERE employee_id = NEW.employee_id AND date = v_today AND check_in_time IS NOT NULL
  ) INTO v_checked_in;

  IF v_checked_in THEN
    IF NEW.duration = 'full' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take a full day''s leave for today';
    ELSIF NEW.half_day_session = 'morning' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take the morning off';
    ELSIF v_rel > shift_offset_min(s.split_time, s.start_time) THEN
      RAISE EXCEPTION 'Afternoon half-day leave for today can only be requested until %', fmt_clock(s.split_time);
    END IF;
  ELSIF NEW.duration = 'full' AND v_rel > 60 THEN
    RAISE EXCEPTION 'Full-day leave for today can only be requested until %. You can still request a half day',
      fmt_clock((s.start_time + interval '1 hour')::time);
  END IF;

  RETURN NEW;
END;
$$;

-- ── Permissions: inside the shift, even after midnight ──────

/** Same checks, from the moment the requested time starts. */
CREATE OR REPLACE FUNCTION request_day_problem_at(p_employee uuid, p_date date, p_starts_at timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
BEGIN
  IF p_date < v_today THEN RETURN 'That day has already passed.'; END IF;
  IF now() >= p_starts_at THEN RETURN 'It’s past the start time for today.'; END IF;
  IF EXISTS (SELECT 1 FROM attendance_records WHERE employee_id = p_employee AND date = p_date AND check_in_time IS NOT NULL) THEN
    RETURN 'Already checked in that day.';
  END IF;
  IF EXISTS (SELECT 1 FROM leave_requests WHERE employee_id = p_employee AND status IN ('pending', 'approved')
             AND p_date BETWEEN start_date AND end_date) THEN
    RETURN 'There’s leave on that day. Cancel the leave first.';
  END IF;
  RETURN NULL;
END;
$$;
REVOKE EXECUTE ON FUNCTION request_day_problem_at(uuid, date, timestamptz) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION request_permission(p_date date, p_start time, p_end time, p_reason text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_emp   uuid := auth.uid();
  v_set   attendance_settings;
  v_shift shifts;
  v_mins  integer;
  v_used  integer;
  v_prob  text;
  v_id    uuid;
BEGIN
  IF v_emp IS NULL OR NOT EXISTS (SELECT 1 FROM employees WHERE id = v_emp) THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF btrim(coalesce(p_reason, '')) = '' THEN RAISE EXCEPTION 'Say why you need the time.'; END IF;
  IF p_start IS NULL OR p_end IS NULL OR p_end <= p_start THEN RAISE EXCEPTION 'The end time must be after the start time.'; END IF;
  SELECT * INTO v_set FROM attendance_settings LIMIT 1;
  v_mins := extract(epoch FROM (p_end - p_start))::integer / 60;
  IF v_mins > v_set.permission_max_minutes THEN
    RAISE EXCEPTION 'A permission can be up to % minutes.', v_set.permission_max_minutes;
  END IF;
  v_shift := shift_for(v_emp, p_date);
  -- Measured from the shift start, so a night shift's after-midnight hours count
  IF shift_offset_min(p_end, v_shift.start_time) <= shift_offset_min(p_start, v_shift.start_time)
     OR shift_offset_min(p_end, v_shift.start_time) > shift_length_min(v_shift) THEN
    RAISE EXCEPTION 'Choose a time within your shift (% – %).', fmt_clock(v_shift.start_time), fmt_clock(v_shift.end_time);
  END IF;
  IF EXISTS (SELECT 1 FROM permission_requests WHERE employee_id = v_emp AND date = p_date AND status IN ('pending', 'approved')) THEN
    RAISE EXCEPTION 'There’s already a permission for that day.';
  END IF;
  SELECT count(*) INTO v_used FROM permission_requests
  WHERE employee_id = v_emp AND status IN ('pending', 'approved')
    AND date_trunc('month', date) = date_trunc('month', p_date);
  IF v_used >= v_set.permission_monthly_limit THEN
    RAISE EXCEPTION 'You’ve used your % permission% for %.', v_set.permission_monthly_limit,
      CASE WHEN v_set.permission_monthly_limit = 1 THEN '' ELSE 's' END, to_char(p_date, 'FMMonth');
  END IF;
  -- Before the permission starts; being checked in already is fine (they leave mid-shift)
  v_prob := request_day_problem_at(v_emp, p_date, shift_moment(p_date, v_shift, p_start));
  IF v_prob IS NOT NULL AND v_prob <> 'Already checked in that day.' THEN RAISE EXCEPTION '%', v_prob; END IF;

  INSERT INTO permission_requests (employee_id, date, start_time, end_time, reason)
  VALUES (v_emp, p_date, p_start, p_end, btrim(p_reason)) RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
