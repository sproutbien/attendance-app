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
