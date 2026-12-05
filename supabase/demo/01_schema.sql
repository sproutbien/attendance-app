-- ============================================================
-- Sproutbien DEMO project — step 1 of 2: full schema
-- Migrations 001–031 in order, unchanged. Paste into the DEMO project's
-- SQL Editor (never the production one) and run.
-- ============================================================


-- ################ 001_initial_schema.sql ################
-- ============================================================
-- Sproutbien Attendance Tracker — Initial Schema
-- Run this in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

-- ── Tables ──────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS employees (
  id          uuid        PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name   text        NOT NULL,
  email       text        UNIQUE NOT NULL,
  role        text        NOT NULL DEFAULT 'employee'
                          CHECK (role IN ('employee', 'admin')),
  department  text,
  status      text        NOT NULL DEFAULT 'active'
                          CHECK (status IN ('active', 'inactive')),
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS attendance_records (
  id              uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id     uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  date            date        NOT NULL,
  check_in_time   timestamptz,
  check_out_time  timestamptz,
  status          text        NOT NULL DEFAULT 'absent'
                              CHECK (status IN ('present', 'absent', 'late', 'on_leave')),
  notes           text,
  UNIQUE (employee_id, date)
);

CREATE TABLE IF NOT EXISTS leave_requests (
  id           uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id  uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  start_date   date        NOT NULL,
  end_date     date        NOT NULL,
  reason       text        NOT NULL,
  status       text        NOT NULL DEFAULT 'pending'
                           CHECK (status IN ('pending', 'approved', 'rejected')),
  requested_at timestamptz NOT NULL DEFAULT now(),
  reviewed_by  uuid        REFERENCES employees(id),
  reviewed_at  timestamptz
);

-- ── Enable RLS ───────────────────────────────────────────────

ALTER TABLE employees          ENABLE ROW LEVEL SECURITY;
ALTER TABLE attendance_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE leave_requests     ENABLE ROW LEVEL SECURITY;

-- ── Helper: is the calling user an admin? ────────────────────

CREATE OR REPLACE FUNCTION is_admin()
RETURNS boolean
LANGUAGE sql SECURITY DEFINER STABLE
AS $$
  SELECT EXISTS (
    SELECT 1 FROM employees
    WHERE id = auth.uid() AND role = 'admin'
  );
$$;

-- ── RLS policies: employees ──────────────────────────────────

CREATE POLICY "employees: own row or admin"
  ON employees FOR SELECT
  USING (id = auth.uid() OR is_admin());

CREATE POLICY "employees: admin insert"
  ON employees FOR INSERT
  WITH CHECK (is_admin());

CREATE POLICY "employees: own row update or admin"
  ON employees FOR UPDATE
  USING (id = auth.uid() OR is_admin());

CREATE POLICY "employees: admin delete"
  ON employees FOR DELETE
  USING (is_admin());

-- ── RLS policies: attendance_records ─────────────────────────

CREATE POLICY "attendance: own row or admin"
  ON attendance_records FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());

CREATE POLICY "attendance: own row insert or admin"
  ON attendance_records FOR INSERT
  WITH CHECK (employee_id = auth.uid() OR is_admin());

CREATE POLICY "attendance: own row update or admin"
  ON attendance_records FOR UPDATE
  USING (employee_id = auth.uid() OR is_admin());

CREATE POLICY "attendance: admin delete"
  ON attendance_records FOR DELETE
  USING (is_admin());

-- ── RLS policies: leave_requests ─────────────────────────────

CREATE POLICY "leave: own row or admin"
  ON leave_requests FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());

CREATE POLICY "leave: employee insert own"
  ON leave_requests FOR INSERT
  WITH CHECK (employee_id = auth.uid());

CREATE POLICY "leave: own pending update or admin"
  ON leave_requests FOR UPDATE
  USING (
    (employee_id = auth.uid() AND status = 'pending') OR is_admin()
  );

CREATE POLICY "leave: admin delete"
  ON leave_requests FOR DELETE
  USING (is_admin());

-- ── Trigger: auto-create attendance rows on leave approval ───

CREATE OR REPLACE FUNCTION handle_leave_approval()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
AS $$
DECLARE
  d date;
BEGIN
  IF NEW.status = 'approved' AND OLD.status <> 'approved' THEN
    d := NEW.start_date;
    WHILE d <= NEW.end_date LOOP
      INSERT INTO attendance_records (employee_id, date, status)
      VALUES (NEW.employee_id, d, 'on_leave')
      ON CONFLICT (employee_id, date)
        DO UPDATE SET status = 'on_leave';
      d := d + INTERVAL '1 day';
    END LOOP;

    IF NEW.reviewed_at IS NULL THEN
      NEW.reviewed_at := now();
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER on_leave_approved
  BEFORE UPDATE ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION handle_leave_approval();



-- ################ 002_create_employee_function.sql ################
-- ============================================================
-- Sproutbien — Admin: create employee + auth user in one call
-- Run this in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

-- Requires pgcrypto (enabled by default on all Supabase projects)
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE OR REPLACE FUNCTION create_employee(
  p_email       text,
  p_password    text,
  p_full_name   text,
  p_role        text DEFAULT 'employee',
  p_department  text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, extensions
AS $$
DECLARE
  v_user_id uuid;
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can create employees';
  END IF;

  v_user_id := gen_random_uuid();

  -- Insert into Supabase auth.users
  INSERT INTO auth.users (
    id, instance_id,
    email, encrypted_password,
    email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data,
    aud, role,
    created_at, updated_at,
    -- GoTrue can't scan NULL into these string columns ("Database error querying schema")
    confirmation_token, recovery_token,
    email_change_token_new, email_change_token_current, email_change,
    phone_change, phone_change_token, reauthentication_token
  ) VALUES (
    v_user_id,
    '00000000-0000-0000-0000-000000000000',
    p_email,
    crypt(p_password, gen_salt('bf')),
    NOW(),
    '{"provider":"email","providers":["email"]}'::jsonb,
    jsonb_build_object('full_name', p_full_name),
    'authenticated', 'authenticated',
    NOW(), NOW(),
    '', '',
    '', '', '',
    '', '', ''
  );

  -- Insert into auth.identities (needed for email login to work)
  INSERT INTO auth.identities (
    id, user_id, provider_id,
    identity_data, provider,
    last_sign_in_at, created_at, updated_at
  ) VALUES (
    v_user_id,
    v_user_id,
    p_email,
    jsonb_build_object('sub', v_user_id::text, 'email', p_email),
    'email',
    NOW(), NOW(), NOW()
  );

  -- Insert the employee profile
  INSERT INTO public.employees (id, full_name, email, role, department, status)
  VALUES (v_user_id, p_full_name, p_email, p_role, p_department, 'active');

  RETURN v_user_id;
END;
$$;



-- ################ 003_payroll.sql ################
-- ============================================================
-- Sproutbien — Payroll: salary per employee + working days
-- Run in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

-- Monthly gross salary on each employee profile
ALTER TABLE employees
  ADD COLUMN IF NOT EXISTS monthly_salary numeric(12, 2);

-- One row per calendar month stores the company working-day count
CREATE TABLE IF NOT EXISTS payroll_settings (
  year_month   text PRIMARY KEY,                          -- e.g. "2026-09"
  working_days integer NOT NULL
    CHECK (working_days > 0 AND working_days <= 31),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE payroll_settings ENABLE ROW LEVEL SECURITY;

-- Only admins can read or write payroll settings
CREATE POLICY "payroll_settings: admin only"
  ON payroll_settings FOR ALL
  USING (is_admin())
  WITH CHECK (is_admin());



-- ################ 004_fix_auth_null_tokens.sql ################
-- ============================================================
-- Sproutbien — Fix "Database error querying schema" on login
-- Users inserted directly into auth.users (seed.sql / create_employee)
-- had NULL token columns, which GoTrue cannot read. Backfill them.
-- Run this in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

UPDATE auth.users SET
  confirmation_token         = COALESCE(confirmation_token, ''),
  recovery_token             = COALESCE(recovery_token, ''),
  email_change_token_new     = COALESCE(email_change_token_new, ''),
  email_change_token_current = COALESCE(email_change_token_current, ''),
  email_change               = COALESCE(email_change, ''),
  phone_change               = COALESCE(phone_change, ''),
  phone_change_token         = COALESCE(phone_change_token, ''),
  reauthentication_token     = COALESCE(reauthentication_token, '')
WHERE confirmation_token IS NULL
   OR recovery_token IS NULL
   OR email_change_token_new IS NULL
   OR email_change_token_current IS NULL
   OR email_change IS NULL
   OR phone_change IS NULL
   OR phone_change_token IS NULL
   OR reauthentication_token IS NULL;



-- ################ 005_public_holidays.sql ################
-- ============================================================
-- Sproutbien — Public holidays (managed by admins, visible to all)
-- Run in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

CREATE TABLE IF NOT EXISTS public_holidays (
  date       date        PRIMARY KEY,
  name       text        NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public_holidays ENABLE ROW LEVEL SECURITY;

-- Every signed-in user sees holidays on their calendar
CREATE POLICY "public_holidays: authenticated read"
  ON public_holidays FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "public_holidays: admin insert"
  ON public_holidays FOR INSERT
  WITH CHECK (is_admin());

CREATE POLICY "public_holidays: admin update"
  ON public_holidays FOR UPDATE
  USING (is_admin());

CREATE POLICY "public_holidays: admin delete"
  ON public_holidays FOR DELETE
  USING (is_admin());



-- ################ 006_whatsapp_notifications.sql ################
-- ============================================================
-- Sproutbien — WhatsApp leave notifications
-- Run in: Supabase Dashboard → SQL Editor → New query
-- Setup steps (Meta app, Edge Function, Vault secrets): docs/WHATSAPP_SETUP.md
-- ============================================================

-- Employee WhatsApp number, digits only with country code (e.g. 919876543210)
ALTER TABLE employees
  ADD COLUMN IF NOT EXISTS phone text
  CHECK (phone ~ '^[1-9][0-9]{7,14}$');

-- pg_net lets the trigger call the Edge Function asynchronously
CREATE EXTENSION IF NOT EXISTS pg_net;

-- ── Trigger: notify on new request / approval / rejection ────

CREATE OR REPLACE FUNCTION notify_leave_whatsapp()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_event  text;
  v_url    text;
  v_secret text;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.status = 'pending' THEN
    v_event := 'leave_submitted';
  ELSIF TG_OP = 'UPDATE'
    AND NEW.status IS DISTINCT FROM OLD.status
    AND NEW.status IN ('approved', 'rejected') THEN
    v_event := 'leave_reviewed';
  ELSE
    RETURN NEW;
  END IF;

  SELECT decrypted_secret INTO v_url    FROM vault.decrypted_secrets WHERE name = 'leave_whatsapp_url';
  SELECT decrypted_secret INTO v_secret FROM vault.decrypted_secrets WHERE name = 'leave_whatsapp_secret';

  -- Not configured yet: skip silently so leave requests keep working
  IF v_url IS NULL OR v_secret IS NULL THEN
    RETURN NEW;
  END IF;

  -- Fire-and-forget; only the id is sent, the function re-reads the row itself
  PERFORM net.http_post(
    url     := v_url,
    body    := jsonb_build_object('event', v_event, 'leave_id', NEW.id),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-webhook-secret', v_secret
    )
  );

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_whatsapp ON leave_requests;

CREATE TRIGGER on_leave_whatsapp
  AFTER INSERT OR UPDATE OF status ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION notify_leave_whatsapp();



-- ################ 007_designation.sql ################
-- ============================================================
-- Sproutbien — Employee designation (job title), set by admins
-- Run in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

ALTER TABLE employees
  ADD COLUMN IF NOT EXISTS designation text;



-- ################ 008_breaks.sql ################
-- ============================================================
-- Sproutbien — Pause/resume breaks during the work day
-- Run in: Supabase Dashboard → SQL Editor → New query
-- ============================================================

-- break_started_at: set while the employee is on a break, NULL otherwise
-- break_seconds:    total of all finished breaks for that day
ALTER TABLE attendance_records
  ADD COLUMN IF NOT EXISTS break_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS break_seconds    integer NOT NULL DEFAULT 0
                                            CHECK (break_seconds >= 0);



-- ################ 009_half_day_leave.sql ################
-- ============================================================
-- Sproutbien — Half-day leave (morning / afternoon)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   Morning half-day   9:30 AM – 1:30 PM  → check-in opens at 1:30 PM
--   Afternoon half-day 1:30 PM – 5:30 PM  → auto check-out at 1:30 PM
-- Times are Asia/Kolkata.
-- ============================================================

-- ── Leave requests: full or half day ────────────────────────

ALTER TABLE leave_requests
  ADD COLUMN IF NOT EXISTS duration         text NOT NULL DEFAULT 'full'
                                            CHECK (duration IN ('full', 'half')),
  ADD COLUMN IF NOT EXISTS half_day_session text
                                            CHECK (half_day_session IN ('morning', 'afternoon'));

-- A half day is a single date with a session; a full day has no session
ALTER TABLE leave_requests DROP CONSTRAINT IF EXISTS leave_requests_half_day_shape;
ALTER TABLE leave_requests ADD CONSTRAINT leave_requests_half_day_shape CHECK (
  (duration = 'full' AND half_day_session IS NULL) OR
  (duration = 'half' AND half_day_session IS NOT NULL AND start_date = end_date)
);

-- ── Attendance: which half of the day is approved leave ─────

ALTER TABLE attendance_records
  ADD COLUMN IF NOT EXISTS half_day_session text
                           CHECK (half_day_session IN ('morning', 'afternoon'));

-- ── Approval trigger: half days tag the day instead of taking all of it ──

CREATE OR REPLACE FUNCTION handle_leave_approval()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
AS $$
DECLARE
  d date;
BEGIN
  IF NEW.status = 'approved' AND OLD.status <> 'approved' THEN
    IF NEW.duration = 'half' THEN
      -- Keep an existing check-in's present/late status; the other half is leave
      INSERT INTO attendance_records (employee_id, date, status, half_day_session)
      VALUES (NEW.employee_id, NEW.start_date, 'on_leave', NEW.half_day_session)
      ON CONFLICT (employee_id, date) DO UPDATE SET
        half_day_session = EXCLUDED.half_day_session,
        status = CASE WHEN attendance_records.check_in_time IS NULL
                      THEN 'on_leave' ELSE attendance_records.status END;
    ELSE
      d := NEW.start_date;
      WHILE d <= NEW.end_date LOOP
        INSERT INTO attendance_records (employee_id, date, status)
        VALUES (NEW.employee_id, d, 'on_leave')
        ON CONFLICT (employee_id, date)
          DO UPDATE SET status = 'on_leave', half_day_session = NULL;
        d := d + INTERVAL '1 day';
      END LOOP;
    END IF;

    IF NEW.reviewed_at IS NULL THEN
      NEW.reviewed_at := now();
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ── Auto check-out for afternoon half days ──────────────────
-- Closes the day at 1:30 PM (folding any running break into break_seconds),
-- even if the employee never opens the app. Returns how many rows it closed.

CREATE OR REPLACE FUNCTION auto_checkout_afternoon_half_days()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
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
    SELECT id, ((date + time '13:30') AT TIME ZONE 'Asia/Kolkata') AS cutoff
    FROM attendance_records
    WHERE half_day_session = 'afternoon'
      AND check_in_time IS NOT NULL
      AND check_out_time IS NULL
  ) c
  WHERE ar.id = c.id
    AND now() >= c.cutoff
    AND ar.check_in_time < c.cutoff;

  GET DIAGNOSTICS closed = ROW_COUNT;
  RETURN closed;
END;
$$;

REVOKE EXECUTE ON FUNCTION auto_checkout_afternoon_half_days() FROM PUBLIC, anon, authenticated;

-- Run every 5 minutes (re-running this file updates the job instead of duplicating it)
CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule(
  'half-day-auto-checkout',
  '*/5 * * * *',
  $$SELECT auto_checkout_afternoon_half_days()$$
);



-- ################ 010_cancel_leave.sql ################
-- ============================================================
-- Sproutbien — Employees can cancel leave (pending or approved)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Cancelling is allowed until 10 minutes before the leave starts:
--   full day / morning half day → starts 9:30 AM  → cancel by 9:20 AM
--   afternoon half day          → starts 1:30 PM  → cancel by 1:20 PM
-- Times are Asia/Kolkata. Admins are told via WhatsApp and in the app.
-- ============================================================

-- ── New status + cancellation bookkeeping ───────────────────

ALTER TABLE leave_requests DROP CONSTRAINT IF EXISTS leave_requests_status_check;
ALTER TABLE leave_requests ADD CONSTRAINT leave_requests_status_check
  CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled'));

ALTER TABLE leave_requests
  ADD COLUMN IF NOT EXISTS cancelled_at            timestamptz,
  ADD COLUMN IF NOT EXISTS cancelled_after_approval boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS cancel_seen_at          timestamptz;  -- set when an admin dismisses the in-app alert

-- ── Employees no longer update leave rows directly ──────────
-- The old policy let an employee edit their own pending request — including
-- setting status = 'approved'. Cancelling now goes through cancel_leave_request().

DROP POLICY IF EXISTS "leave: own pending update or admin" ON leave_requests;
DROP POLICY IF EXISTS "leave: admin update" ON leave_requests;
CREATE POLICY "leave: admin update"
  ON leave_requests FOR UPDATE
  USING (is_admin())
  WITH CHECK (is_admin());

-- ── When a leave request starts ─────────────────────────────

CREATE OR REPLACE FUNCTION leave_starts_at(p_start date, p_session text)
RETURNS timestamptz
LANGUAGE sql IMMUTABLE
AS $$
  SELECT (p_start + CASE WHEN p_session = 'afternoon' THEN time '13:30' ELSE time '09:30' END)
         AT TIME ZONE 'Asia/Kolkata'
$$;

-- ── Cancel (called by the employee from the Leave page) ─────

CREATE OR REPLACE FUNCTION cancel_leave_request(p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r leave_requests;
BEGIN
  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;

  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF now() >= leave_starts_at(r.start_date, r.half_day_session) - interval '10 minutes' THEN
    RAISE EXCEPTION 'Too late to cancel: leave can be cancelled up to 10 minutes before it starts';
  END IF;

  -- Undo what approval put on the attendance sheet (days without a check-in)
  IF r.status = 'approved' THEN
    IF r.duration = 'half' THEN
      DELETE FROM attendance_records
      WHERE employee_id = r.employee_id AND date = r.start_date
        AND check_in_time IS NULL AND status = 'on_leave';
      UPDATE attendance_records SET half_day_session = NULL
      WHERE employee_id = r.employee_id AND date = r.start_date
        AND half_day_session = r.half_day_session;
    ELSE
      DELETE FROM attendance_records
      WHERE employee_id = r.employee_id
        AND date BETWEEN r.start_date AND r.end_date
        AND check_in_time IS NULL AND status = 'on_leave';
    END IF;
  END IF;

  UPDATE leave_requests SET
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION cancel_leave_request(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION cancel_leave_request(uuid) TO authenticated;

-- ── WhatsApp: also notify admins on cancellation ────────────

CREATE OR REPLACE FUNCTION notify_leave_whatsapp()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_event  text;
  v_url    text;
  v_secret text;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.status = 'pending' THEN
    v_event := 'leave_submitted';
  ELSIF TG_OP = 'UPDATE'
    AND NEW.status IS DISTINCT FROM OLD.status
    AND NEW.status IN ('approved', 'rejected') THEN
    v_event := 'leave_reviewed';
  ELSIF TG_OP = 'UPDATE'
    AND NEW.status IS DISTINCT FROM OLD.status
    AND NEW.status = 'cancelled' THEN
    v_event := 'leave_cancelled';
  ELSE
    RETURN NEW;
  END IF;

  SELECT decrypted_secret INTO v_url    FROM vault.decrypted_secrets WHERE name = 'leave_whatsapp_url';
  SELECT decrypted_secret INTO v_secret FROM vault.decrypted_secrets WHERE name = 'leave_whatsapp_secret';

  -- Not configured yet: skip silently so leave requests keep working
  IF v_url IS NULL OR v_secret IS NULL THEN
    RETURN NEW;
  END IF;

  -- Fire-and-forget; only the id is sent, the function re-reads the row itself
  PERFORM net.http_post(
    url     := v_url,
    body    := jsonb_build_object('event', v_event, 'leave_id', NEW.id),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-webhook-secret', v_secret
    )
  );

  RETURN NEW;
END;
$$;



-- ################ 011_employee_update_admin_only.sql ################
-- ============================================================
-- Sproutbien — Only admins can edit employee profiles
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- The old policy let every employee UPDATE their own row, i.e. any column:
-- role (self-promote to admin), monthly_salary, phone, status, ...
-- Employees never edit their own profile in the app — all edits come from
-- the admin Employees page — so updates are now admin-only.
-- ============================================================

DROP POLICY IF EXISTS "employees: own row update or admin" ON employees;
DROP POLICY IF EXISTS "employees: admin update" ON employees;

CREATE POLICY "employees: admin update"
  ON employees FOR UPDATE
  USING (is_admin())
  WITH CHECK (is_admin());



-- ################ 012_same_day_leave_rules.sql ################
-- ============================================================
-- Sproutbien — Limits on leave requested for today
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- For leave starting today (Asia/Kolkata):
--                        not checked in         already checked in
--   full day             until 10:30 AM         not allowed
--   morning half day     any time               not allowed
--   afternoon half day   any time               until 1:30 PM
-- Leave can't start in the past. Mirrors sameDayLeaveBlock() in src/lib/halfDay.ts.
-- ============================================================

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
BEGIN
  IF NEW.start_date < v_today THEN
    RAISE EXCEPTION 'Leave can''t start in the past';
  END IF;
  IF NEW.start_date > v_today THEN
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM attendance_records
    WHERE employee_id = NEW.employee_id AND date = v_today AND check_in_time IS NOT NULL
  ) INTO v_checked_in;

  IF v_checked_in THEN
    IF NEW.duration = 'full' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take a full day''s leave for today';
    ELSIF NEW.half_day_session = 'morning' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take the morning off';
    ELSIF v_time > time '13:30' THEN
      RAISE EXCEPTION 'Afternoon half-day leave for today can only be requested until 1:30 PM';
    END IF;
  ELSIF NEW.duration = 'full' AND v_time > time '10:30' THEN
    RAISE EXCEPTION 'Full-day leave for today can only be requested until 10:30 AM. You can still request a half day';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_request_timing ON leave_requests;

CREATE TRIGGER on_leave_request_timing
  BEFORE INSERT ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION check_leave_request_timing();



-- ################ 013_attendance_corrections.sql ################
-- ============================================================
-- Sproutbien — Attendance correction requests
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Employees ask to fix their check-in and/or check-out time for a day in the
-- last 7 days (today included). An admin approves (optionally adjusting the
-- times) or rejects. Approval writes the times onto attendance_records and
-- re-applies the late / half-day rules. Times are Asia/Kolkata.
-- ============================================================

CREATE TABLE IF NOT EXISTS attendance_corrections (
  id                   uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id          uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  date                 date        NOT NULL,
  -- What the employee asks for; NULL = leave that time as it is
  requested_check_in   timestamptz,
  requested_check_out  timestamptz,
  reason               text        NOT NULL CHECK (length(trim(reason)) > 0),
  -- The record as it was when the request was made
  original_check_in    timestamptz,
  original_check_out   timestamptz,
  status               text        NOT NULL DEFAULT 'pending'
                                   CHECK (status IN ('pending', 'approved', 'rejected')),
  -- What the admin actually applied (may differ from the request)
  approved_check_in    timestamptz,
  approved_check_out   timestamptz,
  admin_note           text,
  requested_at         timestamptz NOT NULL DEFAULT now(),
  reviewed_by          uuid        REFERENCES employees(id),
  reviewed_at          timestamptz,
  CHECK (requested_check_in IS NOT NULL OR requested_check_out IS NOT NULL)
);

-- One open request per employee per day
CREATE UNIQUE INDEX IF NOT EXISTS attendance_corrections_one_pending
  ON attendance_corrections (employee_id, date) WHERE status = 'pending';

ALTER TABLE attendance_corrections ENABLE ROW LEVEL SECURITY;

CREATE POLICY "corrections: own row or admin"
  ON attendance_corrections FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());

CREATE POLICY "corrections: employee insert own"
  ON attendance_corrections FOR INSERT
  WITH CHECK (employee_id = auth.uid());

-- Employees can withdraw a request that hasn't been decided yet
CREATE POLICY "corrections: withdraw own pending"
  ON attendance_corrections FOR DELETE
  USING (employee_id = auth.uid() AND status = 'pending');

-- Admins reject directly; approval goes through approve_attendance_correction()
CREATE POLICY "corrections: admin update"
  ON attendance_corrections FOR UPDATE
  USING (is_admin())
  WITH CHECK (is_admin());

-- ── Validate new requests ───────────────────────────────────

CREATE OR REPLACE FUNCTION check_attendance_correction()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_rec   attendance_records;
BEGIN
  IF NEW.date > v_today OR NEW.date < v_today - 6 THEN
    RAISE EXCEPTION 'Corrections can only be requested for the last 7 days';
  END IF;
  IF (NEW.requested_check_in  IS NOT NULL AND (NEW.requested_check_in  AT TIME ZONE 'Asia/Kolkata')::date <> NEW.date)
  OR (NEW.requested_check_out IS NOT NULL AND (NEW.requested_check_out AT TIME ZONE 'Asia/Kolkata')::date <> NEW.date) THEN
    RAISE EXCEPTION 'Corrected times must be on the day being corrected';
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

DROP TRIGGER IF EXISTS on_attendance_correction_insert ON attendance_corrections;
CREATE TRIGGER on_attendance_correction_insert
  BEFORE INSERT ON attendance_corrections
  FOR EACH ROW EXECUTE FUNCTION check_attendance_correction();

-- ── Status for a check-in time (mirrors checkInFields() in useAttendance.ts) ──
--   ≤ 9:40 present · 9:41–11:30 late · after 11:30 morning half day
--   On a morning half day: present until 1:30 PM, late after.

CREATE OR REPLACE FUNCTION check_in_status(p_check_in timestamptz, p_session text, OUT status text, OUT session text)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
  v_local   timestamp := p_check_in AT TIME ZONE 'Asia/Kolkata';
  v_minutes integer   := extract(hour FROM v_local)::integer * 60 + extract(minute FROM v_local)::integer;
BEGIN
  session := COALESCE(p_session, CASE WHEN v_minutes > 11 * 60 + 30 THEN 'morning' END);
  IF session = 'morning' THEN
    status := CASE WHEN v_minutes <= 13 * 60 + 30 THEN 'present' ELSE 'late' END;
  ELSE
    status := CASE WHEN v_minutes <= 9 * 60 + 40 THEN 'present' ELSE 'late' END;
  END IF;
END;
$$;

-- ── Approve (admin), optionally with adjusted times ─────────
-- p_check_in / p_check_out NULL = keep what's on the record.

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

  IF v_in IS NULL THEN
    RAISE EXCEPTION 'A check-in time is needed';
  END IF;
  IF (v_in AT TIME ZONE 'Asia/Kolkata')::date <> c.date
  OR (v_out IS NOT NULL AND (v_out AT TIME ZONE 'Asia/Kolkata')::date <> c.date) THEN
    RAISE EXCEPTION 'Times must be on the day being corrected';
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
  SELECT * INTO v_result FROM check_in_status(v_in, v_leave);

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

REVOKE EXECUTE ON FUNCTION approve_attendance_correction(uuid, timestamptz, timestamptz, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION approve_attendance_correction(uuid, timestamptz, timestamptz, text) TO authenticated;



-- ################ 014_leave_types_balances.sql ################
-- ============================================================
-- Sproutbien — Leave types and balances
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Policy:
--   • Types: Casual 12/yr, Sick 12/yr, Earned 12/yr (paid, 1 day a month each) + Loss of Pay (unpaid).
--     Quotas are editable by admins (leave_types table).
--   • Leave year: 1 April – 31 March. The first tracked year is Apr 2026 – Mar 2027.
--   • Accrual: every paid type is credited monthly (quota / 12) on the 1st,
--     from the joining month if the employee joined during the year.
--   • Carry forward at year end: Earned up to 24 days; Casual and Sick lapse.
--   • Sundays and public holidays inside a leave don't count; a half day is 0.5.
--   • On approval, days beyond the available balance become Loss of Pay.
--   • Admins can adjust balances (+/-) with a reason.
--   • Paid leave now counts as a paid day in payroll (attendance_records.paid_leave).
-- ============================================================

-- ── Leave types ─────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS leave_types (
  code              text    PRIMARY KEY,
  name              text    NOT NULL,
  is_paid           boolean NOT NULL,
  yearly_quota      numeric(5, 2) NOT NULL DEFAULT 0 CHECK (yearly_quota >= 0),
  carry_forward_cap numeric(5, 2) NOT NULL DEFAULT 0 CHECK (carry_forward_cap >= 0),
  sort_order        integer NOT NULL DEFAULT 0
);

INSERT INTO leave_types (code, name, is_paid, yearly_quota, carry_forward_cap, sort_order) VALUES
  ('casual', 'Casual Leave', true,  12, 0,  1),
  ('sick',   'Sick Leave',   true,  12, 0,  2),
  ('earned', 'Earned Leave', true,  12, 24, 3),
  ('lop',    'Loss of Pay',  false,  0, 0,  4)
ON CONFLICT (code) DO NOTHING;

ALTER TABLE leave_types ENABLE ROW LEVEL SECURITY;

CREATE POLICY "leave_types: everyone reads"
  ON leave_types FOR SELECT USING (auth.uid() IS NOT NULL);
CREATE POLICY "leave_types: admin update"
  ON leave_types FOR UPDATE USING (is_admin()) WITH CHECK (is_admin());

-- ── Joining date (accrual starts from the joining month) ────
-- NULL = joined before the current leave year (full-year accrual).

ALTER TABLE employees ADD COLUMN IF NOT EXISTS joining_date date;

-- ── Leave requests: type, working days, paid / LOP split ────

ALTER TABLE leave_requests
  ADD COLUMN IF NOT EXISTS leave_type text NOT NULL DEFAULT 'casual' REFERENCES leave_types(code),
  ADD COLUMN IF NOT EXISTS days       numeric(5, 1),   -- working days requested (set on insert)
  ADD COLUMN IF NOT EXISTS paid_days  numeric(5, 1),   -- set on approval
  ADD COLUMN IF NOT EXISTS lop_days   numeric(5, 1);   -- set on approval

-- How much of each attendance day is covered by paid leave (0, 0.5 or 1)
ALTER TABLE attendance_records
  ADD COLUMN IF NOT EXISTS paid_leave numeric(2, 1) NOT NULL DEFAULT 0;

-- ── Manual balance adjustments ──────────────────────────────

CREATE TABLE IF NOT EXISTS leave_adjustments (
  id          uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  leave_type  text        NOT NULL REFERENCES leave_types(code),
  leave_year  integer     NOT NULL,           -- 2026 = Apr 2026 – Mar 2027
  days        numeric(5, 1) NOT NULL CHECK (days <> 0),
  reason      text        NOT NULL CHECK (length(trim(reason)) > 0),
  created_by  uuid        REFERENCES employees(id) DEFAULT auth.uid(),
  created_at  timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE leave_adjustments ENABLE ROW LEVEL SECURITY;

CREATE POLICY "leave_adjustments: own or admin"
  ON leave_adjustments FOR SELECT USING (employee_id = auth.uid() OR is_admin());
CREATE POLICY "leave_adjustments: admin insert"
  ON leave_adjustments FOR INSERT WITH CHECK (is_admin());

-- ── Helpers ─────────────────────────────────────────────────

-- Leave year a date falls in: Apr 2026 – Mar 2027 → 2026
CREATE OR REPLACE FUNCTION leave_year_of(d date)
RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN extract(month FROM d) >= 4 THEN extract(year FROM d)::integer
              ELSE extract(year FROM d)::integer - 1 END
$$;

-- Working days in a leave: Sundays and public holidays don't count; a half day is 0.5
CREATE OR REPLACE FUNCTION leave_working_days(p_start date, p_end date, p_duration text)
RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END * count(*)
  FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
  WHERE extract(dow FROM g.d) <> 0
    AND NOT EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = g.d::date)
$$;

-- Months credited in leave year y, up to and including the month of p_through
CREATE OR REPLACE FUNCTION leave_months_credited(p_employee uuid, y integer, p_through date)
RETURNS integer LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_first date := make_date(y, 4, 1);
  v_last  date := least(date_trunc('month', p_through)::date, make_date(y + 1, 3, 1));
  v_join  date;
BEGIN
  SELECT date_trunc('month', joining_date)::date INTO v_join FROM employees WHERE id = p_employee;
  IF v_join IS NOT NULL AND v_join > v_first THEN v_first := v_join; END IF;
  IF v_last < v_first THEN RETURN 0; END IF;
  RETURN (extract(year FROM age(v_last, v_first)) * 12 + extract(month FROM age(v_last, v_first)))::integer + 1;
END;
$$;

-- Closing balance of a paid type at the end of leave year y (before carry-forward cap)
CREATE OR REPLACE FUNCTION leave_closing_balance(p_employee uuid, p_type text, y integer)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  t leave_types;
BEGIN
  SELECT * INTO t FROM leave_types WHERE code = p_type;
  RETURN leave_carried_in(p_employee, p_type, y)
    + t.yearly_quota / 12 * leave_months_credited(p_employee, y, make_date(y + 1, 3, 1))
    + COALESCE((SELECT sum(days) FROM leave_adjustments
                WHERE employee_id = p_employee AND leave_type = p_type AND leave_year = y), 0)
    - COALESCE((SELECT sum(paid_days) FROM leave_requests
                WHERE employee_id = p_employee AND leave_type = p_type AND status = 'approved'
                  AND leave_year_of(start_date) = y), 0);
END;
$$;

-- Carried into year y from y-1 (capped). 2026 is the first tracked year.
CREATE OR REPLACE FUNCTION leave_carried_in(p_employee uuid, p_type text, y integer)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_cap numeric;
BEGIN
  SELECT carry_forward_cap INTO v_cap FROM leave_types WHERE code = p_type;
  IF y <= 2026 OR COALESCE(v_cap, 0) = 0 THEN RETURN 0; END IF;
  RETURN least(v_cap, greatest(0, leave_closing_balance(p_employee, p_type, y - 1)));
END;
$$;

-- ── Balances (employee sees own; admin sees anyone) ─────────
-- As of p_as_of: credits up to that month, leave taken in that leave year.

CREATE OR REPLACE FUNCTION leave_balances(p_employee uuid, p_as_of date DEFAULT NULL)
RETURNS TABLE (
  leave_type   text,
  name         text,
  is_paid      boolean,
  yearly_quota numeric,
  carried      numeric,
  accrued      numeric,
  adjusted     numeric,
  used         numeric,
  pending      numeric,
  available    numeric
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of date := COALESCE(p_as_of, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  y       integer := leave_year_of(v_as_of);
BEGIN
  -- auth.uid() is NULL only for trusted server-side callers (SQL editor, triggers, cron)
  IF auth.uid() IS NOT NULL AND p_employee <> auth.uid() AND NOT is_admin() THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;

  RETURN QUERY
  WITH base AS (
    SELECT
      t.code, t.name, t.is_paid, t.yearly_quota, t.sort_order,
      CASE WHEN t.is_paid THEN leave_carried_in(p_employee, t.code, y) ELSE 0 END AS carried,
      CASE WHEN t.is_paid THEN round(t.yearly_quota / 12 * leave_months_credited(p_employee, y, v_as_of), 2) ELSE 0 END AS accrued,
      COALESCE((SELECT sum(a.days) FROM leave_adjustments a
                WHERE a.employee_id = p_employee AND a.leave_type = t.code AND a.leave_year = y), 0) AS adjusted,
      CASE WHEN t.is_paid
        THEN COALESCE((SELECT sum(r.paid_days) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.leave_type = t.code AND r.status = 'approved'
                         AND leave_year_of(r.start_date) = y), 0)
        -- Loss of Pay row: every unpaid day, whichever type it was requested as
        ELSE COALESCE((SELECT sum(r.lop_days) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.status = 'approved'
                         AND leave_year_of(r.start_date) = y), 0)
      END AS used,
      COALESCE((SELECT sum(r.days) FROM leave_requests r
                WHERE r.employee_id = p_employee AND r.leave_type = t.code AND r.status = 'pending'
                  AND leave_year_of(r.start_date) = y), 0) AS pending
    FROM leave_types t
  )
  SELECT b.code, b.name, b.is_paid, b.yearly_quota, b.carried, b.accrued, b.adjusted, b.used, b.pending,
         CASE WHEN b.is_paid THEN b.carried + b.accrued + b.adjusted - b.used END
  FROM base b
  ORDER BY b.sort_order;
END;
$$;

REVOKE EXECUTE ON FUNCTION leave_balances(uuid, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION leave_balances(uuid, date) TO authenticated;

-- ── Working days are computed on insert ─────────────────────

CREATE OR REPLACE FUNCTION set_leave_request_days()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.days      := leave_working_days(NEW.start_date, NEW.end_date, NEW.duration);
  NEW.paid_days := NULL;
  NEW.lop_days  := NULL;
  IF NEW.days = 0 THEN
    RAISE EXCEPTION 'The selected dates are all Sundays or public holidays — no leave is needed';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_request_days ON leave_requests;
CREATE TRIGGER on_leave_request_days
  BEFORE INSERT ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION set_leave_request_days();

-- ── Put an approved leave on the attendance sheet ───────────
-- Working days only; paid days fill the earliest dates, the rest is LOP.

CREATE OR REPLACE FUNCTION apply_leave_to_attendance(
  p_employee uuid, p_start date, p_end date, p_duration text, p_session text, p_paid numeric
)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  d         date;
  v_portion numeric := CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END;
  v_left    numeric := COALESCE(p_paid, 0);
  v_paid    numeric;
BEGIN
  FOR d IN
    SELECT g.d::date FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
    WHERE extract(dow FROM g.d) <> 0
      AND NOT EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = g.d::date)
    ORDER BY 1
  LOOP
    v_paid := least(v_portion, v_left);
    v_left := v_left - v_paid;

    IF p_duration = 'half' THEN
      -- Keep an existing check-in's present/late status; the other half is leave
      INSERT INTO attendance_records (employee_id, date, status, half_day_session, paid_leave)
      VALUES (p_employee, d, 'on_leave', p_session, v_paid)
      ON CONFLICT (employee_id, date) DO UPDATE SET
        half_day_session = EXCLUDED.half_day_session,
        paid_leave       = EXCLUDED.paid_leave,
        status = CASE WHEN attendance_records.check_in_time IS NULL
                      THEN 'on_leave' ELSE attendance_records.status END;
    ELSE
      -- A day they actually checked in keeps its status
      INSERT INTO attendance_records (employee_id, date, status, paid_leave)
      VALUES (p_employee, d, 'on_leave', v_paid)
      ON CONFLICT (employee_id, date) DO UPDATE SET
        paid_leave = EXCLUDED.paid_leave,
        status = CASE WHEN attendance_records.check_in_time IS NULL
                      THEN 'on_leave' ELSE attendance_records.status END,
        half_day_session = CASE WHEN attendance_records.check_in_time IS NULL
                                THEN NULL ELSE attendance_records.half_day_session END;
    END IF;
  END LOOP;
END;
$$;

-- ── Approval: split into paid / LOP, then mark attendance ───

CREATE OR REPLACE FUNCTION handle_leave_approval()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_paid_type boolean;
  v_available numeric;
BEGIN
  IF NEW.status = 'approved' AND OLD.status <> 'approved' THEN
    NEW.days := COALESCE(NEW.days, leave_working_days(NEW.start_date, NEW.end_date, NEW.duration));
    SELECT is_paid INTO v_paid_type FROM leave_types WHERE code = NEW.leave_type;

    IF v_paid_type THEN
      -- Balance as of the leave's start (this request isn't counted as used yet)
      SELECT b.available INTO v_available
      FROM leave_balances(NEW.employee_id, NEW.start_date) b
      WHERE b.leave_type = NEW.leave_type;
      NEW.paid_days := least(NEW.days, greatest(0, floor(COALESCE(v_available, 0) * 2) / 2));
    ELSE
      NEW.paid_days := 0;
    END IF;
    NEW.lop_days := NEW.days - NEW.paid_days;

    PERFORM apply_leave_to_attendance(NEW.employee_id, NEW.start_date, NEW.end_date,
                                      NEW.duration, NEW.half_day_session, NEW.paid_days);

    IF NEW.reviewed_at IS NULL THEN
      NEW.reviewed_at := now();
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ── Cancelling also clears paid leave from attendance ───────

CREATE OR REPLACE FUNCTION cancel_leave_request(p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r leave_requests;
BEGIN
  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;

  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF now() >= leave_starts_at(r.start_date, r.half_day_session) - interval '10 minutes' THEN
    RAISE EXCEPTION 'Too late to cancel: leave can be cancelled up to 10 minutes before it starts';
  END IF;

  -- Undo what approval put on the attendance sheet (days without a check-in)
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN r.start_date AND r.end_date
      AND check_in_time IS NULL AND status = 'on_leave';
    UPDATE attendance_records SET
      paid_leave = 0,
      half_day_session = CASE WHEN r.duration = 'half' THEN NULL ELSE half_day_session END
    WHERE employee_id = r.employee_id
      AND date BETWEEN r.start_date AND r.end_date;
  END IF;

  UPDATE leave_requests SET
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;

-- ── Back-fill existing requests ─────────────────────────────
-- Existing leave is Casual (column default). Approved leave is split against
-- the Casual balance in date order, and its attendance days are updated.

UPDATE leave_requests SET days = leave_working_days(start_date, end_date, duration) WHERE days IS NULL;

-- Old approvals also marked Sundays / holidays as leave; new ones don't
DELETE FROM attendance_records a
WHERE a.status = 'on_leave' AND a.check_in_time IS NULL
  AND (extract(dow FROM a.date) = 0 OR EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = a.date));

DO $$
DECLARE
  r           leave_requests;
  v_available numeric;
  v_paid      numeric;
BEGIN
  FOR r IN SELECT * FROM leave_requests WHERE status = 'approved' AND paid_days IS NULL ORDER BY start_date, requested_at LOOP
    SELECT b.available INTO v_available
    FROM leave_balances(r.employee_id, r.start_date) b
    WHERE b.leave_type = r.leave_type;
    v_paid := least(r.days, greatest(0, floor(COALESCE(v_available, 0) * 2) / 2));
    UPDATE leave_requests SET paid_days = v_paid, lop_days = r.days - v_paid WHERE id = r.id;
    -- Only touch attendance days still marked as leave
    PERFORM apply_leave_to_attendance(r.employee_id, r.start_date, r.end_date, r.duration, r.half_day_session, v_paid);
  END LOOP;
END;
$$;



-- ################ 015_no_overlapping_leave.sql ################
-- ============================================================
-- Sproutbien — No leave on days that already have leave
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- A new request can't overlap a pending or approved request of the same
-- employee. Cancelled and rejected requests free their days again.
-- Exception: the other half of a half day (morning + afternoon) is allowed.
-- ============================================================

CREATE OR REPLACE FUNCTION check_leave_overlap()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  clash leave_requests;
BEGIN
  -- Serialise requests per employee so two submissions at once can't both slip through
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));

  SELECT * INTO clash
  FROM leave_requests r
  WHERE r.employee_id = NEW.employee_id
    AND r.status IN ('pending', 'approved')
    AND r.start_date <= NEW.end_date
    AND r.end_date   >= NEW.start_date
    AND NOT (r.duration = 'half' AND NEW.duration = 'half'
             AND r.half_day_session IS DISTINCT FROM NEW.half_day_session)
  ORDER BY r.start_date
  LIMIT 1;

  IF clash.id IS NOT NULL THEN
    RAISE EXCEPTION 'You already have % leave for %. Cancel it first if you want to change it.',
      clash.status,
      CASE WHEN clash.start_date = clash.end_date
           THEN to_char(clash.start_date, 'DD Mon YYYY')
             || CASE WHEN clash.duration = 'half' THEN ' (' || clash.half_day_session || ' half day)' ELSE '' END
           ELSE to_char(clash.start_date, 'DD Mon') || ' – ' || to_char(clash.end_date, 'DD Mon YYYY')
      END;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_overlap ON leave_requests;
CREATE TRIGGER on_leave_overlap
  BEFORE INSERT ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION check_leave_overlap();

-- Overlaps that already exist (e.g. from testing) are listed by this query;
-- cancel or reject the duplicates:
--
-- SELECT e.full_name, a.start_date, a.end_date, a.status, b.start_date, b.end_date, b.status
-- FROM leave_requests a
-- JOIN leave_requests b ON a.employee_id = b.employee_id AND a.id < b.id
--   AND a.start_date <= b.end_date AND a.end_date >= b.start_date
--   AND NOT (a.duration = 'half' AND b.duration = 'half' AND a.half_day_session IS DISTINCT FROM b.half_day_session)
-- JOIN employees e ON e.id = a.employee_id
-- WHERE a.status IN ('pending', 'approved') AND b.status IN ('pending', 'approved');



-- ################ 016_leave_balance_check.sql ################
-- ============================================================
-- Sproutbien — Paid leave can't exceed the credited balance
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- A Casual / Sick / Earned request is refused when it needs more days than
-- are free right now: credited so far (+ carried, + adjustments), minus
-- approved and pending leave of that type in the same leave year.
-- Future months' credit can't be booked ahead, so the balance never goes negative.
-- Loss of Pay is unpaid and always allowed.
-- ============================================================

-- The date whose balance a request in leave year of p_start is checked against:
-- today for this leave year, 1 April for a later one, 31 March for an earlier one.
CREATE OR REPLACE FUNCTION leave_bookable_as_of(p_start date)
RETURNS date LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_today date    := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  y       integer := leave_year_of(p_start);
BEGIN
  IF y = leave_year_of(v_today) THEN RETURN v_today; END IF;
  IF y > leave_year_of(v_today) THEN RETURN make_date(y, 4, 1); END IF;
  RETURN make_date(y + 1, 3, 31);
END;
$$;

CREATE OR REPLACE FUNCTION check_leave_balance()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_type  leave_types;
  v_bal   record;
  v_days  numeric := leave_working_days(NEW.start_date, NEW.end_date, NEW.duration);
  v_free  numeric;
BEGIN
  SELECT * INTO v_type FROM leave_types WHERE code = NEW.leave_type;
  IF NOT COALESCE(v_type.is_paid, false) THEN RETURN NEW; END IF;

  -- Same per-employee lock as the overlap check, so two requests at once can't both fit
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));

  SELECT b.available, b.pending INTO v_bal
  FROM leave_balances(NEW.employee_id, leave_bookable_as_of(NEW.start_date)) b
  WHERE b.leave_type = NEW.leave_type;

  v_free := greatest(0, COALESCE(v_bal.available, 0) - COALESCE(v_bal.pending, 0));

  IF v_days > v_free THEN
    IF v_free = 0 THEN
      RAISE EXCEPTION 'You have no % left%. Choose another leave type or Loss of Pay.',
        v_type.name,
        CASE WHEN COALESCE(v_bal.pending, 0) > 0
             THEN ' (' || trim_scale(v_bal.pending) || ' day(s) are waiting for approval)' ELSE '' END;
    END IF;
    RAISE EXCEPTION 'Not enough %: this request needs % day(s) but only % % available%. Pick fewer days or choose Loss of Pay.',
      v_type.name, trim_scale(v_days), trim_scale(v_free),
      CASE WHEN v_free = 1 THEN 'is' ELSE 'are' END,
      CASE WHEN COALESCE(v_bal.pending, 0) > 0
           THEN ' (after ' || trim_scale(v_bal.pending) || ' day(s) waiting for approval)' ELSE '' END;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_balance ON leave_requests;
CREATE TRIGGER on_leave_balance
  BEFORE INSERT ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION check_leave_balance();

-- Balances already below zero (from leave booked before this check) are listed by:
--
-- SELECT e.full_name, b.name, b.available
-- FROM employees e, leave_balances(e.id) b
-- WHERE b.is_paid AND b.available < 0;



-- ################ 017_leave_accrual_start.sql ################
-- ============================================================
-- Sproutbien — Leave credit starts October 2026
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- The system was reset on 30 Sep 2026. Paid leave is credited from
-- October 2026 (1 day per type on 1 Oct), not from April, so everyone
-- starts at 0. Later joiners still start from their joining month.
-- ============================================================

CREATE OR REPLACE FUNCTION leave_months_credited(p_employee uuid, y integer, p_through date)
RETURNS integer LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_first date := greatest(make_date(y, 4, 1), date '2026-10-01');   -- nothing credited before tracking started
  v_last  date := least(date_trunc('month', p_through)::date, make_date(y + 1, 3, 1));
  v_join  date;
BEGIN
  SELECT date_trunc('month', joining_date)::date INTO v_join FROM employees WHERE id = p_employee;
  IF v_join IS NOT NULL AND v_join > v_first THEN v_first := v_join; END IF;
  IF v_last < v_first THEN RETURN 0; END IF;
  RETURN (extract(year FROM age(v_last, v_first)) * 12 + extract(month FROM age(v_last, v_first)))::integer + 1;
END;
$$;

-- Check (as of today = 30 Sep 2026 this should be 0 for everyone; from 1 Oct, 1):
-- SELECT e.full_name, b.name, b.accrued, b.available
-- FROM employees e, leave_balances(e.id) b WHERE b.is_paid ORDER BY 1, 2;



-- ################ 018_employee_bin.sql ################
-- ============================================================
-- Sproutbien — Delete employees to a bin (kept 6 months)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Deleting an employee moves them to the bin: employees.deleted_at is set,
-- status becomes 'inactive' (so every report / attendance / leave list that
-- filters on active staff drops them) and their login is blocked.
-- From the bin an admin can restore them, or delete them permanently.
-- A daily pg_cron job permanently deletes anyone binned more than 6 months ago.
--
-- Permanent delete removes the auth user; employees, attendance, leave,
-- corrections and leave adjustments cascade away with it. Rows they *reviewed*
-- as an admin are kept, with the reviewer cleared.
-- ============================================================

ALTER TABLE employees ADD COLUMN IF NOT EXISTS deleted_at timestamptz;

-- ── A binned admin is no longer an admin ────────────────────
CREATE OR REPLACE FUNCTION is_admin()
RETURNS boolean
LANGUAGE sql SECURITY DEFINER STABLE
AS $$
  SELECT EXISTS (
    SELECT 1 FROM employees
    WHERE id = auth.uid() AND role = 'admin' AND deleted_at IS NULL
  );
$$;

-- ── Reviewer / creator links must not block a permanent delete ──
ALTER TABLE leave_requests DROP CONSTRAINT IF EXISTS leave_requests_reviewed_by_fkey;
ALTER TABLE leave_requests
  ADD CONSTRAINT leave_requests_reviewed_by_fkey
  FOREIGN KEY (reviewed_by) REFERENCES employees(id) ON DELETE SET NULL;

ALTER TABLE attendance_corrections DROP CONSTRAINT IF EXISTS attendance_corrections_reviewed_by_fkey;
ALTER TABLE attendance_corrections
  ADD CONSTRAINT attendance_corrections_reviewed_by_fkey
  FOREIGN KEY (reviewed_by) REFERENCES employees(id) ON DELETE SET NULL;

ALTER TABLE leave_adjustments DROP CONSTRAINT IF EXISTS leave_adjustments_created_by_fkey;
ALTER TABLE leave_adjustments
  ADD CONSTRAINT leave_adjustments_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES employees(id) ON DELETE SET NULL;

-- ── Move to bin ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION bin_employee(p_employee uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can delete employees';
  END IF;
  IF p_employee = auth.uid() THEN
    RAISE EXCEPTION 'You cannot delete your own account';
  END IF;

  UPDATE employees
     SET deleted_at = now(), status = 'inactive'
   WHERE id = p_employee AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Employee not found or already in the bin';
  END IF;

  -- Block login and sign them out everywhere
  UPDATE auth.users SET banned_until = 'infinity' WHERE id = p_employee;
  DELETE FROM auth.sessions WHERE user_id = p_employee;
END;
$$;

-- ── Restore from bin (comes back active) ────────────────────
CREATE OR REPLACE FUNCTION restore_employee(p_employee uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can restore employees';
  END IF;

  UPDATE employees
     SET deleted_at = NULL, status = 'active'
   WHERE id = p_employee AND deleted_at IS NOT NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Employee is not in the bin';
  END IF;

  UPDATE auth.users SET banned_until = NULL WHERE id = p_employee;
END;
$$;

-- ── Delete permanently (only from the bin) ──────────────────
CREATE OR REPLACE FUNCTION purge_employee(p_employee uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can delete employees';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM employees WHERE id = p_employee AND deleted_at IS NOT NULL) THEN
    RAISE EXCEPTION 'Only employees in the bin can be deleted permanently';
  END IF;

  DELETE FROM auth.users WHERE id = p_employee;   -- cascades to employees and their records
END;
$$;

-- ── Daily auto-purge of anyone binned > 6 months ago ────────
CREATE OR REPLACE FUNCTION purge_expired_binned_employees()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  purged integer;
BEGIN
  DELETE FROM auth.users
   WHERE id IN (SELECT id FROM employees WHERE deleted_at < now() - interval '6 months');
  GET DIAGNOSTICS purged = ROW_COUNT;
  RETURN purged;
END;
$$;

REVOKE EXECUTE ON FUNCTION purge_expired_binned_employees() FROM PUBLIC, anon, authenticated;

-- 03:00 IST every day (21:30 UTC). Re-running this file updates the job.
CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule(
  'purge-binned-employees',
  '30 21 * * *',
  $$SELECT purge_expired_binned_employees()$$
);



-- ################ 019_employee_profile.sql ################
-- ============================================================
-- Sproutbien — Employee management: full profile + employment status
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Adds to employees: employee ID (SB001…), profile photo, employment type,
-- work location, reporting manager, emergency contact, last working day,
-- and the full employment-status list:
--
--   active, probation, on_notice   → work normally
--   on_long_leave                   → can log in, not marked Absent
--   resigned, terminated, inactive  → login blocked, left out of
--                                     attendance / leave / payroll lists
--
-- HR notes live in their own admin-only table (employees can read their
-- own employees row, so they can't go there).
-- Department / work location / employment type come from admin-managed
-- lists (employee_options).
-- ============================================================

-- ── Employment status ───────────────────────────────────────
ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_status_check;
ALTER TABLE employees ADD CONSTRAINT employees_status_check
  CHECK (status IN ('active', 'probation', 'on_notice', 'on_long_leave', 'resigned', 'terminated', 'inactive'));

-- ── New profile columns ─────────────────────────────────────
ALTER TABLE employees
  ADD COLUMN IF NOT EXISTS employee_code              text,
  ADD COLUMN IF NOT EXISTS photo_path                 text,   -- object path in the 'avatars' bucket
  ADD COLUMN IF NOT EXISTS employment_type            text,
  ADD COLUMN IF NOT EXISTS work_location              text,
  ADD COLUMN IF NOT EXISTS reporting_manager_id       uuid REFERENCES employees(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS last_working_day           date,
  ADD COLUMN IF NOT EXISTS emergency_contact_name     text,
  ADD COLUMN IF NOT EXISTS emergency_contact_relation text,
  ADD COLUMN IF NOT EXISTS emergency_contact_phone    text;

ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_manager_not_self;
ALTER TABLE employees ADD CONSTRAINT employees_manager_not_self
  CHECK (reporting_manager_id IS NULL OR reporting_manager_id <> id);

-- ── Employee ID: SB001, SB002, … (editable, unique) ─────────
CREATE SEQUENCE IF NOT EXISTS employee_code_seq;

-- Backfill existing staff in the order they were added
WITH numbered AS (
  SELECT id, row_number() OVER (ORDER BY created_at, full_name) AS n
  FROM employees WHERE employee_code IS NULL
)
UPDATE employees e
   SET employee_code = 'SB' || lpad((n + (SELECT count(*) FROM employees WHERE employee_code IS NOT NULL))::text, 3, '0')
  FROM numbered WHERE e.id = numbered.id;

SELECT setval('employee_code_seq', greatest((SELECT count(*) FROM employees), 1), (SELECT count(*) FROM employees) > 0);

CREATE UNIQUE INDEX IF NOT EXISTS employees_employee_code_key ON employees (upper(employee_code));

CREATE OR REPLACE FUNCTION assign_employee_code()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  v_code text;
BEGIN
  NEW.employee_code := nullif(upper(trim(NEW.employee_code)), '');
  IF NEW.employee_code IS NULL THEN
    LOOP  -- skip numbers an admin has already used by hand
      v_code := 'SB' || lpad(nextval('employee_code_seq')::text, 3, '0');
      EXIT WHEN NOT EXISTS (SELECT 1 FROM employees WHERE upper(employee_code) = v_code);
    END LOOP;
    NEW.employee_code := v_code;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employees_assign_code ON employees;
CREATE TRIGGER employees_assign_code
  BEFORE INSERT OR UPDATE OF employee_code ON employees
  FOR EACH ROW EXECUTE FUNCTION assign_employee_code();

ALTER TABLE employees ALTER COLUMN employee_code SET NOT NULL;

-- ── Admin rights need a working status ──────────────────────
CREATE OR REPLACE FUNCTION is_admin()
RETURNS boolean
LANGUAGE sql SECURITY DEFINER STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM employees
    WHERE id = auth.uid() AND role = 'admin' AND deleted_at IS NULL
      AND status NOT IN ('resigned', 'terminated', 'inactive')
  );
$$;

-- ── Status change → block / allow login ─────────────────────
-- Resigned, terminated, inactive and binned employees can't log in.
CREATE OR REPLACE FUNCTION sync_employee_login()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_blocked boolean := NEW.deleted_at IS NOT NULL OR NEW.status IN ('resigned', 'terminated', 'inactive');
BEGIN
  -- An admin locking themselves out (or dropping their own admin role) could leave nobody in charge
  IF NEW.id = auth.uid() AND (v_blocked OR (OLD.role = 'admin' AND NEW.role <> 'admin')) THEN
    RAISE EXCEPTION 'You cannot change your own status or role. Ask another admin';
  END IF;

  IF v_blocked THEN
    UPDATE auth.users SET banned_until = 'infinity' WHERE id = NEW.id;
    DELETE FROM auth.sessions WHERE user_id = NEW.id;
  ELSE
    UPDATE auth.users SET banned_until = NULL WHERE id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employees_sync_login ON employees;
CREATE TRIGGER employees_sync_login
  AFTER UPDATE OF status, deleted_at, role ON employees
  FOR EACH ROW
  WHEN (OLD.status IS DISTINCT FROM NEW.status
     OR OLD.deleted_at IS DISTINCT FROM NEW.deleted_at
     OR OLD.role IS DISTINCT FROM NEW.role)
  EXECUTE FUNCTION sync_employee_login();

-- Employees deactivated before this migration could still log in — block them now
UPDATE auth.users SET banned_until = 'infinity'
 WHERE id IN (SELECT id FROM employees WHERE status = 'inactive');

-- ── Notice period ends → Resigned (daily, 00:05 IST) ────────
CREATE OR REPLACE FUNCTION close_ended_notice_periods()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  n integer;
BEGIN
  UPDATE employees SET status = 'resigned'
   WHERE status = 'on_notice'
     AND last_working_day < (now() AT TIME ZONE 'Asia/Kolkata')::date;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

REVOKE EXECUTE ON FUNCTION close_ended_notice_periods() FROM PUBLIC, anon, authenticated;

CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule('close-notice-periods', '35 18 * * *', $$SELECT close_ended_notice_periods()$$);

-- ── HR notes (admin only) ───────────────────────────────────
CREATE TABLE IF NOT EXISTS employee_hr_notes (
  employee_id uuid        PRIMARY KEY REFERENCES employees(id) ON DELETE CASCADE,
  notes       text        NOT NULL DEFAULT '',
  updated_by  uuid        REFERENCES employees(id) ON DELETE SET NULL,
  updated_at  timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE employee_hr_notes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "hr_notes: admin all" ON employee_hr_notes;
CREATE POLICY "hr_notes: admin all"
  ON employee_hr_notes FOR ALL
  USING (is_admin())
  WITH CHECK (is_admin());

-- ── Admin-managed lists ─────────────────────────────────────
CREATE TABLE IF NOT EXISTS employee_options (
  id         uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  kind       text        NOT NULL CHECK (kind IN ('department', 'work_location', 'employment_type')),
  name       text        NOT NULL CHECK (length(trim(name)) > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (kind, name)
);

ALTER TABLE employee_options ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "employee_options: everyone reads" ON employee_options;
CREATE POLICY "employee_options: everyone reads"
  ON employee_options FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "employee_options: admin write" ON employee_options;
CREATE POLICY "employee_options: admin write"
  ON employee_options FOR ALL
  USING (is_admin())
  WITH CHECK (is_admin());

INSERT INTO employee_options (kind, name) VALUES
  ('employment_type', 'Full-time'),
  ('employment_type', 'Part-time'),
  ('employment_type', 'Intern'),
  ('employment_type', 'Contract')
ON CONFLICT DO NOTHING;

-- Departments already typed in become the starting list
INSERT INTO employee_options (kind, name)
SELECT DISTINCT 'department', trim(department) FROM employees WHERE nullif(trim(department), '') IS NOT NULL
ON CONFLICT DO NOTHING;

-- Renaming an option renames it on every employee that uses it
CREATE OR REPLACE FUNCTION rename_employee_option(p_id uuid, p_name text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_old employee_options;
  v_new text := trim(p_name);
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can edit lists';
  END IF;
  SELECT * INTO v_old FROM employee_options WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Option not found'; END IF;

  UPDATE employee_options SET name = v_new WHERE id = p_id;
  IF v_old.kind = 'department' THEN
    UPDATE employees SET department = v_new WHERE department = v_old.name;
  ELSIF v_old.kind = 'work_location' THEN
    UPDATE employees SET work_location = v_new WHERE work_location = v_old.name;
  ELSE
    UPDATE employees SET employment_type = v_new WHERE employment_type = v_old.name;
  END IF;
END;
$$;

-- ── Profile photos ──────────────────────────────────────────
-- Public bucket (photos show in the app without signed URLs); files sit
-- under <employee id>/…, and only that employee or an admin can write there.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('avatars', 'avatars', true, 2097152, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "avatars: own folder or admin insert" ON storage.objects;
CREATE POLICY "avatars: own folder or admin insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'avatars' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

DROP POLICY IF EXISTS "avatars: own folder or admin update" ON storage.objects;
CREATE POLICY "avatars: own folder or admin update"
  ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'avatars' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

DROP POLICY IF EXISTS "avatars: own folder or admin delete" ON storage.objects;
CREATE POLICY "avatars: own folder or admin delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'avatars' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

-- Employees can't update their own employees row, so they set their photo through this
CREATE OR REPLACE FUNCTION set_employee_photo(p_employee uuid, p_path text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_employee <> auth.uid() AND NOT is_admin() THEN
    RAISE EXCEPTION 'You can only change your own photo';
  END IF;
  IF p_path IS NOT NULL AND split_part(p_path, '/', 1) <> p_employee::text THEN
    RAISE EXCEPTION 'Invalid photo path';
  END IF;
  UPDATE employees SET photo_path = p_path WHERE id = p_employee;
END;
$$;



-- ################ 020_shifts.sql ################
-- ============================================================
-- Sproutbien — Shifts drive the attendance rules
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Each shift has (all Asia/Kolkata, same day — no overnight shifts):
--   start_time      work starts; full-day leave for today can be requested until start + 1 hour
--   late_after      checking in after this is Late
--   half_day_after  checking in after this makes the morning a half-day leave
--   split_time      where the morning and afternoon halves meet: morning-leave check-in
--                   opens, afternoon-leave auto check-out, and on a morning half day
--                   checking in after this is Late
--   end_time        work ends
--
-- The "General" shift (9:30–5:30, late after 9:40, half day after 11:30, split
-- 1:30) is the default and matches the old fixed rules, so nothing changes for
-- anyone until they're given another shift.
--
-- Shift changes are dated (employee_shifts.effective_from): past days keep the
-- shift they were worked under. Employees with no row are on the default shift.
--
-- Check-in status (present / late / automatic morning half day) is now set by
-- the server (attendance_records trigger), not the browser.
-- ============================================================

-- ── Shifts ──────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shifts (
  id             uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  name           text        NOT NULL UNIQUE CHECK (length(trim(name)) > 0),
  start_time     time        NOT NULL,
  end_time       time        NOT NULL,
  late_after     time        NOT NULL,
  half_day_after time        NOT NULL,
  split_time     time        NOT NULL,
  is_default     boolean     NOT NULL DEFAULT false,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT shifts_times_in_order CHECK (
    start_time <= late_after
    AND late_after <= half_day_after
    AND half_day_after <= split_time
    AND start_time < split_time
    AND split_time < end_time
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS shifts_one_default ON shifts (is_default) WHERE is_default;

ALTER TABLE shifts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "shifts: everyone reads" ON shifts;
CREATE POLICY "shifts: everyone reads" ON shifts FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "shifts: admin write" ON shifts;
CREATE POLICY "shifts: admin write" ON shifts FOR ALL USING (is_admin()) WITH CHECK (is_admin());

INSERT INTO shifts (name, start_time, end_time, late_after, half_day_after, split_time, is_default)
SELECT 'General', '09:30', '17:30', '09:40', '11:30', '13:30', true
WHERE NOT EXISTS (SELECT 1 FROM shifts WHERE is_default);

-- The default shift can't be deleted (everyone without a shift is on it)
CREATE OR REPLACE FUNCTION protect_default_shift()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF OLD.is_default THEN
    RAISE EXCEPTION 'The default shift can''t be deleted. Make another shift the default first';
  END IF;
  RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS shifts_protect_default ON shifts;
CREATE TRIGGER shifts_protect_default BEFORE DELETE ON shifts
  FOR EACH ROW EXECUTE FUNCTION protect_default_shift();

CREATE OR REPLACE FUNCTION set_default_shift(p_shift uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can change shifts';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM shifts WHERE id = p_shift) THEN
    RAISE EXCEPTION 'Shift not found';
  END IF;
  UPDATE shifts SET is_default = false WHERE is_default AND id <> p_shift;
  UPDATE shifts SET is_default = true WHERE id = p_shift;
END;
$$;

-- ── Who works which shift, from when ────────────────────────
CREATE TABLE IF NOT EXISTS employee_shifts (
  employee_id    uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  effective_from date        NOT NULL,
  shift_id       uuid        NOT NULL REFERENCES shifts(id) ON DELETE RESTRICT,
  created_by     uuid        REFERENCES employees(id) ON DELETE SET NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (employee_id, effective_from)
);

ALTER TABLE employee_shifts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "employee_shifts: own or admin read" ON employee_shifts;
CREATE POLICY "employee_shifts: own or admin read" ON employee_shifts FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());

DROP POLICY IF EXISTS "employee_shifts: admin write" ON employee_shifts;
CREATE POLICY "employee_shifts: admin write" ON employee_shifts FOR ALL
  USING (is_admin()) WITH CHECK (is_admin());

-- Move someone to a shift from a date. Later scheduled changes are dropped,
-- so the newest decision wins.
CREATE OR REPLACE FUNCTION set_employee_shift(p_employee uuid, p_shift uuid, p_from date)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied: only admins can change shifts';
  END IF;
  IF p_from < (now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'A shift change can''t start in the past';
  END IF;

  DELETE FROM employee_shifts WHERE employee_id = p_employee AND effective_from > p_from;
  INSERT INTO employee_shifts (employee_id, effective_from, shift_id, created_by)
  VALUES (p_employee, p_from, p_shift, auth.uid())
  ON CONFLICT (employee_id, effective_from)
    DO UPDATE SET shift_id = EXCLUDED.shift_id, created_by = EXCLUDED.created_by, created_at = now();
END;
$$;

-- The shift an employee works on a date (default shift when none assigned)
CREATE OR REPLACE FUNCTION shift_for(p_employee uuid, p_date date)
RETURNS shifts
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s shifts;
BEGIN
  IF auth.uid() IS NOT NULL AND p_employee <> auth.uid() AND NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;
  SELECT * INTO s FROM shifts WHERE id = (
    SELECT shift_id FROM employee_shifts
     WHERE employee_id = p_employee AND effective_from <= p_date
     ORDER BY effective_from DESC LIMIT 1
  );
  IF s.id IS NULL THEN
    SELECT * INTO s FROM shifts WHERE is_default;
  END IF;
  RETURN s;
END;
$$;

-- "9:30 AM"
CREATE OR REPLACE FUNCTION fmt_clock(t time)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$ SELECT to_char(date '2000-01-01' + t, 'FMHH12:MI AM') $$;  -- to_char has no time variant

-- ── Check-in status from the shift ──────────────────────────
--   ≤ late_after present · after it late · after half_day_after automatic morning half day
--   On a morning half day: present until split_time, late after.

DROP FUNCTION IF EXISTS check_in_status(timestamptz, text);

CREATE OR REPLACE FUNCTION check_in_status(p_employee uuid, p_check_in timestamptz, p_session text, OUT status text, OUT session text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_local timestamp := p_check_in AT TIME ZONE 'Asia/Kolkata';
  v_time  time      := date_trunc('minute', v_local)::time;   -- 9:40:59 still counts as 9:40
  s       shifts    := shift_for(p_employee, v_local::date);
BEGIN
  session := COALESCE(p_session, CASE WHEN v_time > s.half_day_after THEN 'morning' END);
  IF session = 'morning' THEN
    status := CASE WHEN v_time <= s.split_time THEN 'present' ELSE 'late' END;
  ELSE
    status := CASE WHEN v_time <= s.late_after THEN 'present' ELSE 'late' END;
  END IF;
END;
$$;

-- Server sets status whenever a day gets its first check-in
CREATE OR REPLACE FUNCTION set_check_in_status()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r record;
BEGIN
  IF NEW.check_in_time IS NOT NULL AND (TG_OP = 'INSERT' OR OLD.check_in_time IS NULL) THEN
    SELECT * INTO r FROM check_in_status(NEW.employee_id, NEW.check_in_time, NEW.half_day_session);
    NEW.status := r.status;
    NEW.half_day_session := r.session;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS attendance_set_check_in_status ON attendance_records;
CREATE TRIGGER attendance_set_check_in_status
  BEFORE INSERT OR UPDATE OF check_in_time ON attendance_records
  FOR EACH ROW EXECUTE FUNCTION set_check_in_status();

-- ── Correction approval uses the shift too ──────────────────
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

  IF v_in IS NULL THEN
    RAISE EXCEPTION 'A check-in time is needed';
  END IF;
  IF (v_in AT TIME ZONE 'Asia/Kolkata')::date <> c.date
  OR (v_out IS NOT NULL AND (v_out AT TIME ZONE 'Asia/Kolkata')::date <> c.date) THEN
    RAISE EXCEPTION 'Times must be on the day being corrected';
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
  SELECT * INTO v_result FROM check_in_status(c.employee_id, v_in, v_leave);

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

-- ── Afternoon half days: auto check-out at the shift's split ─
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
    SELECT id, ((date + (shift_for(employee_id, date)).split_time) AT TIME ZONE 'Asia/Kolkata') AS cutoff
    FROM attendance_records
    WHERE half_day_session = 'afternoon'
      AND check_in_time IS NOT NULL
      AND check_out_time IS NULL
  ) c
  WHERE ar.id = c.id
    AND now() >= c.cutoff
    AND ar.check_in_time < c.cutoff;

  GET DIAGNOSTICS closed = ROW_COUNT;
  RETURN closed;
END;
$$;

REVOKE EXECUTE ON FUNCTION auto_checkout_afternoon_half_days() FROM PUBLIC, anon, authenticated;

-- ── When a leave starts: shift start, or the split for an afternoon half ──
CREATE OR REPLACE FUNCTION leave_starts_at(p_employee uuid, p_start date, p_session text)
RETURNS timestamptz
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s shifts := shift_for(p_employee, p_start);
BEGIN
  RETURN (p_start + CASE WHEN p_session = 'afternoon' THEN s.split_time ELSE s.start_time END)
         AT TIME ZONE 'Asia/Kolkata';
END;
$$;

CREATE OR REPLACE FUNCTION cancel_leave_request(p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r leave_requests;
BEGIN
  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;

  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF now() >= leave_starts_at(r.employee_id, r.start_date, r.half_day_session) - interval '10 minutes' THEN
    RAISE EXCEPTION 'Too late to cancel: leave can be cancelled up to 10 minutes before it starts';
  END IF;

  -- Undo what approval put on the attendance sheet (days without a check-in)
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN r.start_date AND r.end_date
      AND check_in_time IS NULL AND status = 'on_leave';
    UPDATE attendance_records SET
      paid_leave = 0,
      half_day_session = CASE WHEN r.duration = 'half' THEN NULL ELSE half_day_session END
    WHERE employee_id = r.employee_id
      AND date BETWEEN r.start_date AND r.end_date;
  END IF;

  UPDATE leave_requests SET
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;

DROP FUNCTION IF EXISTS leave_starts_at(date, text);

-- ── Same-day leave limits from the shift ────────────────────
--                        not checked in            already checked in
--   full day             until start + 1 hour      not allowed
--   morning half day     any time                  not allowed
--   afternoon half day   any time                  until split_time
-- Mirrors sameDayLeaveBlock() in src/lib/shifts.ts.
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
  s            shifts;
  v_full_until time;
BEGIN
  IF NEW.start_date < v_today THEN
    RAISE EXCEPTION 'Leave can''t start in the past';
  END IF;
  IF NEW.start_date > v_today THEN
    RETURN NEW;
  END IF;

  s := shift_for(NEW.employee_id, v_today);
  v_full_until := s.start_time + interval '1 hour';

  SELECT EXISTS (
    SELECT 1 FROM attendance_records
    WHERE employee_id = NEW.employee_id AND date = v_today AND check_in_time IS NOT NULL
  ) INTO v_checked_in;

  IF v_checked_in THEN
    IF NEW.duration = 'full' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take a full day''s leave for today';
    ELSIF NEW.half_day_session = 'morning' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take the morning off';
    ELSIF v_time > s.split_time THEN
      RAISE EXCEPTION 'Afternoon half-day leave for today can only be requested until %', fmt_clock(s.split_time);
    END IF;
  ELSIF NEW.duration = 'full' AND v_time > v_full_until THEN
    RAISE EXCEPTION 'Full-day leave for today can only be requested until %. You can still request a half day', fmt_clock(v_full_until);
  END IF;

  RETURN NEW;
END;
$$;

-- Signed-in users only (the WhatsApp function and cron run as service role / postgres)
REVOKE EXECUTE ON FUNCTION shift_for(uuid, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION shift_for(uuid, date) TO authenticated, service_role;
REVOKE EXECUTE ON FUNCTION check_in_status(uuid, timestamptz, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION check_in_status(uuid, timestamptz, text) TO authenticated, service_role;



-- ################ 021_leave_voice_notes.sql ################
-- 021: Optional voice note on leave requests
--
--   • Employees can record up to 2 minutes of audio when requesting leave.
--   • A written reason OR a voice note is required (either is enough).
--   • Recordings live in the private 'leave-voice-notes' bucket under <employee id>/…
--     Employees can hear their own; admins can hear everyone's. Kept forever.

ALTER TABLE leave_requests
  ADD COLUMN IF NOT EXISTS voice_note_path    text,       -- object path in the 'leave-voice-notes' bucket
  ADD COLUMN IF NOT EXISTS voice_note_seconds smallint;

-- The recording must sit in the requester's own folder
ALTER TABLE leave_requests DROP CONSTRAINT IF EXISTS leave_requests_voice_note_owner;
ALTER TABLE leave_requests ADD CONSTRAINT leave_requests_voice_note_owner
  CHECK (voice_note_path IS NULL OR voice_note_path LIKE employee_id::text || '/%');

ALTER TABLE leave_requests DROP CONSTRAINT IF EXISTS leave_requests_voice_note_length;
ALTER TABLE leave_requests ADD CONSTRAINT leave_requests_voice_note_length
  CHECK (voice_note_seconds IS NULL OR voice_note_seconds BETWEEN 0 AND 125);

-- Written reason or voice note (NOT VALID: older rows aren't re-checked)
ALTER TABLE leave_requests DROP CONSTRAINT IF EXISTS leave_requests_reason_or_voice;
ALTER TABLE leave_requests ADD CONSTRAINT leave_requests_reason_or_voice
  CHECK (length(trim(reason)) > 0 OR voice_note_path IS NOT NULL) NOT VALID;

-- ── Storage ────────────────────────────────────────────────
-- Private bucket; 5 MB covers 2 minutes in every browser's format (Safari's AAC is the largest)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('leave-voice-notes', 'leave-voice-notes', false, 5242880,
        ARRAY['audio/webm', 'audio/ogg', 'audio/mp4', 'audio/mpeg', 'audio/aac', 'audio/x-m4a'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "leave-voice-notes: own folder insert" ON storage.objects;
CREATE POLICY "leave-voice-notes: own folder insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'leave-voice-notes' AND (storage.foldername(name))[1] = auth.uid()::text);

DROP POLICY IF EXISTS "leave-voice-notes: own folder or admin read" ON storage.objects;
CREATE POLICY "leave-voice-notes: own folder or admin read"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'leave-voice-notes' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

-- Only lets the app clean up an upload whose leave request then failed to save;
-- once a request points at the recording, the employee can't remove it
DROP POLICY IF EXISTS "leave-voice-notes: unattached own delete" ON storage.objects;
CREATE POLICY "leave-voice-notes: unattached own delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'leave-voice-notes'
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND NOT EXISTS (SELECT 1 FROM public.leave_requests lr WHERE lr.voice_note_path = storage.objects.name)
  );



-- ################ 022_leave_split_with_lop.sql ################
-- ============================================================
-- Sproutbien — Use what's left of a paid leave type, rest as Loss of Pay
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Before: a Sick request for 7 days with 1 day left was refused outright.
-- Now the employee can tick "use 1 Sick day + 6 days Loss of Pay":
--   • split_with_lop = their consent; without it the old refusal still applies.
--   • planned_paid_days = the paid part worked out at request time (server-set).
--   • Pending balances count only the planned paid part against the type,
--     and the rest as pending Loss of Pay.
--   • Approval is unchanged: it already pays what the balance covers and
--     records the remainder as lop_days.
-- ============================================================

ALTER TABLE leave_requests
  ADD COLUMN IF NOT EXISTS split_with_lop    boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS planned_paid_days numeric(5, 1);

CREATE OR REPLACE FUNCTION check_leave_balance()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_type  leave_types;
  v_bal   record;
  v_days  numeric := leave_working_days(NEW.start_date, NEW.end_date, NEW.duration);
  v_free  numeric;
  v_paid  numeric;
BEGIN
  NEW.planned_paid_days := NULL;   -- only ever set here

  SELECT * INTO v_type FROM leave_types WHERE code = NEW.leave_type;
  IF NOT COALESCE(v_type.is_paid, false) THEN
    NEW.split_with_lop := false;
    RETURN NEW;
  END IF;

  -- Same per-employee lock as the overlap check, so two requests at once can't both fit
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));

  SELECT b.available, b.pending INTO v_bal
  FROM leave_balances(NEW.employee_id, leave_bookable_as_of(NEW.start_date)) b
  WHERE b.leave_type = NEW.leave_type;

  v_free := greatest(0, COALESCE(v_bal.available, 0) - COALESCE(v_bal.pending, 0));
  v_paid := floor(v_free * 2) / 2;   -- leave is taken in half days

  IF v_days > v_free THEN
    IF NEW.split_with_lop AND v_paid > 0 THEN
      NEW.planned_paid_days := v_paid;
      RETURN NEW;
    END IF;
    IF v_paid = 0 THEN
      RAISE EXCEPTION 'You have no % left%. Choose another leave type or Loss of Pay.',
        v_type.name,
        CASE WHEN COALESCE(v_bal.pending, 0) > 0
             THEN ' (' || trim_scale(v_bal.pending) || ' day(s) are waiting for approval)' ELSE '' END;
    END IF;
    RAISE EXCEPTION 'Not enough %: this request needs % day(s) but only % % available%. Pick fewer days, choose Loss of Pay, or take the rest as Loss of Pay.',
      v_type.name, trim_scale(v_days), trim_scale(v_free),
      CASE WHEN v_free = 1 THEN 'is' ELSE 'are' END,
      CASE WHEN COALESCE(v_bal.pending, 0) > 0
           THEN ' (after ' || trim_scale(v_bal.pending) || ' day(s) waiting for approval)' ELSE '' END;
  END IF;

  NEW.split_with_lop := false;   -- it all fits; nothing to split
  RETURN NEW;
END;
$$;

-- Same as migration 014, except "pending" counts a split request's planned
-- paid part against its type and the rest against Loss of Pay
CREATE OR REPLACE FUNCTION leave_balances(p_employee uuid, p_as_of date DEFAULT NULL)
RETURNS TABLE (
  leave_type   text,
  name         text,
  is_paid      boolean,
  yearly_quota numeric,
  carried      numeric,
  accrued      numeric,
  adjusted     numeric,
  used         numeric,
  pending      numeric,
  available    numeric
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of date := COALESCE(p_as_of, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  y       integer := leave_year_of(v_as_of);
BEGIN
  -- auth.uid() is NULL only for trusted server-side callers (SQL editor, triggers, cron)
  IF auth.uid() IS NOT NULL AND p_employee <> auth.uid() AND NOT is_admin() THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;

  RETURN QUERY
  WITH base AS (
    SELECT
      t.code, t.name, t.is_paid, t.yearly_quota, t.sort_order,
      CASE WHEN t.is_paid THEN leave_carried_in(p_employee, t.code, y) ELSE 0 END AS carried,
      CASE WHEN t.is_paid THEN round(t.yearly_quota / 12 * leave_months_credited(p_employee, y, v_as_of), 2) ELSE 0 END AS accrued,
      COALESCE((SELECT sum(a.days) FROM leave_adjustments a
                WHERE a.employee_id = p_employee AND a.leave_type = t.code AND a.leave_year = y), 0) AS adjusted,
      CASE WHEN t.is_paid
        THEN COALESCE((SELECT sum(r.paid_days) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.leave_type = t.code AND r.status = 'approved'
                         AND leave_year_of(r.start_date) = y), 0)
        -- Loss of Pay row: every unpaid day, whichever type it was requested as
        ELSE COALESCE((SELECT sum(r.lop_days) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.status = 'approved'
                         AND leave_year_of(r.start_date) = y), 0)
      END AS used,
      CASE WHEN t.is_paid
        THEN COALESCE((SELECT sum(COALESCE(r.planned_paid_days, r.days)) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.leave_type = t.code AND r.status = 'pending'
                         AND leave_year_of(r.start_date) = y), 0)
        ELSE COALESCE((SELECT sum(CASE WHEN r.leave_type = t.code THEN r.days ELSE r.days - r.planned_paid_days END)
                       FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.status = 'pending'
                         AND (r.leave_type = t.code OR r.planned_paid_days IS NOT NULL)
                         AND leave_year_of(r.start_date) = y), 0)
      END AS pending
    FROM leave_types t
  )
  SELECT b.code, b.name, b.is_paid, b.yearly_quota, b.carried, b.accrued, b.adjusted, b.used, b.pending,
         CASE WHEN b.is_paid THEN b.carried + b.accrued + b.adjusted - b.used END
  FROM base b
  ORDER BY b.sort_order;
END;
$$;



-- ################ 023_shift_min_break.sql ################
-- ============================================================
-- Sproutbien — Minimum break per shift
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Each shift has a minimum break (minutes). On a full working day, worked
-- hours are reduced by whichever is larger: the breaks the employee actually
-- paused for, or this minimum. So not pausing the timer gains nothing.
--   • Full days only — half days (half_day_session set) aren't affected.
--   • Only once the day is checked out, and only when the day lasted at least
--     half the shift (someone who left after 2 hours didn't take lunch).
-- Worked hours are worked out in the app, so nothing else changes here;
-- payroll is by days and isn't affected.
-- ============================================================

ALTER TABLE shifts
  ADD COLUMN IF NOT EXISTS min_break_minutes smallint NOT NULL DEFAULT 40
    CHECK (min_break_minutes BETWEEN 0 AND 240);



-- ################ 024_cancel_todays_leave.sql ################
-- ============================================================
-- Sproutbien — No check-in on a leave day; cancel today's leave instead
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Employees can't check in on a day covered by their own pending or
--     approved FULL-day leave (half days keep their existing rules).
--     Admin-approved attendance corrections are not affected.
--   • cancel_leave_today(id, mode) lets them cancel today's part of such a
--     leave at any time that day, as long as they haven't checked in
--     (the usual "10 minutes before it starts" rule still applies to leave
--     on later days):
--       mode 'today'  → only today; days before and after stay as leave
--       mode 'onward' → today to the end of the leave; earlier days stay
--     A multi-day leave is split into separate requests. The cancelled part
--     shows up for the admin like any other cancellation; paid days that are
--     freed go back to the balance (approved leave keeps paid days on its
--     earliest remaining dates).
-- ============================================================

-- ── Splitting a leave must not re-run the "new request" checks ──
-- The pieces of a split leave were already checked (and maybe approved) as a
-- whole, so these insert triggers are skipped while cancel_leave_today()
-- writes them (transaction-local setting).

DROP TRIGGER IF EXISTS on_leave_request_timing ON leave_requests;
CREATE TRIGGER on_leave_request_timing
  BEFORE INSERT ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION check_leave_request_timing();

DROP TRIGGER IF EXISTS on_leave_request_days ON leave_requests;
CREATE TRIGGER on_leave_request_days
  BEFORE INSERT ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION set_leave_request_days();

DROP TRIGGER IF EXISTS on_leave_overlap ON leave_requests;
CREATE TRIGGER on_leave_overlap
  BEFORE INSERT ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION check_leave_overlap();

DROP TRIGGER IF EXISTS on_leave_balance ON leave_requests;
CREATE TRIGGER on_leave_balance
  BEFORE INSERT ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION check_leave_balance();

-- No "new leave request" WhatsApp for the pieces (the cancellation still notifies)
DROP TRIGGER IF EXISTS on_leave_whatsapp ON leave_requests;
CREATE TRIGGER on_leave_whatsapp
  AFTER INSERT OR UPDATE OF status ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION notify_leave_whatsapp();

-- ── Cancel today's part of a full-day leave ─────────────────

CREATE OR REPLACE FUNCTION cancel_leave_today(p_id uuid, p_mode text DEFAULT 'onward')
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r          leave_requests;
  v_today    date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_cut_end  date;            -- last cancelled day
  v_before   numeric := 0;    -- working days kept before today
  v_after    numeric := 0;    -- working days kept after the cancelled part
  v_cut      numeric;
  v_paid     numeric;         -- paid days (approved) or planned paid days (pending) to share out
  v_paid_b   numeric := 0;
  v_paid_a   numeric := 0;
BEGIN
  IF p_mode NOT IN ('today', 'onward') THEN
    RAISE EXCEPTION 'Unknown cancel option';
  END IF;

  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;
  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF r.duration <> 'full' OR v_today NOT BETWEEN r.start_date AND r.end_date THEN
    RAISE EXCEPTION 'This leave doesn''t cover today';
  END IF;
  IF EXISTS (SELECT 1 FROM attendance_records
             WHERE employee_id = r.employee_id AND date = v_today AND check_in_time IS NOT NULL) THEN
    RAISE EXCEPTION 'You''ve already checked in today';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('leave:' || r.employee_id::text));

  v_cut_end := CASE WHEN p_mode = 'today' THEN v_today ELSE r.end_date END;
  IF r.start_date < v_today THEN
    v_before := leave_working_days(r.start_date, v_today - 1, 'full');
  END IF;
  IF v_cut_end < r.end_date THEN
    v_after := leave_working_days(v_cut_end + 1, r.end_date, 'full');
  END IF;
  v_cut := leave_working_days(v_today, v_cut_end, 'full');

  -- Paid days stay on the earliest remaining dates
  v_paid := CASE WHEN r.status = 'approved' THEN r.paid_days ELSE r.planned_paid_days END;
  IF v_paid IS NOT NULL THEN
    v_paid_b := least(v_paid, v_before);
    v_paid_a := least(v_paid - v_paid_b, v_after);
  END IF;

  -- Take today's (and maybe later) days off the attendance sheet
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN v_today AND v_cut_end
      AND check_in_time IS NULL AND status = 'on_leave';
  END IF;

  -- Kept days become their own requests (same status, reason, voice note, review)
  PERFORM set_config('sb.leave_split', 'on', true);
  IF v_before > 0 THEN
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, r.start_date, v_today - 1, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_b END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_before,
      CASE WHEN r.status = 'approved' THEN v_paid_b END,
      CASE WHEN r.status = 'approved' THEN v_before - v_paid_b END);
  END IF;
  IF v_after > 0 THEN
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_a END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_after,
      CASE WHEN r.status = 'approved' THEN v_paid_a END,
      CASE WHEN r.status = 'approved' THEN v_after - v_paid_a END);
    -- A freed paid day may now cover a day that was Loss of Pay
    IF r.status = 'approved' THEN
      PERFORM apply_leave_to_attendance(r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, v_paid_a);
    END IF;
  END IF;
  PERFORM set_config('sb.leave_split', 'off', true);

  -- The original request becomes the cancelled part (admin is notified as usual)
  UPDATE leave_requests SET
    start_date               = v_today,
    end_date                 = v_cut_end,
    days                     = v_cut,
    paid_days                = CASE WHEN r.status = 'approved' THEN greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    lop_days                 = CASE WHEN r.status = 'approved' THEN v_cut - greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    planned_paid_days        = NULL,
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION cancel_leave_today(uuid, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION cancel_leave_today(uuid, text) TO authenticated;

-- ── No check-in on your own full-day leave ──────────────────
-- Only when the employee checks themselves in; an admin approving an
-- attendance correction (auth.uid() = the admin) isn't blocked.

CREATE OR REPLACE FUNCTION block_check_in_on_leave()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.check_in_time IS NOT NULL
     AND (TG_OP = 'INSERT' OR OLD.check_in_time IS NULL)
     AND auth.uid() = NEW.employee_id
     AND EXISTS (
       SELECT 1 FROM leave_requests l
       WHERE l.employee_id = NEW.employee_id
         AND l.status IN ('pending', 'approved')
         AND l.duration = 'full'
         AND NEW.date BETWEEN l.start_date AND l.end_date)
  THEN
    RAISE EXCEPTION 'You have leave today. Cancel today''s leave on the Leaves page before checking in.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS attendance_block_check_in_on_leave ON attendance_records;
CREATE TRIGGER attendance_block_check_in_on_leave
  BEFORE INSERT OR UPDATE OF check_in_time ON attendance_records
  FOR EACH ROW EXECUTE FUNCTION block_check_in_on_leave();



-- ################ 025_sick_leave_documents.sql ################
-- ============================================================
-- Sproutbien — Documents on sick leave
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Sick leave (including Sick + Loss of Pay splits) can have up to 5
--     documents: PDF, PNG, JPEG, Word (.doc/.docx), 10 MB each. Optional.
--   • Employees add them while applying or later, up to 30 days after the
--     request was made, on pending or approved leave. Within those 30 days
--     they can also remove their own uploads. They can always view them.
--   • Admins can view, add and remove documents on any sick leave, any time.
--   • Files live in the private 'leave-documents' bucket under
--     <employee id>/<leave id>/…
--   • When cancel_leave_today() splits a leave, the kept parts keep the documents.
-- ============================================================

CREATE TABLE IF NOT EXISTS leave_documents (
  id          uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  leave_id    uuid        NOT NULL REFERENCES leave_requests(id) ON DELETE CASCADE,
  employee_id uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  path        text        NOT NULL,     -- object in the 'leave-documents' bucket
  file_name   text        NOT NULL CHECK (length(file_name) BETWEEN 1 AND 200),
  mime_type   text        NOT NULL,
  size_bytes  integer     NOT NULL CHECK (size_bytes BETWEEN 1 AND 10485760),
  uploaded_by uuid        REFERENCES employees(id) ON DELETE SET NULL,
  uploaded_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT leave_documents_own_folder CHECK (path LIKE employee_id::text || '/%')
);

CREATE INDEX IF NOT EXISTS leave_documents_leave_idx ON leave_documents (leave_id);

ALTER TABLE leave_documents ENABLE ROW LEVEL SECURITY;

-- Employee can still add/remove documents on this leave
CREATE OR REPLACE FUNCTION leave_documents_open(p_leave uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM leave_requests l
    WHERE l.id = p_leave
      AND l.employee_id = auth.uid()
      AND l.leave_type = 'sick'
      AND l.status IN ('pending', 'approved')
      AND now() <= l.requested_at + interval '30 days');
$$;

DROP POLICY IF EXISTS "leave_documents: own or admin read" ON leave_documents;
CREATE POLICY "leave_documents: own or admin read" ON leave_documents FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());

DROP POLICY IF EXISTS "leave_documents: own (open window) or admin insert" ON leave_documents;
CREATE POLICY "leave_documents: own (open window) or admin insert" ON leave_documents FOR INSERT
  WITH CHECK (is_admin() OR (employee_id = auth.uid() AND leave_documents_open(leave_id)));

DROP POLICY IF EXISTS "leave_documents: own upload (open window) or admin delete" ON leave_documents;
CREATE POLICY "leave_documents: own upload (open window) or admin delete" ON leave_documents FOR DELETE
  USING (is_admin() OR (employee_id = auth.uid() AND uploaded_by = auth.uid() AND leave_documents_open(leave_id)));

-- Sick leave only, 5 per leave, owner and uploader set by the server
CREATE OR REPLACE FUNCTION check_leave_document()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r leave_requests;
BEGIN
  SELECT * INTO r FROM leave_requests WHERE id = NEW.leave_id;
  IF r.id IS NULL THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.leave_type <> 'sick' THEN
    RAISE EXCEPTION 'Documents can only be added to sick leave';
  END IF;
  NEW.employee_id := r.employee_id;
  NEW.uploaded_by := auth.uid();
  IF (SELECT count(*) FROM leave_documents WHERE leave_id = NEW.leave_id) >= 5 THEN
    RAISE EXCEPTION 'A leave can have at most 5 documents';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_document ON leave_documents;
CREATE TRIGGER on_leave_document
  BEFORE INSERT ON leave_documents
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION check_leave_document();

-- ── Storage ────────────────────────────────────────────────
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('leave-documents', 'leave-documents', false, 10485760, ARRAY[
  'application/pdf', 'image/png', 'image/jpeg', 'application/msword',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "leave-documents: own folder or admin insert" ON storage.objects;
CREATE POLICY "leave-documents: own folder or admin insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'leave-documents' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

DROP POLICY IF EXISTS "leave-documents: own folder or admin read" ON storage.objects;
CREATE POLICY "leave-documents: own folder or admin read"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'leave-documents' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

-- Files are removed after their row: employees only once nothing points at them
DROP POLICY IF EXISTS "leave-documents: unattached own or admin delete" ON storage.objects;
CREATE POLICY "leave-documents: unattached own or admin delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'leave-documents'
    AND (public.is_admin() OR (
      (storage.foldername(name))[1] = auth.uid()::text
      AND NOT EXISTS (SELECT 1 FROM public.leave_documents d WHERE d.path = storage.objects.name))));

-- ── A split leave's kept parts keep its documents ───────────
CREATE OR REPLACE FUNCTION copy_split_leave_documents()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO leave_documents (leave_id, employee_id, path, file_name, mime_type, size_bytes, uploaded_by, uploaded_at)
  SELECT NEW.id, d.employee_id, d.path, d.file_name, d.mime_type, d.size_bytes, d.uploaded_by, d.uploaded_at
  FROM leave_documents d
  WHERE d.leave_id = current_setting('sb.leave_split_from', true)::uuid;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_split_documents ON leave_requests;
CREATE TRIGGER on_leave_split_documents
  AFTER INSERT ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) = 'on')
  EXECUTE FUNCTION copy_split_leave_documents();

-- Same as migration 024, plus recording which leave is being split
CREATE OR REPLACE FUNCTION cancel_leave_today(p_id uuid, p_mode text DEFAULT 'onward')
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r          leave_requests;
  v_today    date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_cut_end  date;            -- last cancelled day
  v_before   numeric := 0;    -- working days kept before today
  v_after    numeric := 0;    -- working days kept after the cancelled part
  v_cut      numeric;
  v_paid     numeric;         -- paid days (approved) or planned paid days (pending) to share out
  v_paid_b   numeric := 0;
  v_paid_a   numeric := 0;
BEGIN
  IF p_mode NOT IN ('today', 'onward') THEN
    RAISE EXCEPTION 'Unknown cancel option';
  END IF;

  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;
  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF r.duration <> 'full' OR v_today NOT BETWEEN r.start_date AND r.end_date THEN
    RAISE EXCEPTION 'This leave doesn''t cover today';
  END IF;
  IF EXISTS (SELECT 1 FROM attendance_records
             WHERE employee_id = r.employee_id AND date = v_today AND check_in_time IS NOT NULL) THEN
    RAISE EXCEPTION 'You''ve already checked in today';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('leave:' || r.employee_id::text));

  v_cut_end := CASE WHEN p_mode = 'today' THEN v_today ELSE r.end_date END;
  IF r.start_date < v_today THEN
    v_before := leave_working_days(r.start_date, v_today - 1, 'full');
  END IF;
  IF v_cut_end < r.end_date THEN
    v_after := leave_working_days(v_cut_end + 1, r.end_date, 'full');
  END IF;
  v_cut := leave_working_days(v_today, v_cut_end, 'full');

  -- Paid days stay on the earliest remaining dates
  v_paid := CASE WHEN r.status = 'approved' THEN r.paid_days ELSE r.planned_paid_days END;
  IF v_paid IS NOT NULL THEN
    v_paid_b := least(v_paid, v_before);
    v_paid_a := least(v_paid - v_paid_b, v_after);
  END IF;

  -- Take today's (and maybe later) days off the attendance sheet
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN v_today AND v_cut_end
      AND check_in_time IS NULL AND status = 'on_leave';
  END IF;

  -- Kept days become their own requests (same status, reason, voice note, review)
  PERFORM set_config('sb.leave_split', 'on', true);
  PERFORM set_config('sb.leave_split_from', p_id::text, true);   -- documents follow the kept days
  IF v_before > 0 THEN
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, r.start_date, v_today - 1, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_b END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_before,
      CASE WHEN r.status = 'approved' THEN v_paid_b END,
      CASE WHEN r.status = 'approved' THEN v_before - v_paid_b END);
  END IF;
  IF v_after > 0 THEN
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_a END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_after,
      CASE WHEN r.status = 'approved' THEN v_paid_a END,
      CASE WHEN r.status = 'approved' THEN v_after - v_paid_a END);
    -- A freed paid day may now cover a day that was Loss of Pay
    IF r.status = 'approved' THEN
      PERFORM apply_leave_to_attendance(r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, v_paid_a);
    END IF;
  END IF;
  PERFORM set_config('sb.leave_split', 'off', true);

  -- The original request becomes the cancelled part (admin is notified as usual)
  UPDATE leave_requests SET
    start_date               = v_today,
    end_date                 = v_cut_end,
    days                     = v_cut,
    paid_days                = CASE WHEN r.status = 'approved' THEN greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    lop_days                 = CASE WHEN r.status = 'approved' THEN v_cut - greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    planned_paid_days        = NULL,
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;



-- ################ 026_monthly_leave_caps.sql ################
-- ============================================================
-- Sproutbien — Monthly limits on Casual / Earned leave
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- For months with many public holidays an admin can limit how many paid
-- Casual + Earned days each employee takes in that month (e.g. Oct 2026: 2).
--   • Counted by the days that fall in the month (a leave from 30 Oct to
--     4 Nov uses October's limit for 30–31 Oct only). Half days are 0.5.
--   • Paid days of a leave are its earliest dates (as before), so a leave
--     stops being paid at the first day over a limit; the rest is Loss of Pay.
--   • Days over the limit become Loss of Pay automatically — no refusal and no
--     "use what's left" consent needed (that's still asked for a short balance).
--   • A new request counts the employee's approved and pending leave in the
--     month; approval counts approved leave only (first approved, first paid),
--     the same way the balance works.
--   • Sick Leave and Loss of Pay are never limited.
--   • Leave approved before a limit was set keeps its paid days.
-- ============================================================

CREATE TABLE IF NOT EXISTS leave_month_caps (
  month      date          PRIMARY KEY CHECK (extract(day FROM month) = 1),   -- first of the month
  max_days   numeric(4, 1) NOT NULL CHECK (max_days >= 0 AND max_days * 2 = floor(max_days * 2)),
  note       text,
  created_at timestamptz   NOT NULL DEFAULT now()
);

ALTER TABLE leave_month_caps ENABLE ROW LEVEL SECURITY;

CREATE POLICY "leave_month_caps: everyone reads"
  ON leave_month_caps FOR SELECT USING (auth.uid() IS NOT NULL);
CREATE POLICY "leave_month_caps: admin insert"
  ON leave_month_caps FOR INSERT WITH CHECK (is_admin());
CREATE POLICY "leave_month_caps: admin update"
  ON leave_month_caps FOR UPDATE USING (is_admin()) WITH CHECK (is_admin());
CREATE POLICY "leave_month_caps: admin delete"
  ON leave_month_caps FOR DELETE USING (is_admin());

-- Leave types the monthly limits apply to
CREATE OR REPLACE FUNCTION leave_type_month_capped(p_type text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT p_type IN ('casual', 'earned')
$$;

-- Paid days of a leave that fall in p_month, when its p_paid days are its earliest working dates
CREATE OR REPLACE FUNCTION leave_paid_in_month(p_start date, p_end date, p_duration text, p_paid numeric, p_month date)
RETURNS numeric LANGUAGE sql STABLE AS $$
  WITH w AS (
    SELECT g.d::date AS d, row_number() OVER (ORDER BY g.d) AS n,
           CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END AS portion
    FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
    WHERE extract(dow FROM g.d) <> 0
      AND NOT EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = g.d::date)
  )
  SELECT COALESCE(sum(least(portion, greatest(0, COALESCE(p_paid, 0) - (n - 1) * portion))), 0)
  FROM w
  WHERE date_trunc('month', d)::date = p_month
$$;

-- Paid Casual + Earned days an employee has in a month: approved leave, plus
-- pending leave (its planned paid part) when p_with_pending. p_exclude = the request being checked.
CREATE OR REPLACE FUNCTION leave_month_capped_used(p_employee uuid, p_month date, p_exclude uuid, p_with_pending boolean)
RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT COALESCE(sum(leave_paid_in_month(r.start_date, r.end_date, r.duration,
           CASE WHEN r.status = 'approved' THEN COALESCE(r.paid_days, r.days)
                ELSE COALESCE(r.planned_paid_days, r.days) END,
           p_month)), 0)
  FROM leave_requests r
  WHERE r.employee_id = p_employee
    AND leave_type_month_capped(r.leave_type)
    AND (r.status = 'approved' OR (p_with_pending AND r.status = 'pending'))
    AND r.id IS DISTINCT FROM p_exclude
    AND r.start_date < (p_month + interval '1 month')::date
    AND r.end_date >= p_month
$$;

-- Most paid days a leave can have under the monthly limits (ignoring the balance):
-- walks its working dates in order and stops at the first one over a limit.
CREATE OR REPLACE FUNCTION leave_cap_paid(
  p_employee uuid, p_type text, p_start date, p_end date, p_duration text,
  p_exclude uuid, p_with_pending boolean
)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_portion numeric := CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END;
  v_paid    numeric := 0;
  v_month   date;
  v_max     numeric;
  v_left    numeric;   -- NULL = no limit this month
  v_take    numeric;
  d         date;
BEGIN
  IF NOT leave_type_month_capped(p_type) THEN
    RETURN leave_working_days(p_start, p_end, p_duration);
  END IF;

  FOR d IN
    SELECT g.d::date FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
    WHERE extract(dow FROM g.d) <> 0
      AND NOT EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = g.d::date)
    ORDER BY 1
  LOOP
    IF v_month IS DISTINCT FROM date_trunc('month', d)::date THEN
      v_month := date_trunc('month', d)::date;
      SELECT c.max_days INTO v_max FROM leave_month_caps c WHERE c.month = v_month;
      v_left := CASE WHEN v_max IS NULL THEN NULL
                     ELSE greatest(0, v_max - leave_month_capped_used(p_employee, v_month, p_exclude, p_with_pending)) END;
    END IF;

    IF v_left IS NULL THEN
      v_paid := v_paid + v_portion;
    ELSE
      v_take := least(v_portion, v_left);
      v_paid := v_paid + v_take;
      v_left := v_left - v_take;
      IF v_take < v_portion THEN RETURN v_paid; END IF;
    END IF;
  END LOOP;
  RETURN v_paid;
END;
$$;

-- ── Employee: what the limits mean for a leave they're about to request ──
-- { "cap_paid": 2, "months": [{ "month": "2026-10-01", "max_days": 2, "used": 0.5, "note": "Diwali" }] }
-- cap_paid = paid days the limits allow (the balance is checked separately).

CREATE OR REPLACE FUNCTION leave_cap_preview(p_start date, p_end date, p_duration text, p_type text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not allowed'; END IF;
  RETURN jsonb_build_object(
    'cap_paid', leave_cap_paid(auth.uid(), p_type, p_start, p_end, p_duration, NULL, true),
    'months', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'month', c.month, 'max_days', c.max_days, 'note', c.note,
               'used', leave_month_capped_used(auth.uid(), c.month, NULL, true))
             ORDER BY c.month)
      FROM leave_month_caps c
      WHERE c.month BETWEEN date_trunc('month', p_start)::date AND p_end), '[]'::jsonb));
END;
$$;

REVOKE EXECUTE ON FUNCTION leave_cap_preview(date, date, text, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION leave_cap_preview(date, date, text, text) TO authenticated;

-- ── Paid days a request would get if approved now ───────────
-- Balance as of the leave's start (this request not counted), then the monthly limits.

CREATE OR REPLACE FUNCTION leave_paid_on_approval(r leave_requests)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_days      numeric := COALESCE(r.days, leave_working_days(r.start_date, r.end_date, r.duration));
  v_available numeric;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM leave_types WHERE code = r.leave_type AND is_paid) THEN
    RETURN 0;
  END IF;
  SELECT b.available INTO v_available
  FROM leave_balances(r.employee_id, r.start_date) b
  WHERE b.leave_type = r.leave_type;
  RETURN least(v_days,
               greatest(0, floor(COALESCE(v_available, 0) * 2) / 2),
               leave_cap_paid(r.employee_id, r.leave_type, r.start_date, r.end_date, r.duration, r.id, false));
END;
$$;

-- Admin: preview for a pending request, so the queue can show the Loss of Pay part
-- { "paid": 1, "cap_paid": 1 }  (cap_paid < days → a monthly limit applies)
CREATE OR REPLACE FUNCTION leave_approval_preview(p_request uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r leave_requests;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  SELECT * INTO r FROM leave_requests WHERE id = p_request;
  IF r.id IS NULL THEN RETURN NULL; END IF;
  RETURN jsonb_build_object(
    'paid', leave_paid_on_approval(r),
    'cap_paid', leave_cap_paid(r.employee_id, r.leave_type, r.start_date, r.end_date, r.duration, r.id, false));
END;
$$;

REVOKE EXECUTE ON FUNCTION leave_approval_preview(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION leave_approval_preview(uuid) TO authenticated;

-- ── New requests: same as migration 022, plus the monthly limits ──

CREATE OR REPLACE FUNCTION check_leave_balance()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_type   leave_types;
  v_bal    record;
  v_days   numeric := leave_working_days(NEW.start_date, NEW.end_date, NEW.duration);
  v_free   numeric;
  v_paid   numeric;   -- what the balance covers
  v_cap    numeric;   -- what the monthly limits allow
  v_target numeric;   -- paid days wanted after the limits
BEGIN
  NEW.planned_paid_days := NULL;   -- only ever set here

  SELECT * INTO v_type FROM leave_types WHERE code = NEW.leave_type;
  IF NOT COALESCE(v_type.is_paid, false) THEN
    NEW.split_with_lop := false;
    RETURN NEW;
  END IF;

  -- Same per-employee lock as the overlap check, so two requests at once can't both fit
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));

  SELECT b.available, b.pending INTO v_bal
  FROM leave_balances(NEW.employee_id, leave_bookable_as_of(NEW.start_date)) b
  WHERE b.leave_type = NEW.leave_type;

  v_free   := greatest(0, COALESCE(v_bal.available, 0) - COALESCE(v_bal.pending, 0));
  v_paid   := floor(v_free * 2) / 2;   -- leave is taken in half days
  v_cap    := leave_cap_paid(NEW.employee_id, NEW.leave_type, NEW.start_date, NEW.end_date, NEW.duration, NULL, true);
  v_target := least(v_days, v_cap);

  -- Balance short of what the limits allow: their consent is needed, as before
  IF v_paid < v_target THEN
    IF NEW.split_with_lop AND v_paid > 0 THEN
      NEW.planned_paid_days := v_paid;
      RETURN NEW;
    END IF;
    IF v_paid = 0 THEN
      RAISE EXCEPTION 'You have no % left%. Choose another leave type or Loss of Pay.',
        v_type.name,
        CASE WHEN COALESCE(v_bal.pending, 0) > 0
             THEN ' (' || trim_scale(v_bal.pending) || ' day(s) are waiting for approval)' ELSE '' END;
    END IF;
    RAISE EXCEPTION 'Not enough %: this request needs % day(s) but only % % available%. Pick fewer days, choose Loss of Pay, or take the rest as Loss of Pay.',
      v_type.name, trim_scale(v_target), trim_scale(v_free),
      CASE WHEN v_free = 1 THEN 'is' ELSE 'are' END,
      CASE WHEN COALESCE(v_bal.pending, 0) > 0
           THEN ' (after ' || trim_scale(v_bal.pending) || ' day(s) waiting for approval)' ELSE '' END;
  END IF;

  -- Over a monthly limit: the rest is Loss of Pay automatically
  IF v_target < v_days THEN
    NEW.planned_paid_days := v_target;
    NEW.split_with_lop := true;
    RETURN NEW;
  END IF;

  NEW.split_with_lop := false;   -- it all fits; nothing to split
  RETURN NEW;
END;
$$;

-- ── Approval: same as migration 014, with paid days from leave_paid_on_approval() ──

CREATE OR REPLACE FUNCTION handle_leave_approval()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status = 'approved' AND OLD.status <> 'approved' THEN
    NEW.days      := COALESCE(NEW.days, leave_working_days(NEW.start_date, NEW.end_date, NEW.duration));
    NEW.paid_days := leave_paid_on_approval(NEW);
    NEW.lop_days  := NEW.days - NEW.paid_days;

    PERFORM apply_leave_to_attendance(NEW.employee_id, NEW.start_date, NEW.end_date,
                                      NEW.duration, NEW.half_day_session, NEW.paid_days);

    IF NEW.reviewed_at IS NULL THEN
      NEW.reviewed_at := now();
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ── Cancel today's part: same as migration 025, except paid days freed by the
-- cancelled part move to later days only as far as the monthly limits allow ──

CREATE OR REPLACE FUNCTION cancel_leave_today(p_id uuid, p_mode text DEFAULT 'onward')
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r          leave_requests;
  v_today    date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_cut_end  date;            -- last cancelled day
  v_before   numeric := 0;    -- working days kept before today
  v_after    numeric := 0;    -- working days kept after the cancelled part
  v_cut      numeric;
  v_paid     numeric;         -- paid days (approved) or planned paid days (pending) to share out
  v_paid_b   numeric := 0;
  v_paid_a   numeric := 0;
BEGIN
  IF p_mode NOT IN ('today', 'onward') THEN
    RAISE EXCEPTION 'Unknown cancel option';
  END IF;

  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;
  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF r.duration <> 'full' OR v_today NOT BETWEEN r.start_date AND r.end_date THEN
    RAISE EXCEPTION 'This leave doesn''t cover today';
  END IF;
  IF EXISTS (SELECT 1 FROM attendance_records
             WHERE employee_id = r.employee_id AND date = v_today AND check_in_time IS NOT NULL) THEN
    RAISE EXCEPTION 'You''ve already checked in today';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('leave:' || r.employee_id::text));

  v_cut_end := CASE WHEN p_mode = 'today' THEN v_today ELSE r.end_date END;
  IF r.start_date < v_today THEN
    v_before := leave_working_days(r.start_date, v_today - 1, 'full');
  END IF;
  IF v_cut_end < r.end_date THEN
    v_after := leave_working_days(v_cut_end + 1, r.end_date, 'full');
  END IF;
  v_cut := leave_working_days(v_today, v_cut_end, 'full');

  -- Paid days stay on the earliest remaining dates
  v_paid := CASE WHEN r.status = 'approved' THEN r.paid_days ELSE r.planned_paid_days END;
  IF v_paid IS NOT NULL THEN
    v_paid_b := least(v_paid, v_before);
  END IF;

  -- Take today's (and maybe later) days off the attendance sheet
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN v_today AND v_cut_end
      AND check_in_time IS NULL AND status = 'on_leave';
  END IF;

  -- Kept days become their own requests (same status, reason, voice note, review)
  PERFORM set_config('sb.leave_split', 'on', true);
  PERFORM set_config('sb.leave_split_from', p_id::text, true);   -- documents follow the kept days
  IF v_before > 0 THEN
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, r.start_date, v_today - 1, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_b END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_before,
      CASE WHEN r.status = 'approved' THEN v_paid_b END,
      CASE WHEN r.status = 'approved' THEN v_before - v_paid_b END);
  END IF;
  IF v_after > 0 THEN
    -- Worked out after the earlier part is saved, so its days count towards the limits
    IF v_paid IS NOT NULL THEN
      v_paid_a := least(v_paid - v_paid_b, v_after,
                        leave_cap_paid(r.employee_id, r.leave_type, v_cut_end + 1, r.end_date, 'full',
                                       p_id, r.status = 'pending'));
    END IF;
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_a END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_after,
      CASE WHEN r.status = 'approved' THEN v_paid_a END,
      CASE WHEN r.status = 'approved' THEN v_after - v_paid_a END);
    -- A freed paid day may now cover a day that was Loss of Pay
    IF r.status = 'approved' THEN
      PERFORM apply_leave_to_attendance(r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, v_paid_a);
    END IF;
  END IF;
  PERFORM set_config('sb.leave_split', 'off', true);

  -- The original request becomes the cancelled part (admin is notified as usual)
  UPDATE leave_requests SET
    start_date               = v_today,
    end_date                 = v_cut_end,
    days                     = v_cut,
    paid_days                = CASE WHEN r.status = 'approved' THEN greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    lop_days                 = CASE WHEN r.status = 'approved' THEN v_cut - greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    planned_paid_days        = NULL,
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;


-- ################ 027_choice_holidays.sql ################
-- ============================================================
-- Sproutbien — Choice holidays (e.g. "Onam: take 1 of 27 or 28 Aug")
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • An admin offers a holiday as a choice: its dates (all in one month),
--     how many to take, a deadline to choose by, the default date(s), and an
--     optional limit on how many people can be off on each date.
--   • Employees choose their date(s) until the deadline, and can change them
--     until then. Admins can set or change anyone's dates at any time, and
--     aren't held to the per-date limits.
--   • Until someone chooses, the default date(s) are their holiday; anyone who
--     hasn't chosen by the deadline keeps the default.
--   • The chosen date is a holiday for that employee only: it isn't counted in
--     leave, isn't Absent, and shows as a holiday on their calendar. The other
--     date is a normal working day for them.
--   • Leave can't be requested on a choice date before choosing (until the
--     deadline), and choices can't change while there's pending or approved
--     leave on any of the dates.
--   • Leave that already exists is recounted automatically when holidays
--     change under it: adding / moving / removing a public holiday, or adding /
--     editing / deleting a choice holiday. Fewer days: Loss of Pay goes first,
--     then paid days return to the balance. More days: paid if the balance
--     (and monthly limit) allows, otherwise Loss of Pay. Leave left with no
--     working days at all is cancelled quietly.
--   • A choice can be edited or deleted until its first date. Editing the
--     number of days or removing a date clears everyone's choices.
--   • "Is this a holiday for this employee?" is answered by is_holiday_for();
--     leave counting and the monthly leave limits now use it.
-- ============================================================

CREATE TABLE IF NOT EXISTS holiday_choices (
  id         uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  name       text        NOT NULL CHECK (length(trim(name)) > 0),
  pick_count integer     NOT NULL CHECK (pick_count >= 1),
  choose_by  date        NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS holiday_choice_dates (
  choice_id  uuid    NOT NULL REFERENCES holiday_choices(id) ON DELETE CASCADE,
  date       date    NOT NULL UNIQUE,              -- a date belongs to one choice at most
  is_default boolean NOT NULL DEFAULT false,
  max_people integer CHECK (max_people >= 1),      -- NULL = no limit
  PRIMARY KEY (choice_id, date)
);

CREATE TABLE IF NOT EXISTS holiday_picks (
  choice_id   uuid        NOT NULL,
  employee_id uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  date        date        NOT NULL,
  picked_by   uuid        REFERENCES employees(id) ON DELETE SET NULL,
  picked_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (choice_id, employee_id, date),
  FOREIGN KEY (choice_id, date) REFERENCES holiday_choice_dates(choice_id, date) ON DELETE CASCADE
);

-- Everyone reads the choices; picks are own or admin. All writes go through the functions below.
ALTER TABLE holiday_choices      ENABLE ROW LEVEL SECURITY;
ALTER TABLE holiday_choice_dates ENABLE ROW LEVEL SECURITY;
ALTER TABLE holiday_picks        ENABLE ROW LEVEL SECURITY;

CREATE POLICY "holiday_choices: everyone reads"
  ON holiday_choices FOR SELECT USING (auth.uid() IS NOT NULL);
CREATE POLICY "holiday_choice_dates: everyone reads"
  ON holiday_choice_dates FOR SELECT USING (auth.uid() IS NOT NULL);
CREATE POLICY "holiday_picks: own or admin"
  ON holiday_picks FOR SELECT USING (employee_id = auth.uid() OR is_admin());

-- ── Is a date a holiday for this employee? ──────────────────

-- Their choice: their own complete set of dates, else the defaults
CREATE OR REPLACE FUNCTION choice_holiday_on(p_employee uuid, p_date date)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM holiday_choice_dates d
    JOIN holiday_choices c ON c.id = d.choice_id
    WHERE d.date = p_date
      AND CASE
            WHEN (SELECT count(*) FROM holiday_picks p WHERE p.choice_id = c.id AND p.employee_id = p_employee) = c.pick_count
              THEN EXISTS (SELECT 1 FROM holiday_picks p
                           WHERE p.choice_id = c.id AND p.employee_id = p_employee AND p.date = p_date)
            ELSE d.is_default
          END)
$$;

REVOKE EXECUTE ON FUNCTION choice_holiday_on(uuid, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION choice_holiday_on(uuid, date) TO authenticated;

CREATE OR REPLACE FUNCTION is_holiday_for(p_employee uuid, p_date date)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = p_date)
      OR choice_holiday_on(p_employee, p_date)
$$;

-- Working days in an employee's leave: Sundays and their holidays don't count; a half day is 0.5.
-- (The older leave_working_days(start, end, duration) only knows company-wide holidays.)
CREATE OR REPLACE FUNCTION leave_working_days(p_employee uuid, p_start date, p_end date, p_duration text)
RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END * count(*)
  FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
  WHERE extract(dow FROM g.d) <> 0
    AND NOT is_holiday_for(p_employee, g.d::date)
$$;

-- Choice holidays per employee between two dates (admin: everyone; employee: their own)
CREATE OR REPLACE FUNCTION choice_holidays_between(p_from date, p_to date)
RETURNS TABLE (employee_id uuid, date date, name text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT e.id, d.date, c.name
  FROM holiday_choice_dates d
  JOIN holiday_choices c ON c.id = d.choice_id
  CROSS JOIN employees e
  WHERE d.date BETWEEN p_from AND p_to
    AND (e.id = auth.uid() OR is_admin())
    AND choice_holiday_on(e.id, d.date)
  ORDER BY d.date
$$;

REVOKE EXECUTE ON FUNCTION choice_holidays_between(date, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION choice_holidays_between(date, date) TO authenticated;

-- ── Employee: their choices still to come ───────────────────
-- [{ id, name, pick_count, choose_by, open, my_dates, chosen, dates: [{ date, is_default, max_people, taken }] }]
-- my_dates = their holiday date(s) now (chosen, else the defaults); taken = others who chose it.

CREATE OR REPLACE FUNCTION my_holiday_choices()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(jsonb_agg(x ORDER BY x->>'first_date'), '[]'::jsonb)
  FROM (
    SELECT jsonb_build_object(
      'id', c.id, 'name', c.name, 'pick_count', c.pick_count, 'choose_by', c.choose_by,
      'first_date', min(d.date),
      'open', (now() AT TIME ZONE 'Asia/Kolkata')::date <= c.choose_by,
      'chosen', (SELECT count(*) FROM holiday_picks p WHERE p.choice_id = c.id AND p.employee_id = auth.uid()) = c.pick_count,
      'my_dates', COALESCE(jsonb_agg(d.date ORDER BY d.date) FILTER (WHERE choice_holiday_on(auth.uid(), d.date)), '[]'::jsonb),
      'dates', jsonb_agg(jsonb_build_object(
                 'date', d.date, 'is_default', d.is_default, 'max_people', d.max_people,
                 'taken', (SELECT count(*) FROM holiday_picks p
                           WHERE p.choice_id = c.id AND p.date = d.date AND p.employee_id <> auth.uid()))
               ORDER BY d.date)) AS x
    FROM holiday_choices c
    JOIN holiday_choice_dates d ON d.choice_id = c.id
    WHERE auth.uid() IS NOT NULL
    GROUP BY c.id
    HAVING max(d.date) >= (now() AT TIME ZONE 'Asia/Kolkata')::date
  ) s
$$;

REVOKE EXECUTE ON FUNCTION my_holiday_choices() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION my_holiday_choices() TO authenticated;

-- ── Choose (employee) or set (admin) someone's dates ────────
-- p_dates empty = clear (back to the defaults).

CREATE OR REPLACE FUNCTION set_holiday_picks(p_choice uuid, p_dates date[], p_employee uuid DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_emp   uuid    := COALESCE(p_employee, auth.uid());
  v_admin boolean := is_admin();
  v_today date    := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_dates date[]  := ARRAY(SELECT DISTINCT x FROM unnest(COALESCE(p_dates, '{}')) AS x ORDER BY 1);
  c       holiday_choices;
  v_date  date;
  v_max   integer;
BEGIN
  IF auth.uid() IS NULL OR (v_emp <> auth.uid() AND NOT v_admin) THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;

  -- Locks: the choice (per-date limits) and the employee's leave (no leave slipping in meanwhile)
  SELECT * INTO c FROM holiday_choices WHERE id = p_choice FOR UPDATE;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Holiday not found'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || v_emp::text));

  IF NOT v_admin AND v_today > c.choose_by THEN
    RAISE EXCEPTION 'The last day to choose your % holiday was %. Ask your admin to change it.',
      c.name, to_char(c.choose_by, 'FMDD Mon');
  END IF;
  IF cardinality(v_dates) NOT IN (0, c.pick_count) THEN
    RAISE EXCEPTION 'Choose % day% for %.', c.pick_count, CASE WHEN c.pick_count = 1 THEN '' ELSE 's' END, c.name;
  END IF;

  SELECT x INTO v_date FROM unnest(v_dates) AS x
  WHERE NOT EXISTS (SELECT 1 FROM holiday_choice_dates d WHERE d.choice_id = c.id AND d.date = x)
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION '% isn''t one of the % dates.', to_char(v_date, 'FMDD Mon'), c.name;
  END IF;

  -- Leave days were counted with today's holidays; don't move a holiday under existing leave
  SELECT d.date INTO v_date
  FROM holiday_choice_dates d
  WHERE d.choice_id = c.id
    AND EXISTS (SELECT 1 FROM leave_requests l
                WHERE l.employee_id = v_emp AND l.status IN ('pending', 'approved')
                  AND d.date BETWEEN l.start_date AND l.end_date)
  ORDER BY d.date LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'There''s pending or approved leave on %. Cancel that leave first, then change the % holiday.',
      to_char(v_date, 'FMDD Mon'), c.name;
  END IF;

  IF NOT v_admin THEN
    SELECT d.date, d.max_people INTO v_date, v_max
    FROM holiday_choice_dates d
    WHERE d.choice_id = c.id AND d.date = ANY (v_dates) AND d.max_people IS NOT NULL
      AND (SELECT count(*) FROM holiday_picks p
           WHERE p.choice_id = c.id AND p.date = d.date AND p.employee_id <> v_emp) >= d.max_people
    ORDER BY d.date LIMIT 1;
    IF FOUND THEN
      RAISE EXCEPTION '% is full (% people already chose it). Choose another day.', to_char(v_date, 'FMDD Mon'), v_max;
    END IF;
  END IF;

  DELETE FROM holiday_picks WHERE choice_id = c.id AND employee_id = v_emp;
  INSERT INTO holiday_picks (choice_id, employee_id, date, picked_by)
  SELECT c.id, v_emp, x, auth.uid() FROM unnest(v_dates) AS x;
END;
$$;

REVOKE EXECUTE ON FUNCTION set_holiday_picks(uuid, date[], uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION set_holiday_picks(uuid, date[], uuid) TO authenticated;

-- ── Admin: add / edit / delete a choice holiday ─────────────
-- p_dates: [{ "date": "2026-08-27", "is_default": false, "max_people": 5 }, …]

CREATE OR REPLACE FUNCTION save_holiday_choice(
  p_id uuid, p_name text, p_pick_count integer, p_choose_by date, p_dates jsonb
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today   date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_id      uuid := p_id;
  v_n       integer;
  v_first   date;
  v_bad     record;
  v_old     holiday_choices;
  v_clear   boolean := false;
  v_from    date;
  v_to      date;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;

  CREATE TEMP TABLE IF NOT EXISTS _choice_dates (date date, is_default boolean, max_people integer) ON COMMIT DROP;
  DELETE FROM _choice_dates;
  INSERT INTO _choice_dates
  SELECT (x->>'date')::date, COALESCE((x->>'is_default')::boolean, false), nullif(x->>'max_people', '')::integer
  FROM jsonb_array_elements(COALESCE(p_dates, '[]')) AS x;

  SELECT count(*), min(date) INTO v_n, v_first FROM _choice_dates;

  IF COALESCE(trim(p_name), '') = '' THEN RAISE EXCEPTION 'Give the holiday a name.'; END IF;
  IF v_n < 2 THEN RAISE EXCEPTION 'Add at least two dates to choose from.'; END IF;
  IF (SELECT count(DISTINCT date) FROM _choice_dates) <> v_n THEN RAISE EXCEPTION 'A date is listed twice.'; END IF;
  IF p_pick_count IS NULL OR p_pick_count < 1 OR p_pick_count >= v_n THEN
    RAISE EXCEPTION 'Days to take must be at least 1 and fewer than the number of dates.';
  END IF;
  IF (SELECT count(DISTINCT date_trunc('month', date)) FROM _choice_dates) > 1 THEN
    RAISE EXCEPTION 'All the dates must be in the same month (payroll counts holidays per month).';
  END IF;
  IF (SELECT count(*) FROM _choice_dates WHERE is_default) <> p_pick_count THEN
    RAISE EXCEPTION 'Mark % date% as the default for anyone who doesn''t choose.',
      p_pick_count, CASE WHEN p_pick_count = 1 THEN '' ELSE 's' END;
  END IF;
  IF EXISTS (SELECT 1 FROM _choice_dates WHERE max_people IS NOT NULL AND max_people < 1) THEN
    RAISE EXCEPTION 'The limit per date must be 1 or more (or left empty).';
  END IF;
  IF p_choose_by IS NULL OR p_choose_by >= v_first THEN
    RAISE EXCEPTION 'The last day to choose must be before the first date.';
  END IF;

  SELECT date INTO v_bad FROM _choice_dates WHERE extract(dow FROM date) = 0 LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is a Sunday.', to_char(v_bad.date, 'FMDD Mon'); END IF;
  SELECT t.date, h.name INTO v_bad FROM _choice_dates t JOIN public_holidays h ON h.date = t.date LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is already a public holiday (%).', to_char(v_bad.date, 'FMDD Mon'), v_bad.name; END IF;
  SELECT t.date, c.name INTO v_bad
  FROM _choice_dates t JOIN holiday_choice_dates d ON d.date = t.date JOIN holiday_choices c ON c.id = d.choice_id
  WHERE c.id IS DISTINCT FROM p_id LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is already a date of %.', to_char(v_bad.date, 'FMDD Mon'), v_bad.name; END IF;

  IF p_id IS NULL THEN
    INSERT INTO holiday_choices (name, pick_count, choose_by)
    VALUES (trim(p_name), p_pick_count, p_choose_by) RETURNING id INTO v_id;
  ELSE
    SELECT * INTO v_old FROM holiday_choices WHERE id = p_id FOR UPDATE;
    IF v_old.id IS NULL THEN RAISE EXCEPTION 'Holiday not found'; END IF;
    SELECT min(date), max(date) INTO v_from, v_to FROM holiday_choice_dates WHERE choice_id = p_id;
    IF (SELECT min(date) FROM holiday_choice_dates WHERE choice_id = p_id) <= v_today THEN
      RAISE EXCEPTION '% has already started and can''t be changed. You can still change people''s dates.', v_old.name;
    END IF;
    -- Fewer/more days to take, or a date taken away: everyone chooses again
    v_clear := v_old.pick_count <> p_pick_count
      OR EXISTS (SELECT 1 FROM holiday_choice_dates d WHERE d.choice_id = p_id
                 AND NOT EXISTS (SELECT 1 FROM _choice_dates t WHERE t.date = d.date));
    IF v_clear THEN DELETE FROM holiday_picks WHERE choice_id = p_id; END IF;
    UPDATE holiday_choices SET name = trim(p_name), pick_count = p_pick_count, choose_by = p_choose_by WHERE id = p_id;
    DELETE FROM holiday_choice_dates d WHERE d.choice_id = p_id
      AND NOT EXISTS (SELECT 1 FROM _choice_dates t WHERE t.date = d.date);
  END IF;

  INSERT INTO holiday_choice_dates (choice_id, date, is_default, max_people)
  SELECT v_id, date, is_default, max_people FROM _choice_dates
  ON CONFLICT (choice_id, date) DO UPDATE SET is_default = EXCLUDED.is_default, max_people = EXCLUDED.max_people;

  -- Existing leave on the old and new dates
  PERFORM recount_leave_between(least(v_first, COALESCE(v_from, v_first)),
                                greatest((SELECT max(date) FROM _choice_dates), COALESCE(v_to, v_first)));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION delete_holiday_choice(p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c      holiday_choices;
  v_from date;
  v_to   date;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  SELECT * INTO c FROM holiday_choices WHERE id = p_id FOR UPDATE;
  IF c.id IS NULL THEN RETURN; END IF;
  SELECT min(date), max(date) INTO v_from, v_to FROM holiday_choice_dates WHERE choice_id = p_id;
  IF v_from <= (now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION '% has already started and can''t be deleted.', c.name;
  END IF;
  DELETE FROM holiday_choices WHERE id = p_id;
  PERFORM recount_leave_between(v_from, v_to);
END;
$$;

REVOKE EXECUTE ON FUNCTION save_holiday_choice(uuid, text, integer, date, jsonb) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION save_holiday_choice(uuid, text, integer, date, jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION delete_holiday_choice(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION delete_holiday_choice(uuid) TO authenticated;

-- A public holiday can't land on a choice date
CREATE OR REPLACE FUNCTION check_public_holiday_not_choice()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  v_name text;
BEGIN
  SELECT c.name INTO v_name FROM holiday_choice_dates d JOIN holiday_choices c ON c.id = d.choice_id WHERE d.date = NEW.date;
  IF FOUND THEN
    RAISE EXCEPTION '% is one of the % dates. Remove it from that holiday first.', to_char(NEW.date, 'FMDD Mon'), v_name;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS public_holidays_not_choice ON public_holidays;
CREATE TRIGGER public_holidays_not_choice
  BEFORE INSERT OR UPDATE OF date ON public_holidays
  FOR EACH ROW EXECUTE FUNCTION check_public_holiday_not_choice();

-- ── Leave on a choice date needs the choice made first ──────
-- Until the deadline; after it, the defaults apply to anyone who didn't choose.

CREATE OR REPLACE FUNCTION check_leave_choice_holiday()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v record;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));
  SELECT d.date, c.name INTO v
  FROM holiday_choice_dates d
  JOIN holiday_choices c ON c.id = d.choice_id
  WHERE d.date BETWEEN NEW.start_date AND NEW.end_date
    AND (now() AT TIME ZONE 'Asia/Kolkata')::date <= c.choose_by
    AND (SELECT count(*) FROM holiday_picks p WHERE p.choice_id = c.id AND p.employee_id = NEW.employee_id) <> c.pick_count
  ORDER BY d.date LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION '% is one of the % holiday dates. Choose your % holiday first (on your Dashboard or Leaves page), then request leave.',
      to_char(v.date, 'FMDD Mon'), v.name, v.name;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_leave_choice_holiday ON leave_requests;
CREATE TRIGGER on_leave_choice_holiday
  BEFORE INSERT ON leave_requests
  FOR EACH ROW WHEN (current_setting('sb.leave_split', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION check_leave_choice_holiday();

-- ============================================================
-- Leave counting with each employee's own holidays.
-- The functions below are the latest versions (migrations 014 and 026)
-- with only the holiday check changed to is_holiday_for().
-- ============================================================

CREATE OR REPLACE FUNCTION set_leave_request_days()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.days      := leave_working_days(NEW.employee_id, NEW.start_date, NEW.end_date, NEW.duration);
  NEW.paid_days := NULL;
  NEW.lop_days  := NULL;
  IF NEW.days = 0 THEN
    RAISE EXCEPTION 'The selected dates are all Sundays or holidays — no leave is needed';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION apply_leave_to_attendance(
  p_employee uuid, p_start date, p_end date, p_duration text, p_session text, p_paid numeric
)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  d         date;
  v_portion numeric := CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END;
  v_left    numeric := COALESCE(p_paid, 0);
  v_paid    numeric;
BEGIN
  FOR d IN
    SELECT g.d::date FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
    WHERE extract(dow FROM g.d) <> 0
      AND NOT is_holiday_for(p_employee, g.d::date)
    ORDER BY 1
  LOOP
    v_paid := least(v_portion, v_left);
    v_left := v_left - v_paid;

    IF p_duration = 'half' THEN
      -- Keep an existing check-in's present/late status; the other half is leave
      INSERT INTO attendance_records (employee_id, date, status, half_day_session, paid_leave)
      VALUES (p_employee, d, 'on_leave', p_session, v_paid)
      ON CONFLICT (employee_id, date) DO UPDATE SET
        half_day_session = EXCLUDED.half_day_session,
        paid_leave       = EXCLUDED.paid_leave,
        status = CASE WHEN attendance_records.check_in_time IS NULL
                      THEN 'on_leave' ELSE attendance_records.status END;
    ELSE
      -- A day they actually checked in keeps its status
      INSERT INTO attendance_records (employee_id, date, status, paid_leave)
      VALUES (p_employee, d, 'on_leave', v_paid)
      ON CONFLICT (employee_id, date) DO UPDATE SET
        paid_leave = EXCLUDED.paid_leave,
        status = CASE WHEN attendance_records.check_in_time IS NULL
                      THEN 'on_leave' ELSE attendance_records.status END,
        half_day_session = CASE WHEN attendance_records.check_in_time IS NULL
                                THEN NULL ELSE attendance_records.half_day_session END;
    END IF;
  END LOOP;
END;
$$;

DROP FUNCTION IF EXISTS leave_paid_in_month(date, date, text, numeric, date);

CREATE OR REPLACE FUNCTION leave_paid_in_month(p_employee uuid, p_start date, p_end date, p_duration text, p_paid numeric, p_month date)
RETURNS numeric LANGUAGE sql STABLE AS $$
  WITH w AS (
    SELECT g.d::date AS d, row_number() OVER (ORDER BY g.d) AS n,
           CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END AS portion
    FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
    WHERE extract(dow FROM g.d) <> 0
      AND NOT is_holiday_for(p_employee, g.d::date)
  )
  SELECT COALESCE(sum(least(portion, greatest(0, COALESCE(p_paid, 0) - (n - 1) * portion))), 0)
  FROM w
  WHERE date_trunc('month', d)::date = p_month
$$;

CREATE OR REPLACE FUNCTION leave_month_capped_used(p_employee uuid, p_month date, p_exclude uuid, p_with_pending boolean)
RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT COALESCE(sum(leave_paid_in_month(r.employee_id, r.start_date, r.end_date, r.duration,
           CASE WHEN r.status = 'approved' THEN COALESCE(r.paid_days, r.days)
                ELSE COALESCE(r.planned_paid_days, r.days) END,
           p_month)), 0)
  FROM leave_requests r
  WHERE r.employee_id = p_employee
    AND leave_type_month_capped(r.leave_type)
    AND (r.status = 'approved' OR (p_with_pending AND r.status = 'pending'))
    AND r.id IS DISTINCT FROM p_exclude
    AND r.start_date < (p_month + interval '1 month')::date
    AND r.end_date >= p_month
$$;

CREATE OR REPLACE FUNCTION leave_cap_paid(
  p_employee uuid, p_type text, p_start date, p_end date, p_duration text,
  p_exclude uuid, p_with_pending boolean
)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_portion numeric := CASE WHEN p_duration = 'half' THEN 0.5 ELSE 1 END;
  v_paid    numeric := 0;
  v_month   date;
  v_max     numeric;
  v_left    numeric;   -- NULL = no limit this month
  v_take    numeric;
  d         date;
BEGIN
  IF NOT leave_type_month_capped(p_type) THEN
    RETURN leave_working_days(p_employee, p_start, p_end, p_duration);
  END IF;

  FOR d IN
    SELECT g.d::date FROM generate_series(p_start, p_end, interval '1 day') AS g(d)
    WHERE extract(dow FROM g.d) <> 0
      AND NOT is_holiday_for(p_employee, g.d::date)
    ORDER BY 1
  LOOP
    IF v_month IS DISTINCT FROM date_trunc('month', d)::date THEN
      v_month := date_trunc('month', d)::date;
      SELECT c.max_days INTO v_max FROM leave_month_caps c WHERE c.month = v_month;
      v_left := CASE WHEN v_max IS NULL THEN NULL
                     ELSE greatest(0, v_max - leave_month_capped_used(p_employee, v_month, p_exclude, p_with_pending)) END;
    END IF;

    IF v_left IS NULL THEN
      v_paid := v_paid + v_portion;
    ELSE
      v_take := least(v_portion, v_left);
      v_paid := v_paid + v_take;
      v_left := v_left - v_take;
      IF v_take < v_portion THEN RETURN v_paid; END IF;
    END IF;
  END LOOP;
  RETURN v_paid;
END;
$$;

CREATE OR REPLACE FUNCTION leave_paid_on_approval(r leave_requests)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_days      numeric := COALESCE(r.days, leave_working_days(r.employee_id, r.start_date, r.end_date, r.duration));
  v_available numeric;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM leave_types WHERE code = r.leave_type AND is_paid) THEN
    RETURN 0;
  END IF;
  SELECT b.available INTO v_available
  FROM leave_balances(r.employee_id, r.start_date) b
  WHERE b.leave_type = r.leave_type;
  RETURN least(v_days,
               greatest(0, floor(COALESCE(v_available, 0) * 2) / 2),
               leave_cap_paid(r.employee_id, r.leave_type, r.start_date, r.end_date, r.duration, r.id, false));
END;
$$;

CREATE OR REPLACE FUNCTION check_leave_balance()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_type   leave_types;
  v_bal    record;
  v_days   numeric := leave_working_days(NEW.employee_id, NEW.start_date, NEW.end_date, NEW.duration);
  v_free   numeric;
  v_paid   numeric;   -- what the balance covers
  v_cap    numeric;   -- what the monthly limits allow
  v_target numeric;   -- paid days wanted after the limits
BEGIN
  NEW.planned_paid_days := NULL;   -- only ever set here

  SELECT * INTO v_type FROM leave_types WHERE code = NEW.leave_type;
  IF NOT COALESCE(v_type.is_paid, false) THEN
    NEW.split_with_lop := false;
    RETURN NEW;
  END IF;

  -- Same per-employee lock as the overlap check, so two requests at once can't both fit
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));

  SELECT b.available, b.pending INTO v_bal
  FROM leave_balances(NEW.employee_id, leave_bookable_as_of(NEW.start_date)) b
  WHERE b.leave_type = NEW.leave_type;

  v_free   := greatest(0, COALESCE(v_bal.available, 0) - COALESCE(v_bal.pending, 0));
  v_paid   := floor(v_free * 2) / 2;   -- leave is taken in half days
  v_cap    := leave_cap_paid(NEW.employee_id, NEW.leave_type, NEW.start_date, NEW.end_date, NEW.duration, NULL, true);
  v_target := least(v_days, v_cap);

  -- Balance short of what the limits allow: their consent is needed, as before
  IF v_paid < v_target THEN
    IF NEW.split_with_lop AND v_paid > 0 THEN
      NEW.planned_paid_days := v_paid;
      RETURN NEW;
    END IF;
    IF v_paid = 0 THEN
      RAISE EXCEPTION 'You have no % left%. Choose another leave type or Loss of Pay.',
        v_type.name,
        CASE WHEN COALESCE(v_bal.pending, 0) > 0
             THEN ' (' || trim_scale(v_bal.pending) || ' day(s) are waiting for approval)' ELSE '' END;
    END IF;
    RAISE EXCEPTION 'Not enough %: this request needs % day(s) but only % % available%. Pick fewer days, choose Loss of Pay, or take the rest as Loss of Pay.',
      v_type.name, trim_scale(v_target), trim_scale(v_free),
      CASE WHEN v_free = 1 THEN 'is' ELSE 'are' END,
      CASE WHEN COALESCE(v_bal.pending, 0) > 0
           THEN ' (after ' || trim_scale(v_bal.pending) || ' day(s) waiting for approval)' ELSE '' END;
  END IF;

  -- Over a monthly limit: the rest is Loss of Pay automatically
  IF v_target < v_days THEN
    NEW.planned_paid_days := v_target;
    NEW.split_with_lop := true;
    RETURN NEW;
  END IF;

  NEW.split_with_lop := false;   -- it all fits; nothing to split
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION handle_leave_approval()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status = 'approved' AND OLD.status <> 'approved' THEN
    NEW.days      := COALESCE(NEW.days, leave_working_days(NEW.employee_id, NEW.start_date, NEW.end_date, NEW.duration));
    NEW.paid_days := leave_paid_on_approval(NEW);
    NEW.lop_days  := NEW.days - NEW.paid_days;

    PERFORM apply_leave_to_attendance(NEW.employee_id, NEW.start_date, NEW.end_date,
                                      NEW.duration, NEW.half_day_session, NEW.paid_days);

    IF NEW.reviewed_at IS NULL THEN
      NEW.reviewed_at := now();
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION cancel_leave_today(p_id uuid, p_mode text DEFAULT 'onward')
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r          leave_requests;
  v_today    date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_cut_end  date;            -- last cancelled day
  v_before   numeric := 0;    -- working days kept before today
  v_after    numeric := 0;    -- working days kept after the cancelled part
  v_cut      numeric;
  v_paid     numeric;         -- paid days (approved) or planned paid days (pending) to share out
  v_paid_b   numeric := 0;
  v_paid_a   numeric := 0;
BEGIN
  IF p_mode NOT IN ('today', 'onward') THEN
    RAISE EXCEPTION 'Unknown cancel option';
  END IF;

  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;
  IF r.id IS NULL OR r.employee_id <> auth.uid() THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;
  IF r.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or approved leave can be cancelled';
  END IF;
  IF r.duration <> 'full' OR v_today NOT BETWEEN r.start_date AND r.end_date THEN
    RAISE EXCEPTION 'This leave doesn''t cover today';
  END IF;
  IF EXISTS (SELECT 1 FROM attendance_records
             WHERE employee_id = r.employee_id AND date = v_today AND check_in_time IS NOT NULL) THEN
    RAISE EXCEPTION 'You''ve already checked in today';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('leave:' || r.employee_id::text));

  v_cut_end := CASE WHEN p_mode = 'today' THEN v_today ELSE r.end_date END;
  IF r.start_date < v_today THEN
    v_before := leave_working_days(r.employee_id, r.start_date, v_today - 1, 'full');
  END IF;
  IF v_cut_end < r.end_date THEN
    v_after := leave_working_days(r.employee_id, v_cut_end + 1, r.end_date, 'full');
  END IF;
  v_cut := leave_working_days(r.employee_id, v_today, v_cut_end, 'full');

  -- Paid days stay on the earliest remaining dates
  v_paid := CASE WHEN r.status = 'approved' THEN r.paid_days ELSE r.planned_paid_days END;
  IF v_paid IS NOT NULL THEN
    v_paid_b := least(v_paid, v_before);
  END IF;

  -- Take today's (and maybe later) days off the attendance sheet
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN v_today AND v_cut_end
      AND check_in_time IS NULL AND status = 'on_leave';
  END IF;

  -- Kept days become their own requests (same status, reason, voice note, review)
  PERFORM set_config('sb.leave_split', 'on', true);
  PERFORM set_config('sb.leave_split_from', p_id::text, true);   -- documents follow the kept days
  IF v_before > 0 THEN
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, r.start_date, v_today - 1, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_b END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_before,
      CASE WHEN r.status = 'approved' THEN v_paid_b END,
      CASE WHEN r.status = 'approved' THEN v_before - v_paid_b END);
  END IF;
  IF v_after > 0 THEN
    -- Worked out after the earlier part is saved, so its days count towards the limits
    IF v_paid IS NOT NULL THEN
      v_paid_a := least(v_paid - v_paid_b, v_after,
                        leave_cap_paid(r.employee_id, r.leave_type, v_cut_end + 1, r.end_date, 'full',
                                       p_id, r.status = 'pending'));
    END IF;
    INSERT INTO leave_requests (
      employee_id, start_date, end_date, duration, half_day_session, leave_type, reason,
      voice_note_path, voice_note_seconds, split_with_lop, planned_paid_days,
      status, requested_at, reviewed_by, reviewed_at, days, paid_days, lop_days)
    VALUES (
      r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, r.leave_type, r.reason,
      r.voice_note_path, r.voice_note_seconds, r.split_with_lop,
      CASE WHEN r.status = 'pending' AND v_paid IS NOT NULL THEN v_paid_a END,
      r.status, r.requested_at, r.reviewed_by, r.reviewed_at, v_after,
      CASE WHEN r.status = 'approved' THEN v_paid_a END,
      CASE WHEN r.status = 'approved' THEN v_after - v_paid_a END);
    -- A freed paid day may now cover a day that was Loss of Pay
    IF r.status = 'approved' THEN
      PERFORM apply_leave_to_attendance(r.employee_id, v_cut_end + 1, r.end_date, 'full', NULL, v_paid_a);
    END IF;
  END IF;
  PERFORM set_config('sb.leave_split', 'off', true);

  -- The original request becomes the cancelled part (admin is notified as usual)
  UPDATE leave_requests SET
    start_date               = v_today,
    end_date                 = v_cut_end,
    days                     = v_cut,
    paid_days                = CASE WHEN r.status = 'approved' THEN greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    lop_days                 = CASE WHEN r.status = 'approved' THEN v_cut - greatest(0, least(v_cut, v_paid - v_paid_b - v_paid_a)) END,
    planned_paid_days        = NULL,
    status                   = 'cancelled',
    cancelled_at             = now(),
    cancelled_after_approval = (r.status = 'approved')
  WHERE id = p_id;
END;
$$;

-- ============================================================
-- Recount existing leave when holidays change under it
-- ============================================================

-- One pending or approved leave, with today's holidays for that employee.
CREATE OR REPLACE FUNCTION recount_leave(p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r       leave_requests;
  v_days  numeric;
  v_paid  numeric := 0;
  v_avail numeric;
BEGIN
  SELECT * INTO r FROM leave_requests WHERE id = p_id FOR UPDATE;
  IF r.id IS NULL OR r.status NOT IN ('pending', 'approved') THEN RETURN; END IF;
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || r.employee_id::text));

  v_days := leave_working_days(r.employee_id, r.start_date, r.end_date, r.duration);
  IF v_days = r.days THEN RETURN; END IF;

  -- Take what approval put on the attendance sheet off again (as cancelling does)
  IF r.status = 'approved' THEN
    DELETE FROM attendance_records
    WHERE employee_id = r.employee_id
      AND date BETWEEN r.start_date AND r.end_date
      AND check_in_time IS NULL AND status = 'on_leave';
    UPDATE attendance_records SET
      paid_leave = 0,
      half_day_session = CASE WHEN r.duration = 'half' THEN NULL ELSE half_day_session END
    WHERE employee_id = r.employee_id
      AND date BETWEEN r.start_date AND r.end_date;
  END IF;

  -- Every day is now a holiday: no leave needed. Cancelled quietly — no WhatsApp
  -- (the split setting skips that trigger) and no "cancelled" alert for the admin.
  IF v_days = 0 THEN
    PERFORM set_config('sb.leave_split', 'on', true);
    UPDATE leave_requests SET
      status                   = 'cancelled',
      cancelled_at             = now(),
      cancel_seen_at           = now(),
      cancelled_after_approval = (r.status = 'approved'),
      days                     = 0,
      paid_days                = CASE WHEN r.status = 'approved' THEN 0 END,
      lop_days                 = CASE WHEN r.status = 'approved' THEN 0 END,
      planned_paid_days        = NULL
    WHERE id = p_id;
    PERFORM set_config('sb.leave_split', 'off', true);
    RETURN;
  END IF;

  -- Pending: only the day count and the planned paid part (approval settles the rest)
  IF r.status = 'pending' THEN
    UPDATE leave_requests SET
      days              = v_days,
      planned_paid_days = CASE WHEN r.planned_paid_days < v_days THEN r.planned_paid_days END,
      split_with_lop    = COALESCE(r.planned_paid_days < v_days, false)
    WHERE id = p_id;
    RETURN;
  END IF;

  -- Approved. Fewer days: keep the paid days (so Loss of Pay goes first), never more than
  -- the days left. More days: the extra is paid if the balance allows. Monthly limits apply.
  IF EXISTS (SELECT 1 FROM leave_types WHERE code = r.leave_type AND is_paid) THEN
    v_paid := COALESCE(r.paid_days, 0);
    IF v_days > r.days THEN
      SELECT b.available INTO v_avail
      FROM leave_balances(r.employee_id, r.start_date) b
      WHERE b.leave_type = r.leave_type;
      v_paid := v_paid + greatest(0, floor(COALESCE(v_avail, 0) * 2) / 2);
    END IF;
    v_paid := least(v_days, v_paid,
                    leave_cap_paid(r.employee_id, r.leave_type, r.start_date, r.end_date, r.duration, r.id, false));
  END IF;

  UPDATE leave_requests SET days = v_days, paid_days = v_paid, lop_days = v_days - v_paid WHERE id = p_id;
  PERFORM apply_leave_to_attendance(r.employee_id, r.start_date, r.end_date, r.duration, r.half_day_session, v_paid);
END;
$$;

-- Every pending / approved leave touching these dates (one employee, or everyone)
CREATE OR REPLACE FUNCTION recount_leave_between(p_from date, p_to date, p_employee uuid DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id uuid;
BEGIN
  FOR v_id IN
    SELECT id FROM leave_requests
    WHERE status IN ('pending', 'approved')
      AND start_date <= p_to AND end_date >= p_from
      AND (p_employee IS NULL OR employee_id = p_employee)
    ORDER BY start_date, requested_at
  LOOP
    PERFORM recount_leave(v_id);
  END LOOP;
END;
$$;

REVOKE EXECUTE ON FUNCTION recount_leave(uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION recount_leave_between(date, date, uuid) FROM PUBLIC, anon, authenticated;

-- Public holiday added, moved or removed
CREATE OR REPLACE FUNCTION recount_leave_for_public_holiday()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP IN ('INSERT', 'UPDATE') THEN PERFORM recount_leave_between(NEW.date, NEW.date); END IF;
  IF TG_OP IN ('UPDATE', 'DELETE') THEN PERFORM recount_leave_between(OLD.date, OLD.date); END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS public_holidays_recount_leave ON public_holidays;
CREATE TRIGGER public_holidays_recount_leave
  AFTER INSERT OR UPDATE OF date OR DELETE ON public_holidays
  FOR EACH ROW EXECUTE FUNCTION recount_leave_for_public_holiday();

-- ── Admin: who has leave on these dates (warning before changing holidays) ──

CREATE OR REPLACE FUNCTION leave_on_dates(p_dates date[])
RETURNS TABLE (employee_id uuid, full_name text, start_date date, end_date date, status text, leave_type text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT l.employee_id, e.full_name, l.start_date, l.end_date, l.status, l.leave_type
  FROM leave_requests l
  JOIN employees e ON e.id = l.employee_id
  WHERE is_admin()
    AND l.status IN ('pending', 'approved')
    AND EXISTS (SELECT 1 FROM unnest(p_dates) AS d WHERE d BETWEEN l.start_date AND l.end_date)
  ORDER BY l.start_date, e.full_name
$$;

REVOKE EXECUTE ON FUNCTION leave_on_dates(date[]) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION leave_on_dates(date[]) TO authenticated;


-- ################ 028_fix_choice_holiday_save.sql ################
-- ============================================================
-- Sproutbien — Fix: saving a choice holiday failed
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Supabase refuses DELETE statements without a WHERE clause when they come
-- from the app, so save_holiday_choice() (migration 027) failed with
-- "DELETE requires a WHERE clause". Same function, with that line fixed.
-- ============================================================

CREATE OR REPLACE FUNCTION save_holiday_choice(
  p_id uuid, p_name text, p_pick_count integer, p_choose_by date, p_dates jsonb
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today   date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_id      uuid := p_id;
  v_n       integer;
  v_first   date;
  v_bad     record;
  v_old     holiday_choices;
  v_clear   boolean := false;
  v_from    date;
  v_to      date;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;

  CREATE TEMP TABLE IF NOT EXISTS _choice_dates (date date, is_default boolean, max_people integer) ON COMMIT DROP;
  DELETE FROM _choice_dates WHERE true;   -- Supabase refuses a DELETE without WHERE
  INSERT INTO _choice_dates
  SELECT (x->>'date')::date, COALESCE((x->>'is_default')::boolean, false), nullif(x->>'max_people', '')::integer
  FROM jsonb_array_elements(COALESCE(p_dates, '[]')) AS x;

  SELECT count(*), min(date) INTO v_n, v_first FROM _choice_dates;

  IF COALESCE(trim(p_name), '') = '' THEN RAISE EXCEPTION 'Give the holiday a name.'; END IF;
  IF v_n < 2 THEN RAISE EXCEPTION 'Add at least two dates to choose from.'; END IF;
  IF (SELECT count(DISTINCT date) FROM _choice_dates) <> v_n THEN RAISE EXCEPTION 'A date is listed twice.'; END IF;
  IF p_pick_count IS NULL OR p_pick_count < 1 OR p_pick_count >= v_n THEN
    RAISE EXCEPTION 'Days to take must be at least 1 and fewer than the number of dates.';
  END IF;
  IF (SELECT count(DISTINCT date_trunc('month', date)) FROM _choice_dates) > 1 THEN
    RAISE EXCEPTION 'All the dates must be in the same month (payroll counts holidays per month).';
  END IF;
  IF (SELECT count(*) FROM _choice_dates WHERE is_default) <> p_pick_count THEN
    RAISE EXCEPTION 'Mark % date% as the default for anyone who doesn''t choose.',
      p_pick_count, CASE WHEN p_pick_count = 1 THEN '' ELSE 's' END;
  END IF;
  IF EXISTS (SELECT 1 FROM _choice_dates WHERE max_people IS NOT NULL AND max_people < 1) THEN
    RAISE EXCEPTION 'The limit per date must be 1 or more (or left empty).';
  END IF;
  IF p_choose_by IS NULL OR p_choose_by >= v_first THEN
    RAISE EXCEPTION 'The last day to choose must be before the first date.';
  END IF;

  SELECT date INTO v_bad FROM _choice_dates WHERE extract(dow FROM date) = 0 LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is a Sunday.', to_char(v_bad.date, 'FMDD Mon'); END IF;
  SELECT t.date, h.name INTO v_bad FROM _choice_dates t JOIN public_holidays h ON h.date = t.date LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is already a public holiday (%).', to_char(v_bad.date, 'FMDD Mon'), v_bad.name; END IF;
  SELECT t.date, c.name INTO v_bad
  FROM _choice_dates t JOIN holiday_choice_dates d ON d.date = t.date JOIN holiday_choices c ON c.id = d.choice_id
  WHERE c.id IS DISTINCT FROM p_id LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is already a date of %.', to_char(v_bad.date, 'FMDD Mon'), v_bad.name; END IF;

  IF p_id IS NULL THEN
    INSERT INTO holiday_choices (name, pick_count, choose_by)
    VALUES (trim(p_name), p_pick_count, p_choose_by) RETURNING id INTO v_id;
  ELSE
    SELECT * INTO v_old FROM holiday_choices WHERE id = p_id FOR UPDATE;
    IF v_old.id IS NULL THEN RAISE EXCEPTION 'Holiday not found'; END IF;
    SELECT min(date), max(date) INTO v_from, v_to FROM holiday_choice_dates WHERE choice_id = p_id;
    IF (SELECT min(date) FROM holiday_choice_dates WHERE choice_id = p_id) <= v_today THEN
      RAISE EXCEPTION '% has already started and can''t be changed. You can still change people''s dates.', v_old.name;
    END IF;
    -- Fewer/more days to take, or a date taken away: everyone chooses again
    v_clear := v_old.pick_count <> p_pick_count
      OR EXISTS (SELECT 1 FROM holiday_choice_dates d WHERE d.choice_id = p_id
                 AND NOT EXISTS (SELECT 1 FROM _choice_dates t WHERE t.date = d.date));
    IF v_clear THEN DELETE FROM holiday_picks WHERE choice_id = p_id; END IF;
    UPDATE holiday_choices SET name = trim(p_name), pick_count = p_pick_count, choose_by = p_choose_by WHERE id = p_id;
    DELETE FROM holiday_choice_dates d WHERE d.choice_id = p_id
      AND NOT EXISTS (SELECT 1 FROM _choice_dates t WHERE t.date = d.date);
  END IF;

  INSERT INTO holiday_choice_dates (choice_id, date, is_default, max_people)
  SELECT v_id, date, is_default, max_people FROM _choice_dates
  ON CONFLICT (choice_id, date) DO UPDATE SET is_default = EXCLUDED.is_default, max_people = EXCLUDED.max_people;

  -- Existing leave on the old and new dates
  PERFORM recount_leave_between(least(v_first, COALESCE(v_from, v_first)),
                                greatest((SELECT max(date) FROM _choice_dates), COALESCE(v_to, v_first)));
  RETURN v_id;
END;
$$;


-- ################ 029_onboarding.sql ################
-- ============================================================
-- Sproutbien — Onboarding: checklist, employee documents, probation
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Checklist template (admin-managed): tasks for the admin or the new
--     employee. A task can ask for a document of a category; it's done when
--     one is uploaded. Starting onboarding copies the template to that employee;
--     admins can add or remove tasks per person afterwards.
--   • Employees tick their own tasks (not document tasks — those tick themselves);
--     admins tick anything.
--   • Employee documents (offer letter, ID proof, PAN, bank proof, certificates,
--     other): private 'employee-documents' bucket under <employee id>/…, PDF /
--     PNG / JPEG / Word, 10 MB each. Employees upload and view their own; only
--     admins remove them (they're HR records).
--   • Probation end date, and confirm_probation() → Active, noted in HR notes.
--   • Before their joining date, employees can log in (to finish onboarding)
--     but can't check in.
-- ============================================================

-- ── Probation ───────────────────────────────────────────────
ALTER TABLE employees ADD COLUMN IF NOT EXISTS probation_end_date date;

-- ── Document categories ─────────────────────────────────────
CREATE OR REPLACE FUNCTION employee_document_category_ok(p text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT p IN ('Offer letter', 'ID proof', 'PAN card', 'Bank proof', 'Certificates', 'Other')
$$;

-- ── Checklist template ──────────────────────────────────────
CREATE TABLE IF NOT EXISTS onboarding_template (
  id                uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  title             text        NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 120),
  details           text        CHECK (details IS NULL OR length(details) <= 500),
  assignee          text        NOT NULL CHECK (assignee IN ('admin', 'employee')),
  document_category text        CHECK (document_category IS NULL OR employee_document_category_ok(document_category)),
  sort_order        integer     NOT NULL DEFAULT 0,
  created_at        timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE onboarding_template ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "onboarding_template: admin all" ON onboarding_template;
CREATE POLICY "onboarding_template: admin all" ON onboarding_template FOR ALL
  USING (is_admin()) WITH CHECK (is_admin());

INSERT INTO onboarding_template (title, details, assignee, document_category, sort_order)
SELECT * FROM (VALUES
  ('Upload your ID proof', 'Aadhaar card or passport.', 'employee', 'ID proof', 1),
  ('Upload your PAN card', NULL, 'employee', 'PAN card', 2),
  ('Upload bank proof', 'A cancelled cheque or the first page of your passbook, for salary.', 'employee', 'Bank proof', 3),
  ('Upload your educational certificates', NULL, 'employee', 'Certificates', 4),
  ('Share your emergency contact with HR', 'Name, relationship and phone number.', 'employee', NULL, 5),
  ('Read the leave policy', 'Casual, Sick and Earned leave are credited monthly; ask HR if anything is unclear.', 'employee', NULL, 6),
  ('Upload the signed offer letter', NULL, 'admin', 'Offer letter', 10),
  ('Set up email and work accounts', NULL, 'admin', NULL, 11),
  ('Hand over laptop and equipment', NULL, 'admin', NULL, 12),
  ('Add to the team WhatsApp group', NULL, 'admin', NULL, 13),
  ('Set shift and reporting manager', NULL, 'admin', NULL, 14)
) AS t(title, details, assignee, document_category, sort_order)
WHERE NOT EXISTS (SELECT 1 FROM onboarding_template);

-- ── Each employee's checklist ───────────────────────────────
CREATE TABLE IF NOT EXISTS onboarding_tasks (
  id                uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id       uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  title             text        NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 120),
  details           text        CHECK (details IS NULL OR length(details) <= 500),
  assignee          text        NOT NULL CHECK (assignee IN ('admin', 'employee')),
  document_category text        CHECK (document_category IS NULL OR employee_document_category_ok(document_category)),
  sort_order        integer     NOT NULL DEFAULT 0,
  done_at           timestamptz,
  done_by           uuid        REFERENCES employees(id) ON DELETE SET NULL,
  created_at        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS onboarding_tasks_employee_idx ON onboarding_tasks (employee_id);

ALTER TABLE onboarding_tasks ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "onboarding_tasks: own or admin read" ON onboarding_tasks;
CREATE POLICY "onboarding_tasks: own or admin read" ON onboarding_tasks FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());
DROP POLICY IF EXISTS "onboarding_tasks: admin insert" ON onboarding_tasks;
CREATE POLICY "onboarding_tasks: admin insert" ON onboarding_tasks FOR INSERT WITH CHECK (is_admin());
DROP POLICY IF EXISTS "onboarding_tasks: admin update" ON onboarding_tasks;
CREATE POLICY "onboarding_tasks: admin update" ON onboarding_tasks FOR UPDATE USING (is_admin()) WITH CHECK (is_admin());
DROP POLICY IF EXISTS "onboarding_tasks: admin delete" ON onboarding_tasks;
CREATE POLICY "onboarding_tasks: admin delete" ON onboarding_tasks FOR DELETE USING (is_admin());

-- ── Employee documents ──────────────────────────────────────
CREATE TABLE IF NOT EXISTS employee_documents (
  id          uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  category    text        NOT NULL CHECK (employee_document_category_ok(category)),
  path        text        NOT NULL,     -- object in the 'employee-documents' bucket
  file_name   text        NOT NULL CHECK (length(file_name) BETWEEN 1 AND 200),
  mime_type   text        NOT NULL,
  size_bytes  integer     NOT NULL CHECK (size_bytes BETWEEN 1 AND 10485760),
  uploaded_by uuid        REFERENCES employees(id) ON DELETE SET NULL,
  uploaded_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT employee_documents_own_folder CHECK (path LIKE employee_id::text || '/%')
);
CREATE INDEX IF NOT EXISTS employee_documents_employee_idx ON employee_documents (employee_id);

ALTER TABLE employee_documents ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "employee_documents: own or admin read" ON employee_documents;
CREATE POLICY "employee_documents: own or admin read" ON employee_documents FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());
DROP POLICY IF EXISTS "employee_documents: own or admin insert" ON employee_documents;
CREATE POLICY "employee_documents: own or admin insert" ON employee_documents FOR INSERT
  WITH CHECK (employee_id = auth.uid() OR is_admin());
DROP POLICY IF EXISTS "employee_documents: admin delete" ON employee_documents;
CREATE POLICY "employee_documents: admin delete" ON employee_documents FOR DELETE USING (is_admin());

-- Uploader set by the server; at most 50 per employee
CREATE OR REPLACE FUNCTION check_employee_document()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  NEW.uploaded_by := auth.uid();
  IF (SELECT count(*) FROM employee_documents WHERE employee_id = NEW.employee_id) >= 50 THEN
    RAISE EXCEPTION 'An employee can have at most 50 documents. Remove some first.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_employee_document ON employee_documents;
CREATE TRIGGER on_employee_document
  BEFORE INSERT ON employee_documents
  FOR EACH ROW EXECUTE FUNCTION check_employee_document();

-- A document ticks off the open checklist task asking for that category
CREATE OR REPLACE FUNCTION tick_document_task()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE onboarding_tasks SET done_at = now(), done_by = auth.uid()
  WHERE employee_id = NEW.employee_id
    AND document_category = NEW.category
    AND done_at IS NULL;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS on_employee_document_tick ON employee_documents;
CREATE TRIGGER on_employee_document_tick
  AFTER INSERT ON employee_documents
  FOR EACH ROW EXECUTE FUNCTION tick_document_task();

-- ── Storage ────────────────────────────────────────────────
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('employee-documents', 'employee-documents', false, 10485760, ARRAY[
  'application/pdf', 'image/png', 'image/jpeg', 'application/msword',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "employee-documents: own folder or admin insert" ON storage.objects;
CREATE POLICY "employee-documents: own folder or admin insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'employee-documents' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

DROP POLICY IF EXISTS "employee-documents: own folder or admin read" ON storage.objects;
CREATE POLICY "employee-documents: own folder or admin read"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'employee-documents' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

-- Admins remove files; employees only clean up an upload whose record failed to save
DROP POLICY IF EXISTS "employee-documents: unattached own or admin delete" ON storage.objects;
CREATE POLICY "employee-documents: unattached own or admin delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'employee-documents'
    AND (public.is_admin() OR (
      (storage.foldername(name))[1] = auth.uid()::text
      AND NOT EXISTS (SELECT 1 FROM public.employee_documents d WHERE d.path = storage.objects.name))));

-- ── Start onboarding: copy the template to an employee ──────
-- Does nothing if they already have a checklist. Document tasks already
-- covered by an uploaded document start ticked.
CREATE OR REPLACE FUNCTION start_onboarding(p_employee uuid)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n integer;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF EXISTS (SELECT 1 FROM onboarding_tasks WHERE employee_id = p_employee) THEN RETURN 0; END IF;

  INSERT INTO onboarding_tasks (employee_id, title, details, assignee, document_category, sort_order, done_at, done_by)
  SELECT p_employee, t.title, t.details, t.assignee, t.document_category, t.sort_order,
         CASE WHEN d.id IS NOT NULL THEN now() END,
         CASE WHEN d.id IS NOT NULL THEN auth.uid() END
  FROM onboarding_template t
  LEFT JOIN LATERAL (SELECT id FROM employee_documents
                     WHERE employee_id = p_employee AND category = t.document_category LIMIT 1) d ON true
  ORDER BY t.sort_order, t.created_at;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

REVOKE EXECUTE ON FUNCTION start_onboarding(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION start_onboarding(uuid) TO authenticated;

-- ── Tick / untick a task ────────────────────────────────────
-- Employees: their own tasks that aren't document tasks. Admins: any task.
CREATE OR REPLACE FUNCTION set_onboarding_task_done(p_task uuid, p_done boolean)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  t onboarding_tasks;
BEGIN
  SELECT * INTO t FROM onboarding_tasks WHERE id = p_task;
  IF t.id IS NULL THEN RAISE EXCEPTION 'Task not found'; END IF;
  IF NOT is_admin() THEN
    IF t.employee_id IS DISTINCT FROM auth.uid() OR t.assignee <> 'employee' THEN
      RAISE EXCEPTION 'Not allowed';
    END IF;
    IF t.document_category IS NOT NULL THEN
      RAISE EXCEPTION 'Upload the document to complete this step.';
    END IF;
  END IF;
  UPDATE onboarding_tasks SET
    done_at = CASE WHEN p_done THEN COALESCE(done_at, now()) END,
    done_by = CASE WHEN p_done THEN COALESCE(done_by, auth.uid()) END
  WHERE id = p_task;
END;
$$;

REVOKE EXECUTE ON FUNCTION set_onboarding_task_done(uuid, boolean) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION set_onboarding_task_done(uuid, boolean) TO authenticated;

-- ── Confirm probation → Active, noted in HR notes ───────────
CREATE OR REPLACE FUNCTION confirm_probation(p_employee uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  e    employees;
  me   text;
  line text;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  SELECT * INTO e FROM employees WHERE id = p_employee;
  IF e.id IS NULL THEN RAISE EXCEPTION 'Employee not found'; END IF;
  IF e.status <> 'probation' THEN RAISE EXCEPTION '% isn''t on probation.', e.full_name; END IF;

  UPDATE employees SET status = 'active' WHERE id = p_employee;

  SELECT full_name INTO me FROM employees WHERE id = auth.uid();
  line := 'Probation confirmed on ' || to_char((now() AT TIME ZONE 'Asia/Kolkata')::date, 'FMDD Mon YYYY')
          || COALESCE(' by ' || me, '') || '.';
  INSERT INTO employee_hr_notes (employee_id, notes, updated_by, updated_at)
  VALUES (p_employee, line, auth.uid(), now())
  ON CONFLICT (employee_id) DO UPDATE SET
    notes      = CASE WHEN employee_hr_notes.notes = '' THEN line ELSE employee_hr_notes.notes || E'\n' || line END,
    updated_by = auth.uid(),
    updated_at = now();
END;
$$;

REVOKE EXECUTE ON FUNCTION confirm_probation(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION confirm_probation(uuid) TO authenticated;

-- ── No check-in before the joining date ─────────────────────
-- Only when the employee checks themselves in; admin-approved corrections aren't affected.
CREATE OR REPLACE FUNCTION block_check_in_before_joining()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_join date;
BEGIN
  IF NEW.check_in_time IS NOT NULL
     AND (TG_OP = 'INSERT' OR OLD.check_in_time IS NULL)
     AND auth.uid() = NEW.employee_id THEN
    SELECT joining_date INTO v_join FROM employees WHERE id = NEW.employee_id;
    IF v_join IS NOT NULL AND NEW.date < v_join THEN
      RAISE EXCEPTION 'Check-in opens on your joining date, %.', to_char(v_join, 'FMDD Mon YYYY');
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS attendance_block_check_in_before_joining ON attendance_records;
CREATE TRIGGER attendance_block_check_in_before_joining
  BEFORE INSERT OR UPDATE OF check_in_time ON attendance_records
  FOR EACH ROW EXECUTE FUNCTION block_check_in_before_joining();


-- ################ 030_hiring.sql ################
-- ============================================================
-- Sproutbien — Hiring: a simple candidates list
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Candidates: name, role applied for, contact, where they came from,
--     notes, an optional résumé, and a stage:
--       applied → interview → offer → hired / not selected
--   • Hire (in the app) adds them as an employee with the usual form,
--     starts their onboarding checklist, copies the résumé to their
--     documents and links the candidate to the new employee.
--   • Admins only. Résumés live in the private 'candidate-resumes' bucket.
-- ============================================================

CREATE TABLE IF NOT EXISTS candidates (
  id               uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  full_name        text        NOT NULL CHECK (length(trim(full_name)) BETWEEN 1 AND 120),
  role             text        CHECK (role IS NULL OR length(role) <= 120),        -- position applied for
  email            text        CHECK (email IS NULL OR length(email) <= 200),
  phone            text        CHECK (phone IS NULL OR length(phone) <= 40),
  source           text        CHECK (source IS NULL OR length(source) <= 80),     -- e.g. Referral, LinkedIn
  notes            text        NOT NULL DEFAULT '' CHECK (length(notes) <= 5000),
  stage            text        NOT NULL DEFAULT 'applied'
                               CHECK (stage IN ('applied', 'interview', 'offer', 'hired', 'not_selected')),
  stage_changed_at timestamptz NOT NULL DEFAULT now(),
  resume_path      text,                                                            -- object in 'candidate-resumes'
  resume_name      text        CHECK (resume_name IS NULL OR length(resume_name) <= 200),
  resume_type      text,
  resume_size      integer     CHECK (resume_size IS NULL OR resume_size BETWEEN 1 AND 10485760),
  employee_id      uuid        REFERENCES employees(id) ON DELETE SET NULL,          -- set when hired
  created_by       uuid        REFERENCES employees(id) ON DELETE SET NULL DEFAULT auth.uid(),
  created_at       timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS candidates_stage_idx ON candidates (stage);

ALTER TABLE candidates ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "candidates: admin all" ON candidates;
CREATE POLICY "candidates: admin all" ON candidates FOR ALL USING (is_admin()) WITH CHECK (is_admin());

-- Stage changes are timestamped (for "in Interview for 6 days")
CREATE OR REPLACE FUNCTION touch_candidate_stage()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.stage IS DISTINCT FROM OLD.stage THEN
    NEW.stage_changed_at := now();
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_candidate_stage ON candidates;
CREATE TRIGGER on_candidate_stage
  BEFORE UPDATE OF stage ON candidates
  FOR EACH ROW EXECUTE FUNCTION touch_candidate_stage();

-- ── Résumés: private, admins only ───────────────────────────
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('candidate-resumes', 'candidate-resumes', false, 10485760, ARRAY[
  'application/pdf', 'image/png', 'image/jpeg', 'application/msword',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "candidate-resumes: admin insert" ON storage.objects;
CREATE POLICY "candidate-resumes: admin insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'candidate-resumes' AND public.is_admin());
DROP POLICY IF EXISTS "candidate-resumes: admin read" ON storage.objects;
CREATE POLICY "candidate-resumes: admin read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'candidate-resumes' AND public.is_admin());
DROP POLICY IF EXISTS "candidate-resumes: admin delete" ON storage.objects;
CREATE POLICY "candidate-resumes: admin delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'candidate-resumes' AND public.is_admin());


-- ################ 031_leave_policy.sql ################
-- ============================================================
-- Sproutbien — Leave policy page and acknowledgements
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • The policy page is built in the app from the live settings (leave
--     types, holidays, monthly limits, shift times). Admins add anything
--     else as "Additional rules" (leave_policy, one row).
--   • version = how many times the policy was published to everyone
--     (0 = never). Publishing asks every employee to read it and press
--     "I've read it"; leave_policy_acks records who did, per version.
--   • The onboarding step "Read the leave policy" is now done by
--     acknowledging the policy (action = 'leave_policy'), not ticked by hand.
-- ============================================================

CREATE TABLE IF NOT EXISTS leave_policy (
  id               boolean     PRIMARY KEY DEFAULT true CHECK (id),   -- a single row
  additional_rules text        NOT NULL DEFAULT '' CHECK (length(additional_rules) <= 5000),
  version          integer     NOT NULL DEFAULT 0 CHECK (version >= 0),
  published_at     timestamptz,
  published_by     uuid        REFERENCES employees(id) ON DELETE SET NULL
);
INSERT INTO leave_policy (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE leave_policy ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "leave_policy: everyone reads" ON leave_policy;
CREATE POLICY "leave_policy: everyone reads" ON leave_policy FOR SELECT USING (auth.uid() IS NOT NULL);
DROP POLICY IF EXISTS "leave_policy: admin update" ON leave_policy;
CREATE POLICY "leave_policy: admin update" ON leave_policy FOR UPDATE USING (is_admin()) WITH CHECK (is_admin());

CREATE TABLE IF NOT EXISTS leave_policy_acks (
  employee_id     uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  version         integer     NOT NULL,
  acknowledged_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (employee_id, version)
);

ALTER TABLE leave_policy_acks ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "leave_policy_acks: own or admin read" ON leave_policy_acks;
CREATE POLICY "leave_policy_acks: own or admin read" ON leave_policy_acks FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());

-- ── Onboarding steps done by an action in the app ───────────
ALTER TABLE onboarding_template ADD COLUMN IF NOT EXISTS action text CHECK (action IS NULL OR action IN ('leave_policy'));
ALTER TABLE onboarding_tasks    ADD COLUMN IF NOT EXISTS action text CHECK (action IS NULL OR action IN ('leave_policy'));

UPDATE onboarding_template SET action = 'leave_policy', details = 'Open it from here and press “I’ve read it” at the end.'
 WHERE title = 'Read the leave policy' AND assignee = 'employee';
UPDATE onboarding_tasks SET action = 'leave_policy', details = 'Open it from here and press “I’ve read it” at the end.'
 WHERE title = 'Read the leave policy' AND assignee = 'employee';

-- ── Employee: "I've read it" ────────────────────────────────
CREATE OR REPLACE FUNCTION acknowledge_leave_policy()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not allowed'; END IF;
  INSERT INTO leave_policy_acks (employee_id, version)
  SELECT auth.uid(), version FROM leave_policy WHERE id
  ON CONFLICT (employee_id, version) DO NOTHING;
  UPDATE onboarding_tasks SET done_at = now(), done_by = auth.uid()
  WHERE employee_id = auth.uid() AND action = 'leave_policy' AND done_at IS NULL;
END;
$$;

REVOKE EXECUTE ON FUNCTION acknowledge_leave_policy() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION acknowledge_leave_policy() TO authenticated;

-- ── Admin: save the additional rules, optionally asking everyone to read it again ──
CREATE OR REPLACE FUNCTION save_leave_policy(p_rules text, p_publish boolean)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v integer;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  UPDATE leave_policy SET
    additional_rules = COALESCE(p_rules, ''),
    version          = CASE WHEN p_publish THEN version + 1 ELSE version END,
    published_at     = CASE WHEN p_publish THEN now() ELSE published_at END,
    published_by     = CASE WHEN p_publish THEN auth.uid() ELSE published_by END
  WHERE id
  RETURNING version INTO v;
  RETURN v;
END;
$$;

REVOKE EXECUTE ON FUNCTION save_leave_policy(text, boolean) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION save_leave_policy(text, boolean) TO authenticated;

-- ── Same as migration 029, carrying the action across; a policy already
-- acknowledged ticks its step ──
CREATE OR REPLACE FUNCTION start_onboarding(p_employee uuid)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n integer;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF EXISTS (SELECT 1 FROM onboarding_tasks WHERE employee_id = p_employee) THEN RETURN 0; END IF;

  INSERT INTO onboarding_tasks (employee_id, title, details, assignee, document_category, action, sort_order, done_at, done_by)
  SELECT p_employee, t.title, t.details, t.assignee, t.document_category, t.action, t.sort_order,
         CASE WHEN d.id IS NOT NULL OR a.version IS NOT NULL THEN now() END,
         CASE WHEN d.id IS NOT NULL OR a.version IS NOT NULL THEN auth.uid() END
  FROM onboarding_template t
  LEFT JOIN LATERAL (SELECT id FROM employee_documents
                     WHERE employee_id = p_employee AND category = t.document_category LIMIT 1) d ON true
  LEFT JOIN LATERAL (SELECT k.version FROM leave_policy_acks k JOIN leave_policy p ON p.id
                     WHERE t.action = 'leave_policy' AND k.employee_id = p_employee AND k.version = p.version) a ON true
  ORDER BY t.sort_order, t.created_at;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

-- Same as migration 029, plus: employees can't tick an action step by hand
CREATE OR REPLACE FUNCTION set_onboarding_task_done(p_task uuid, p_done boolean)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  t onboarding_tasks;
BEGIN
  SELECT * INTO t FROM onboarding_tasks WHERE id = p_task;
  IF t.id IS NULL THEN RAISE EXCEPTION 'Task not found'; END IF;
  IF NOT is_admin() THEN
    IF t.employee_id IS DISTINCT FROM auth.uid() OR t.assignee <> 'employee' THEN
      RAISE EXCEPTION 'Not allowed';
    END IF;
    IF t.document_category IS NOT NULL THEN
      RAISE EXCEPTION 'Upload the document to complete this step.';
    END IF;
    IF t.action = 'leave_policy' THEN
      RAISE EXCEPTION 'Open the leave policy and press “I’ve read it” to complete this step.';
    END IF;
  END IF;
  UPDATE onboarding_tasks SET
    done_at = CASE WHEN p_done THEN COALESCE(done_at, now()) END,
    done_by = CASE WHEN p_done THEN COALESCE(done_by, auth.uid()) END
  WHERE id = p_task;
END;
$$;


-- ################ 032_checkin_selfie.sql ################
-- ============================================================
-- Sproutbien — Selfie at check-in
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Admin switches it on for everyone (attendance_settings.selfie_required)
--     and can override per person (employees.selfie_rule: default/always/never).
--   • When it applies, the employee takes a selfie with the camera to check in.
--     If the camera doesn't work they can still check in; the day is flagged
--     "No selfie" with the reason (selfie_missing_reason) for the admin.
--   • Selfies live in the private 'checkin-selfies' bucket under <employee id>/…
--     The employee and admins can see them. They're deleted after 15 days:
--     the app removes expired files through the Storage API whenever an admin
--     or the employee opens it (SQL can't delete Storage files).
--   • Only check-in. Admin edits, corrections and server jobs aren't affected.
-- ============================================================

-- ── Company setting (one row) ──────────────────────────────
CREATE TABLE IF NOT EXISTS attendance_settings (
  id              boolean     PRIMARY KEY DEFAULT true CHECK (id),   -- a single row
  selfie_required boolean     NOT NULL DEFAULT false,
  updated_at      timestamptz NOT NULL DEFAULT now(),
  updated_by      uuid        REFERENCES employees(id) ON DELETE SET NULL
);
INSERT INTO attendance_settings (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE attendance_settings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "attendance_settings: everyone reads" ON attendance_settings;
CREATE POLICY "attendance_settings: everyone reads" ON attendance_settings FOR SELECT USING (auth.uid() IS NOT NULL);
DROP POLICY IF EXISTS "attendance_settings: admin update" ON attendance_settings;
CREATE POLICY "attendance_settings: admin update" ON attendance_settings FOR UPDATE USING (is_admin()) WITH CHECK (is_admin());

-- ── Per-person override ────────────────────────────────────
ALTER TABLE employees ADD COLUMN IF NOT EXISTS selfie_rule text NOT NULL DEFAULT 'default';
ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_selfie_rule;
ALTER TABLE employees ADD CONSTRAINT employees_selfie_rule CHECK (selfie_rule IN ('default', 'always', 'never'));

-- ── On the attendance record ───────────────────────────────
ALTER TABLE attendance_records
  ADD COLUMN IF NOT EXISTS selfie_path           text,   -- object path in 'checkin-selfies'
  ADD COLUMN IF NOT EXISTS selfie_missing_reason text;   -- set = checked in without the required selfie

ALTER TABLE attendance_records DROP CONSTRAINT IF EXISTS attendance_selfie_owner;
ALTER TABLE attendance_records ADD CONSTRAINT attendance_selfie_owner
  CHECK (selfie_path IS NULL OR selfie_path LIKE employee_id::text || '/%');

ALTER TABLE attendance_records DROP CONSTRAINT IF EXISTS attendance_selfie_reason_length;
ALTER TABLE attendance_records ADD CONSTRAINT attendance_selfie_reason_length
  CHECK (selfie_missing_reason IS NULL OR length(selfie_missing_reason) <= 300);

-- A selfie belongs to one check-in
CREATE UNIQUE INDEX IF NOT EXISTS attendance_records_selfie_path_key
  ON attendance_records (selfie_path) WHERE selfie_path IS NOT NULL;

-- ── Does this person need a selfie to check in? ────────────
CREATE OR REPLACE FUNCTION selfie_required(p_employee uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT CASE e.selfie_rule
           WHEN 'always' THEN true
           WHEN 'never'  THEN false
           ELSE COALESCE((SELECT s.selfie_required FROM attendance_settings s WHERE s.id), false)
         END
  FROM employees e
  WHERE e.id = p_employee AND (p_employee = auth.uid() OR is_admin() OR auth.uid() IS NULL);
$$;

REVOKE EXECUTE ON FUNCTION selfie_required(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION selfie_required(uuid) TO authenticated;

-- ── Enforced on the employee's own check-in ────────────────
CREATE OR REPLACE FUNCTION attendance_check_in_selfie()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_checking_in boolean := NEW.check_in_time IS NOT NULL
                           AND (TG_OP = 'INSERT' OR OLD.check_in_time IS NULL);
BEGIN
  -- Admin entries, approved corrections and server jobs are left alone
  IF auth.uid() IS NULL OR auth.uid() <> NEW.employee_id THEN RETURN NEW; END IF;

  IF v_checking_in THEN
    NEW.selfie_missing_reason := NULLIF(trim(NEW.selfie_missing_reason), '');
    IF NEW.selfie_path IS NOT NULL THEN
      -- Must be a photo just uploaded, not an older one reused
      IF NOT EXISTS (SELECT 1 FROM storage.objects o
                     WHERE o.bucket_id = 'checkin-selfies' AND o.name = NEW.selfie_path
                       AND o.created_at > now() - interval '15 minutes') THEN
        RAISE EXCEPTION 'The selfie didn''t upload. Please take it again.';
      END IF;
      NEW.selfie_missing_reason := NULL;
    ELSIF selfie_required(NEW.employee_id) THEN
      IF NEW.selfie_missing_reason IS NULL THEN
        RAISE EXCEPTION 'A selfie is needed to check in.';
      END IF;
    ELSE
      NEW.selfie_missing_reason := NULL;
    END IF;
    RETURN NEW;
  END IF;

  -- Otherwise employees can't add or change the selfie fields
  IF TG_OP = 'INSERT' THEN
    NEW.selfie_path := NULL;
    NEW.selfie_missing_reason := NULL;
  ELSIF NOT is_admin()
    AND (NEW.selfie_path IS DISTINCT FROM OLD.selfie_path
         OR NEW.selfie_missing_reason IS DISTINCT FROM OLD.selfie_missing_reason) THEN
    RAISE EXCEPTION 'The check-in selfie can''t be changed.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS attendance_check_in_selfie ON attendance_records;
CREATE TRIGGER attendance_check_in_selfie
  BEFORE INSERT OR UPDATE ON attendance_records
  FOR EACH ROW EXECUTE FUNCTION attendance_check_in_selfie();

-- ── Storage ────────────────────────────────────────────────
-- Private; the app saves a small JPEG (about 50–100 KB)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('checkin-selfies', 'checkin-selfies', false, 1048576, ARRAY['image/jpeg', 'image/webp', 'image/png'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "checkin-selfies: own folder insert" ON storage.objects;
CREATE POLICY "checkin-selfies: own folder insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'checkin-selfies' AND (storage.foldername(name))[1] = auth.uid()::text);

DROP POLICY IF EXISTS "checkin-selfies: own folder or admin read" ON storage.objects;
CREATE POLICY "checkin-selfies: own folder or admin read"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'checkin-selfies' AND ((storage.foldername(name))[1] = auth.uid()::text OR public.is_admin()));

-- Admins: any. Employees: an upload whose check-in then failed, or their own expired selfies.
DROP POLICY IF EXISTS "checkin-selfies: expired, unattached own or admin delete" ON storage.objects;
CREATE POLICY "checkin-selfies: expired, unattached own or admin delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'checkin-selfies'
    AND (public.is_admin()
         OR ((storage.foldername(name))[1] = auth.uid()::text
             AND (created_at < now() - interval '15 days'
                  OR NOT EXISTS (SELECT 1 FROM public.attendance_records r WHERE r.selfie_path = storage.objects.name))))
  );

-- Files past 15 days, for the app to remove (admins: everyone's; employees: their own)
CREATE OR REPLACE FUNCTION expired_checkin_selfies()
RETURNS SETOF text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT o.name FROM storage.objects o
  WHERE o.bucket_id = 'checkin-selfies'
    AND o.created_at < now() - interval '15 days'
    AND (is_admin() OR (storage.foldername(o.name))[1] = auth.uid()::text)
  ORDER BY o.created_at
  LIMIT 500;
$$;

REVOKE EXECUTE ON FUNCTION expired_checkin_selfies() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION expired_checkin_selfies() TO authenticated;


-- ################ 033_first_login_password.sql ################
-- ============================================================
-- Sproutbien — Change the temporary password at first login
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • An account an admin creates starts with must_change_password = true;
--     the app then shows only a "choose your own password" screen.
--   • The flag clears itself when the password in auth.users actually changes
--     (this screen, or a "forgot password" reset), so it can't be skipped by
--     calling the API directly.
--   • Accounts that have never been logged in to are flagged now too.
-- ============================================================

ALTER TABLE employees ADD COLUMN IF NOT EXISTS must_change_password boolean NOT NULL DEFAULT false;

-- Created by someone else (an admin through create_employee) → flag it.
-- Server jobs and the SQL editor (no signed-in user) leave it off.
CREATE OR REPLACE FUNCTION employees_flag_temporary_password()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NEW.id <> auth.uid() THEN
    NEW.must_change_password := true;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employees_flag_temporary_password ON employees;
CREATE TRIGGER employees_flag_temporary_password
  BEFORE INSERT ON employees
  FOR EACH ROW EXECUTE FUNCTION employees_flag_temporary_password();

-- Only the server may clear it: employees can't update their own row (migration 011),
-- and admins shouldn't switch it off by accident
CREATE OR REPLACE FUNCTION employees_keep_password_flag()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NEW.must_change_password IS DISTINCT FROM OLD.must_change_password
     AND current_setting('sb.password_changed', true) IS DISTINCT FROM 'on' THEN
    NEW.must_change_password := OLD.must_change_password;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employees_keep_password_flag ON employees;
CREATE TRIGGER employees_keep_password_flag
  BEFORE UPDATE OF must_change_password ON employees
  FOR EACH ROW EXECUTE FUNCTION employees_keep_password_flag();

-- The password itself changed → done
CREATE OR REPLACE FUNCTION public.clear_temporary_password_flag()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.encrypted_password IS DISTINCT FROM OLD.encrypted_password THEN
    PERFORM set_config('sb.password_changed', 'on', true);
    UPDATE public.employees SET must_change_password = false
    WHERE id = NEW.id AND must_change_password;
    PERFORM set_config('sb.password_changed', 'off', true);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS clear_temporary_password_flag ON auth.users;
CREATE TRIGGER clear_temporary_password_flag
  AFTER UPDATE OF encrypted_password ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.clear_temporary_password_flag();

-- Accounts nobody has logged in to yet still have the admin's password
UPDATE employees e SET must_change_password = true
FROM auth.users u
WHERE u.id = e.id AND u.last_sign_in_at IS NULL AND e.deleted_at IS NULL;


-- ################ 034_admin_reset_password.sql ################
-- ============================================================
-- Sproutbien — Admin: reset an employee's password
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Sets a new temporary password the admin shares, signs the person out
--     of their devices (no new sessions from old logins; an open tab stops
--     working within the hour), and asks them to choose their own password
--     at the next login (must_change_password, migration 033).
--   • Not for your own account: use "Forgot password" for that.
-- ============================================================

CREATE OR REPLACE FUNCTION admin_reset_password(p_employee uuid, p_password text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, extensions
AS $$
DECLARE
  v_old text;
  v_new text;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF p_employee = auth.uid() THEN
    RAISE EXCEPTION 'To change your own password, use “Forgot password” on the login page.';
  END IF;
  IF p_password IS NULL OR length(p_password) < 8 THEN
    RAISE EXCEPTION 'The temporary password must be at least 8 characters.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.employees WHERE id = p_employee AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Employee not found';
  END IF;

  SELECT encrypted_password INTO v_old FROM auth.users WHERE id = p_employee;
  IF NOT FOUND THEN RAISE EXCEPTION 'This employee has no login account.'; END IF;

  UPDATE auth.users
     SET encrypted_password = crypt(p_password, gen_salt('bf')), updated_at = now()
   WHERE id = p_employee
  RETURNING encrypted_password INTO v_new;

  -- Something kept the old password (e.g. a protected demo login): change nothing
  IF v_new IS NOT DISTINCT FROM v_old THEN
    RAISE EXCEPTION 'This account''s password can''t be changed.';
  END IF;

  -- Sign out everywhere: no device can renew its login
  DELETE FROM auth.sessions WHERE user_id = p_employee;
  DELETE FROM auth.refresh_tokens WHERE user_id = p_employee::text;

  -- The password change above cleared the flag (migration 033); this one is temporary again
  PERFORM set_config('sb.password_changed', 'on', true);
  UPDATE public.employees SET must_change_password = true WHERE id = p_employee;
  PERFORM set_config('sb.password_changed', 'off', true);
END;
$$;

REVOKE EXECUTE ON FUNCTION admin_reset_password(uuid, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION admin_reset_password(uuid, text) TO authenticated;


-- ################ 035_branding.sql ################
-- ============================================================
-- Sproutbien — White-label branding + superadmin
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • branding (one row): app name, tagline, company details, brand colour,
--     logo + square icon. Everyone can read it (the login page shows it
--     before anyone signs in); only a superadmin can change it.
--   • superadmins: the vendor's own logins. They are NOT employees, so they
--     never appear in staff lists, attendance or payroll. Add one by hand:
--       1. Authentication → Users → Add user (email + password, auto-confirm)
--       2. INSERT INTO superadmins (user_id)
--            SELECT id FROM auth.users WHERE email = 'you@example.com';
--   • Logos live in the public 'branding' storage bucket.
--   • No foreign keys to employees, so the demo's nightly TRUNCATE can't wipe it.
-- ============================================================

CREATE TABLE IF NOT EXISTS superadmins (
  user_id    uuid        PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE superadmins ENABLE ROW LEVEL SECURITY;   -- no policies: read through is_superadmin()

CREATE OR REPLACE FUNCTION is_superadmin()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (SELECT 1 FROM superadmins WHERE user_id = auth.uid());
$$;

REVOKE EXECUTE ON FUNCTION is_superadmin() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION is_superadmin() TO authenticated;

CREATE TABLE IF NOT EXISTS branding (
  id              boolean     PRIMARY KEY DEFAULT true CHECK (id),   -- a single row
  app_name        text        NOT NULL DEFAULT 'SproutBien'                    CHECK (length(trim(app_name)) BETWEEN 1 AND 40),
  tagline         text        NOT NULL DEFAULT 'nurturing businesses digitally' CHECK (length(tagline) <= 60),
  product_name    text        NOT NULL DEFAULT 'Attendance Tracker'             CHECK (length(product_name) <= 40),
  company_name    text        NOT NULL DEFAULT 'Sproutbien'                     CHECK (length(company_name) <= 80),
  company_address text        NOT NULL DEFAULT ''                               CHECK (length(company_address) <= 200),
  support_email   text        NOT NULL DEFAULT ''                               CHECK (length(support_email) <= 120),
  support_phone   text        NOT NULL DEFAULT ''                               CHECK (length(support_phone) <= 30),
  primary_color   text        NOT NULL DEFAULT '#2a7a22'                        CHECK (primary_color ~ '^#[0-9a-fA-F]{6}$'),
  logo_path       text,       -- object in the 'branding' bucket; NULL = the built-in logo
  icon_path       text,       -- square icon (sidebar, browser tab); NULL = use the logo
  updated_at      timestamptz NOT NULL DEFAULT now(),
  updated_by      uuid        -- no FK on purpose (see header)
);
INSERT INTO branding (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE branding ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "branding: anyone reads" ON branding;
CREATE POLICY "branding: anyone reads" ON branding FOR SELECT USING (true);
DROP POLICY IF EXISTS "branding: superadmin update" ON branding;
CREATE POLICY "branding: superadmin update" ON branding FOR UPDATE USING (is_superadmin()) WITH CHECK (is_superadmin());
GRANT SELECT ON branding TO anon;

-- ── Storage ────────────────────────────────────────────────
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('branding', 'branding', true, 2097152, ARRAY['image/png', 'image/jpeg', 'image/webp', 'image/svg+xml'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "branding: superadmin insert" ON storage.objects;
CREATE POLICY "branding: superadmin insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'branding' AND public.is_superadmin());
DROP POLICY IF EXISTS "branding: superadmin read" ON storage.objects;
CREATE POLICY "branding: superadmin read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'branding' AND public.is_superadmin());
DROP POLICY IF EXISTS "branding: superadmin delete" ON storage.objects;
CREATE POLICY "branding: superadmin delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'branding' AND public.is_superadmin());


-- ################ 036_admin_branding.sql ################
-- ============================================================
-- Sproutbien — Let a customer's admins change their own branding
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Two switches only a superadmin can flip (both off by default):
--       admin_edit_look     logo, square icon and brand colour
--       admin_edit_details  app name, tagline, product name, company
--                           name/address and support contact
--   • All branding saves now go through update_branding(), which checks
--     who may change what.
-- ============================================================

ALTER TABLE branding
  ADD COLUMN IF NOT EXISTS admin_edit_look    boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS admin_edit_details boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION update_branding(p jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  b     branding;
  sup   boolean := is_superadmin();
  look  boolean;
  det   boolean;
  f     text;
BEGIN
  SELECT * INTO b FROM branding WHERE id;
  IF NOT sup AND NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  look := sup OR b.admin_edit_look;
  det  := sup OR b.admin_edit_details;

  IF NOT look THEN
    FOREACH f IN ARRAY ARRAY['primary_color', 'logo_path', 'icon_path'] LOOP
      IF p ? f AND (p->>f) IS DISTINCT FROM (to_jsonb(b)->>f) THEN
        RAISE EXCEPTION 'You can''t change the logo or colours.';
      END IF;
    END LOOP;
  END IF;
  IF NOT det THEN
    FOREACH f IN ARRAY ARRAY['app_name', 'tagline', 'product_name', 'company_name', 'company_address', 'support_email', 'support_phone'] LOOP
      IF p ? f AND (p->>f) IS DISTINCT FROM (to_jsonb(b)->>f) THEN
        RAISE EXCEPTION 'You can''t change the names or contact details.';
      END IF;
    END LOOP;
  END IF;
  IF NOT sup AND ((p ? 'admin_edit_look' AND (p->>'admin_edit_look')::boolean IS DISTINCT FROM b.admin_edit_look)
               OR (p ? 'admin_edit_details' AND (p->>'admin_edit_details')::boolean IS DISTINCT FROM b.admin_edit_details)) THEN
    RAISE EXCEPTION 'Only your provider can change who may edit the branding.';
  END IF;

  -- Images must be files in the branding bucket
  FOREACH f IN ARRAY ARRAY['logo_path', 'icon_path'] LOOP
    IF p ? f AND p->>f IS NOT NULL AND (p->>f) IS DISTINCT FROM (to_jsonb(b)->>f)
       AND NOT EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'branding' AND o.name = p->>f) THEN
      RAISE EXCEPTION 'That image didn''t upload. Please try again.';
    END IF;
  END LOOP;

  UPDATE branding SET
    app_name           = CASE WHEN p ? 'app_name'        THEN p->>'app_name'        ELSE app_name END,
    tagline            = CASE WHEN p ? 'tagline'         THEN p->>'tagline'         ELSE tagline END,
    product_name       = CASE WHEN p ? 'product_name'    THEN p->>'product_name'    ELSE product_name END,
    company_name       = CASE WHEN p ? 'company_name'    THEN p->>'company_name'    ELSE company_name END,
    company_address    = CASE WHEN p ? 'company_address' THEN p->>'company_address' ELSE company_address END,
    support_email      = CASE WHEN p ? 'support_email'   THEN p->>'support_email'   ELSE support_email END,
    support_phone      = CASE WHEN p ? 'support_phone'   THEN p->>'support_phone'   ELSE support_phone END,
    primary_color      = CASE WHEN p ? 'primary_color'   THEN p->>'primary_color'   ELSE primary_color END,
    logo_path          = CASE WHEN p ? 'logo_path'       THEN p->>'logo_path'       ELSE logo_path END,
    icon_path          = CASE WHEN p ? 'icon_path'       THEN p->>'icon_path'       ELSE icon_path END,
    admin_edit_look    = CASE WHEN p ? 'admin_edit_look'    THEN (p->>'admin_edit_look')::boolean    ELSE admin_edit_look END,
    admin_edit_details = CASE WHEN p ? 'admin_edit_details' THEN (p->>'admin_edit_details')::boolean ELSE admin_edit_details END,
    updated_at = now(),
    updated_by = auth.uid()
  WHERE id;
END;
$$;

REVOKE EXECUTE ON FUNCTION update_branding(jsonb) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION update_branding(jsonb) TO authenticated;

-- Admins upload/remove logo files while "Logo and colours" is on
CREATE OR REPLACE FUNCTION can_edit_branding_images()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT is_superadmin() OR (is_admin() AND COALESCE((SELECT admin_edit_look FROM branding WHERE id), false));
$$;

REVOKE EXECUTE ON FUNCTION can_edit_branding_images() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION can_edit_branding_images() TO authenticated;

DROP POLICY IF EXISTS "branding: superadmin insert" ON storage.objects;
DROP POLICY IF EXISTS "branding: superadmin read" ON storage.objects;
DROP POLICY IF EXISTS "branding: superadmin delete" ON storage.objects;
DROP POLICY IF EXISTS "branding: editors insert" ON storage.objects;
CREATE POLICY "branding: editors insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'branding' AND public.can_edit_branding_images());
DROP POLICY IF EXISTS "branding: editors read" ON storage.objects;
CREATE POLICY "branding: editors read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'branding' AND public.can_edit_branding_images());
DROP POLICY IF EXISTS "branding: editors delete" ON storage.objects;
CREATE POLICY "branding: editors delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'branding' AND public.can_edit_branding_images());


-- ################ 037_geofence.sql ################
-- ============================================================
-- Sproutbien — Location check (geofence) at check-in
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Each work location can have an area: a centre point and a radius in metres
--     (employee_options.lat / lng / radius_m). Locations without an area (e.g.
--     "Remote") are never checked.
--   • Admin switches it on for everyone (attendance_settings.geofence_required),
--     with a per-person override (employees.geofence_rule: default/always/never).
--     "Strict" (geofence_strict) refuses check-ins clearly outside the area or
--     without a location; otherwise they go through and are flagged.
--   • At check-in the app sends the reading (lat, lng, accuracy); the server
--     works out the distance and one of:
--       inside       within the area
--       unsure       the reading is too rough to tell (e.g. a laptop on Wi-Fi)
--       outside      clearly outside, even allowing for the reading's accuracy
--       no_location  the location couldn't be read (geofence_note says why)
--   • Coordinates are cleared after 30 days (daily job); the result and the
--     distance stay. Check-in only.
-- ============================================================

-- ── Settings ───────────────────────────────────────────────
ALTER TABLE attendance_settings
  ADD COLUMN IF NOT EXISTS geofence_required boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS geofence_strict   boolean NOT NULL DEFAULT false;

ALTER TABLE employees ADD COLUMN IF NOT EXISTS geofence_rule text NOT NULL DEFAULT 'default';
ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_geofence_rule;
ALTER TABLE employees ADD CONSTRAINT employees_geofence_rule CHECK (geofence_rule IN ('default', 'always', 'never'));

-- ── Office areas on work locations ─────────────────────────
ALTER TABLE employee_options
  ADD COLUMN IF NOT EXISTS lat      double precision,
  ADD COLUMN IF NOT EXISTS lng      double precision,
  ADD COLUMN IF NOT EXISTS radius_m integer;
ALTER TABLE employee_options DROP CONSTRAINT IF EXISTS employee_options_area;
ALTER TABLE employee_options ADD CONSTRAINT employee_options_area CHECK (
  (lat IS NULL AND lng IS NULL AND radius_m IS NULL)
  OR (kind = 'work_location' AND lat BETWEEN -90 AND 90 AND lng BETWEEN -180 AND 180 AND radius_m BETWEEN 25 AND 5000)
);

-- ── On the attendance record ───────────────────────────────
ALTER TABLE attendance_records
  ADD COLUMN IF NOT EXISTS check_in_lat         double precision,
  ADD COLUMN IF NOT EXISTS check_in_lng         double precision,
  ADD COLUMN IF NOT EXISTS check_in_accuracy_m  integer,
  ADD COLUMN IF NOT EXISTS check_in_distance_m  integer,
  ADD COLUMN IF NOT EXISTS geofence_status      text,
  ADD COLUMN IF NOT EXISTS geofence_location    text,   -- the work location checked against
  ADD COLUMN IF NOT EXISTS geofence_note        text;
ALTER TABLE attendance_records DROP CONSTRAINT IF EXISTS attendance_geofence_status;
ALTER TABLE attendance_records ADD CONSTRAINT attendance_geofence_status
  CHECK (geofence_status IS NULL OR geofence_status IN ('inside', 'unsure', 'outside', 'no_location'));
ALTER TABLE attendance_records DROP CONSTRAINT IF EXISTS attendance_geofence_note_length;
ALTER TABLE attendance_records ADD CONSTRAINT attendance_geofence_note_length
  CHECK (geofence_note IS NULL OR length(geofence_note) <= 300);

-- ── Which area (if any) applies to this person today ───────
CREATE OR REPLACE FUNCTION geofence_area(p_employee uuid)
RETURNS TABLE (location text, lat double precision, lng double precision, radius_m integer, is_strict boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT o.name, o.lat, o.lng, o.radius_m, s.geofence_strict
  FROM employees e
  JOIN attendance_settings s ON s.id
  JOIN employee_options o ON o.kind = 'work_location' AND o.name = e.work_location AND o.lat IS NOT NULL
  WHERE e.id = p_employee
    AND (p_employee = auth.uid() OR is_admin() OR auth.uid() IS NULL)
    AND CASE e.geofence_rule WHEN 'always' THEN true WHEN 'never' THEN false ELSE s.geofence_required END;
$$;

REVOKE EXECUTE ON FUNCTION geofence_area(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION geofence_area(uuid) TO authenticated;

-- Great-circle distance in metres
CREATE OR REPLACE FUNCTION distance_m(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
RETURNS double precision
LANGUAGE sql IMMUTABLE
AS $$
  SELECT 2 * 6371000 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)
  ));
$$;

-- ── Checked on the employee's own check-in ─────────────────
CREATE OR REPLACE FUNCTION attendance_check_in_geofence()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_checking_in boolean := NEW.check_in_time IS NOT NULL
                           AND (TG_OP = 'INSERT' OR OLD.check_in_time IS NULL);
  a   record;
  d   double precision;
  acc double precision;
BEGIN
  -- Admin entries, approved corrections and server jobs are left alone
  IF auth.uid() IS NULL OR auth.uid() <> NEW.employee_id THEN RETURN NEW; END IF;

  IF v_checking_in THEN
    SELECT * INTO a FROM geofence_area(NEW.employee_id) LIMIT 1;
    IF a.location IS NULL THEN
      -- Not checked for this person: keep nothing
      NEW.check_in_lat := NULL; NEW.check_in_lng := NULL; NEW.check_in_accuracy_m := NULL;
      NEW.check_in_distance_m := NULL; NEW.geofence_status := NULL; NEW.geofence_location := NULL; NEW.geofence_note := NULL;
      RETURN NEW;
    END IF;

    NEW.geofence_location := a.location;
    IF NEW.check_in_lat IS NULL OR NEW.check_in_lng IS NULL THEN
      NEW.check_in_lat := NULL; NEW.check_in_lng := NULL; NEW.check_in_accuracy_m := NULL; NEW.check_in_distance_m := NULL;
      NEW.geofence_status := 'no_location';
      NEW.geofence_note := COALESCE(NULLIF(trim(NEW.geofence_note), ''), 'Location not shared');
      IF a.is_strict THEN
        RAISE EXCEPTION 'Your company needs your location to check in. Allow location access and try again.';
      END IF;
      RETURN NEW;
    END IF;

    IF NEW.check_in_lat NOT BETWEEN -90 AND 90 OR NEW.check_in_lng NOT BETWEEN -180 AND 180 THEN
      RAISE EXCEPTION 'That location doesn''t look right. Please try again.';
    END IF;
    acc := GREATEST(COALESCE(NEW.check_in_accuracy_m, 0), 0);
    d := distance_m(NEW.check_in_lat, NEW.check_in_lng, a.lat, a.lng);
    NEW.check_in_distance_m := round(d);
    NEW.check_in_accuracy_m := round(acc);
    NEW.geofence_note := NULL;
    NEW.geofence_status := CASE
      WHEN d <= a.radius_m AND acc <= a.radius_m THEN 'inside'
      WHEN d - acc > a.radius_m THEN 'outside'
      ELSE 'unsure'
    END;
    IF a.is_strict AND NEW.geofence_status = 'outside' THEN
      RAISE EXCEPTION 'You’re about % from % — check-in only works inside the office area.',
        CASE WHEN d >= 1000 THEN round((d / 1000)::numeric, 1) || ' km' ELSE round(d) || ' m' END, a.location;
    END IF;
    RETURN NEW;
  END IF;

  -- Otherwise employees can't add or change the location fields
  IF TG_OP = 'INSERT' THEN
    NEW.check_in_lat := NULL; NEW.check_in_lng := NULL; NEW.check_in_accuracy_m := NULL;
    NEW.check_in_distance_m := NULL; NEW.geofence_status := NULL; NEW.geofence_location := NULL; NEW.geofence_note := NULL;
  ELSIF NOT is_admin() AND (
       NEW.check_in_lat IS DISTINCT FROM OLD.check_in_lat OR NEW.check_in_lng IS DISTINCT FROM OLD.check_in_lng
    OR NEW.check_in_accuracy_m IS DISTINCT FROM OLD.check_in_accuracy_m OR NEW.check_in_distance_m IS DISTINCT FROM OLD.check_in_distance_m
    OR NEW.geofence_status IS DISTINCT FROM OLD.geofence_status OR NEW.geofence_location IS DISTINCT FROM OLD.geofence_location
    OR NEW.geofence_note IS DISTINCT FROM OLD.geofence_note) THEN
    RAISE EXCEPTION 'The check-in location can''t be changed.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS attendance_check_in_geofence ON attendance_records;
CREATE TRIGGER attendance_check_in_geofence
  BEFORE INSERT OR UPDATE ON attendance_records
  FOR EACH ROW EXECUTE FUNCTION attendance_check_in_geofence();

-- ── Coordinates kept 30 days; the result and distance stay ─
CREATE OR REPLACE FUNCTION clear_old_check_in_locations()
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE attendance_records
     SET check_in_lat = NULL, check_in_lng = NULL, check_in_accuracy_m = NULL
   WHERE check_in_lat IS NOT NULL AND date < current_date - 30;
$$;

REVOKE EXECUTE ON FUNCTION clear_old_check_in_locations() FROM PUBLIC, anon, authenticated;

SELECT cron.unschedule('clear-old-check-in-locations')
WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'clear-old-check-in-locations');
SELECT cron.schedule('clear-old-check-in-locations', '50 18 * * *', $$SELECT clear_old_check_in_locations()$$);

-- ============================================================
-- Sproutbien — Employees can remove a document they just uploaded
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • remove_own_document(id): an employee removes a document they uploaded
--     themselves within the last 24 hours (e.g. picked the wrong file during
--     onboarding). Older uploads, and anything HR added, stay admin-only.
--   • If no documents are left in that category, the matching onboarding
--     step is unticked again.
--   • The file itself is then deleted by the app: the existing storage policy
--     lets an employee delete their own file once its record is gone.
-- ============================================================

CREATE OR REPLACE FUNCTION remove_own_document(p_document uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  d employee_documents;
BEGIN
  SELECT * INTO d FROM employee_documents WHERE id = p_document;
  IF d.id IS NULL THEN RAISE EXCEPTION 'Document not found'; END IF;
  IF d.employee_id IS DISTINCT FROM auth.uid() OR d.uploaded_by IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'You can only remove documents you uploaded yourself.';
  END IF;
  IF d.uploaded_at < now() - interval '24 hours' THEN
    RAISE EXCEPTION 'This document was uploaded more than a day ago. Ask HR to remove it.';
  END IF;

  DELETE FROM employee_documents WHERE id = d.id;

  IF NOT EXISTS (SELECT 1 FROM employee_documents WHERE employee_id = d.employee_id AND category = d.category) THEN
    UPDATE onboarding_tasks SET done_at = NULL, done_by = NULL
    WHERE employee_id = d.employee_id AND document_category = d.category;
  END IF;
END;
$$;

REVOKE EXECUTE ON FUNCTION remove_own_document(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION remove_own_document(uuid) TO authenticated;

-- ============================================================
-- Sproutbien — HR verifies onboarding documents
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Admin can ask an employee to re-send a document, with a reason
--     (employee_documents.resend_reason). The matching onboarding step
--     unticks; the employee's next upload in that category replaces the
--     flagged file(s) and ticks the step again. The admin can withdraw it.
--   • Once the employee has finished their own steps and nothing is waiting
--     to be re-sent, the admin passes verification (onboarding_reviews).
--     Admin steps don't need to be done first.
--   • The employee sees "verified" on their Dashboard until they press Done.
--   • After verification, employees can no longer remove their own uploads.
--   • Employees who had already finished their steps are marked verified
--     (and the notice as seen), so nobody is left waiting for a review.
-- ============================================================

ALTER TABLE employee_documents
  ADD COLUMN IF NOT EXISTS resend_reason       text CHECK (length(resend_reason) BETWEEN 1 AND 200),
  ADD COLUMN IF NOT EXISTS resend_requested_at timestamptz;

CREATE TABLE IF NOT EXISTS onboarding_reviews (
  employee_id uuid        PRIMARY KEY REFERENCES employees(id) ON DELETE CASCADE,
  verified_at timestamptz NOT NULL DEFAULT now(),
  verified_by uuid        REFERENCES employees(id) ON DELETE SET NULL,
  seen_at     timestamptz              -- employee pressed Done on the notice
);

ALTER TABLE onboarding_reviews ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "onboarding_reviews: own or admin read" ON onboarding_reviews;
CREATE POLICY "onboarding_reviews: own or admin read" ON onboarding_reviews FOR SELECT
  USING (employee_id = auth.uid() OR is_admin());
-- No direct writes: the functions below do them.

-- Already finished before this existed → verified quietly
INSERT INTO onboarding_reviews (employee_id, verified_at, seen_at)
SELECT t.employee_id, now(), now()
FROM onboarding_tasks t
GROUP BY t.employee_id
HAVING bool_and(t.done_at IS NOT NULL OR t.assignee <> 'employee')
   AND bool_or(t.assignee = 'employee')
ON CONFLICT (employee_id) DO NOTHING;

-- ── Admin: ask for a document again ─────────────────────────
CREATE OR REPLACE FUNCTION request_document_resend(p_document uuid, p_reason text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  d employee_documents;
  r text := btrim(coalesce(p_reason, ''));
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF r = '' THEN RAISE EXCEPTION 'Say what needs fixing.'; END IF;
  SELECT * INTO d FROM employee_documents WHERE id = p_document;
  IF d.id IS NULL THEN RAISE EXCEPTION 'Document not found'; END IF;

  UPDATE employee_documents SET resend_reason = left(r, 200), resend_requested_at = now() WHERE id = d.id;
  UPDATE onboarding_tasks SET done_at = NULL, done_by = NULL
  WHERE employee_id = d.employee_id AND document_category = d.category;
  DELETE FROM onboarding_reviews WHERE employee_id = d.employee_id;
END;
$$;

-- ── Admin: withdraw a re-send request ───────────────────────
CREATE OR REPLACE FUNCTION withdraw_document_resend(p_document uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  d employee_documents;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  SELECT * INTO d FROM employee_documents WHERE id = p_document;
  IF d.id IS NULL THEN RAISE EXCEPTION 'Document not found'; END IF;

  UPDATE employee_documents SET resend_reason = NULL, resend_requested_at = NULL WHERE id = d.id;
  IF NOT EXISTS (SELECT 1 FROM employee_documents
                 WHERE employee_id = d.employee_id AND category = d.category AND resend_reason IS NOT NULL) THEN
    UPDATE onboarding_tasks SET done_at = now(), done_by = auth.uid()
    WHERE employee_id = d.employee_id AND document_category = d.category AND done_at IS NULL;
  END IF;
END;
$$;

-- ── A new upload replaces flagged files in its category ─────
-- Rows only; the app then deletes the files (the storage policy allows an
-- employee to delete their own file once its record is gone).
CREATE OR REPLACE FUNCTION replace_flagged_documents()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  DELETE FROM employee_documents
  WHERE employee_id = NEW.employee_id AND category = NEW.category
    AND resend_reason IS NOT NULL AND id <> NEW.id;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS on_employee_document_replace ON employee_documents;
CREATE TRIGGER on_employee_document_replace
  AFTER INSERT ON employee_documents
  FOR EACH ROW EXECUTE FUNCTION replace_flagged_documents();

-- ── Admin: pass / undo verification ─────────────────────────
CREATE OR REPLACE FUNCTION pass_document_verification(p_employee uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF EXISTS (SELECT 1 FROM employee_documents WHERE employee_id = p_employee AND resend_reason IS NOT NULL) THEN
    RAISE EXCEPTION 'A document is still waiting to be re-sent.';
  END IF;
  IF EXISTS (SELECT 1 FROM onboarding_tasks WHERE employee_id = p_employee AND assignee = 'employee' AND done_at IS NULL) THEN
    RAISE EXCEPTION 'They haven''t finished their steps yet.';
  END IF;
  INSERT INTO onboarding_reviews (employee_id, verified_at, verified_by, seen_at)
  VALUES (p_employee, now(), auth.uid(), NULL)
  ON CONFLICT (employee_id) DO UPDATE SET verified_at = now(), verified_by = auth.uid(), seen_at = NULL;
END;
$$;

CREATE OR REPLACE FUNCTION undo_document_verification(p_employee uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  DELETE FROM onboarding_reviews WHERE employee_id = p_employee;
END;
$$;

-- ── Employee: Done on the "verified" notice ─────────────────
CREATE OR REPLACE FUNCTION dismiss_verification_notice()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE onboarding_reviews SET seen_at = now() WHERE employee_id = auth.uid() AND seen_at IS NULL;
END;
$$;

-- ── Own-upload removal (038) stops once verified ────────────
CREATE OR REPLACE FUNCTION remove_own_document(p_document uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  d employee_documents;
BEGIN
  SELECT * INTO d FROM employee_documents WHERE id = p_document;
  IF d.id IS NULL THEN RAISE EXCEPTION 'Document not found'; END IF;
  IF d.employee_id IS DISTINCT FROM auth.uid() OR d.uploaded_by IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'You can only remove documents you uploaded yourself.';
  END IF;
  IF d.uploaded_at < now() - interval '24 hours' THEN
    RAISE EXCEPTION 'This document was uploaded more than a day ago. Ask HR to remove it.';
  END IF;
  IF EXISTS (SELECT 1 FROM onboarding_reviews WHERE employee_id = d.employee_id) THEN
    RAISE EXCEPTION 'HR has already verified your documents. Ask HR to remove it.';
  END IF;

  DELETE FROM employee_documents WHERE id = d.id;

  IF NOT EXISTS (SELECT 1 FROM employee_documents WHERE employee_id = d.employee_id AND category = d.category) THEN
    UPDATE onboarding_tasks SET done_at = NULL, done_by = NULL
    WHERE employee_id = d.employee_id AND document_category = d.category;
  END IF;
END;
$$;

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'request_document_resend(uuid, text)', 'withdraw_document_resend(uuid)',
    'pass_document_verification(uuid)', 'undo_document_verification(uuid)',
    'dismiss_verification_notice()', 'remove_own_document(uuid)'
  ] LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT  EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
END $$;

-- ============================================================
-- Sproutbien — My Profile: employees update their own contact details
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • update_my_contact(): an employee saves their phone / WhatsApp number
--     and emergency contact. Saved straight away; nothing else on their
--     record can be changed this way (employees UPDATE stays admin-only).
--     employees.contact_updated_at records when they last did, for HR.
--   • my_reporting_manager(): name, designation, photo and contact of the
--     caller's reporting manager (employees can otherwise only read their
--     own row).
-- ============================================================

ALTER TABLE employees ADD COLUMN IF NOT EXISTS contact_updated_at timestamptz;   -- by the employee, via My Profile

CREATE OR REPLACE FUNCTION update_my_contact(p_phone text, p_ec_name text, p_ec_relation text, p_ec_phone text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_phone text := nullif(btrim(coalesce(p_phone, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (SELECT 1 FROM employees WHERE id = auth.uid()) THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;
  IF v_phone IS NOT NULL AND v_phone !~ '^[1-9][0-9]{7,14}$' THEN
    RAISE EXCEPTION 'Enter a valid phone number with country code, e.g. +91 98765 43210.';
  END IF;
  IF length(coalesce(p_ec_name, '')) > 100 OR length(coalesce(p_ec_relation, '')) > 50 OR length(coalesce(p_ec_phone, '')) > 30 THEN
    RAISE EXCEPTION 'One of the emergency contact fields is too long.';
  END IF;

  UPDATE employees SET
    phone                      = v_phone,
    emergency_contact_name     = nullif(btrim(coalesce(p_ec_name, '')), ''),
    emergency_contact_relation = nullif(btrim(coalesce(p_ec_relation, '')), ''),
    emergency_contact_phone    = nullif(btrim(coalesce(p_ec_phone, '')), ''),
    contact_updated_at         = now()
  WHERE id = auth.uid();
END;
$$;

CREATE OR REPLACE FUNCTION my_reporting_manager()
RETURNS TABLE (full_name text, designation text, photo_path text, email text, phone text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT m.full_name, m.designation, m.photo_path, m.email, m.phone
  FROM employees me JOIN employees m ON m.id = me.reporting_manager_id
  WHERE me.id = auth.uid() AND m.deleted_at IS NULL;
$$;

REVOKE EXECUTE ON FUNCTION update_my_contact(text, text, text, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION update_my_contact(text, text, text, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION my_reporting_manager() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION my_reporting_manager() TO authenticated;

-- ============================================================
-- Sproutbien — Choice holidays: the admin sets when choosing opens
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • holiday_choices.opens_on: the first day employees can choose (NULL =
--     straight away, as before; existing choice holidays keep that).
--     It must be on or before the last day to choose.
--   • Before that day employees don't see the choice at all (no "Choose your
--     holiday" card) and can't choose; the default date(s) still apply.
--     Admins can still set anyone's dates.
--   • Leave on a choice date before choosing opens explains when it opens.
-- ============================================================

ALTER TABLE holiday_choices ADD COLUMN IF NOT EXISTS opens_on date;
ALTER TABLE holiday_choices DROP CONSTRAINT IF EXISTS holiday_choices_opens_before_deadline;
ALTER TABLE holiday_choices ADD CONSTRAINT holiday_choices_opens_before_deadline CHECK (opens_on IS NULL OR opens_on <= choose_by);

-- ── Employee: their choices (only once choosing has opened) ─
CREATE OR REPLACE FUNCTION my_holiday_choices()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(jsonb_agg(x ORDER BY x->>'first_date'), '[]'::jsonb)
  FROM (
    SELECT jsonb_build_object(
      'id', c.id, 'name', c.name, 'pick_count', c.pick_count, 'choose_by', c.choose_by, 'opens_on', c.opens_on,
      'first_date', min(d.date),
      'open', (now() AT TIME ZONE 'Asia/Kolkata')::date <= c.choose_by,
      'chosen', (SELECT count(*) FROM holiday_picks p WHERE p.choice_id = c.id AND p.employee_id = auth.uid()) = c.pick_count,
      'my_dates', COALESCE(jsonb_agg(d.date ORDER BY d.date) FILTER (WHERE choice_holiday_on(auth.uid(), d.date)), '[]'::jsonb),
      'dates', jsonb_agg(jsonb_build_object(
                 'date', d.date, 'is_default', d.is_default, 'max_people', d.max_people,
                 'taken', (SELECT count(*) FROM holiday_picks p
                           WHERE p.choice_id = c.id AND p.date = d.date AND p.employee_id <> auth.uid()))
               ORDER BY d.date)) AS x
    FROM holiday_choices c
    JOIN holiday_choice_dates d ON d.choice_id = c.id
    WHERE auth.uid() IS NOT NULL
      AND (c.opens_on IS NULL OR c.opens_on <= (now() AT TIME ZONE 'Asia/Kolkata')::date)   -- not shown before the window opens
    GROUP BY c.id
    HAVING max(d.date) >= (now() AT TIME ZONE 'Asia/Kolkata')::date
  ) s
$$;

-- ── Choose (employee) or set (admin) someone's dates ────────
CREATE OR REPLACE FUNCTION set_holiday_picks(p_choice uuid, p_dates date[], p_employee uuid DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_emp   uuid    := COALESCE(p_employee, auth.uid());
  v_admin boolean := is_admin();
  v_today date    := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_dates date[]  := ARRAY(SELECT DISTINCT x FROM unnest(COALESCE(p_dates, '{}')) AS x ORDER BY 1);
  c       holiday_choices;
  v_date  date;
  v_max   integer;
BEGIN
  IF auth.uid() IS NULL OR (v_emp <> auth.uid() AND NOT v_admin) THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;

  -- Locks: the choice (per-date limits) and the employee's leave (no leave slipping in meanwhile)
  SELECT * INTO c FROM holiday_choices WHERE id = p_choice FOR UPDATE;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Holiday not found'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || v_emp::text));

  IF NOT v_admin AND c.opens_on IS NOT NULL AND v_today < c.opens_on THEN
    RAISE EXCEPTION 'Choosing your % holiday opens on %.', c.name, to_char(c.opens_on, 'FMDD Mon');
  END IF;
  IF NOT v_admin AND v_today > c.choose_by THEN
    RAISE EXCEPTION 'The last day to choose your % holiday was %. Ask your admin to change it.',
      c.name, to_char(c.choose_by, 'FMDD Mon');
  END IF;
  IF cardinality(v_dates) NOT IN (0, c.pick_count) THEN
    RAISE EXCEPTION 'Choose % day% for %.', c.pick_count, CASE WHEN c.pick_count = 1 THEN '' ELSE 's' END, c.name;
  END IF;

  SELECT x INTO v_date FROM unnest(v_dates) AS x
  WHERE NOT EXISTS (SELECT 1 FROM holiday_choice_dates d WHERE d.choice_id = c.id AND d.date = x)
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION '% isn''t one of the % dates.', to_char(v_date, 'FMDD Mon'), c.name;
  END IF;

  -- Leave days were counted with today's holidays; don't move a holiday under existing leave
  SELECT d.date INTO v_date
  FROM holiday_choice_dates d
  WHERE d.choice_id = c.id
    AND EXISTS (SELECT 1 FROM leave_requests l
                WHERE l.employee_id = v_emp AND l.status IN ('pending', 'approved')
                  AND d.date BETWEEN l.start_date AND l.end_date)
  ORDER BY d.date LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'There''s pending or approved leave on %. Cancel that leave first, then change the % holiday.',
      to_char(v_date, 'FMDD Mon'), c.name;
  END IF;

  IF NOT v_admin THEN
    SELECT d.date, d.max_people INTO v_date, v_max
    FROM holiday_choice_dates d
    WHERE d.choice_id = c.id AND d.date = ANY (v_dates) AND d.max_people IS NOT NULL
      AND (SELECT count(*) FROM holiday_picks p
           WHERE p.choice_id = c.id AND p.date = d.date AND p.employee_id <> v_emp) >= d.max_people
    ORDER BY d.date LIMIT 1;
    IF FOUND THEN
      RAISE EXCEPTION '% is full (% people already chose it). Choose another day.', to_char(v_date, 'FMDD Mon'), v_max;
    END IF;
  END IF;

  DELETE FROM holiday_picks WHERE choice_id = c.id AND employee_id = v_emp;
  INSERT INTO holiday_picks (choice_id, employee_id, date, picked_by)
  SELECT c.id, v_emp, x, auth.uid() FROM unnest(v_dates) AS x;
END;
$$;

-- ── Admin: add / edit a choice holiday, now with opens_on ───
DROP FUNCTION IF EXISTS save_holiday_choice(uuid, text, integer, date, jsonb);
CREATE OR REPLACE FUNCTION save_holiday_choice(
  p_id uuid, p_name text, p_pick_count integer, p_choose_by date, p_dates jsonb, p_opens_on date DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today   date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_id      uuid := p_id;
  v_n       integer;
  v_first   date;
  v_bad     record;
  v_old     holiday_choices;
  v_clear   boolean := false;
  v_from    date;
  v_to      date;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;

  CREATE TEMP TABLE IF NOT EXISTS _choice_dates (date date, is_default boolean, max_people integer) ON COMMIT DROP;
  DELETE FROM _choice_dates WHERE true;   -- Supabase refuses a DELETE without WHERE
  INSERT INTO _choice_dates
  SELECT (x->>'date')::date, COALESCE((x->>'is_default')::boolean, false), nullif(x->>'max_people', '')::integer
  FROM jsonb_array_elements(COALESCE(p_dates, '[]')) AS x;

  SELECT count(*), min(date) INTO v_n, v_first FROM _choice_dates;

  IF COALESCE(trim(p_name), '') = '' THEN RAISE EXCEPTION 'Give the holiday a name.'; END IF;
  IF v_n < 2 THEN RAISE EXCEPTION 'Add at least two dates to choose from.'; END IF;
  IF (SELECT count(DISTINCT date) FROM _choice_dates) <> v_n THEN RAISE EXCEPTION 'A date is listed twice.'; END IF;
  IF p_pick_count IS NULL OR p_pick_count < 1 OR p_pick_count >= v_n THEN
    RAISE EXCEPTION 'Days to take must be at least 1 and fewer than the number of dates.';
  END IF;
  IF (SELECT count(DISTINCT date_trunc('month', date)) FROM _choice_dates) > 1 THEN
    RAISE EXCEPTION 'All the dates must be in the same month (payroll counts holidays per month).';
  END IF;
  IF (SELECT count(*) FROM _choice_dates WHERE is_default) <> p_pick_count THEN
    RAISE EXCEPTION 'Mark % date% as the default for anyone who doesn''t choose.',
      p_pick_count, CASE WHEN p_pick_count = 1 THEN '' ELSE 's' END;
  END IF;
  IF EXISTS (SELECT 1 FROM _choice_dates WHERE max_people IS NOT NULL AND max_people < 1) THEN
    RAISE EXCEPTION 'The limit per date must be 1 or more (or left empty).';
  END IF;
  IF p_choose_by IS NULL OR p_choose_by >= v_first THEN
    RAISE EXCEPTION 'The last day to choose must be before the first date.';
  END IF;
  IF p_opens_on IS NOT NULL AND p_opens_on > p_choose_by THEN
    RAISE EXCEPTION 'Choosing must open on or before the last day to choose.';
  END IF;

  SELECT date INTO v_bad FROM _choice_dates WHERE extract(dow FROM date) = 0 LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is a Sunday.', to_char(v_bad.date, 'FMDD Mon'); END IF;
  SELECT t.date, h.name INTO v_bad FROM _choice_dates t JOIN public_holidays h ON h.date = t.date LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is already a public holiday (%).', to_char(v_bad.date, 'FMDD Mon'), v_bad.name; END IF;
  SELECT t.date, c.name INTO v_bad
  FROM _choice_dates t JOIN holiday_choice_dates d ON d.date = t.date JOIN holiday_choices c ON c.id = d.choice_id
  WHERE c.id IS DISTINCT FROM p_id LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '% is already a date of %.', to_char(v_bad.date, 'FMDD Mon'), v_bad.name; END IF;

  IF p_id IS NULL THEN
    INSERT INTO holiday_choices (name, pick_count, choose_by, opens_on)
    VALUES (trim(p_name), p_pick_count, p_choose_by, p_opens_on) RETURNING id INTO v_id;
  ELSE
    SELECT * INTO v_old FROM holiday_choices WHERE id = p_id FOR UPDATE;
    IF v_old.id IS NULL THEN RAISE EXCEPTION 'Holiday not found'; END IF;
    SELECT min(date), max(date) INTO v_from, v_to FROM holiday_choice_dates WHERE choice_id = p_id;
    IF (SELECT min(date) FROM holiday_choice_dates WHERE choice_id = p_id) <= v_today THEN
      RAISE EXCEPTION '% has already started and can''t be changed. You can still change people''s dates.', v_old.name;
    END IF;
    -- Fewer/more days to take, or a date taken away: everyone chooses again
    v_clear := v_old.pick_count <> p_pick_count
      OR EXISTS (SELECT 1 FROM holiday_choice_dates d WHERE d.choice_id = p_id
                 AND NOT EXISTS (SELECT 1 FROM _choice_dates t WHERE t.date = d.date));
    IF v_clear THEN DELETE FROM holiday_picks WHERE choice_id = p_id; END IF;
    UPDATE holiday_choices SET name = trim(p_name), pick_count = p_pick_count, choose_by = p_choose_by, opens_on = p_opens_on WHERE id = p_id;
    DELETE FROM holiday_choice_dates d WHERE d.choice_id = p_id
      AND NOT EXISTS (SELECT 1 FROM _choice_dates t WHERE t.date = d.date);
  END IF;

  INSERT INTO holiday_choice_dates (choice_id, date, is_default, max_people)
  SELECT v_id, date, is_default, max_people FROM _choice_dates
  ON CONFLICT (choice_id, date) DO UPDATE SET is_default = EXCLUDED.is_default, max_people = EXCLUDED.max_people;

  -- Existing leave on the old and new dates
  PERFORM recount_leave_between(least(v_first, COALESCE(v_from, v_first)),
                                greatest((SELECT max(date) FROM _choice_dates), COALESCE(v_to, v_first)));
  RETURN v_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION save_holiday_choice(uuid, text, integer, date, jsonb, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION save_holiday_choice(uuid, text, integer, date, jsonb, date) TO authenticated;

-- ── Leave on a choice date needs the choice made first ──────
CREATE OR REPLACE FUNCTION check_leave_choice_holiday()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v record;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('leave:' || NEW.employee_id::text));
  SELECT d.date, c.name, c.opens_on INTO v
  FROM holiday_choice_dates d
  JOIN holiday_choices c ON c.id = d.choice_id
  WHERE d.date BETWEEN NEW.start_date AND NEW.end_date
    AND (now() AT TIME ZONE 'Asia/Kolkata')::date <= c.choose_by
    AND (SELECT count(*) FROM holiday_picks p WHERE p.choice_id = c.id AND p.employee_id = NEW.employee_id) <> c.pick_count
  ORDER BY d.date LIMIT 1;
  IF FOUND AND v.opens_on IS NOT NULL AND (now() AT TIME ZONE 'Asia/Kolkata')::date < v.opens_on THEN
    RAISE EXCEPTION '% is one of the % holiday dates. Choosing opens on %; request leave for that day after you''ve chosen.',
      to_char(v.date, 'FMDD Mon'), v.name, to_char(v.opens_on, 'FMDD Mon');
  END IF;
  IF FOUND THEN
    RAISE EXCEPTION '% is one of the % holiday dates. Choose your % holiday first (on your Dashboard or Leaves page), then request leave.',
      to_char(v.date, 'FMDD Mon'), v.name, v.name;
  END IF;
  RETURN NEW;
END;
$$;

-- ============================================================
-- Sproutbien — One-day shift changes and permissions (short leave)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Shift change for a day: an employee asks to work another shift on one
--     date (e.g. Afternoon instead of Morning). An admin approves or rejects,
--     or sets one directly. Once approved, shift_for() returns that shift for
--     the day, so every shift rule follows it (late / half day, leave cut-offs,
--     auto check-out, minimum break). Asked for before the new shift starts
--     and before checking in; not on a day with leave.
--   • Permission: a few hours out on one day (e.g. 2:00–4:00 PM), inside the
--     shift, made up the same day by working later. Admin approves or rejects.
--     Limits (attendance_settings): permissions per month (default 2) and
--     minutes each (default 120); pending and approved ones count. Whether the
--     time was made up is worked out in the app from that day's hours; a
--     shortfall is only flagged for HR, nothing is deducted.
--   • Employees cancel their own pending requests, or approved ones for a
--     later day. All writes go through the functions below.
-- ============================================================

ALTER TABLE attendance_settings
  ADD COLUMN IF NOT EXISTS permission_monthly_limit smallint NOT NULL DEFAULT 2   CHECK (permission_monthly_limit BETWEEN 0 AND 31),
  ADD COLUMN IF NOT EXISTS permission_max_minutes   smallint NOT NULL DEFAULT 120 CHECK (permission_max_minutes BETWEEN 15 AND 480);

-- ── Tables ──────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shift_changes (
  id            uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id   uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  date          date        NOT NULL,
  shift_id      uuid        NOT NULL REFERENCES shifts(id) ON DELETE RESTRICT,   -- the shift for that day
  from_shift_id uuid        REFERENCES shifts(id) ON DELETE SET NULL,           -- their usual shift then
  reason        text        NOT NULL CHECK (length(trim(reason)) BETWEEN 1 AND 300),
  status        text        NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled')),
  admin_note    text        CHECK (length(admin_note) <= 300),
  requested_by  uuid        REFERENCES employees(id) ON DELETE SET NULL,
  requested_at  timestamptz NOT NULL DEFAULT now(),
  reviewed_by   uuid        REFERENCES employees(id) ON DELETE SET NULL,
  reviewed_at   timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS shift_changes_one_open ON shift_changes (employee_id, date) WHERE status IN ('pending', 'approved');

CREATE TABLE IF NOT EXISTS permission_requests (
  id           uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id  uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  date         date        NOT NULL,
  start_time   time        NOT NULL,
  end_time     time        NOT NULL,
  reason       text        NOT NULL CHECK (length(trim(reason)) BETWEEN 1 AND 300),
  status       text        NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled')),
  admin_note   text        CHECK (length(admin_note) <= 300),
  requested_at timestamptz NOT NULL DEFAULT now(),
  reviewed_by  uuid        REFERENCES employees(id) ON DELETE SET NULL,
  reviewed_at  timestamptz,
  CHECK (end_time > start_time)
);
CREATE UNIQUE INDEX IF NOT EXISTS permission_requests_one_open ON permission_requests (employee_id, date) WHERE status IN ('pending', 'approved');

ALTER TABLE shift_changes       ENABLE ROW LEVEL SECURITY;
ALTER TABLE permission_requests ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "shift_changes: own or admin read" ON shift_changes;
CREATE POLICY "shift_changes: own or admin read" ON shift_changes FOR SELECT USING (employee_id = auth.uid() OR is_admin());
DROP POLICY IF EXISTS "permission_requests: own or admin read" ON permission_requests;
CREATE POLICY "permission_requests: own or admin read" ON permission_requests FOR SELECT USING (employee_id = auth.uid() OR is_admin());

-- ── The shift on a date: an approved one-day change first ───
CREATE OR REPLACE FUNCTION shift_for(p_employee uuid, p_date date)
RETURNS shifts
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s shifts;
BEGIN
  IF auth.uid() IS NOT NULL AND p_employee <> auth.uid() AND NOT is_admin() THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;
  SELECT sh.* INTO s FROM shift_changes c JOIN shifts sh ON sh.id = c.shift_id
  WHERE c.employee_id = p_employee AND c.date = p_date AND c.status = 'approved';
  IF s.id IS NULL THEN
    SELECT * INTO s FROM shifts WHERE id = (
      SELECT shift_id FROM employee_shifts
       WHERE employee_id = p_employee AND effective_from <= p_date
       ORDER BY effective_from DESC LIMIT 1
    );
  END IF;
  IF s.id IS NULL THEN
    SELECT * INTO s FROM shifts WHERE is_default;
  END IF;
  RETURN s;
END;
$$;

-- Their usual shift on a date, ignoring one-day changes
CREATE OR REPLACE FUNCTION assigned_shift_for(p_employee uuid, p_date date)
RETURNS shifts
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT * FROM shifts WHERE id = COALESCE(
    (SELECT shift_id FROM employee_shifts WHERE employee_id = p_employee AND effective_from <= p_date ORDER BY effective_from DESC LIMIT 1),
    (SELECT id FROM shifts WHERE is_default LIMIT 1));
$$;
REVOKE EXECUTE ON FUNCTION assigned_shift_for(uuid, date) FROM PUBLIC, anon, authenticated;

-- Shared checks for a day someone wants to change
CREATE OR REPLACE FUNCTION request_day_problem(p_employee uuid, p_date date, p_starts time)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now   timestamp := now() AT TIME ZONE 'Asia/Kolkata';
  v_today date      := v_now::date;
BEGIN
  IF p_date < v_today THEN RETURN 'That day has already passed.'; END IF;
  IF p_date = v_today AND v_now::time >= p_starts THEN RETURN 'It’s past the start time for today.'; END IF;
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
REVOKE EXECUTE ON FUNCTION request_day_problem(uuid, date, time) FROM PUBLIC, anon, authenticated;

-- ── Shift change: request (employee) or set directly (admin) ─
CREATE OR REPLACE FUNCTION request_shift_change(p_date date, p_shift uuid, p_reason text, p_employee uuid DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin  boolean := is_admin();
  v_emp    uuid    := COALESCE(p_employee, auth.uid());
  v_direct boolean := v_admin AND p_employee IS NOT NULL AND p_employee <> auth.uid();
  v_usual  shifts;
  v_new    shifts;
  v_prob   text;
  v_id     uuid;
BEGIN
  IF auth.uid() IS NULL OR (v_emp <> auth.uid() AND NOT v_admin) THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF btrim(coalesce(p_reason, '')) = '' THEN RAISE EXCEPTION 'Say why you want to change shift.'; END IF;
  SELECT * INTO v_new FROM shifts WHERE id = p_shift;
  IF v_new.id IS NULL THEN RAISE EXCEPTION 'Shift not found'; END IF;
  v_usual := assigned_shift_for(v_emp, p_date);
  IF v_usual.id = v_new.id THEN RAISE EXCEPTION 'That’s already the shift for that day.'; END IF;
  IF EXISTS (SELECT 1 FROM shift_changes WHERE employee_id = v_emp AND date = p_date AND status IN ('pending', 'approved')) THEN
    RAISE EXCEPTION 'There’s already a shift change for that day.';
  END IF;
  v_prob := request_day_problem(v_emp, p_date, least(v_usual.start_time, v_new.start_time));
  IF v_prob IS NOT NULL THEN RAISE EXCEPTION '%', v_prob; END IF;

  INSERT INTO shift_changes (employee_id, date, shift_id, from_shift_id, reason, status, requested_by, reviewed_by, reviewed_at)
  VALUES (v_emp, p_date, v_new.id, v_usual.id, btrim(p_reason),
          CASE WHEN v_direct THEN 'approved' ELSE 'pending' END, auth.uid(),
          CASE WHEN v_direct THEN auth.uid() END, CASE WHEN v_direct THEN now() END)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- ── Permission: request ─────────────────────────────────────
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
  IF p_start < v_shift.start_time OR p_end > v_shift.end_time THEN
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
  -- Before the permission starts; being checked in already is fine (they leave mid-day)
  v_prob := request_day_problem(v_emp, p_date, p_start);
  IF v_prob IS NOT NULL AND v_prob <> 'Already checked in that day.' THEN RAISE EXCEPTION '%', v_prob; END IF;

  INSERT INTO permission_requests (employee_id, date, start_time, end_time, reason)
  VALUES (v_emp, p_date, p_start, p_end, btrim(p_reason)) RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- ── Admin: approve / reject ─────────────────────────────────
CREATE OR REPLACE FUNCTION review_shift_change(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c    shift_changes;
  v_sh shifts;
  v_us shifts;
  v_pr text;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  SELECT * INTO c FROM shift_changes WHERE id = p_id FOR UPDATE;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Request not found'; END IF;
  IF c.status <> 'pending' THEN RAISE EXCEPTION 'This request has already been %.', c.status; END IF;
  IF p_approve THEN
    SELECT * INTO v_sh FROM shifts WHERE id = c.shift_id;
    v_us := assigned_shift_for(c.employee_id, c.date);
    v_pr := request_day_problem(c.employee_id, c.date, least(v_us.start_time, v_sh.start_time));
    IF v_pr IS NOT NULL THEN RAISE EXCEPTION 'Can’t approve: %', v_pr; END IF;
  END IF;
  UPDATE shift_changes SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
    admin_note = nullif(btrim(coalesce(p_note, '')), ''), reviewed_by = auth.uid(), reviewed_at = now()
  WHERE id = p_id;
END;
$$;

CREATE OR REPLACE FUNCTION review_permission(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r permission_requests;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  SELECT * INTO r FROM permission_requests WHERE id = p_id FOR UPDATE;
  IF r.id IS NULL THEN RAISE EXCEPTION 'Request not found'; END IF;
  IF r.status <> 'pending' THEN RAISE EXCEPTION 'This request has already been %.', r.status; END IF;
  IF p_approve AND r.date < (now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'Can’t approve: that day has already passed.';
  END IF;
  UPDATE permission_requests SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
    admin_note = nullif(btrim(coalesce(p_note, '')), ''), reviewed_by = auth.uid(), reviewed_at = now()
  WHERE id = p_id;
END;
$$;

-- ── Employee: cancel (pending, or approved for a later day) ─
CREATE OR REPLACE FUNCTION cancel_my_request(p_kind text, p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today  date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_emp    uuid;
  v_status text;
  v_date   date;
BEGIN
  IF p_kind = 'shift' THEN
    SELECT employee_id, status, date INTO v_emp, v_status, v_date FROM shift_changes WHERE id = p_id FOR UPDATE;
  ELSIF p_kind = 'permission' THEN
    SELECT employee_id, status, date INTO v_emp, v_status, v_date FROM permission_requests WHERE id = p_id FOR UPDATE;
  ELSE
    RAISE EXCEPTION 'Unknown request type';
  END IF;
  IF v_emp IS NULL OR v_emp <> auth.uid() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF NOT (v_status = 'pending' OR (v_status = 'approved' AND v_date > v_today)) THEN
    RAISE EXCEPTION 'This request can’t be cancelled any more. Ask your admin.';
  END IF;
  IF p_kind = 'shift' THEN
    UPDATE shift_changes SET status = 'cancelled' WHERE id = p_id;
  ELSE
    UPDATE permission_requests SET status = 'cancelled' WHERE id = p_id;
  END IF;
END;
$$;

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'request_shift_change(date, uuid, text, uuid)', 'request_permission(date, time, time, text)',
    'review_shift_change(uuid, boolean, text)', 'review_permission(uuid, boolean, text)', 'cancel_my_request(text, uuid)'
  ] LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT  EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
END $$;

-- ============================================================
-- Sproutbien — Leave for past days; absent days count as Loss of Pay
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Employees can request leave starting up to 7 days back (any type),
--     e.g. Sick leave for yesterday. The admin approves it as usual, and the
--     day turns from Absent into leave (paid if the balance covers it).
--     A past day they checked in on can't be covered by full-day leave (a
--     half day is fine). Leave that also covers today keeps today's rules.
--   • The Loss of Pay balance ("taken") now also counts past working days
--     with no check-in and no approved leave (Absent), since those are
--     unpaid in payroll anyway. Requesting leave for such a day moves it
--     from Loss of Pay to the leave type once approved.
-- ============================================================

-- How far back leave can start. Mirrors LEAVE_BACKDATE_DAYS in src/lib/leave.ts.
CREATE OR REPLACE FUNCTION leave_backdate_days()
RETURNS integer LANGUAGE sql IMMUTABLE AS $$ SELECT 7 $$;

-- First day attendance is tracked; earlier days are never Absent. Mirrors TRACKING_START in src/lib/calendar.ts.
CREATE OR REPLACE FUNCTION attendance_tracking_start()
RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT date '2026-10-01' $$;

-- ── Leave timing: up to 7 days back ─────────────────────────
-- Today's rules are unchanged (see migration 020):
--                        not checked in            already checked in
--   full day             until start + 1 hour      not allowed
--   morning half day     any time                  not allowed
--   afternoon half day   any time                  until split_time
-- Mirrors sameDayLeaveBlock() in src/lib/halfDay.ts and earliestLeaveDate() in src/lib/leave.ts.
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
  v_full_until time;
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
  v_full_until := s.start_time + interval '1 hour';

  SELECT EXISTS (
    SELECT 1 FROM attendance_records
    WHERE employee_id = NEW.employee_id AND date = v_today AND check_in_time IS NOT NULL
  ) INTO v_checked_in;

  IF v_checked_in THEN
    IF NEW.duration = 'full' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take a full day''s leave for today';
    ELSIF NEW.half_day_session = 'morning' THEN
      RAISE EXCEPTION 'You''ve already checked in today, so you can''t take the morning off';
    ELSIF v_time > s.split_time THEN
      RAISE EXCEPTION 'Afternoon half-day leave for today can only be requested until %', fmt_clock(s.split_time);
    END IF;
  ELSIF NEW.duration = 'full' AND v_time > v_full_until THEN
    RAISE EXCEPTION 'Full-day leave for today can only be requested until %. You can still request a half day', fmt_clock(v_full_until);
  END IF;

  RETURN NEW;
END;
$$;

-- ── Absent days ─────────────────────────────────────────────
-- Unpaid part of past working days without a check-in or approved leave,
-- between two dates (today never counts). Same day rules as the Reports page
-- (useMonthlyReport): a half-day leave covers half; a check-in covers the rest.
CREATE OR REPLACE FUNCTION absent_days(p_employee uuid, p_from date, p_to date)
RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT COALESCE(sum(greatest(0,
           1 - CASE WHEN a.status IN ('present', 'late')
                    THEN CASE WHEN a.half_day_session IS NOT NULL THEN 0.5 ELSE 1 END
                    ELSE 0 END
             - CASE WHEN a.half_day_session IS NOT NULL THEN 0.5
                    WHEN a.status = 'on_leave' THEN 1
                    ELSE 0 END)), 0)
  FROM employees e
  CROSS JOIN LATERAL generate_series(
    greatest(p_from, attendance_tracking_start(), COALESCE(e.joining_date, p_from)),
    least(p_to, (now() AT TIME ZONE 'Asia/Kolkata')::date - 1, COALESCE(e.last_working_day, p_to)),
    interval '1 day') AS g(d)
  LEFT JOIN attendance_records a ON a.employee_id = e.id AND a.date = g.d::date
  WHERE e.id = p_employee
    AND extract(dow FROM g.d) <> 0
    AND NOT is_holiday_for(e.id, g.d::date)
$$;

-- ── Balances: Loss of Pay includes absent days ──────────────
-- Same as migration 022, except the Loss of Pay row's "used" adds absent_days().
CREATE OR REPLACE FUNCTION leave_balances(p_employee uuid, p_as_of date DEFAULT NULL)
RETURNS TABLE (
  leave_type   text,
  name         text,
  is_paid      boolean,
  yearly_quota numeric,
  carried      numeric,
  accrued      numeric,
  adjusted     numeric,
  used         numeric,
  pending      numeric,
  available    numeric
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_as_of date := COALESCE(p_as_of, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  y       integer := leave_year_of(v_as_of);
BEGIN
  -- auth.uid() is NULL only for trusted server-side callers (SQL editor, triggers, cron)
  IF auth.uid() IS NOT NULL AND p_employee <> auth.uid() AND NOT is_admin() THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;

  RETURN QUERY
  WITH base AS (
    SELECT
      t.code, t.name, t.is_paid, t.yearly_quota, t.sort_order,
      CASE WHEN t.is_paid THEN leave_carried_in(p_employee, t.code, y) ELSE 0 END AS carried,
      CASE WHEN t.is_paid THEN round(t.yearly_quota / 12 * leave_months_credited(p_employee, y, v_as_of), 2) ELSE 0 END AS accrued,
      COALESCE((SELECT sum(a.days) FROM leave_adjustments a
                WHERE a.employee_id = p_employee AND a.leave_type = t.code AND a.leave_year = y), 0) AS adjusted,
      CASE WHEN t.is_paid
        THEN COALESCE((SELECT sum(r.paid_days) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.leave_type = t.code AND r.status = 'approved'
                         AND leave_year_of(r.start_date) = y), 0)
        -- Loss of Pay row: every unpaid day, whichever type it was requested as, plus absent days
        ELSE COALESCE((SELECT sum(r.lop_days) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.status = 'approved'
                         AND leave_year_of(r.start_date) = y), 0)
             + absent_days(p_employee, make_date(y, 4, 1), least(v_as_of, make_date(y + 1, 3, 31)))
      END AS used,
      CASE WHEN t.is_paid
        THEN COALESCE((SELECT sum(COALESCE(r.planned_paid_days, r.days)) FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.leave_type = t.code AND r.status = 'pending'
                         AND leave_year_of(r.start_date) = y), 0)
        ELSE COALESCE((SELECT sum(CASE WHEN r.leave_type = t.code THEN r.days ELSE r.days - r.planned_paid_days END)
                       FROM leave_requests r
                       WHERE r.employee_id = p_employee AND r.status = 'pending'
                         AND (r.leave_type = t.code OR r.planned_paid_days IS NOT NULL)
                         AND leave_year_of(r.start_date) = y), 0)
      END AS pending
    FROM leave_types t
  )
  SELECT b.code, b.name, b.is_paid, b.yearly_quota, b.carried, b.accrued, b.adjusted, b.used, b.pending,
         CASE WHEN b.is_paid THEN b.carried + b.accrued + b.adjusted - b.used END
  FROM base b
  ORDER BY b.sort_order;
END;
$$;

-- Only through leave_balances(), which checks who's asking
REVOKE EXECUTE ON FUNCTION absent_days(uuid, date, date) FROM PUBLIC, anon, authenticated;

-- ============================================================
-- Sproutbien — Offer letters
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • offer_letter_settings (one row): company details for the letterhead,
--     the signatory and their signature image.
--   • offers: one row per letter sent to a candidate. Made when an admin
--     approves the final draft: the letter's details are frozen in `fields`
--     and the PDF is saved in the private 'offer-letters' bucket. The
--     offer-letter Edge Function emails it (docs/OFFER_LETTER_SETUP.md).
--       approved → sent → accepted / declined, or withdrawn by an admin.
--     A sent offer past its accept-by date shows as expired.
--   • The candidate answers on a public page (/offer/<token>) through
--     offer_public() and respond_offer(); the random token in the email
--     link is the only key, and it only ever shows that one offer.
--   • Admins only otherwise. Signatures and PDFs are never public.
-- ============================================================

CREATE TABLE IF NOT EXISTS offer_letter_settings (
  id                 boolean     PRIMARY KEY DEFAULT true CHECK (id),   -- a single row
  company_legal_name text        NOT NULL DEFAULT 'Sproutbien LLP' CHECK (length(trim(company_legal_name)) BETWEEN 1 AND 120),
  company_address    text        NOT NULL DEFAULT 'TC-4/2111, Opp. IOB Bank, Kuravankonam, Kowdiar, Thiruvananthapuram, Kerala'
                                 CHECK (length(company_address) <= 300),
  company_phone      text        NOT NULL DEFAULT '+91 75588 00550 / +91 75588 00551' CHECK (length(company_phone) <= 80),
  company_email      text        NOT NULL DEFAULT 'hr@sproutbien.com' CHECK (length(company_email) <= 120),
  company_website    text        NOT NULL DEFAULT '' CHECK (length(company_website) <= 120),
  jurisdiction       text        NOT NULL DEFAULT 'Thiruvananthapuram' CHECK (length(jurisdiction) <= 60),   -- courts named in the terms
  ref_prefix         text        NOT NULL DEFAULT 'SB/HR' CHECK (length(ref_prefix) BETWEEN 1 AND 20),
  signatory_name     text        NOT NULL DEFAULT 'Arun Sivaraj' CHECK (length(trim(signatory_name)) BETWEEN 1 AND 80),
  signatory_title    text        NOT NULL DEFAULT 'Chief Executive Officer' CHECK (length(signatory_title) <= 80),
  signature_path     text,       -- object in 'offer-letters' (signature/…)
  updated_at         timestamptz NOT NULL DEFAULT now(),
  updated_by         uuid        REFERENCES employees(id) ON DELETE SET NULL
);
INSERT INTO offer_letter_settings (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE offer_letter_settings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "offer settings: admin read" ON offer_letter_settings;
CREATE POLICY "offer settings: admin read" ON offer_letter_settings FOR SELECT USING (is_admin());
DROP POLICY IF EXISTS "offer settings: admin update" ON offer_letter_settings;
CREATE POLICY "offer settings: admin update" ON offer_letter_settings FOR UPDATE USING (is_admin()) WITH CHECK (is_admin());

CREATE SEQUENCE IF NOT EXISTS offer_ref_seq;

CREATE TABLE IF NOT EXISTS offers (
  id             uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  candidate_id   uuid        NOT NULL REFERENCES candidates(id) ON DELETE CASCADE,
  ref_no         text        NOT NULL UNIQUE,                 -- e.g. SB/HR/2026/007, set on insert
  status         text        NOT NULL DEFAULT 'approved'
                             CHECK (status IN ('approved', 'sent', 'accepted', 'declined', 'withdrawn')),
  fields         jsonb       NOT NULL,                        -- everything printed on the letter (see src/lib/offerLetter.ts)
  email_to       text        NOT NULL CHECK (length(email_to) BETWEEN 3 AND 200),
  letter_date    date        NOT NULL,
  joining_date   date        NOT NULL,
  accept_by      date        NOT NULL,
  pdf_path       text,                                        -- object in 'offer-letters'
  token          uuid        NOT NULL UNIQUE DEFAULT gen_random_uuid(),   -- the candidate's link
  approved_by    uuid        REFERENCES employees(id) ON DELETE SET NULL DEFAULT auth.uid(),
  approved_at    timestamptz NOT NULL DEFAULT now(),
  sent_at        timestamptz,
  send_count     smallint    NOT NULL DEFAULT 0,
  email_error    text,                                        -- last failed send, cleared on success
  viewed_at      timestamptz,                                 -- first time the candidate opened the link
  responded_at   timestamptz,
  response_name  text        CHECK (response_name IS NULL OR length(response_name) <= 120),   -- name typed to accept
  decline_reason text        CHECK (decline_reason IS NULL OR length(decline_reason) <= 1000),
  response_meta  jsonb,                                       -- IP address and browser of the response
  withdrawn_at   timestamptz,
  CHECK (accept_by >= letter_date)
);

CREATE INDEX IF NOT EXISTS offers_candidate_idx ON offers (candidate_id, approved_at DESC);

ALTER TABLE offers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "offers: admin all" ON offers;
CREATE POLICY "offers: admin all" ON offers FOR ALL USING (is_admin()) WITH CHECK (is_admin());

-- Reference number from the settings prefix and the letter's year
CREATE OR REPLACE FUNCTION set_offer_ref()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  NEW.ref_no := (SELECT ref_prefix FROM offer_letter_settings WHERE id)
             || '/' || extract(year FROM NEW.letter_date)::int
             || '/' || lpad(nextval('offer_ref_seq')::text, 3, '0');
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_offer_ref ON offers;
CREATE TRIGGER on_offer_ref BEFORE INSERT ON offers FOR EACH ROW EXECUTE FUNCTION set_offer_ref();

-- A letter's content can't change once approved; admins only move it along
CREATE OR REPLACE FUNCTION guard_offer_update()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.fields IS DISTINCT FROM OLD.fields OR NEW.ref_no IS DISTINCT FROM OLD.ref_no
     OR NEW.token IS DISTINCT FROM OLD.token OR NEW.candidate_id IS DISTINCT FROM OLD.candidate_id
     OR NEW.letter_date IS DISTINCT FROM OLD.letter_date OR NEW.accept_by IS DISTINCT FROM OLD.accept_by
     OR NEW.joining_date IS DISTINCT FROM OLD.joining_date OR NEW.email_to IS DISTINCT FROM OLD.email_to
     OR (OLD.pdf_path IS NOT NULL AND NEW.pdf_path IS DISTINCT FROM OLD.pdf_path) THEN
    RAISE EXCEPTION 'An approved offer letter can''t be changed. Withdraw it and send a revised one.';
  END IF;
  IF NEW.status = 'withdrawn' AND OLD.status <> 'withdrawn' THEN
    IF OLD.status IN ('accepted', 'declined') THEN
      RAISE EXCEPTION 'This offer was already % and can''t be withdrawn', OLD.status;
    END IF;
    NEW.withdrawn_at := now();
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_offer_update ON offers;
CREATE TRIGGER on_offer_update BEFORE UPDATE ON offers FOR EACH ROW EXECUTE FUNCTION guard_offer_update();

-- ── The candidate's page ────────────────────────────────────

CREATE OR REPLACE FUNCTION offer_effective_status(o offers)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN o.status = 'sent' AND (now() AT TIME ZONE 'Asia/Kolkata')::date > o.accept_by
              THEN 'expired' ELSE o.status END
$$;

-- What the candidate's page shows (nothing for an unknown token)
CREATE OR REPLACE FUNCTION offer_public(p_token uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  o offers;
BEGIN
  SELECT * INTO o FROM offers WHERE token = p_token AND status <> 'approved';
  IF o.id IS NULL THEN RETURN NULL; END IF;
  IF o.viewed_at IS NULL THEN
    UPDATE offers SET viewed_at = now() WHERE id = o.id;
  END IF;
  RETURN jsonb_build_object(
    'ref_no',        o.ref_no,
    'status',        offer_effective_status(o),
    'candidate_name', o.fields->>'candidate_name',
    'designation',   o.fields->>'designation',
    'department',    o.fields->>'department',
    'company_name',  o.fields->>'company_legal_name',
    'company_email', o.fields->>'company_email',
    'company_phone', o.fields->>'company_phone',
    'ctc_annual',    (o.fields->>'ctc_annual')::numeric,
    'joining_date',  o.joining_date,
    'letter_date',   o.letter_date,
    'accept_by',     o.accept_by,
    'responded_at',  o.responded_at,
    'response_name', o.response_name
  );
END;
$$;

CREATE OR REPLACE FUNCTION respond_offer(p_token uuid, p_accept boolean, p_name text, p_reason text DEFAULT NULL)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  o       offers;
  v_hdr   json := COALESCE(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
BEGIN
  SELECT * INTO o FROM offers WHERE token = p_token FOR UPDATE;
  IF o.id IS NULL OR o.status = 'approved' THEN
    RAISE EXCEPTION 'Offer not found';
  END IF;
  IF o.status IN ('accepted', 'declined') THEN
    RAISE EXCEPTION 'You have already % this offer', o.status;
  END IF;
  IF o.status = 'withdrawn' THEN
    RAISE EXCEPTION 'This offer has been withdrawn. Please contact us if you have any questions.';
  END IF;
  IF offer_effective_status(o) = 'expired' THEN
    RAISE EXCEPTION 'This offer lapsed on %. Please contact us if you are still interested.', to_char(o.accept_by, 'FMDD Mon YYYY');
  END IF;
  IF p_accept AND length(trim(COALESCE(p_name, ''))) < 2 THEN
    RAISE EXCEPTION 'Type your full name to accept';
  END IF;

  UPDATE offers SET
    status         = CASE WHEN p_accept THEN 'accepted' ELSE 'declined' END,
    responded_at   = now(),
    response_name  = left(nullif(trim(p_name), ''), 120),
    decline_reason = CASE WHEN p_accept THEN NULL ELSE left(nullif(trim(p_reason), ''), 1000) END,
    response_meta  = jsonb_build_object(
                       'ip', split_part(COALESCE(v_hdr->>'x-forwarded-for', v_hdr->>'x-real-ip', ''), ',', 1),
                       'user_agent', left(COALESCE(v_hdr->>'user-agent', ''), 300))
  WHERE id = o.id;
  RETURN CASE WHEN p_accept THEN 'accepted' ELSE 'declined' END;
END;
$$;

REVOKE EXECUTE ON FUNCTION offer_public(uuid) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION offer_public(uuid) TO anon, authenticated;
REVOKE EXECUTE ON FUNCTION respond_offer(uuid, boolean, text, text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION respond_offer(uuid, boolean, text, text) TO anon, authenticated;

-- ── Storage: signatures and PDFs, admins only ───────────────
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('offer-letters', 'offer-letters', false, 10485760, ARRAY['application/pdf', 'image/png', 'image/jpeg'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "offer-letters: admin read" ON storage.objects;
CREATE POLICY "offer-letters: admin read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'offer-letters' AND public.is_admin());
DROP POLICY IF EXISTS "offer-letters: admin insert" ON storage.objects;
CREATE POLICY "offer-letters: admin insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'offer-letters' AND public.is_admin());
DROP POLICY IF EXISTS "offer-letters: admin delete" ON storage.objects;
CREATE POLICY "offer-letters: admin delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'offer-letters' AND public.is_admin());

-- ============================================================
-- Sproutbien — Employee date of birth
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- Set by admins on the Add / Edit Employee form. The admin home page
-- lists birthdays coming up in the next 30 days (day and month only).
-- Same access as the rest of the employees row: admins read and write,
-- employees read only their own.
-- ============================================================

ALTER TABLE employees ADD COLUMN IF NOT EXISTS date_of_birth date;

ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_date_of_birth_check;
ALTER TABLE employees ADD CONSTRAINT employees_date_of_birth_check
  CHECK (date_of_birth IS NULL OR (date_of_birth >= DATE '1900-01-01' AND date_of_birth <= current_date));


-- ============================================================
-- 046 — The product is now "People Desk" (was "Attendance Tracker")
-- Only replaces the old default; a name a customer set themselves is kept.
-- ============================================================

ALTER TABLE branding ALTER COLUMN product_name SET DEFAULT 'People Desk';

UPDATE branding SET product_name = 'People Desk', updated_at = now()
 WHERE product_name = 'Attendance Tracker';


-- ============================================================
-- Sproutbien — Birthday and work-anniversary celebrations
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Who is celebrated: Active / Probation staff with a date of birth
--     (birthday) or a joining date at least a year back (anniversary),
--     unless an admin ticked employees.no_celebrations. Day and month only.
--   • Team card: teammates sign from 3 days before until the day itself
--     (a message, optionally one photo). Admins can write from 30 days
--     before until 3 days after (late wishes).
--   • Only the person celebrated (from the day) and admins can read the
--     messages and photos. Teammates see who has signed, not what.
--   • Pop-up: shown to the person on the day or the next 3 days, once.
--     "Thank you!" is shown to everyone who signed.
--   • Photos: private bucket 'celebration-photos', <celebration>/<author>/<file>.
--   Rows are created on demand by the functions below; all writes go
--   through them (tables are read-only, admins only).
-- ============================================================

ALTER TABLE employees ADD COLUMN IF NOT EXISTS no_celebrations boolean NOT NULL DEFAULT false;   -- admin only

CREATE TABLE IF NOT EXISTS celebrations (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id   uuid NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  kind          text NOT NULL CHECK (kind IN ('birthday', 'anniversary')),
  occasion_date date NOT NULL,              -- this year's day
  years         int,                        -- anniversaries: years with the company
  seen_at       timestamptz,                -- the person saw the pop-up
  thanked_at    timestamptz,                -- the person tapped "Thank you!"
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (employee_id, kind, occasion_date)
);

CREATE TABLE IF NOT EXISTS celebration_wishes (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  celebration_id uuid NOT NULL REFERENCES celebrations(id) ON DELETE CASCADE,
  author_id      uuid REFERENCES employees(id) ON DELETE SET NULL,
  author_name    text NOT NULL,
  from_admin     boolean NOT NULL DEFAULT false,
  message        text NOT NULL CHECK (length(btrim(message)) BETWEEN 1 AND 1000),
  photo_path     text,                      -- object in 'celebration-photos'
  thanks_seen_at timestamptz,               -- author dismissed the "says thank you" note
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (celebration_id, author_id)
);
CREATE INDEX IF NOT EXISTS celebration_wishes_author_idx ON celebration_wishes (author_id);

ALTER TABLE celebrations       ENABLE ROW LEVEL SECURITY;
ALTER TABLE celebration_wishes ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "celebrations: admins read" ON celebrations;
CREATE POLICY "celebrations: admins read" ON celebrations FOR SELECT TO authenticated USING (is_admin());
DROP POLICY IF EXISTS "celebration_wishes: admins read" ON celebration_wishes;
CREATE POLICY "celebration_wishes: admins read" ON celebration_wishes FOR SELECT TO authenticated USING (is_admin());
GRANT SELECT ON celebrations, celebration_wishes TO authenticated;

-- ── Dates ───────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION celebration_today()
RETURNS date LANGUAGE sql STABLE AS $$ SELECT (now() AT TIME ZONE 'Asia/Kolkata')::date $$;

-- The yearly repeat of d between p_from and p_to (29 Feb falls on 28 Feb in other years); null if none
CREATE OR REPLACE FUNCTION yearly_repeat_between(d date, p_from date, p_to date)
RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  y int;
  c date;
BEGIN
  IF d IS NULL OR p_from IS NULL OR p_to IS NULL THEN RETURN NULL; END IF;
  FOR y IN extract(year FROM p_from)::int .. extract(year FROM p_to)::int LOOP
    IF extract(month FROM d) = 2 AND extract(day FROM d) = 29 AND NOT (y % 4 = 0 AND (y % 100 <> 0 OR y % 400 = 0)) THEN
      c := make_date(y, 2, 28);
    ELSE
      c := make_date(y, extract(month FROM d)::int, extract(day FROM d)::int);
    END IF;
    IF c > d AND c BETWEEN p_from AND p_to THEN RETURN c; END IF;
  END LOOP;
  RETURN NULL;
END;
$$;

-- Everyone celebrated between two dates
CREATE OR REPLACE FUNCTION celebration_occasions(p_from date, p_to date)
RETURNS TABLE (employee_id uuid, kind text, occasion_date date, years int)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT e.id, o.kind, o.d,
         CASE WHEN o.kind = 'anniversary' THEN extract(year FROM o.d)::int - extract(year FROM e.joining_date)::int END
  FROM employees e
  CROSS JOIN LATERAL (VALUES
    ('birthday'::text,    yearly_repeat_between(e.date_of_birth, p_from, p_to)),
    ('anniversary'::text, yearly_repeat_between(e.joining_date,  p_from, p_to))
  ) AS o(kind, d)
  WHERE o.d IS NOT NULL
    AND e.deleted_at IS NULL
    AND e.status IN ('active', 'probation')
    AND NOT e.no_celebrations;
$$;

-- Can the caller write on this card today? Returns the celebration id (row made if needed).
CREATE OR REPLACE FUNCTION open_celebration(p_employee uuid, p_kind text, p_occasion date)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today date := celebration_today();
  v_admin boolean := is_admin();
  v_years int;
  v_id uuid;
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM employees WHERE id = auth.uid() AND deleted_at IS NULL
      AND status NOT IN ('resigned', 'terminated', 'inactive')
  ) THEN
    RAISE EXCEPTION 'Not allowed';
  END IF;
  IF p_employee = auth.uid() THEN
    RAISE EXCEPTION 'You can’t sign your own card.';
  END IF;
  SELECT o.years INTO v_years FROM celebration_occasions(p_occasion, p_occasion) o
   WHERE o.employee_id = p_employee AND o.kind = p_kind;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'There’s no celebration for them on that day.';
  END IF;
  IF v_admin THEN
    IF v_today < p_occasion - 30 OR v_today > p_occasion + 3 THEN
      RAISE EXCEPTION 'Wishes can be written from 30 days before until 3 days after.';
    END IF;
  ELSIF v_today < p_occasion - 3 OR v_today > p_occasion THEN
    RAISE EXCEPTION 'This card is closed. Cards open 3 days before and close at the end of the day.';
  END IF;

  INSERT INTO celebrations (employee_id, kind, occasion_date, years)
  VALUES (p_employee, p_kind, p_occasion, v_years)
  ON CONFLICT (employee_id, kind, occasion_date) DO NOTHING;
  SELECT id INTO v_id FROM celebrations
   WHERE employee_id = p_employee AND kind = p_kind AND occasion_date = p_occasion;
  RETURN v_id;
END;
$$;

-- Add or change the caller's message (and optional photo, uploaded first)
CREATE OR REPLACE FUNCTION sign_celebration(p_celebration uuid, p_message text, p_photo_path text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c celebrations%ROWTYPE;
  v_msg text := btrim(coalesce(p_message, ''));
BEGIN
  SELECT * INTO c FROM celebrations WHERE id = p_celebration;
  IF NOT FOUND THEN RAISE EXCEPTION 'Card not found.'; END IF;
  PERFORM open_celebration(c.employee_id, c.kind, c.occasion_date);   -- same checks
  IF length(v_msg) = 0 THEN RAISE EXCEPTION 'Write a message first.'; END IF;
  IF length(v_msg) > 1000 THEN RAISE EXCEPTION 'Keep the message under 1000 characters.'; END IF;
  IF p_photo_path IS NOT NULL AND (
       p_photo_path NOT LIKE p_celebration::text || '/' || auth.uid()::text || '/%'
       OR NOT EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'celebration-photos' AND name = p_photo_path)
     ) THEN
    RAISE EXCEPTION 'The photo didn’t upload. Try adding it again.';
  END IF;

  INSERT INTO celebration_wishes (celebration_id, author_id, author_name, from_admin, message, photo_path)
  SELECT p_celebration, e.id, e.full_name, is_admin(), v_msg, p_photo_path
    FROM employees e WHERE e.id = auth.uid()
  ON CONFLICT (celebration_id, author_id) DO UPDATE
    SET message = EXCLUDED.message, photo_path = EXCLUDED.photo_path,
        from_admin = EXCLUDED.from_admin, updated_at = now();
END;
$$;

-- Take the caller's message off a card that is still open. Returns the photo to delete, if any.
CREATE OR REPLACE FUNCTION remove_my_wish(p_celebration uuid)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c celebrations%ROWTYPE;
  v_photo text;
BEGIN
  SELECT * INTO c FROM celebrations WHERE id = p_celebration;
  IF NOT FOUND THEN RAISE EXCEPTION 'Card not found.'; END IF;
  PERFORM open_celebration(c.employee_id, c.kind, c.occasion_date);
  DELETE FROM celebration_wishes WHERE celebration_id = p_celebration AND author_id = auth.uid()
  RETURNING photo_path INTO v_photo;
  RETURN v_photo;
END;
$$;

-- Admins: take a photo, or a whole message, off any card. Returns the photo to delete, if any.
CREATE OR REPLACE FUNCTION admin_remove_wish(p_wish uuid, p_photo_only boolean)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_photo text;
BEGIN
  IF NOT is_admin() THEN RAISE EXCEPTION 'Only admins can do this.'; END IF;
  SELECT photo_path INTO v_photo FROM celebration_wishes WHERE id = p_wish;
  IF p_photo_only THEN
    UPDATE celebration_wishes SET photo_path = NULL, updated_at = now() WHERE id = p_wish;
  ELSE
    DELETE FROM celebration_wishes WHERE id = p_wish;
  END IF;
  RETURN v_photo;
END;
$$;

-- ── Teammates: open cards (3 days before until the day) ─────

CREATE OR REPLACE FUNCTION team_celebrations()
RETURNS TABLE (
  employee_id uuid, full_name text, designation text, photo_path text,
  kind text, years int, occasion_date date, celebration_id uuid,
  my_message text, my_photo_path text, signers jsonb
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT o.employee_id, e.full_name, e.designation, e.photo_path,
         o.kind, o.years, o.occasion_date, c.id,
         mine.message, mine.photo_path,
         coalesce((
           SELECT jsonb_agg(jsonb_build_object('name', w.author_name, 'photo_path', a.photo_path) ORDER BY w.created_at)
           FROM celebration_wishes w LEFT JOIN employees a ON a.id = w.author_id
           WHERE w.celebration_id = c.id
         ), '[]'::jsonb)
  FROM celebration_occasions(celebration_today(), celebration_today() + 3) o
  JOIN employees e ON e.id = o.employee_id
  LEFT JOIN celebrations c ON c.employee_id = o.employee_id AND c.kind = o.kind AND c.occasion_date = o.occasion_date
  LEFT JOIN celebration_wishes mine ON mine.celebration_id = c.id AND mine.author_id = auth.uid()
  WHERE o.employee_id <> auth.uid()
    AND EXISTS (SELECT 1 FROM employees me WHERE me.id = auth.uid() AND me.deleted_at IS NULL
                  AND me.status NOT IN ('resigned', 'terminated', 'inactive'))
  ORDER BY o.occasion_date, e.full_name;
$$;

-- "Priya says thank you!" for people who signed (shown for a week, until dismissed)
CREATE OR REPLACE FUNCTION my_thanks()
RETURNS TABLE (celebration_id uuid, full_name text, photo_path text, kind text, years int, occasion_date date)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT c.id, e.full_name, e.photo_path, c.kind, c.years, c.occasion_date
  FROM celebration_wishes w
  JOIN celebrations c ON c.id = w.celebration_id
  JOIN employees e ON e.id = c.employee_id
  WHERE w.author_id = auth.uid() AND w.thanks_seen_at IS NULL
    AND c.thanked_at IS NOT NULL AND c.thanked_at > now() - interval '7 days'
  ORDER BY c.thanked_at DESC;
$$;

CREATE OR REPLACE FUNCTION dismiss_thanks(p_celebration uuid)
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE celebration_wishes SET thanks_seen_at = now()
   WHERE celebration_id = p_celebration AND author_id = auth.uid();
$$;

-- ── The person celebrated ───────────────────────────────────

-- Their cards up to today, newest first, with every message.
-- Makes the row for a celebration in the last 3 days so the pop-up shows even with no messages.
CREATE OR REPLACE FUNCTION my_celebrations()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today date := celebration_today();
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not allowed'; END IF;

  INSERT INTO celebrations (employee_id, kind, occasion_date, years)
  SELECT o.employee_id, o.kind, o.occasion_date, o.years
    FROM celebration_occasions(v_today - 3, v_today) o
   WHERE o.employee_id = auth.uid()
  ON CONFLICT (employee_id, kind, occasion_date) DO NOTHING;

  RETURN coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'id', c.id, 'kind', c.kind, 'years', c.years, 'occasion_date', c.occasion_date,
      'seen_at', c.seen_at, 'thanked_at', c.thanked_at,
      'wishes', coalesce((
        SELECT jsonb_agg(jsonb_build_object(
          'id', w.id, 'author_name', w.author_name, 'author_photo', a.photo_path,
          'author_designation', a.designation, 'from_admin', w.from_admin,
          'message', w.message, 'photo_path', w.photo_path, 'created_at', w.created_at
        ) ORDER BY w.from_admin DESC, w.created_at)
        FROM celebration_wishes w LEFT JOIN employees a ON a.id = w.author_id
        WHERE w.celebration_id = c.id
      ), '[]'::jsonb)
    ) ORDER BY c.occasion_date DESC, c.kind)
    FROM celebrations c
    WHERE c.employee_id = auth.uid() AND c.occasion_date <= v_today
  ), '[]'::jsonb);
END;
$$;

CREATE OR REPLACE FUNCTION celebration_seen(p_id uuid, p_thanked boolean)
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE celebrations
     SET seen_at = coalesce(seen_at, now()),
         thanked_at = CASE WHEN p_thanked THEN coalesce(thanked_at, now()) ELSE thanked_at END
   WHERE id = p_id AND employee_id = auth.uid() AND occasion_date <= celebration_today();
$$;

-- ── Photos ──────────────────────────────────────────────────

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('celebration-photos', 'celebration-photos', false, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE SET public = false, file_size_limit = 5242880, allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

DROP POLICY IF EXISTS "celebration-photos: author uploads" ON storage.objects;
CREATE POLICY "celebration-photos: author uploads" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'celebration-photos'
    AND (storage.foldername(name))[2] = auth.uid()::text
    AND EXISTS (SELECT 1 FROM public.celebrations c
                 WHERE c.id::text = (storage.foldername(name))[1] AND c.employee_id <> auth.uid()));

DROP POLICY IF EXISTS "celebration-photos: read" ON storage.objects;
CREATE POLICY "celebration-photos: read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'celebration-photos' AND (
    public.is_admin()
    OR (storage.foldername(name))[2] = auth.uid()::text
    OR EXISTS (SELECT 1 FROM public.celebrations c
                WHERE c.id::text = (storage.foldername(name))[1]
                  AND c.employee_id = auth.uid() AND c.occasion_date <= public.celebration_today())));

DROP POLICY IF EXISTS "celebration-photos: author or admin deletes" ON storage.objects;
CREATE POLICY "celebration-photos: author or admin deletes" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'celebration-photos' AND ((storage.foldername(name))[2] = auth.uid()::text OR public.is_admin()));

-- ── Access ──────────────────────────────────────────────────

REVOKE EXECUTE ON FUNCTION celebration_occasions(date, date) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION open_celebration(uuid, text, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION open_celebration(uuid, text, date) TO authenticated;
REVOKE EXECUTE ON FUNCTION sign_celebration(uuid, text, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION sign_celebration(uuid, text, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION remove_my_wish(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION remove_my_wish(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION admin_remove_wish(uuid, boolean) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION admin_remove_wish(uuid, boolean) TO authenticated;
REVOKE EXECUTE ON FUNCTION team_celebrations() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION team_celebrations() TO authenticated;
REVOKE EXECUTE ON FUNCTION my_thanks() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION my_thanks() TO authenticated;
REVOKE EXECUTE ON FUNCTION dismiss_thanks(uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION dismiss_thanks(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION my_celebrations() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION my_celebrations() TO authenticated;
REVOKE EXECUTE ON FUNCTION celebration_seen(uuid, boolean) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION celebration_seen(uuid, boolean) TO authenticated;


-- ============================================================
-- Sproutbien — Fix: card photos for employees
-- Run in: Supabase Dashboard → SQL Editor → New query
--
-- 047's photo rules looked up the card in `celebrations`, which only
-- admins can read, so employees could not upload a photo and the person
-- celebrated could not see the photos on their card. The checks now run
-- in functions that can see the card.
-- ============================================================

CREATE OR REPLACE FUNCTION can_upload_celebration_photo(p_name text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT (storage.foldername(p_name))[2] = auth.uid()::text
     AND EXISTS (SELECT 1 FROM celebrations c
                  WHERE c.id::text = (storage.foldername(p_name))[1]
                    AND c.employee_id <> auth.uid());
$$;

CREATE OR REPLACE FUNCTION can_read_celebration_photo(p_name text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT is_admin()
      OR (storage.foldername(p_name))[2] = auth.uid()::text
      OR EXISTS (SELECT 1 FROM celebrations c
                  WHERE c.id::text = (storage.foldername(p_name))[1]
                    AND c.employee_id = auth.uid()
                    AND c.occasion_date <= celebration_today());
$$;

REVOKE EXECUTE ON FUNCTION can_upload_celebration_photo(text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION can_upload_celebration_photo(text) TO authenticated;
REVOKE EXECUTE ON FUNCTION can_read_celebration_photo(text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION can_read_celebration_photo(text) TO authenticated;

DROP POLICY IF EXISTS "celebration-photos: author uploads" ON storage.objects;
CREATE POLICY "celebration-photos: author uploads" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'celebration-photos' AND public.can_upload_celebration_photo(name));

DROP POLICY IF EXISTS "celebration-photos: read" ON storage.objects;
CREATE POLICY "celebration-photos: read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'celebration-photos' AND public.can_read_celebration_photo(name));


-- ============================================================
-- Sproutbien — Announcements (important messages with a sound)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Admins, and employees an admin ticks "Can send announcements" for,
--     send a short message (optional link, e.g. a meeting link) to everyone
--     or to picked people, now or at a set time.
--   • Optional event time + reminder ("10 minutes before") → a second pop-up
--     and phone notification before the meeting.
--   • Recipients get a pop-up with a chime while the app is open, and a phone /
--     desktop notification when it's closed (Web Push, sent by the
--     announce-push Edge Function). One-way: they can only mark it "Got it".
--   • Senders see "Seen by X of Y" and who hasn't seen it yet.
--   Everything is written through the functions below; tables are read-only
--   to the app (RLS).
-- Setup: docs/ANNOUNCEMENTS_SETUP.md
-- ============================================================

ALTER TABLE employees ADD COLUMN IF NOT EXISTS can_announce boolean NOT NULL DEFAULT false;

/** Admins, and active employees an admin allowed to send announcements. */
CREATE OR REPLACE FUNCTION can_announce()
RETURNS boolean
LANGUAGE sql SECURITY DEFINER STABLE SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM employees
    WHERE id = auth.uid() AND deleted_at IS NULL
      AND (role = 'admin' OR (can_announce AND status NOT IN ('resigned', 'terminated', 'inactive')))
  );
$$;

CREATE TABLE IF NOT EXISTS announcements (
  id              uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  title           text        NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 120),
  body            text        NOT NULL DEFAULT '' CHECK (length(body) <= 4000),
  link_url        text        CHECK (link_url IS NULL OR (link_url ~* '^https?://[^\s]+$' AND length(link_url) <= 2000)),
  link_label      text        CHECK (link_label IS NULL OR length(trim(link_label)) BETWEEN 1 AND 40),
  send_at         timestamptz NOT NULL DEFAULT now(),
  event_at        timestamptz,                  -- e.g. when the meeting starts
  remind_minutes  int         CHECK (remind_minutes BETWEEN 1 AND 1440),
  sent_by         uuid        REFERENCES employees(id) ON DELETE SET NULL,
  sender_name     text        NOT NULL,         -- kept as sent
  created_at      timestamptz NOT NULL DEFAULT now(),
  cancelled_at    timestamptz,                  -- withdrawn: gone from everyone's list
  CHECK (remind_minutes IS NULL OR event_at IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS announcements_send_idx ON announcements (send_at DESC);

CREATE TABLE IF NOT EXISTS announcement_recipients (
  announcement_id       uuid NOT NULL REFERENCES announcements(id) ON DELETE CASCADE,
  employee_id           uuid NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  seen_at               timestamptz,   -- tapped "Got it" (or opened it from a notification)
  reminder_seen_at      timestamptz,
  push_sent_at          timestamptz,   -- claimed by announce-push
  reminder_push_sent_at timestamptz,
  PRIMARY KEY (announcement_id, employee_id)
);
CREATE INDEX IF NOT EXISTS announcement_recipients_emp_idx ON announcement_recipients (employee_id);

-- One row per browser / phone that allowed notifications
CREATE TABLE IF NOT EXISTS push_subscriptions (
  endpoint     text        PRIMARY KEY,
  employee_id  uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  p256dh       text        NOT NULL,
  auth         text        NOT NULL,
  user_agent   text,
  created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS push_subscriptions_emp_idx ON push_subscriptions (employee_id);

ALTER TABLE announcements           ENABLE ROW LEVEL SECURITY;
ALTER TABLE announcement_recipients ENABLE ROW LEVEL SECURITY;
ALTER TABLE push_subscriptions      ENABLE ROW LEVEL SECURITY;

-- Own rows only (realtime uses this to tell the app a new message arrived)
DROP POLICY IF EXISTS "announcement recipients: own" ON announcement_recipients;
CREATE POLICY "announcement recipients: own" ON announcement_recipients FOR SELECT USING (employee_id = auth.uid());
DROP POLICY IF EXISTS "push subscriptions: own" ON push_subscriptions;
CREATE POLICY "push subscriptions: own" ON push_subscriptions FOR SELECT USING (employee_id = auth.uid());
-- announcements: no policy → read through the functions below

-- Realtime: the app reloads its messages the moment a row for this person is added
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (SELECT 1 FROM pg_publication_tables
                     WHERE pubname = 'supabase_realtime' AND tablename = 'announcement_recipients') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE announcement_recipients;
  END IF;
END $$;

-- ── Sending ─────────────────────────────────────────────────

/** People a sender can pick (senders who aren't admins can't read the employees table). */
CREATE OR REPLACE FUNCTION announce_audience()
RETURNS TABLE (id uuid, full_name text, designation text, department text, photo_path text, role text)
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public
AS $$
BEGIN
  IF NOT can_announce() THEN RAISE EXCEPTION 'You can’t send announcements.'; END IF;
  RETURN QUERY
    SELECT e.id, e.full_name, e.designation, e.department, e.photo_path, e.role::text
    FROM employees e
    WHERE e.deleted_at IS NULL AND e.status NOT IN ('resigned', 'terminated', 'inactive')
    ORDER BY e.full_name;
END $$;

CREATE OR REPLACE FUNCTION send_announcement(
  p_title          text,
  p_body           text,
  p_link_url       text,
  p_link_label     text,
  p_send_at        timestamptz,   -- null = now
  p_event_at       timestamptz,
  p_remind_minutes int,
  p_employee_ids   uuid[]
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_id     uuid;
  v_send   timestamptz := greatest(coalesce(p_send_at, now()), now());
  v_name   text;
  v_count  int;
BEGIN
  IF NOT can_announce() THEN RAISE EXCEPTION 'You can’t send announcements.'; END IF;
  IF coalesce(trim(p_title), '') = '' THEN RAISE EXCEPTION 'Add a title.'; END IF;
  IF p_employee_ids IS NULL OR cardinality(p_employee_ids) = 0 THEN RAISE EXCEPTION 'Pick at least one person.'; END IF;
  IF coalesce(trim(p_link_url), '') <> '' AND trim(p_link_url) !~* '^https?://[^\s]+$' THEN
    RAISE EXCEPTION 'The link has to start with https:// and have no spaces.';
  END IF;
  IF p_send_at IS NOT NULL AND p_send_at > now() + interval '60 days' THEN
    RAISE EXCEPTION 'You can schedule up to 60 days ahead.';
  END IF;
  IF p_remind_minutes IS NOT NULL AND p_event_at IS NULL THEN
    RAISE EXCEPTION 'Set the meeting time to send a reminder.';
  END IF;
  IF p_event_at IS NOT NULL AND p_event_at <= v_send THEN
    RAISE EXCEPTION 'The meeting time has to be after the message goes out.';
  END IF;
  IF p_remind_minutes IS NOT NULL AND p_event_at - make_interval(mins => p_remind_minutes) <= v_send THEN
    RAISE EXCEPTION 'The reminder would go out before the message itself. Pick a shorter reminder or a later meeting.';
  END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = auth.uid();

  INSERT INTO announcements (title, body, link_url, link_label, send_at, event_at, remind_minutes, sent_by, sender_name)
  VALUES (trim(p_title), coalesce(trim(p_body), ''), nullif(trim(p_link_url), ''), nullif(trim(p_link_label), ''),
          v_send, p_event_at, p_remind_minutes, auth.uid(), coalesce(v_name, 'HR'))
  RETURNING id INTO v_id;

  INSERT INTO announcement_recipients (announcement_id, employee_id)
  SELECT v_id, e.id FROM employees e
  WHERE e.id = ANY (p_employee_ids)
    AND e.deleted_at IS NULL AND e.status NOT IN ('resigned', 'terminated', 'inactive');
  GET DIAGNOSTICS v_count = ROW_COUNT;
  IF v_count = 0 THEN RAISE EXCEPTION 'None of the people picked can receive messages.'; END IF;

  RETURN v_id;
END $$;

/** Sent messages with counts: admins see all, other senders their own. */
CREATE OR REPLACE FUNCTION sent_announcements(p_limit int DEFAULT 50)
RETURNS TABLE (
  id uuid, title text, body text, link_url text, link_label text, send_at timestamptz, event_at timestamptz,
  remind_minutes int, sender_name text, sent_by uuid, created_at timestamptz, cancelled_at timestamptz,
  total int, seen int
)
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public
AS $$
BEGIN
  IF NOT can_announce() THEN RAISE EXCEPTION 'You can’t send announcements.'; END IF;
  RETURN QUERY
    SELECT a.id, a.title, a.body, a.link_url, a.link_label, a.send_at, a.event_at, a.remind_minutes,
           a.sender_name, a.sent_by, a.created_at, a.cancelled_at,
           count(r.employee_id)::int, count(r.seen_at)::int
    FROM announcements a
    LEFT JOIN announcement_recipients r ON r.announcement_id = a.id
    WHERE is_admin() OR a.sent_by = auth.uid()
    GROUP BY a.id
    ORDER BY a.send_at DESC
    LIMIT greatest(least(coalesce(p_limit, 50), 200), 1);
END $$;

/** Who got one message and who has seen it. */
CREATE OR REPLACE FUNCTION announcement_status(p_id uuid)
RETURNS TABLE (employee_id uuid, full_name text, seen_at timestamptz, reminder_seen_at timestamptz, has_push boolean)
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM announcements a WHERE a.id = p_id AND can_announce() AND (is_admin() OR a.sent_by = auth.uid())) THEN
    RAISE EXCEPTION 'Message not found.';
  END IF;
  RETURN QUERY
    SELECT r.employee_id, e.full_name, r.seen_at, r.reminder_seen_at,
           EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    FROM announcement_recipients r JOIN employees e ON e.id = r.employee_id
    WHERE r.announcement_id = p_id
    ORDER BY r.seen_at IS NOT NULL, e.full_name;
END $$;

/** Withdraw: a scheduled one never goes out; a sent one disappears from everyone's list. */
CREATE OR REPLACE FUNCTION cancel_announcement(p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  UPDATE announcements a SET cancelled_at = now()
  WHERE a.id = p_id AND a.cancelled_at IS NULL AND can_announce() AND (is_admin() OR a.sent_by = auth.uid());
  IF NOT FOUND THEN RAISE EXCEPTION 'Message not found.'; END IF;
END $$;

-- ── Receiving ───────────────────────────────────────────────

/** The signed-in person's messages that have gone out: last 30 days, plus any whose meeting is still ahead. */
CREATE OR REPLACE FUNCTION my_announcements()
RETURNS TABLE (
  id uuid, title text, body text, link_url text, link_label text, send_at timestamptz, event_at timestamptz,
  remind_minutes int, sender_name text, seen_at timestamptz, reminder_seen_at timestamptz
)
LANGUAGE sql SECURITY DEFINER STABLE SET search_path = public
AS $$
  SELECT a.id, a.title, a.body, a.link_url, a.link_label, a.send_at, a.event_at, a.remind_minutes,
         a.sender_name, r.seen_at, r.reminder_seen_at
  FROM announcement_recipients r JOIN announcements a ON a.id = r.announcement_id
  WHERE r.employee_id = auth.uid() AND a.cancelled_at IS NULL AND a.send_at <= now()
    AND (a.send_at > now() - interval '30 days' OR a.event_at > now())
  ORDER BY a.send_at DESC
  LIMIT 100;
$$;

CREATE OR REPLACE FUNCTION mark_announcement_seen(p_id uuid, p_reminder boolean DEFAULT false)
RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
  UPDATE announcement_recipients
  SET seen_at = coalesce(seen_at, now()),
      reminder_seen_at = CASE WHEN p_reminder THEN coalesce(reminder_seen_at, now()) ELSE reminder_seen_at END
  WHERE announcement_id = p_id AND employee_id = auth.uid();
$$;

CREATE OR REPLACE FUNCTION save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (SELECT 1 FROM employees WHERE id = auth.uid()) THEN
    RAISE EXCEPTION 'Not signed in.';
  END IF;
  IF p_endpoint !~* '^https://' THEN RAISE EXCEPTION 'Bad subscription.'; END IF;
  -- Same browser, maybe a different person signed in now: it follows whoever saved it last
  INSERT INTO push_subscriptions (endpoint, employee_id, p256dh, auth, user_agent)
  VALUES (p_endpoint, auth.uid(), p_p256dh, p_auth, left(p_user_agent, 300))
  ON CONFLICT (endpoint) DO UPDATE
    SET employee_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth,
        user_agent = excluded.user_agent, created_at = now();
END $$;

CREATE OR REPLACE FUNCTION delete_push_subscription(p_endpoint text)
RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
  DELETE FROM push_subscriptions WHERE endpoint = p_endpoint AND employee_id = auth.uid();
$$;

-- ── Push delivery (announce-push Edge Function, service role only) ──

/** True when a notification is waiting to go out (cheap check for the every-minute cron job). */
CREATE OR REPLACE FUNCTION announcement_pushes_due()
RETURNS boolean
LANGUAGE sql SECURITY DEFINER STABLE SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM announcement_recipients r
    JOIN announcements a ON a.id = r.announcement_id
    JOIN push_subscriptions s ON s.employee_id = r.employee_id
    WHERE a.cancelled_at IS NULL AND a.send_at <= now()
      AND (
        (r.push_sent_at IS NULL AND r.seen_at IS NULL AND a.send_at > now() - interval '1 day')
        OR (a.remind_minutes IS NOT NULL AND r.reminder_push_sent_at IS NULL AND r.reminder_seen_at IS NULL
            AND a.event_at - make_interval(mins => a.remind_minutes) <= now() AND a.event_at > now())
      )
  );
$$;

/** Marks due notifications as sent and returns one row per device to push to. */
CREATE OR REPLACE FUNCTION claim_announcement_pushes()
RETURNS TABLE (
  kind text, announcement_id uuid, employee_id uuid, title text, body text, link_url text,
  event_at timestamptz, remind_minutes int, sender_name text, endpoint text, p256dh text, auth text
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH claimed AS (
    UPDATE announcement_recipients r SET push_sent_at = now()
    FROM announcements a
    WHERE a.id = r.announcement_id AND a.cancelled_at IS NULL
      AND a.send_at <= now() AND a.send_at > now() - interval '1 day'
      AND r.push_sent_at IS NULL AND r.seen_at IS NULL
      AND EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    RETURNING r.announcement_id AS aid, r.employee_id AS eid
  )
  SELECT 'message'::text, a.id, c.eid, a.title, a.body, a.link_url, a.event_at, a.remind_minutes, a.sender_name,
         s.endpoint, s.p256dh, s.auth
  FROM claimed c JOIN announcements a ON a.id = c.aid JOIN push_subscriptions s ON s.employee_id = c.eid;

  RETURN QUERY
  WITH claimed AS (
    UPDATE announcement_recipients r SET reminder_push_sent_at = now()
    FROM announcements a
    WHERE a.id = r.announcement_id AND a.cancelled_at IS NULL AND a.send_at <= now()
      AND a.remind_minutes IS NOT NULL
      AND a.event_at - make_interval(mins => a.remind_minutes) <= now() AND a.event_at > now()
      AND r.reminder_push_sent_at IS NULL AND r.reminder_seen_at IS NULL
      AND EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    RETURNING r.announcement_id AS aid, r.employee_id AS eid
  )
  SELECT 'reminder'::text, a.id, c.eid, a.title, a.body, a.link_url, a.event_at, a.remind_minutes, a.sender_name,
         s.endpoint, s.p256dh, s.auth
  FROM claimed c JOIN announcements a ON a.id = c.aid JOIN push_subscriptions s ON s.employee_id = c.eid;
END $$;

REVOKE EXECUTE ON FUNCTION claim_announcement_pushes() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION announcement_pushes_due() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION claim_announcement_pushes() TO service_role;
GRANT EXECUTE ON FUNCTION announcement_pushes_due() TO service_role;

-- ============================================================
-- Sproutbien — Superadmin left out of attendance
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • A superadmin login that also has an employee record works from the
--     admin panel and never checks in, so it showed as absent every day.
--   • superadmin_ids() lets admins see which employees are superadmins, so the
--     Attendance page, week overview and monthly report can leave them out.
--     Other admins and HR are still tracked as usual.
-- ============================================================

CREATE OR REPLACE FUNCTION superadmin_ids()
RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT user_id FROM superadmins WHERE is_admin() OR is_superadmin();
$$;

REVOKE EXECUTE ON FUNCTION superadmin_ids() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION superadmin_ids() TO authenticated;

-- ============================================================
-- Sproutbien — Admin alerts with a sound (needs migration 051)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • When an employee asks for something an admin has to act on, every admin
--     (and any superadmin with an employee record) gets the announcement
--     pop-up with a chime while the app is open, and a phone / desktop
--     notification when it's closed (same delivery as announcements: the
--     announce-push function and its every-minute job).
--       – applies for leave
--       – cancels leave that was already approved
--       – asks for an attendance correction
--       – asks for a one-day shift change
--       – asks for permission (a few hours off)
--   • The pop-up has a "Review" button that opens the right admin page.
--   • Once any admin approves / rejects it (or the employee withdraws it),
--     the alert disappears for everyone, so nobody acts on it twice.
--   • The person who made the request is never alerted about their own request.
--   • Alerts never appear in the Announcements "Sent" list.
--   • If creating an alert fails, the request itself still goes through.
-- ============================================================

ALTER TABLE announcements
  ADD COLUMN IF NOT EXISTS kind         text NOT NULL DEFAULT 'announcement',
  ADD COLUMN IF NOT EXISTS app_path     text,     -- admin page the alert opens, e.g. /admin/leave
  ADD COLUMN IF NOT EXISTS source_table text,
  ADD COLUMN IF NOT EXISTS source_id    uuid;
ALTER TABLE announcements DROP CONSTRAINT IF EXISTS announcements_kind_check;
ALTER TABLE announcements ADD CONSTRAINT announcements_kind_check CHECK (kind IN ('announcement', 'admin_alert'));
ALTER TABLE announcements DROP CONSTRAINT IF EXISTS announcements_app_path_check;
ALTER TABLE announcements ADD CONSTRAINT announcements_app_path_check
  CHECK (app_path IS NULL OR app_path ~ '^/[A-Za-z0-9/_-]*$');
CREATE INDEX IF NOT EXISTS announcements_source_idx ON announcements (source_id) WHERE source_id IS NOT NULL;

-- ── Creating and clearing alerts (used by the triggers below only) ──

CREATE OR REPLACE FUNCTION create_admin_alert(
  p_title text, p_body text, p_path text, p_source_table text, p_source_id uuid, p_about uuid
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_id    uuid;
  v_name  text;
  v_count int;
BEGIN
  -- The demo's nightly reset re-creates sample requests: no alerts for those
  IF coalesce(current_setting('sb.demo_reset', true), '') = 'on' THEN RETURN; END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = p_about;

  INSERT INTO announcements (title, body, send_at, sent_by, sender_name, kind, app_path, source_table, source_id)
  VALUES (left(p_title, 120), left(coalesce(p_body, ''), 4000), now(), NULL, coalesce(v_name, 'An employee'),
          'admin_alert', p_path, p_source_table, p_source_id)
  RETURNING id INTO v_id;

  INSERT INTO announcement_recipients (announcement_id, employee_id)
  SELECT v_id, e.id FROM employees e
  WHERE e.deleted_at IS NULL
    AND e.status NOT IN ('resigned', 'terminated', 'inactive')
    AND (e.role = 'admin' OR e.id IN (SELECT user_id FROM superadmins))
    AND e.id IS DISTINCT FROM auth.uid()   -- not whoever made the change
    AND e.id IS DISTINCT FROM p_about;     -- not the person it's about
  GET DIAGNOSTICS v_count = ROW_COUNT;
  IF v_count = 0 THEN DELETE FROM announcements WHERE id = v_id; END IF;
EXCEPTION WHEN OTHERS THEN
  -- Never block the request itself because an alert couldn't be made
  RAISE WARNING 'create_admin_alert failed: %', SQLERRM;
END $$;

/** Someone dealt with it: the alert disappears for every admin. */
CREATE OR REPLACE FUNCTION clear_admin_alerts(p_source_id uuid)
RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
  UPDATE announcements SET cancelled_at = now()
  WHERE kind = 'admin_alert' AND source_id = p_source_id AND cancelled_at IS NULL;
$$;

REVOKE EXECUTE ON FUNCTION create_admin_alert(text, text, text, text, uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION clear_admin_alerts(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION alert_date(d date)
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT to_char(d, 'Dy DD Mon') $$;

CREATE OR REPLACE FUNCTION alert_time(t timestamptz)
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT ltrim(to_char(t AT TIME ZONE 'Asia/Kolkata', 'HH12:MI AM'), '0')
$$;

-- ── Leave ───────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION leave_admin_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_name  text;
  v_type  text;
  v_dates text;
BEGIN
  SELECT full_name INTO v_name FROM employees WHERE id = NEW.employee_id;
  SELECT name INTO v_type FROM leave_types WHERE code = NEW.leave_type;
  v_dates := alert_date(NEW.start_date)
          || CASE WHEN NEW.end_date > NEW.start_date THEN ' – ' || alert_date(NEW.end_date) ELSE '' END
          || CASE WHEN NEW.half_day_session IS NOT NULL THEN ' (' || NEW.half_day_session || ' half)'
                  WHEN NEW.days IS NOT NULL THEN ' (' || trim_scale(NEW.days) || ' day' || CASE WHEN NEW.days = 1 THEN '' ELSE 's' END || ')'
                  ELSE '' END;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status = 'pending' THEN
      PERFORM create_admin_alert(
        'Leave request: ' || coalesce(v_name, 'an employee'),
        coalesce(v_type, 'Leave') || ' · ' || v_dates || E'\n' || coalesce(NEW.reason, ''),
        '/admin/leave', 'leave_requests', NEW.id, NEW.employee_id);
    END IF;
    RETURN NEW;
  END IF;

  -- Approved, rejected or withdrawn
  IF OLD.status = 'pending' AND NEW.status <> 'pending' THEN
    PERFORM clear_admin_alerts(NEW.id);
  END IF;
  -- Approved leave cancelled by the employee: admins need to know
  IF OLD.status = 'approved' AND NEW.status = 'cancelled' AND NEW.cancel_seen_at IS NULL THEN
    PERFORM create_admin_alert(
      'Leave cancelled: ' || coalesce(v_name, 'an employee'),
      'Approved ' || coalesce(v_type, 'leave') || ' · ' || v_dates || ' was cancelled.',
      '/admin/leave', 'leave_requests', NEW.id, NEW.employee_id);
  END IF;
  -- An admin marked the cancellation as seen
  IF OLD.cancel_seen_at IS NULL AND NEW.cancel_seen_at IS NOT NULL THEN
    PERFORM clear_admin_alerts(NEW.id);
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS leave_admin_alert ON leave_requests;
CREATE TRIGGER leave_admin_alert
  AFTER INSERT OR UPDATE OF status, cancel_seen_at ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION leave_admin_alert();

-- ── Attendance corrections ──────────────────────────────────

CREATE OR REPLACE FUNCTION correction_admin_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_name text;
  v_ask  text;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'pending' AND NEW.status <> 'pending' THEN PERFORM clear_admin_alerts(NEW.id); END IF;
    RETURN NEW;
  END IF;
  IF NEW.status <> 'pending' THEN RETURN NEW; END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = NEW.employee_id;
  v_ask := concat_ws(' · ',
    CASE WHEN NEW.requested_check_in  IS NOT NULL THEN 'In ' || alert_time(NEW.requested_check_in) END,
    CASE WHEN NEW.requested_check_out IS NOT NULL THEN 'Out ' || alert_time(NEW.requested_check_out) END);
  PERFORM create_admin_alert(
    'Attendance correction: ' || coalesce(v_name, 'an employee'),
    alert_date(NEW.date) || CASE WHEN v_ask <> '' THEN ' · ' || v_ask ELSE '' END || E'\n' || NEW.reason,
    '/admin/corrections', 'attendance_corrections', NEW.id, NEW.employee_id);
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS correction_admin_alert ON attendance_corrections;
CREATE TRIGGER correction_admin_alert
  AFTER INSERT OR UPDATE OF status ON attendance_corrections
  FOR EACH ROW EXECUTE FUNCTION correction_admin_alert();

-- ── One-day shift changes ───────────────────────────────────

CREATE OR REPLACE FUNCTION shift_change_admin_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_name  text;
  v_shift text;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'pending' AND NEW.status <> 'pending' THEN PERFORM clear_admin_alerts(NEW.id); END IF;
    RETURN NEW;
  END IF;
  IF NEW.status <> 'pending' THEN RETURN NEW; END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = NEW.employee_id;
  SELECT name INTO v_shift FROM shifts WHERE id = NEW.shift_id;
  PERFORM create_admin_alert(
    'Shift change: ' || coalesce(v_name, 'an employee'),
    alert_date(NEW.date) || ' · ' || coalesce(v_shift, 'another shift') || E'\n' || NEW.reason,
    '/admin/corrections', 'shift_changes', NEW.id, NEW.employee_id);
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS shift_change_admin_alert ON shift_changes;
CREATE TRIGGER shift_change_admin_alert
  AFTER INSERT OR UPDATE OF status ON shift_changes
  FOR EACH ROW EXECUTE FUNCTION shift_change_admin_alert();

-- ── Permission (a few hours off) ────────────────────────────

CREATE OR REPLACE FUNCTION permission_admin_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_name text;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'pending' AND NEW.status <> 'pending' THEN PERFORM clear_admin_alerts(NEW.id); END IF;
    RETURN NEW;
  END IF;
  IF NEW.status <> 'pending' THEN RETURN NEW; END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = NEW.employee_id;
  PERFORM create_admin_alert(
    'Permission request: ' || coalesce(v_name, 'an employee'),
    alert_date(NEW.date) || ' · ' || ltrim(to_char(date '2000-01-01' + NEW.start_time, 'HH12:MI AM'), '0')
      || ' – ' || ltrim(to_char(date '2000-01-01' + NEW.end_time, 'HH12:MI AM'), '0') || E'\n' || NEW.reason,
    '/admin/corrections', 'permission_requests', NEW.id, NEW.employee_id);
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS permission_admin_alert ON permission_requests;
CREATE TRIGGER permission_admin_alert
  AFTER INSERT OR UPDATE OF status ON permission_requests
  FOR EACH ROW EXECUTE FUNCTION permission_admin_alert();

-- ── Announcement functions: alerts carry their page, and stay out of "Sent" ──

DROP FUNCTION IF EXISTS my_announcements();
CREATE FUNCTION my_announcements()
RETURNS TABLE (
  id uuid, title text, body text, link_url text, link_label text, send_at timestamptz, event_at timestamptz,
  remind_minutes int, sender_name text, seen_at timestamptz, reminder_seen_at timestamptz,
  kind text, app_path text
)
LANGUAGE sql SECURITY DEFINER STABLE SET search_path = public
AS $$
  SELECT a.id, a.title, a.body, a.link_url, a.link_label, a.send_at, a.event_at, a.remind_minutes,
         a.sender_name, r.seen_at, r.reminder_seen_at, a.kind, a.app_path
  FROM announcement_recipients r JOIN announcements a ON a.id = r.announcement_id
  WHERE r.employee_id = auth.uid() AND a.cancelled_at IS NULL AND a.send_at <= now()
    AND (a.send_at > now() - interval '30 days' OR a.event_at > now())
  ORDER BY a.send_at DESC
  LIMIT 100;
$$;
GRANT EXECUTE ON FUNCTION my_announcements() TO authenticated;

CREATE OR REPLACE FUNCTION sent_announcements(p_limit int DEFAULT 50)
RETURNS TABLE (
  id uuid, title text, body text, link_url text, link_label text, send_at timestamptz, event_at timestamptz,
  remind_minutes int, sender_name text, sent_by uuid, created_at timestamptz, cancelled_at timestamptz,
  total int, seen int
)
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public
AS $$
BEGIN
  IF NOT can_announce() THEN RAISE EXCEPTION 'You can’t send announcements.'; END IF;
  RETURN QUERY
    SELECT a.id, a.title, a.body, a.link_url, a.link_label, a.send_at, a.event_at, a.remind_minutes,
           a.sender_name, a.sent_by, a.created_at, a.cancelled_at,
           count(r.employee_id)::int, count(r.seen_at)::int
    FROM announcements a
    LEFT JOIN announcement_recipients r ON r.announcement_id = a.id
    WHERE a.kind = 'announcement' AND (is_admin() OR a.sent_by = auth.uid())
    GROUP BY a.id
    ORDER BY a.send_at DESC
    LIMIT greatest(least(coalesce(p_limit, 50), 200), 1);
END $$;

-- Push payloads carry the page to open (announce-push passes it to the service worker)
DROP FUNCTION IF EXISTS claim_announcement_pushes();
CREATE FUNCTION claim_announcement_pushes()
RETURNS TABLE (
  kind text, announcement_id uuid, employee_id uuid, title text, body text, link_url text,
  event_at timestamptz, remind_minutes int, sender_name text, endpoint text, p256dh text, auth text,
  app_path text
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH claimed AS (
    UPDATE announcement_recipients r SET push_sent_at = now()
    FROM announcements a
    WHERE a.id = r.announcement_id AND a.cancelled_at IS NULL
      AND a.send_at <= now() AND a.send_at > now() - interval '1 day'
      AND r.push_sent_at IS NULL AND r.seen_at IS NULL
      AND EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    RETURNING r.announcement_id AS aid, r.employee_id AS eid
  )
  SELECT CASE WHEN a.kind = 'admin_alert' THEN 'alert' ELSE 'message' END, a.id, c.eid, a.title, a.body,
         a.link_url, a.event_at, a.remind_minutes, a.sender_name, s.endpoint, s.p256dh, s.auth, a.app_path
  FROM claimed c JOIN announcements a ON a.id = c.aid JOIN push_subscriptions s ON s.employee_id = c.eid;

  RETURN QUERY
  WITH claimed AS (
    UPDATE announcement_recipients r SET reminder_push_sent_at = now()
    FROM announcements a
    WHERE a.id = r.announcement_id AND a.cancelled_at IS NULL AND a.send_at <= now()
      AND a.remind_minutes IS NOT NULL
      AND a.event_at - make_interval(mins => a.remind_minutes) <= now() AND a.event_at > now()
      AND r.reminder_push_sent_at IS NULL AND r.reminder_seen_at IS NULL
      AND EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    RETURNING r.announcement_id AS aid, r.employee_id AS eid
  )
  SELECT 'reminder'::text, a.id, c.eid, a.title, a.body, a.link_url, a.event_at, a.remind_minutes, a.sender_name,
         s.endpoint, s.p256dh, s.auth, a.app_path
  FROM claimed c JOIN announcements a ON a.id = c.aid JOIN push_subscriptions s ON s.employee_id = c.eid;
END $$;

REVOKE EXECUTE ON FUNCTION claim_announcement_pushes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION claim_announcement_pushes() TO service_role;

-- ============================================================
-- Sproutbien — More admin alerts (needs 029, 039, 044 and 053)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   Same pop-up with a chime + phone notification as migration 053, for:
--   • Onboarding documents ready to verify: a new joiner has finished all
--     their own onboarding steps (including re-sending any document HR asked
--     for). "Review" opens their profile. The alert goes away once someone
--     passes verification, or asks for another document.
--   • A candidate accepted or declined an offer letter. "Review" opens Hiring.
-- ============================================================

-- create_admin_alert() can now name someone who isn't an employee (a candidate).
-- The triggers from 053 call it with six arguments, which the default covers.
DROP FUNCTION IF EXISTS create_admin_alert(text, text, text, text, uuid, uuid);
CREATE OR REPLACE FUNCTION create_admin_alert(
  p_title text, p_body text, p_path text, p_source_table text, p_source_id uuid, p_about uuid,
  p_sender text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_id    uuid;
  v_name  text := p_sender;
  v_count int;
BEGIN
  -- The demo's nightly reset re-creates sample requests: no alerts for those
  IF coalesce(current_setting('sb.demo_reset', true), '') = 'on' THEN RETURN; END IF;

  IF v_name IS NULL THEN SELECT full_name INTO v_name FROM employees WHERE id = p_about; END IF;

  INSERT INTO announcements (title, body, send_at, sent_by, sender_name, kind, app_path, source_table, source_id)
  VALUES (left(p_title, 120), left(coalesce(p_body, ''), 4000), now(), NULL, left(coalesce(v_name, 'An employee'), 120),
          'admin_alert', p_path, p_source_table, p_source_id)
  RETURNING id INTO v_id;

  INSERT INTO announcement_recipients (announcement_id, employee_id)
  SELECT v_id, e.id FROM employees e
  WHERE e.deleted_at IS NULL
    AND e.status NOT IN ('resigned', 'terminated', 'inactive')
    AND (e.role = 'admin' OR e.id IN (SELECT user_id FROM superadmins))
    AND e.id IS DISTINCT FROM auth.uid()   -- not whoever made the change
    AND e.id IS DISTINCT FROM p_about;     -- not the person it's about
  GET DIAGNOSTICS v_count = ROW_COUNT;
  IF v_count = 0 THEN DELETE FROM announcements WHERE id = v_id; END IF;
EXCEPTION WHEN OTHERS THEN
  -- Never block the change itself because an alert couldn't be made
  RAISE WARNING 'create_admin_alert failed: %', SQLERRM;
END $$;

REVOKE EXECUTE ON FUNCTION create_admin_alert(text, text, text, text, uuid, uuid, text) FROM PUBLIC, anon, authenticated;

-- ── Onboarding documents ready to verify ────────────────────
-- The alert's source_id is the employee's id.

CREATE OR REPLACE FUNCTION onboarding_ready_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_name  text;
  v_steps int;
BEGIN
  IF NEW.assignee <> 'employee' THEN RETURN NULL; END IF;

  -- A step was unticked (e.g. HR asked for a document again): no longer ready
  IF OLD.done_at IS NOT NULL AND NEW.done_at IS NULL THEN
    PERFORM clear_admin_alerts(NEW.employee_id);
    RETURN NULL;
  END IF;
  IF NOT (OLD.done_at IS NULL AND NEW.done_at IS NOT NULL) THEN RETURN NULL; END IF;

  -- Ready only when every one of their own steps is done, nothing is waiting to be
  -- re-sent, verification hasn't passed yet, and no alert is already out for it
  IF EXISTS (SELECT 1 FROM onboarding_tasks WHERE employee_id = NEW.employee_id AND assignee = 'employee' AND done_at IS NULL)
     OR EXISTS (SELECT 1 FROM employee_documents WHERE employee_id = NEW.employee_id AND resend_reason IS NOT NULL)
     OR EXISTS (SELECT 1 FROM onboarding_reviews WHERE employee_id = NEW.employee_id)
     OR EXISTS (SELECT 1 FROM announcements WHERE kind = 'admin_alert' AND source_id = NEW.employee_id AND cancelled_at IS NULL) THEN
    RETURN NULL;
  END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = NEW.employee_id;
  SELECT count(*) INTO v_steps FROM onboarding_tasks WHERE employee_id = NEW.employee_id AND assignee = 'employee';
  PERFORM create_admin_alert(
    'Documents ready to verify: ' || coalesce(v_name, 'a new joiner'),
    coalesce(v_name, 'They') || ' finished all ' || v_steps || ' of their onboarding step' || CASE WHEN v_steps = 1 THEN '' ELSE 's' END
      || '. Check their documents and pass verification.',
    '/admin/employees/' || NEW.employee_id, 'onboarding', NEW.employee_id, NEW.employee_id);
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS onboarding_ready_alert ON onboarding_tasks;
CREATE TRIGGER onboarding_ready_alert
  AFTER UPDATE OF done_at ON onboarding_tasks
  FOR EACH ROW EXECUTE FUNCTION onboarding_ready_alert();

-- Verification passed: the alert disappears for every admin
CREATE OR REPLACE FUNCTION onboarding_verified_clear_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  PERFORM clear_admin_alerts(NEW.employee_id);
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS onboarding_verified_clear_alert ON onboarding_reviews;
CREATE TRIGGER onboarding_verified_clear_alert
  AFTER INSERT OR UPDATE OF verified_at ON onboarding_reviews
  FOR EACH ROW EXECUTE FUNCTION onboarding_verified_clear_alert();

-- ── Offer letters: accepted or declined ─────────────────────

CREATE OR REPLACE FUNCTION offer_response_alert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_name text;
  v_role text;
BEGIN
  IF NEW.status NOT IN ('accepted', 'declined') OR OLD.status = NEW.status THEN RETURN NULL; END IF;
  SELECT full_name, role INTO v_name, v_role FROM candidates WHERE id = NEW.candidate_id;

  IF NEW.status = 'accepted' THEN
    PERFORM create_admin_alert(
      'Offer accepted: ' || coalesce(v_name, 'a candidate'),
      coalesce(v_role || ' · ', '') || 'Joining ' || alert_date(NEW.joining_date) || ' · ' || NEW.ref_no
        || E'\nAdd them as an employee to start onboarding.',
      '/admin/hiring', 'offers', NEW.id, NULL, coalesce(v_name, 'Candidate'));
  ELSE
    PERFORM create_admin_alert(
      'Offer declined: ' || coalesce(v_name, 'a candidate'),
      coalesce(v_role || ' · ', '') || NEW.ref_no
        || CASE WHEN NEW.decline_reason IS NOT NULL THEN E'\nReason: ' || NEW.decline_reason ELSE '' END,
      '/admin/hiring', 'offers', NEW.id, NULL, coalesce(v_name, 'Candidate'));
  END IF;
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS offer_response_alert ON offers;
CREATE TRIGGER offer_response_alert
  AFTER UPDATE OF status ON offers
  FOR EACH ROW EXECUTE FUNCTION offer_response_alert();

-- ============================================================
-- Sproutbien — Comments on requests (needs 051, 053 and 054)
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Leave, attendance corrections, one-day shift changes and permissions
--     each get a comment thread.
--   • Admins can comment at any time, before or while deciding. Each comment
--     is either "Visible to employee" or an "Internal note" (admins only).
--   • The employee can reply while the request is pending, and always sees
--     the thread (never the internal notes).
--   • The note an admin writes when approving or rejecting is added to the
--     thread with the decision. Leave now has a decision note too
--     (leave_requests.admin_note). Notes already given on corrections, shift
--     changes and permissions are copied into the threads.
--   • Notifications (pop-up with a chime + phone notification):
--       – admin comment visible to the employee, or a decision with a note
--         → the employee
--       – employee reply → every admin (gone once an admin replies or decides)
--   Everything goes through the functions below; the table itself is closed
--   to the app (RLS, no policies).
-- ============================================================

ALTER TABLE leave_requests ADD COLUMN IF NOT EXISTS admin_note text CHECK (length(admin_note) <= 1000);

CREATE TABLE IF NOT EXISTS request_comments (
  id           uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  request_type text        NOT NULL CHECK (request_type IN ('leave', 'correction', 'shift_change', 'permission')),
  request_id   uuid        NOT NULL,
  employee_id  uuid        NOT NULL REFERENCES employees(id) ON DELETE CASCADE,   -- whose request it is
  author_id    uuid        REFERENCES employees(id) ON DELETE SET NULL,
  author_name  text        NOT NULL,
  by_admin     boolean     NOT NULL,
  internal     boolean     NOT NULL DEFAULT false,                               -- admins only
  decision     text        CHECK (decision IN ('approved', 'rejected')),         -- set on the decision entry
  body         text        NOT NULL DEFAULT '' CHECK (length(body) <= 1000),
  created_at   timestamptz NOT NULL DEFAULT now(),
  CHECK (decision IS NOT NULL OR length(btrim(body)) > 0),
  CHECK (NOT internal OR by_admin)
);
CREATE INDEX IF NOT EXISTS request_comments_request_idx ON request_comments (request_type, request_id, created_at);
ALTER TABLE request_comments ENABLE ROW LEVEL SECURITY;   -- no policies: read and write through the functions below

ALTER TABLE announcements DROP CONSTRAINT IF EXISTS announcements_kind_check;
ALTER TABLE announcements ADD CONSTRAINT announcements_kind_check
  CHECK (kind IN ('announcement', 'admin_alert', 'employee_alert'));

-- ── Helpers ─────────────────────────────────────────────────

/** Owner, status and a short label for a request ("leave request (Mon 08 Dec)"). */
CREATE OR REPLACE FUNCTION request_info(p_type text, p_id uuid, OUT employee_id uuid, OUT status text, OUT label text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF p_type = 'leave' THEN
    SELECT r.employee_id, r.status, 'leave request (' || alert_date(r.start_date) || ')'
      INTO employee_id, status, label FROM leave_requests r WHERE r.id = p_id;
  ELSIF p_type = 'correction' THEN
    SELECT r.employee_id, r.status, 'attendance correction (' || alert_date(r.date) || ')'
      INTO employee_id, status, label FROM attendance_corrections r WHERE r.id = p_id;
  ELSIF p_type = 'shift_change' THEN
    SELECT r.employee_id, r.status, 'shift change request (' || alert_date(r.date) || ')'
      INTO employee_id, status, label FROM shift_changes r WHERE r.id = p_id;
  ELSIF p_type = 'permission' THEN
    SELECT r.employee_id, r.status, 'permission request (' || alert_date(r.date) || ')'
      INTO employee_id, status, label FROM permission_requests r WHERE r.id = p_id;
  END IF;
END $$;

/** Pages that show each request type. */
CREATE OR REPLACE FUNCTION request_page(p_type text, p_admin boolean)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN p_admin AND p_type = 'leave' THEN '/admin/leave'
    WHEN p_admin THEN '/admin/corrections'
    WHEN p_type = 'correction' THEN '/dashboard'
    ELSE '/leave'
  END
$$;

/** Pop-up + phone notification for one employee about their own request. */
CREATE OR REPLACE FUNCTION create_employee_alert(
  p_employee uuid, p_title text, p_body text, p_path text, p_source_id uuid, p_sender text
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_id uuid;
BEGIN
  IF coalesce(current_setting('sb.demo_reset', true), '') = 'on' THEN RETURN; END IF;
  IF p_employee IS NULL OR p_employee = auth.uid() OR NOT EXISTS (
    SELECT 1 FROM employees WHERE id = p_employee AND deleted_at IS NULL
      AND status NOT IN ('resigned', 'terminated', 'inactive')
  ) THEN RETURN; END IF;

  INSERT INTO announcements (title, body, send_at, sent_by, sender_name, kind, app_path, source_table, source_id)
  VALUES (left(p_title, 120), left(coalesce(p_body, ''), 4000), now(), NULL, left(coalesce(p_sender, 'HR'), 120),
          'employee_alert', p_path, 'request_comment', p_source_id)
  RETURNING id INTO v_id;
  INSERT INTO announcement_recipients (announcement_id, employee_id) VALUES (v_id, p_employee);
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'create_employee_alert failed: %', SQLERRM;
END $$;

REVOKE EXECUTE ON FUNCTION request_info(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION create_employee_alert(uuid, text, text, text, uuid, text) FROM PUBLIC, anon, authenticated;

-- ── Reading and writing comments ────────────────────────────

/** Threads for a set of requests of one type. Employees get their own, without internal notes. */
CREATE OR REPLACE FUNCTION request_comments_for(p_type text, p_ids uuid[])
RETURNS TABLE (
  id uuid, request_id uuid, author_id uuid, author_name text, by_admin boolean, internal boolean,
  decision text, body text, created_at timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT c.id, c.request_id, c.author_id, c.author_name, c.by_admin, c.internal, c.decision, c.body, c.created_at
  FROM request_comments c
  WHERE c.request_type = p_type AND c.request_id = ANY (p_ids)
    AND (is_admin() OR (c.employee_id = auth.uid() AND NOT c.internal))
  ORDER BY c.created_at, c.id;
$$;

CREATE OR REPLACE FUNCTION add_request_comment(p_type text, p_id uuid, p_body text, p_internal boolean DEFAULT false)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_admin boolean := is_admin();
  v_body  text := btrim(coalesce(p_body, ''));
  v_req   record;
  v_name  text;
  v_id    uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not signed in.'; END IF;
  IF v_body = '' THEN RAISE EXCEPTION 'Write a comment first.'; END IF;
  IF length(v_body) > 1000 THEN RAISE EXCEPTION 'Keep it under 1000 characters.'; END IF;

  SELECT * INTO v_req FROM request_info(p_type, p_id);
  IF v_req.employee_id IS NULL THEN RAISE EXCEPTION 'Request not found.'; END IF;
  IF NOT v_admin THEN
    IF v_req.employee_id <> auth.uid() THEN RAISE EXCEPTION 'Request not found.'; END IF;
    IF coalesce(p_internal, false) THEN RAISE EXCEPTION 'Only admins can add internal notes.'; END IF;
    IF v_req.status <> 'pending' THEN RAISE EXCEPTION 'This request has been decided, so it can''t take replies.'; END IF;
  END IF;

  SELECT full_name INTO v_name FROM employees WHERE id = auth.uid();
  INSERT INTO request_comments (request_type, request_id, employee_id, author_id, author_name, by_admin, internal, body)
  VALUES (p_type, p_id, v_req.employee_id, auth.uid(), coalesce(v_name, 'Admin'), v_admin,
          v_admin AND coalesce(p_internal, false), v_body)
  RETURNING id INTO v_id;

  IF v_admin THEN
    -- An admin answered: the "employee replied" alerts for this request are dealt with
    UPDATE announcements SET cancelled_at = now()
    WHERE kind = 'admin_alert' AND source_table = 'request_comment' AND source_id = p_id AND cancelled_at IS NULL;
    IF NOT coalesce(p_internal, false) THEN
      PERFORM create_employee_alert(v_req.employee_id,
        coalesce(v_name, 'HR') || ' commented on your ' || v_req.label, v_body,
        request_page(p_type, false), p_id, v_name);
    END IF;
  ELSE
    PERFORM create_admin_alert(
      coalesce(v_name, 'An employee') || ' replied: ' || v_req.label, v_body,
      request_page(p_type, true), 'request_comment', p_id, v_req.employee_id);
  END IF;
  RETURN v_id;
END $$;

REVOKE EXECUTE ON FUNCTION request_comments_for(text, uuid[]) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION request_comments_for(text, uuid[]) TO authenticated;
REVOKE EXECUTE ON FUNCTION add_request_comment(text, uuid, text, boolean) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION add_request_comment(text, uuid, text, boolean) TO authenticated;

-- ── Decisions go into the thread ────────────────────────────

CREATE OR REPLACE FUNCTION request_decision_comment()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_type  text := TG_ARGV[0];
  v_name  text;
  v_note  text := nullif(btrim(coalesce(NEW.admin_note, '')), '');
  v_label text;
BEGIN
  IF NOT (OLD.status = 'pending' AND NEW.status IN ('approved', 'rejected')) THEN RETURN NULL; END IF;
  SELECT full_name INTO v_name FROM employees WHERE id = coalesce(NEW.reviewed_by, auth.uid());

  INSERT INTO request_comments (request_type, request_id, employee_id, author_id, author_name, by_admin, internal, decision, body, created_at)
  VALUES (v_type, NEW.id, NEW.employee_id, coalesce(NEW.reviewed_by, auth.uid()), coalesce(v_name, 'Admin'), true, false,
          NEW.status, coalesce(v_note, ''), coalesce(NEW.reviewed_at, now()));

  IF v_note IS NOT NULL THEN
    SELECT label INTO v_label FROM request_info(v_type, NEW.id);
    PERFORM create_employee_alert(NEW.employee_id,
      'Your ' || coalesce(v_label, 'request') || ' was ' || NEW.status, v_note,
      request_page(v_type, false), NEW.id, v_name);
  END IF;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'request_decision_comment failed: %', SQLERRM;   -- never block the decision itself
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS request_decision_comment ON leave_requests;
CREATE TRIGGER request_decision_comment AFTER UPDATE OF status ON leave_requests
  FOR EACH ROW EXECUTE FUNCTION request_decision_comment('leave');
DROP TRIGGER IF EXISTS request_decision_comment ON attendance_corrections;
CREATE TRIGGER request_decision_comment AFTER UPDATE OF status ON attendance_corrections
  FOR EACH ROW EXECUTE FUNCTION request_decision_comment('correction');
DROP TRIGGER IF EXISTS request_decision_comment ON shift_changes;
CREATE TRIGGER request_decision_comment AFTER UPDATE OF status ON shift_changes
  FOR EACH ROW EXECUTE FUNCTION request_decision_comment('shift_change');
DROP TRIGGER IF EXISTS request_decision_comment ON permission_requests;
CREATE TRIGGER request_decision_comment AFTER UPDATE OF status ON permission_requests
  FOR EACH ROW EXECUTE FUNCTION request_decision_comment('permission');

-- ── Notes already given: copy them into the threads (once) ──

INSERT INTO request_comments (request_type, request_id, employee_id, author_id, author_name, by_admin, internal, decision, body, created_at)
SELECT t.request_type, t.id, t.employee_id, t.reviewed_by, coalesce(e.full_name, 'Admin'), true, false, t.status, t.admin_note,
       coalesce(t.reviewed_at, now())
FROM (
  SELECT 'correction' AS request_type, id, employee_id, reviewed_by, reviewed_at, status, admin_note FROM attendance_corrections
  UNION ALL SELECT 'shift_change', id, employee_id, reviewed_by, reviewed_at, status, admin_note FROM shift_changes
  UNION ALL SELECT 'permission', id, employee_id, reviewed_by, reviewed_at, status, admin_note FROM permission_requests
) t
LEFT JOIN employees e ON e.id = t.reviewed_by
WHERE t.status IN ('approved', 'rejected') AND nullif(btrim(coalesce(t.admin_note, '')), '') IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM request_comments c WHERE c.request_type = t.request_type AND c.request_id = t.id AND c.decision IS NOT NULL);

-- ── Push: employee alerts open their page too ───────────────

CREATE OR REPLACE FUNCTION claim_announcement_pushes()
RETURNS TABLE (
  kind text, announcement_id uuid, employee_id uuid, title text, body text, link_url text,
  event_at timestamptz, remind_minutes int, sender_name text, endpoint text, p256dh text, auth text,
  app_path text
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH claimed AS (
    UPDATE announcement_recipients r SET push_sent_at = now()
    FROM announcements a
    WHERE a.id = r.announcement_id AND a.cancelled_at IS NULL
      AND a.send_at <= now() AND a.send_at > now() - interval '1 day'
      AND r.push_sent_at IS NULL AND r.seen_at IS NULL
      AND EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    RETURNING r.announcement_id AS aid, r.employee_id AS eid
  )
  SELECT CASE WHEN a.kind = 'announcement' THEN 'message' ELSE 'alert' END, a.id, c.eid, a.title, a.body,
         a.link_url, a.event_at, a.remind_minutes, a.sender_name, s.endpoint, s.p256dh, s.auth, a.app_path
  FROM claimed c JOIN announcements a ON a.id = c.aid JOIN push_subscriptions s ON s.employee_id = c.eid;

  RETURN QUERY
  WITH claimed AS (
    UPDATE announcement_recipients r SET reminder_push_sent_at = now()
    FROM announcements a
    WHERE a.id = r.announcement_id AND a.cancelled_at IS NULL AND a.send_at <= now()
      AND a.remind_minutes IS NOT NULL
      AND a.event_at - make_interval(mins => a.remind_minutes) <= now() AND a.event_at > now()
      AND r.reminder_push_sent_at IS NULL AND r.reminder_seen_at IS NULL
      AND EXISTS (SELECT 1 FROM push_subscriptions s WHERE s.employee_id = r.employee_id)
    RETURNING r.announcement_id AS aid, r.employee_id AS eid
  )
  SELECT 'reminder'::text, a.id, c.eid, a.title, a.body, a.link_url, a.event_at, a.remind_minutes, a.sender_name,
         s.endpoint, s.p256dh, s.auth, a.app_path
  FROM claimed c JOIN announcements a ON a.id = c.aid JOIN push_subscriptions s ON s.employee_id = c.eid;
END $$;

REVOKE EXECUTE ON FUNCTION claim_announcement_pushes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION claim_announcement_pushes() TO service_role;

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

-- ============================================================
-- Sproutbien — Each employee's working days in the week
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • work_days: the weekdays they work, 1 = Monday … 6 = Saturday.
--     Default Monday–Saturday. Sunday stays everyone's weekly holiday.
--   • saturdays_off: which Saturdays of the month they have off, 1–5
--     (e.g. {2} = 2nd Saturday off, {2,4} = 2nd and 4th). Only used
--     while Saturday is one of their working days.
--   • A weekly off day counts like a holiday for that employee:
--     is_holiday_for() now includes it, so leave on that day isn't
--     counted or taken from the balance, and no-check-in there isn't an
--     absent / Loss of Pay day (absent_days()).
--   • Changing someone's days recounts their leave from the start of
--     this month (earlier months, already paid, are left alone).
-- ============================================================

ALTER TABLE employees
  ADD COLUMN IF NOT EXISTS work_days     smallint[] NOT NULL DEFAULT '{1,2,3,4,5,6}',
  ADD COLUMN IF NOT EXISTS saturdays_off smallint[] NOT NULL DEFAULT '{}';

ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_work_days_check;
ALTER TABLE employees ADD CONSTRAINT employees_work_days_check
  CHECK (cardinality(work_days) > 0 AND work_days <@ '{1,2,3,4,5,6}'::smallint[]);

ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_saturdays_off_check;
ALTER TABLE employees ADD CONSTRAINT employees_saturdays_off_check
  CHECK (saturdays_off <@ '{1,2,3,4,5}'::smallint[]);

-- Is this date one of the employee's weekly days off (other than Sunday)?
-- Mirrors isWeeklyOff() in src/lib/calendar.ts.
CREATE OR REPLACE FUNCTION is_weekly_off(p_employee uuid, p_date date)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM employees e
    WHERE e.id = p_employee
      AND extract(dow FROM p_date) <> 0
      AND (
        NOT (extract(dow FROM p_date)::smallint = ANY (e.work_days))
        OR (extract(dow FROM p_date) = 6
            AND ((extract(day FROM p_date)::int - 1) / 7 + 1)::smallint = ANY (e.saturdays_off))
      ))
$$;

REVOKE EXECUTE ON FUNCTION is_weekly_off(uuid, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION is_weekly_off(uuid, date) TO authenticated;

-- Holidays for an employee now include their weekly days off.
-- Used by leave counting, monthly leave limits and absent days (migrations 027, 043).
CREATE OR REPLACE FUNCTION is_holiday_for(p_employee uuid, p_date date)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public_holidays h WHERE h.date = p_date)
      OR choice_holiday_on(p_employee, p_date)
      OR is_weekly_off(p_employee, p_date)
$$;

-- Working days changed: recount their pending / approved leave from this month on
CREATE OR REPLACE FUNCTION recount_leave_for_work_days()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM recount_leave_between(
    date_trunc('month', (now() AT TIME ZONE 'Asia/Kolkata'))::date,
    '9999-12-31'::date,
    NEW.id);
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS employees_recount_leave_work_days ON employees;
CREATE TRIGGER employees_recount_leave_work_days
  AFTER UPDATE OF work_days, saturdays_off ON employees
  FOR EACH ROW
  WHEN (OLD.work_days IS DISTINCT FROM NEW.work_days OR OLD.saturdays_off IS DISTINCT FROM NEW.saturdays_off)
  EXECUTE FUNCTION recount_leave_for_work_days();
