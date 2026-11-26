import { render, screen } from '@testing-library/react'
import { describe, expect, it } from 'vitest'
import '@testing-library/jest-dom/vitest'
import App from './App'

describe('FLOWGUARD shells', () => {
  it('renders the business workspace shell', () => {
    window.history.pushState({}, '', '/app')
    render(
      <App />,
    )

    expect(screen.getByRole('heading', { name: 'Business Workspace' })).toBeInTheDocument()
  })
})
