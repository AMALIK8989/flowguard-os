# FLOWGUARD Agent Instructions

## Architecture authority

The downloaded master prompt is the architectural constitution. Reconcile changes against
its Version 4.0 foundation and later precedence notes.

## Repository boundaries

- `backend/`: FastAPI modular-monolith backend.
- `frontend/`: React, TypeScript and Vite client.
- `docs/`: architecture decisions and implementation status.
- `deploy/`: deployment configuration.

## Security rules

- Never trust browser-provided organisation, project, role or permission claims.
- Do not expose provider, database or API credentials to browser code or logs.
- Enforce organisation and project context in every data and AI access path.
- Public API `/public/api/v1` and private API `/api/v1` must remain independently governed.
- Plugin code must use injected platform interfaces and must not access raw infrastructure.

## Frontend rules

- Use Astryx components and its neutral theme foundation.
- Read component and block documentation through `npx astryx <command>`.
- Preserve separate Platform Control Centre and Business Workspace route shells.
- Do not introduce Tailwind or another competing styling system.
- Run `npm run build`, `npm run lint`, and `npm test` before completion.

## Backend rules

- Keep modular package boundaries and typed contracts.
- Add Pydantic schemas for external and inter-module contracts.
- Use PostgreSQL as the source of truth and Alembic for migrations.
- Use Celery and Redis for durable background work.
- Use Qdrant Cloud only for vectors and retrieval metadata.
- Run `pytest`, `ruff check app tests`, and the relevant migration checks.

## Definition of done

Use NOT STARTED, IN PROGRESS, IMPLEMENTED, TESTED, VERIFIED, or BLOCKED explicitly.
Do not describe mock responses or generated migrations as verified integrations.
