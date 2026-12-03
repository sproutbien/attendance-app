# Announcements: setup

Admins open **Announcements** in the admin menu. They write a short message (for example "Team meeting at 3 PM" with
the meeting link), pick everyone, a department or chosen people, and send it now or at a set time. They can also add
the meeting time and a reminder ("10 minutes before").

- **App open:** a pop-up with a chime and a **Join meeting** button. It stays until the person taps **Got it**.
- **App closed:** a phone or desktop notification, once the person has turned notifications on for that device
  (Dashboard → Messages, or My profile → Notifications).
- The sender sees **Seen by X of Y**, who hasn't seen it, and who has no phone alerts. Messages can be withdrawn,
  and scheduled ones cancelled.
- Admins can let other people send too. Open the employee → Edit → tick **Can send announcements**. They get an
  **Announcements** item in their menu.

The in-app pop-up only needs step 1. Phone notifications need steps 2 to 4.

## 1. Database

In Supabase → SQL Editor, run `supabase/migrations/051_announcements.sql`. Run it **before** pushing the app code,
because the employee form saves the new "Can send announcements" setting.

## 2. Keys for phone notifications (VAPID)

On your computer, in a terminal:

```
npx web-push generate-vapid-keys
```

It prints a **Public Key** and a **Private Key**. In Supabase → **Edge Functions → Secrets**, add:

| Name | Value |
|---|---|
| `VAPID_PUBLIC_KEY` | the Public Key |
| `VAPID_PRIVATE_KEY` | the Private Key (keep it secret) |
| `VAPID_SUBJECT` | `mailto:` + an email the push services can contact, e.g. `mailto:info@sproutbien.com` |

Keep the same keys from then on. New keys mean everyone has to turn notifications on again.

## 3. Deploy the function

**Edge Functions → Deploy a new function → Via Editor**. Name it exactly `announce-push`, replace the editor
contents with `supabase/functions/announce-push/index.ts`, and click **Deploy**.
Then open the function's settings and turn **Verify JWT OFF**, because the every-minute job calls it without a login.
That's safe: the function only sends notifications that are already due, and each one only once.

## 4. Every-minute job (scheduled messages and reminders)

Messages sent "now" go out immediately. Scheduled ones and reminders are sent by a job that runs every minute and only
calls the function when something is due. In the SQL Editor (change the project address for the demo project):

```sql
CREATE EXTENSION IF NOT EXISTS pg_net;

SELECT cron.unschedule('announcement-pushes')
WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'announcement-pushes');

SELECT cron.schedule('announcement-pushes', '* * * * *', $$
  SELECT net.http_post(
    url     := 'https://tfjkvaebeocstmgxyvom.supabase.co/functions/v1/announce-push',
    body    := '{}'::jsonb,
    headers := '{"Content-Type": "application/json"}'::jsonb
  )
  WHERE public.announcement_pushes_due();
$$);
```

## Test it

1. On your phone, open People Desk and tap **Turn on** (Dashboard → Messages, or My profile → Notifications).
   You should get a test notification straight away.
2. As an admin, send yourself a message. With the app open, the pop-up and chime appear within a few seconds.
   With the app closed, a notification arrives.
3. Send one with a meeting time 15 minutes ahead and a 10-minute reminder. The reminder arrives about 5 minutes later.

## Good to know

- **iPhone / iPad:** notifications only work from the Home Screen app (iOS 16.4 or later). In Safari, tap Share →
  **Add to Home Screen**, open People Desk from the new icon, then turn notifications on. The app shows these steps itself.
- **Sound:** a notification uses the phone's normal notification sound. Websites can't choose their own. The chime
  plays in the app. A browser only allows sound after the person has tapped or clicked on the page once.
- A message older than a day no longer pops up or sends a notification. It just stays in the Messages list for 30 days.
- The demo site has notifications switched off; the pop-up still works there.
