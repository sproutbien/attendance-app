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
