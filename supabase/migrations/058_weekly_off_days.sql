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
