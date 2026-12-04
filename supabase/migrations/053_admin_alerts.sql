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
