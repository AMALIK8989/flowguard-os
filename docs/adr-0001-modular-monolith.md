# ADR 0001: Start with a Modular Monolith

## Status

Accepted.

## Context

FLOWGUARD has multiple business domains, shared infrastructure, plugins, APIs and AI capabilities.
The initial team and deployment need are not sufficient to justify distributed microservices.

## Decision

Use one FastAPI application with explicit package boundaries and typed service contracts.
Keep public and private API exposure as separate routing and policy boundaries.

Use Supabase PostgreSQL for authoritative business data, a dedicated public schema plus opaque tenant
schemas, private Supabase Storage for originals, Qdrant Cloud for vectors and Redis/Celery for
background work.

## Consequences

- Bounded contexts can evolve without early network and operational cost.
- Modules must not access infrastructure or tenants outside approved interfaces.
- Extraction requires measured scale, ownership, fault-isolation or deployment evidence.
