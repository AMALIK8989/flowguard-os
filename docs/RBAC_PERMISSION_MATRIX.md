# RBAC and Permission Matrix

## Status

Normative for FLOWGUARD authorization.

## Authorization model

Authorization is a union of:

- active organisation membership,
- an active role assignment,
- role permissions,
- assignment scope,
- organisation entitlements,
- resource scope.

Membership alone grants no private project or resource access.

## Core roles

| Role | Scope | Intended capabilities |
|---|---|---|
| Platform Administrator | platform | Platform-level administration and cross-organisation RBAC |
| Organisation Owner | organisation | Organisation administration, membership and RBAC |
| Organisation Administrator | organisation | Operational administration within delegated permissions |
| Team Lead | team | Team, project and resource permissions assigned to that team |
| Project Manager | project | Manage assigned projects and permitted project data |
| Member | project/resource | Read and perform explicitly granted work |
| Auditor | organisation/project/resource | Read-only audit and reporting permissions |

Roles are stored as data, not inferred from email, signup provider or browser claims.

## Permission families

| Domain | Canonical permissions |
|---|---|
| Organisation | `organisations.read`, `organisations.manage`, `organisation.settings.read`, `organisation.settings.manage` |
| Identity/RBAC | `memberships.read/manage`, `rbac.roles.read/manage`, `rbac.assignments.read/manage` |
| Teams | `teams.read`, `teams.manage` |
| Projects | `projects.read`, `projects.read_all`, `projects.create`, `projects.manage`, `projects.manage_all` |
| Tasks | `tasks.read`, `tasks.read_all`, `tasks.create`, `tasks.manage` |
| Commitments | `commitments.read`, `commitments.read_all`, `commitments.create`, `commitments.manage` |
| Risks | `risks.read`, `risks.read_all`, `risks.create`, `risks.manage` |
| Tickets | `tickets.read`, `tickets.read_all`, `tickets.create`, `tickets.manage`, `tickets.comment` |
| Knowledge/Documents | `knowledge.read`, `knowledge.manage`, `documents.read`, `documents.read_all`, `documents.manage` |
| Workflows/AI | `workflows.*`, `workflows.execute`, `ai.executions.read`, `ai.execute` |
| Integrations/Plugins | `integrations.*`, `plugins.*` |
| Scheduler/Jobs/Events | `schedules.*`, `jobs.read`, `events.read/write`, `notifications.*` |

The Supabase migration is authoritative for the complete permission catalogue.

## Scope rules

| Scope | Rule |
|---|---|
| Platform | A platform role and no organisation binding |
| Organisation | Active membership plus organisation-scoped role assignment |
| Team | Active team membership plus team-scoped role assignment |
| Project | Active membership plus project-scoped role assignment, unless an organisation-wide permission explicitly applies |
| Resource | Active membership plus resource-scoped role assignment |

Explicit `*.read_all` and `*.manage_all` permissions are the only organisation-wide project-data exceptions.

## Enforcement

- Public RLS uses `auth.uid()` and `public.has_permission(...)`.
- FastAPI uses a typed permission dependency backed by the same database helper.
- Tenant RLS uses `tenant_template.can_access(...)` cloned into each tenant schema.
- Deny-by-default is required: no matching policy or permission means no access.
- API 401 means unauthenticated; 403 means authenticated but forbidden.
- Organization and project identifiers in browser requests never override database assignment scope.

## Prohibited shortcuts

- Inferring administrator status from an environment or domain.
- Accepting a role or permission field in a request body.
- Using `service_role` for user-scoped reads.
- Returning a different tenant's row from a cross-tenant search.
- Granting project access solely through organisation membership.
- Exposing raw tenant schema names to browser clients.
