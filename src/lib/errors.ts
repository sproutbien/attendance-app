// Turns technical errors (database, login, file storage, network) into plain English that
// tells people what went wrong and what to do next. Messages the app or the database
// already words for people (e.g. "You've already checked in today") pass through unchanged.

type AnyError = { message?: unknown; code?: unknown; details?: unknown; hint?: unknown; status?: unknown; name?: unknown; statusCode?: unknown; error?: unknown }

const TRY_AGAIN = 'Please try again. If it keeps happening, tell your admin.'
const SETUP = 'This part of the app isn’t fully set up yet (the database needs an update). Please tell your admin.'
const SIGN_IN_AGAIN = 'Your login has expired. Please log out, log in again, and retry.'
const NO_PERMISSION = 'You don’t have permission to do this. If you think you should, ask your admin.'

/** Duplicate entries, by the database rule that was broken */
const DUPLICATES: [RegExp, string][] = [
  [/users_email|employees_email|email_exists|user_already_exists|already (been )?registered|\(email\)/i,
    'An employee with this email address already exists. Use a different email address. ' +
    '(If they were deleted earlier, open the Bin on the Employees page and restore them, or delete them permanently first.)'],
  [/employee_code/i, 'That employee ID is already used by someone else. Choose a different ID, or leave it blank to get the next number.'],
  [/attendance_records_employee_id_date/i, 'There’s already an attendance entry for this person on that day.'],
  [/attendance_corrections_one_pending/i, 'You already have a correction request waiting for this day. Wait for your admin to review it.'],
  [/shifts_one_default/i, 'Only one shift can be the default. Untick “default” on the other shift first.'],
  [/shifts_name/i, 'A shift with this name already exists. Choose a different name.'],
  [/employee_options/i, 'That name is already in the list.'],
  [/holiday_choice_dates/i, 'One of these dates is already used by another holiday choice. Pick different dates.'],
  [/public_holidays/i, 'There’s already a holiday on that date.'],
  [/shift_changes_one_open/i, 'There’s already a shift change for that day.'],
  [/permission_requests_one_open/i, 'There’s already a permission request for that day.'],
  [/celebration_wishes/i, 'You’ve already signed this card. Open it to change your message.'],
  [/celebrations_/i, 'There’s already a celebration for them on that day.'],
  [/mail_recipients/i, 'This person is already on the list for this email.'],
  [/ref_no/i, 'That offer reference number is already used.'],
  [/selfie_path/i, 'That selfie was already saved. Refresh the page.'],
]

/** Database rules on what a value may be */
const CHECKS: [RegExp, string][] = [
  [/employees_manager_not_self/i, 'An employee can’t be their own reporting manager.'],
  [/employees_date_of_birth/i, 'The date of birth doesn’t look right. Check the year.'],
  [/employees_status/i, 'That employee status isn’t one of the allowed choices.'],
  [/shifts_times_in_order/i, 'The shift times are in the wrong order. Start must come before “late after”, then “half day after”, then end.'],
  [/leave_requests_reason_or_voice/i, 'Add a reason for the leave, either typed or as a voice note.'],
  [/leave_requests_half_day/i, 'A half day must be a single day, either morning or afternoon.'],
  [/voice_note_length/i, 'The voice note is too long. Please record a shorter one.'],
  [/reason_length|note_length/i, 'The note is too long. Please shorten it.'],
  [/holiday_choices_opens_before_deadline/i, 'Choosing must open on or before the last day to choose.'],
  [/own_folder|_owner/i, 'That file doesn’t belong to this person. Please upload it again.'],
]

/** Messages written in the database that are still too technical */
const REWORDS: [RegExp, string | ((m: RegExpExecArray) => string)][] = [
  [/^not allowed\.?$/i, NO_PERMISSION],
  [/^permission denied(:|\.|$)/i, NO_PERMISSION],
  [/^only admins can (.+?)\.?$/i, 'Only an admin can do this.'],
  [/^invalid photo path/i, 'The photo didn’t upload properly. Please choose it again.'],
  [/^(unknown (cancel option|request type|action)|bad request)\.?$/i, 'Something went wrong with this request. Refresh the page and try again.'],
  [/^not found\.?$/i, 'We couldn’t find that. It may have been deleted. Refresh the page and try again.'],
  [/^unknown fields?: (.+)$/i, m => `The message uses ${m[1]}, which the app doesn’t recognise. Check the spelling, or pick a field from the list.`],
  [/^([a-z][a-z ]*) not found\.?$/i, m => `We couldn’t find that ${m[1].toLowerCase()}. It may have been deleted. Refresh the page and try again.`],
]

/** Columns, for "please fill in …" */
const FIELD_NAMES: Record<string, string> = {
  full_name: 'the full name', email: 'the email address', role: 'the role', date: 'the date',
  start_date: 'the start date', end_date: 'the end date', leave_type: 'the leave type', reason: 'the reason',
  name: 'the name', start_time: 'the start time', end_time: 'the end time', check_in: 'the check-in time',
  monthly_salary: 'the monthly salary', joining_date: 'the joining date', subject: 'the subject', body: 'the message',
}

function str(v: unknown): string { return typeof v === 'string' ? v : '' }

function lookup(list: [RegExp, string][], text: string): string | null {
  for (const [re, msg] of list) if (re.test(text)) return msg
  return null
}

/** A plain-English message for any error the app can run into. */
export function friendlyError(err: unknown): string {
  if (err == null || err === '') return TRY_AGAIN
  const e: AnyError = typeof err === 'object' ? err as AnyError : { message: String(err) }
  const msg = str(e.message) || str(e.error) || (typeof err === 'string' ? err : '')
  const code = str(e.code)
  const all = `${code} ${msg} ${str(e.details)} ${str(e.hint)}`
  const status = Number(e.status ?? e.statusCode) || 0

  // ── Connection ──
  if (/failed to fetch|networkerror|load failed|network request failed|fetch failed|err_internet/i.test(msg))
    return 'We couldn’t reach the server. Check your internet connection and try again.'
  if (/failed to send a request to the edge function/i.test(msg))
    return 'The email/notification service couldn’t be reached. It may not be set up yet. Please tell your admin.'
  if (/edge function returned a non-2xx/i.test(msg))
    return 'The email/notification service ran into a problem. ' + TRY_AGAIN
  if (/timeout|timed out|statement_timeout|57014/i.test(all))
    return 'That took too long to finish. Please try again in a moment.'

  // ── Login ──
  if (/jwt expired|invalid jwt|refresh_token|session_not_found|session_expired|bad_jwt/i.test(all)) return SIGN_IN_AGAIN
  if (/auth session missing/i.test(msg))
    return 'This link has expired or was already used. Go to the login page, press “Forgot password” and ask for a new one.'
  if (/invalid_credentials|invalid login credentials/i.test(all))
    return 'The email or password is wrong. Check them and try again, or use “Forgot password”.'
  if (/email_not_confirmed|email not confirmed/i.test(all))
    return 'This email address hasn’t been confirmed yet. Please ask your admin to check your account.'
  if (/user_banned|user is banned/i.test(all))
    return 'Your account is switched off, so you can’t log in. Please contact your admin.'
  if (/signup_disabled|signups? not allowed/i.test(all))
    return 'There is no account for this email address. Ask your admin to add you, or use the email address they registered.'
  if (/otp_expired|link is invalid or has expired|token has expired/i.test(all))
    return 'This link has expired. Please ask for a new one.'
  if (/over_email_send_rate_limit|email rate limit/i.test(all))
    return 'Too many emails were sent in a short time. Please wait a few minutes and try again.'
  if (/rate limit|over_request_rate_limit|too many requests/i.test(all) || status === 429)
    return 'Too many attempts in a short time. Please wait a minute and try again.'
  if (/same_password|should be different from the old/i.test(all))
    return 'Choose a password that’s different from your current one.'
  if (/weak_password|password should (be|contain)|password is too (short|weak)/i.test(all))
    return 'That password is too weak. Use at least 8 characters, mixing letters and numbers.'

  // ── Files ──
  if (/payload too large|exceeded the maximum allowed size|entity too large/i.test(all) || status === 413)
    return 'This file is too big. Please choose a smaller file (a photo or a PDF under 5 MB works best).'
  if (/mime type|invalid_mime_type/i.test(all))
    return 'This type of file isn’t accepted here. Please use a PDF or a photo (JPG or PNG).'
  if (/the resource already exists|duplicate/i.test(msg) && !/key value/i.test(msg))
    return 'A file with this name is already there. Rename the file and try again.'
  if (/bucket not found/i.test(msg)) return SETUP
  if (/object not found/i.test(msg)) return 'The file couldn’t be found. It may have been removed.'

  // ── Database ──
  if (code === '23505' || /duplicate key value|already exists/i.test(msg))
    return lookup(DUPLICATES, all) ?? 'This already exists, so it can’t be added again. Check the list for a duplicate.'
  if (code === '23503' || /foreign key/i.test(msg))
    return /still referenced|update or delete/i.test(msg)
      ? 'This can’t be deleted because other records still use it. Remove or change those first.'
      : 'Something this refers to no longer exists. Refresh the page and try again.'
  if (code === '23502' || /null value in column/i.test(msg)) {
    const col = /column "([^"]+)"/.exec(msg)?.[1]
    return col ? `Please fill in ${FIELD_NAMES[col] ?? `the “${col.replace(/_/g, ' ')}” field`}.` : 'Please fill in all the required fields.'
  }
  if (code === '23514' || /violates check constraint/i.test(msg))
    return lookup(CHECKS, all) ?? 'One of the values isn’t allowed. Please check the form and try again.'
  if (code === '22001' || /value too long/i.test(msg)) return 'One of the entries is too long. Please shorten it.'
  if (code === '22003' || /out of range/i.test(msg)) return 'One of the numbers is too large.'
  if (/^22(P02|007|008|023)$/.test(code) || /invalid input syntax|invalid input value|date\/time field value/i.test(msg))
    return 'One of the entries isn’t in the right format (for example a date, time or number). Please check the form.'
  if (code === '42501' || /row-level security|permission denied for/i.test(msg)) return NO_PERMISSION
  if (/^(PGRST202|PGRST205|42883|42P01|42703)$/.test(code) || /schema cache|does not exist/i.test(msg)) return SETUP
  if (code === 'PGRST116' || /JSON object requested/i.test(msg))
    return 'We couldn’t find that record. It may have been deleted. Refresh the page and try again.'
  if (/^PGRST/.test(code) || /^(08|53|XX)/.test(code)) return 'Something went wrong on the server. ' + TRY_AGAIN

  // Already written for people
  for (const [re, out] of REWORDS) {
    const m = re.exec(msg.trim())
    if (m) return typeof out === 'string' ? out : out(m)
  }
  if (msg) return msg
  return 'Something went wrong. ' + TRY_AGAIN
}

/** friendlyError, or null when there's no error (for `return errorText(error)` style results). */
export function errorText(err: unknown): string | null {
  return err ? friendlyError(err) : null
}
