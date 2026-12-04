import { supabase } from './supabase'

/**
 * Employee ids that are also superadmin logins (migration 052). They work from
 * the admin panel and never check in, so attendance views leave them out.
 * Empty when the function isn't there yet, so nothing changes before 052 is run.
 */
export async function fetchSuperadminIds(): Promise<Set<string>> {
  const { data, error } = await supabase.rpc('superadmin_ids')
  if (error || !Array.isArray(data)) return new Set()
  return new Set(data as string[])
}
