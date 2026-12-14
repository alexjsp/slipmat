import type { PublicAccess, PublicAccessInput } from '@slipmat/shared'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { useCallback } from 'react'
import { getJson, postJson, putJson } from './api'

const KEY = ['public-access']

/**
 * Whether guests outside the house can reach a party, for the host. Main-port
 * only: the guest port doesn't serve it, so nothing a guest loads may ask.
 */
export function usePublicAccess(enabled = true) {
  return useQuery({
    queryKey: KEY,
    queryFn: () => getJson<PublicAccess>('/api/public-access'),
    enabled,
  })
}

/** Change the public address, or check it again, and keep every reader up to date. */
export function usePublicAccessActions() {
  const client = useQueryClient()

  const recheck = useCallback(async () => {
    const next = await postJson<PublicAccess>('/api/public-access/check')
    client.setQueryData(KEY, next)
    return next
  }, [client])

  const save = useCallback(
    async (url: PublicAccessInput['url']) => {
      client.setQueryData(KEY, await putJson<PublicAccess>('/api/public-access', { url }))
      // The server starts checking the new address but answers before it has;
      // wait for the verdict rather than show "not checked".
      return recheck()
    },
    [client, recheck],
  )

  return { save, recheck }
}
