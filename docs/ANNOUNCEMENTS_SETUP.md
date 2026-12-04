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

## Admin alerts (migration 053)

Admins (and a superadmin who also has an employee record) get the same pop-up with a chime, and a phone notification,
whenever an employee:

- applies for leave, or cancels leave that was already approved
- asks for an attendance correction
- asks for a one-day shift change, or for permission (a few hours off)
- finishes all their onboarding steps, so their documents are ready to verify (migration 054)

and whenever a candidate accepts or declines an offer letter (migration 054).

The pop-up says **Needs your action**. **Review** opens the page it is about (Leave, Requests, the employee's profile or Hiring), and **Later** closes the pop-up.
Tapping the phone notification opens the right page directly. Once any admin approves or rejects the request, or the
employee withdraws it, the alert disappears for every admin.

Setup:

1. Run `supabase/migrations/053_admin_alerts.sql`, then `054_more_admin_alerts.sql`, in the SQL Editor (after 051).
2. Re-deploy `announce-push` with the new `supabase/functions/announce-push/index.ts`, so the phone notification
   opens the right page. Without it, alerts still arrive, but tapping one opens the admin home page.
3. Each admin turns on notifications on their phone from **Announcements** in the admin menu.

Phone notifications for alerts go out with the every-minute job (step 4), so they can take up to a minute. With the
app open, the pop-up shows within a few seconds.

## Comments on requests (migration 055)

Leave, attendance corrections, shift changes and permissions each have a **Comments** thread, on the admin pages and
on the employee's own Leave page and Dashboard.

- **Admins** can comment any time, before or while deciding. Each comment is either **Visible to employee** or an
  **Internal note**, which only admins see (it shows in amber).
- **Employees** see the thread and can reply while the request is pending. They never see internal notes.
- **Deciding:** each request has a "Note to the employee" box. It's optional when approving and **required when
  rejecting**. The note goes into the thread with an Approved / Rejected tag. Leave now has this box too.
- **Tags** show who the conversation is waiting on: *Waiting for employee* or *Employee replied* (admins), and
  *HR is waiting for your reply* (employee).
- **Notifications:** same pop-up, chime and phone notification as the alerts above.
  - Admin comment visible to the employee, or a decision with a note → the employee ("Update on your request").
  - Employee reply → every admin. It disappears once an admin replies or decides.
  Internal notes notify nobody.

Setup: run `supabase/migrations/055_request_comments.sql` (after 053 and 054). Notes already written on corrections,
shift changes and permissions are copied into their threads. Until 055 is run, employees keep seeing the old note.
