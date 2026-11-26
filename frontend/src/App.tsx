import { useEffect, useState, type FormEvent } from 'react'
import { BrowserRouter, Link, Navigate, Route, Routes } from 'react-router-dom'
import type { Session } from '@supabase/supabase-js'
import { Button } from '@astryxdesign/core/Button'
import { Card } from '@astryxdesign/core/Card'
import { Heading } from '@astryxdesign/core/Heading'
import { Stack } from '@astryxdesign/core/Stack'
import { Text } from '@astryxdesign/core/Text'
import { supabase } from './lib/supabase'

type Organisation = {
  organisation_id: string
  name: string
  slug: string
  status: string
  membership_status: string
}

const apiBaseUrl = (import.meta.env.VITE_API_BASE_URL as string | undefined)
  ?? 'http://localhost:8000'

function AuthShell({ title, environment }: { title: string; environment: 'Platform' | 'Business' }) {
  const [session, setSession] = useState<Session | null>(null)
  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [organisationName, setOrganisationName] = useState('')
  const [organisations, setOrganisations] = useState<Organisation[]>([])
  const [error, setError] = useState('')

  useEffect(() => {
    if (!supabase) return

    supabase.auth.getSession().then(({ data }) => setSession(data.session))
    const { data } = supabase.auth.onAuthStateChange((_event, nextSession) => {
      setSession(nextSession)
    })
    return () => data.subscription.unsubscribe()
  }, [])

  useEffect(() => {
    if (!session) {
      setOrganisations([])
      return
    }
    void fetch(`${apiBaseUrl}/api/v1/organisations`, {
      headers: { Authorization: `Bearer ${session.access_token}` },
    })
      .then(async (response) => {
        if (!response.ok) throw new Error('Unable to load organisations')
        setOrganisations(await response.json() as Organisation[])
      })
      .catch((cause: unknown) => setError(cause instanceof Error ? cause.message : 'Unable to load organisations'))
  }, [session])

  async function signIn(event: FormEvent) {
    event.preventDefault()
    setError('')
    if (!supabase) {
      setError('Supabase browser configuration is missing')
      return
    }
    const { error: authError } = await supabase.auth.signInWithPassword({ email, password })
    if (authError) setError(authError.message)
  }

  async function createOrganisation(event: FormEvent) {
    event.preventDefault()
    setError('')
    if (!session) return
    const response = await fetch(`${apiBaseUrl}/api/v1/organisations`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${session.access_token}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ name: organisationName }),
    })
    if (!response.ok) {
      setError(await response.text())
      return
    }
    setOrganisationName('')
    const listResponse = await fetch(`${apiBaseUrl}/api/v1/organisations`, {
      headers: { Authorization: `Bearer ${session.access_token}` },
    })
    if (listResponse.ok) setOrganisations(await listResponse.json() as Organisation[])
  }

  async function signOut() {
    await supabase?.auth.signOut()
  }

  return (
    <main>
      <Stack direction="vertical" gap={8}>
        <header>
          <Stack direction="horizontal" gap={3} hAlign="between" vAlign="center">
            <Heading level={2}>FLOWGUARD</Heading>
            <nav aria-label="Application environments">
              <Stack direction="horizontal" gap={2}>
                <Link to="/platform"><Button label="Platform" variant="secondary" /></Link>
                <Link to="/app"><Button label="Workspace" variant="secondary" /></Link>
                {session && <Button label="Sign out" variant="secondary" onClick={signOut} />}
              </Stack>
            </nav>
          </Stack>
        </header>
        <Card>
          <Stack direction="vertical" gap={3} hAlign="start">
            <Text type="supporting">{environment} environment</Text>
            <Heading level={1}>{title}</Heading>
            {!session ? (
              <form onSubmit={signIn}>
                <Stack direction="vertical" gap={3}>
                  <label>
                    Email
                    <input type="email" value={email} onChange={(event) => setEmail(event.target.value)} required />
                  </label>
                  <label>
                    Password
                    <input type="password" value={password} onChange={(event) => setPassword(event.target.value)} required />
                  </label>
                  <Button label="Sign in" type="submit" />
                </Stack>
              </form>
            ) : (
              <Stack direction="vertical" gap={4}>
                <Text>Signed in: {session.user.email}</Text>
                {environment === 'Business' && (
                  <form onSubmit={createOrganisation}>
                    <Stack direction="horizontal" gap={2}>
                      <input
                        aria-label="Organisation name"
                        value={organisationName}
                        onChange={(event) => setOrganisationName(event.target.value)}
                        placeholder="Organisation name"
                        required
                      />
                      <Button label="Create organisation" type="submit" />
                    </Stack>
                  </form>
                )}
                {organisations.map((organisation) => (
                  <Text key={organisation.organisation_id}>
                    {organisation.name} ({organisation.status})
                  </Text>
                ))}
              </Stack>
            )}
            {error && <Text type="supporting">{error}</Text>}
          </Stack>
        </Card>
      </Stack>
    </main>
  )
}

function App() {
  return (
    <BrowserRouter>
      <Routes>
        <Route path="/" element={<Navigate to="/app" replace />} />
        <Route path="/platform" element={<AuthShell title="Platform Control Centre" environment="Platform" />} />
        <Route path="/app" element={<AuthShell title="Business Workspace" environment="Business" />} />
        <Route path="/platform/*" element={<AuthShell title="Platform Control Centre" environment="Platform" />} />
        <Route path="/app/*" element={<AuthShell title="Business Workspace" environment="Business" />} />
        <Route path="*" element={<Navigate to="/app" replace />} />
      </Routes>
    </BrowserRouter>
  )
}

export default App
