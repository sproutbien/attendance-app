import { useEffect, useRef, useState } from 'react'
import { Navigate, useNavigate, useSearchParams } from 'react-router-dom'
import { Mail } from 'lucide-react'
import { supabase } from '../lib/supabase'
import { useAuth } from '../contexts/AuthContext'
import AuthShell, { PasswordField, SubmitButton } from '../components/AuthShell'
import { DEMO_ACCOUNTS, IS_DEMO, type DemoRole } from '../lib/demo'
import { friendlyError } from '../lib/errors'

type Mode = 'login' | 'forgot'

/** Set VITE_GOOGLE_SIGNIN=true once the Google provider is enabled in Supabase */
const GOOGLE_SIGNIN = import.meta.env.VITE_GOOGLE_SIGNIN === 'true' && !IS_DEMO

/** Supabase sends OAuth failures back in the query string or the hash */
function oauthErrorFromUrl(): string | null {
  const read = (s: string) => new URLSearchParams(s.replace(/^[?#]/, ''))
  const q = read(window.location.search)
  const h = read(window.location.hash)
  const code = q.get('error_code') ?? h.get('error_code')
  const desc = q.get('error_description') ?? h.get('error_description')
  if (!code && !desc && !q.get('error') && !h.get('error')) return null
  if (code === 'signup_disabled' || /signups? not allowed/i.test(desc ?? '')) {
    return 'There is no Sproutbien account for that Google address. Use the email your admin registered, or log in with your password.'
  }
  return desc ? friendlyError({ code, message: desc }) : 'Google sign-in didn’t finish. Please try again.'
}

function GoogleLogo() {
  return (
    <svg width="20" height="20" viewBox="0 0 48 48" aria-hidden="true">
      <path fill="#FFC107" d="M43.6 20.5H42V20H24v8h11.3C33.7 32.7 29.2 36 24 36c-6.6 0-12-5.4-12-12s5.4-12 12-12c3.1 0 5.8 1.2 7.9 3.1l5.7-5.7C34 6.1 29.3 4 24 4 12.9 4 4 12.9 4 24s8.9 20 20 20 20-8.9 20-20c0-1.3-.1-2.4-.4-3.5z" />
      <path fill="#FF3D00" d="M6.3 14.7l6.6 4.8C14.7 15.1 19 12 24 12c3.1 0 5.8 1.2 7.9 3.1l5.7-5.7C34 6.1 29.3 4 24 4 16.3 4 9.7 8.3 6.3 14.7z" />
      <path fill="#4CAF50" d="M24 44c5.2 0 9.9-2 13.4-5.2l-6.2-5.2C29.2 35.1 26.7 36 24 36c-5.2 0-9.6-3.3-11.3-8l-6.5 5C9.5 39.6 16.2 44 24 44z" />
      <path fill="#1976D2" d="M43.6 20.5H42V20H24v8h11.3c-.8 2.2-2.2 4.2-4.1 5.6l6.2 5.2C37 39.2 44 34 44 24c0-1.3-.1-2.4-.4-3.5z" />
    </svg>
  )
}

export default function LoginPage() {
  const { session, loading } = useAuth()
  const navigate = useNavigate()
  const [mode, setMode] = useState<Mode>('login')
  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [error, setError] = useState<string | null>(() => (GOOGLE_SIGNIN ? oauthErrorFromUrl() : null))
  const [notice, setNotice] = useState<string | null>(null)
  const [submitting, setSubmitting] = useState(false)
  const [params] = useSearchParams()
  const autoLogin = useRef(false)

  // Demo: the landing page links to /login?as=admin or ?as=employee
  useEffect(() => {
    const as = params.get('as')
    if (!IS_DEMO || loading || session || autoLogin.current) return
    if (as === 'admin' || as === 'employee') {
      autoLogin.current = true
      void demoLogin(as)
    }
  }, [loading, session])  // eslint-disable-line react-hooks/exhaustive-deps

  if (!loading && session) return <Navigate to="/dashboard" replace />

  async function demoLogin(role: DemoRole) {
    const acc = DEMO_ACCOUNTS[role]
    setEmail(acc.email)
    setPassword(acc.password)
    setError(null)
    setSubmitting(true)
    const { error } = await supabase.auth.signInWithPassword({ email: acc.email, password: acc.password })
    if (error) {
      setError(friendlyError(error))
      setSubmitting(false)
    } else {
      navigate(role === 'admin' ? '/admin/attendance' : '/dashboard', { replace: true })
    }
  }

  function switchMode(next: Mode) {
    setMode(next)
    setError(null)
    setNotice(null)
  }

  async function handleLogin(e: React.FormEvent) {
    e.preventDefault()
    setError(null)
    setSubmitting(true)
    const { error } = await supabase.auth.signInWithPassword({ email, password })
    if (error) {
      setError(friendlyError(error))
      setSubmitting(false)
    } else {
      navigate('/dashboard', { replace: true })
    }
  }

  async function handleGoogle() {
    setError(null)
    setSubmitting(true)
    // Comes back to /login; the session is picked up from the URL and the
    // redirect above sends the user on to the dashboard
    const { error } = await supabase.auth.signInWithOAuth({
      provider: 'google',
      options: {
        redirectTo: `${window.location.origin}${import.meta.env.BASE_URL}login`,
        queryParams: { prompt: 'select_account' },
      },
    })
    if (error) {
      setError(friendlyError(error))
      setSubmitting(false)
    }
  }

  async function handleForgot(e: React.FormEvent) {
    e.preventDefault()
    setError(null)
    setNotice(null)
    setSubmitting(true)
    const { error } = await supabase.auth.resetPasswordForEmail(email, {
      redirectTo: `${window.location.origin}${import.meta.env.BASE_URL}reset-password`,
    })
    setSubmitting(false)
    if (error) setError(friendlyError(error))
    else setNotice(`If an account exists for ${email}, a password reset link is on its way. Check your inbox.`)
  }

  const emailField = (
    <div className="auth-field">
      <Mail size={22} strokeWidth={1.75} />
      <input
        type="email"
        value={email}
        onChange={e => setEmail(e.target.value)}
        placeholder="Email Address"
        aria-label="Email Address"
        required
        autoComplete="email"
      />
    </div>
  )

  return (
    <AuthShell>
      {mode === 'login' ? (
        <form onSubmit={handleLogin}>
          {emailField}
          <PasswordField value={password} onChange={setPassword} autoComplete="current-password" />

          {IS_DEMO ? (
            <div className="auth-demo">
              <p className="auth-demo-title">Live demo · data resets every night</p>
              <div className="auth-demo-buttons">
                {(Object.keys(DEMO_ACCOUNTS) as DemoRole[]).map(role => (
                  <button key={role} type="button" className="auth-demo-btn" disabled={submitting} onClick={() => demoLogin(role)}>
                    <strong>Try as {DEMO_ACCOUNTS[role].label}</strong>
                    <span>{DEMO_ACCOUNTS[role].who}</span>
                  </button>
                ))}
              </div>
            </div>
          ) : (
            <div className="auth-row-end">
              <button type="button" className="auth-link" onClick={() => switchMode('forgot')}>
                Forgot Password?
              </button>
            </div>
          )}

          {error && <div className="auth-msg auth-msg--error">{error}</div>}

          <SubmitButton busy={submitting}>{submitting ? 'Logging in…' : 'Log In'}</SubmitButton>

          {GOOGLE_SIGNIN && (
            <>
              <div className="auth-divider"><span>or</span></div>
              <button type="button" className="auth-google" disabled={submitting} onClick={handleGoogle}>
                <GoogleLogo />
                Continue with Google
              </button>
            </>
          )}
        </form>
      ) : (
        <form onSubmit={handleForgot}>
          <h2 className="auth-heading">Reset your password</h2>
          <p className="auth-subheading">Enter your email and we'll send you a link to set a new password.</p>

          {emailField}

          {error && <div className="auth-msg auth-msg--error">{error}</div>}
          {notice && <div className="auth-msg auth-msg--success">{notice}</div>}

          <SubmitButton busy={submitting}>{submitting ? 'Sending…' : 'Send Reset Link'}</SubmitButton>

          <div className="auth-back">
            <button type="button" className="auth-link" onClick={() => switchMode('login')}>
              ← Back to Log In
            </button>
          </div>
        </form>
      )}
    </AuthShell>
  )
}
