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
