# Milestone 04 - Security Hardening and Core Business Workflows

## Objective

Establish measurable tenant security before expanding business features. Deliver tested organisation operations, project membership, document access metadata and audit history on top of verified authentication and RBAC boundaries.

## Track A - Security assurance

| Control | Required evidence |
|---|---|
| Cross-organisation isolation | Concurrent and sequential denial tests for public and tenant rows |
| PostgreSQL privileges | Schema, table, sequence and function grants verified |
| Connection-pool isolation | Every tenant context is reset and re-established inside the transaction |
| RLS under application roles | `authenticated` and `service_role` policies exercised where Supabase permits |
| RBAC escalation | Members cannot grant permissions, change owners or access outside scope |
| Platform staff restrictions | Platform permissions come only from server-side assignments |
| Staff MFA | Internal staff require `aal2` and a verified MFA-backed Supabase session |
| Audit verification | Success, denial and administrative mutations produce attributable audit events |

## Track B - Core workflows

- Organisation settings and profile
- Member invitation and onboarding
- Member management and role assignment
- Projects and project membership
- Document metadata and permission-aware access
- Organisation and project activity history

## Pool isolation invariant

A physical SQLAlchemy connection has no tenant identity after it is returned to the pool.

1. Reset pooled connections on rollback.
2. Begin an explicit transaction.
3. Resolve organisation and schema from `public.organisations` plus active membership.
4. Set request subject and tenant schema as transaction-local configuration.
5. Set `search_path` only to the resolved tenant schema and `public`.
6. Never accept or execute a browser-provided schema name.
7. End the transaction before returning the connection to the pool.

The concurrent-pool test must run multiple requests for Organisation A and Organisation B and prove that neither response contains the other's organisation ID or tenant data.

## MFA invariant

Supabase remains the MFA authority. FLOWGUARD reads the verified JWT assurance-level claim (`aal`) and requires `aal2` for internal staff operations. FLOWGUARD never implements or stores MFA secrets.

## Implementation stages

1. Tenant pool and privilege hardening
2. Security audit event ledger
3. Organisation settings and membership APIs
4. Project and project-membership APIs
5. Document access metadata
6. Activity history

Status follows only live, measured evidence. Unit tests alone do not prove RLS or migration behaviour.
