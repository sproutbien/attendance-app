-- ============================================================
-- Sproutbien — Sign in with Google
-- Run in: Supabase Dashboard → SQL Editor → New query
--
--   • Someone who signs in with Google never uses the temporary password the
--     admin set, so the "choose your own password" screen (migration 033)
--     shouldn't stop them. When a Google login is linked to an employee's
--     account, the flag clears itself.
--   • Google has confirmed they own the email address, which is what the
--     forced password change is there to establish.
--   • Done on the server (a trigger on auth.identities), so the app can't
--     clear the flag by itself.
-- ============================================================

CREATE OR REPLACE FUNCTION public.clear_password_flag_on_google_link()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.provider = 'google' THEN
    PERFORM set_config('sb.password_changed', 'on', true);
    UPDATE public.employees SET must_change_password = false
    WHERE id = NEW.user_id AND must_change_password;
    PERFORM set_config('sb.password_changed', 'off', true);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS clear_password_flag_on_google_link ON auth.identities;
CREATE TRIGGER clear_password_flag_on_google_link
  AFTER INSERT ON auth.identities
  FOR EACH ROW EXECUTE FUNCTION public.clear_password_flag_on_google_link();

-- Anyone who already linked Google before this ran
UPDATE employees e SET must_change_password = false
FROM auth.identities i
WHERE i.user_id = e.id AND i.provider = 'google' AND e.must_change_password;
