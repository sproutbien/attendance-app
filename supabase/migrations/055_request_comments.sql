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
