import { Navigate } from 'react-router-dom'
import AppLayout from '../components/AppLayout'
import SendAnnouncements from '../components/announcements/SendAnnouncements'
import { useAuth } from '../contexts/AuthContext'

/** Send page for employees an admin allowed to send announcements (admins use /admin/announcements). */
export default function AnnouncementsPage() {
  const { employee } = useAuth()
  if (employee?.role === 'admin') return <Navigate to="/admin/announcements" replace />
  if (!employee?.can_announce) return <Navigate to="/dashboard" replace />
  return (
    <AppLayout wide>
      <div className="sb-container" style={{ paddingTop: 24, paddingBottom: 40 }}>
        <SendAnnouncements />
      </div>
    </AppLayout>
  )
}
