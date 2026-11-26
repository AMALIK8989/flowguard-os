# FLOWGUARD

FLOWGUARD is a modular Business Operating System and developer platform.

## Prerequisites

- Python 3.12+
- Node.js 24+
- A Supabase project (hosted or local via Supabase CLI)
- Docker or Docker-compatible runtime for the Redis/application containers

## Local development

Copy `.env.example` to `.env`, then set the Supabase project URL, database connection string,
and keys. Keep `SUPABASE_SERVICE_ROLE_KEY` on the backend only; never add it to frontend
variables or bundles. For a local Supabase CLI stack, the database normally listens on port
`54322`; when the backend runs in Docker, use `host.docker.internal` instead of `127.0.0.1`.

Backend:

```powershell
cd backend
python -m venv .venv
. .\.venv\Scripts\Activate.ps1
pip install -e ".[dev]"
uvicorn app.main:app --reload
```

Frontend:

```powershell
cd frontend
npm install
npm run dev
```

With Docker available:

```powershell
docker compose up --build
```

The compose stack runs the application and Redis; Supabase provides the database and Auth.
The migration is in `supabase/migrations/` and can be applied with the Supabase CLI or the
Supabase SQL Editor.

For local Supabase CLI development, run `supabase start` and `supabase db reset` from the
repository root after configuring the local database URL in `.env`.

## Architecture

- Public API: `/public/api/v1`
- Private API: `/api/v1`
- Platform experience: `/platform/*`
- Business experience: `/app/*`
- Backend health: `/health`
