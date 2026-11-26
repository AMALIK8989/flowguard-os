# Multi-Tenant Architecture

## Status

Normative for FLOWGUARD tenant isolation.

## Tenant boundary

FLOWGUARD uses a shared platform registry with one private PostgreSQL schema per organisation.

- `public` contains identities, memberships, organisations, roles, permissions, role assignments and platform records.
- `tenant_template` is a private blueprint and is never exposed as organisation data.
- `tenant_<opaque-name>` is the authoritative isolated schema for one organisation.
- Browser clients receive organisation identifiers for navigation, but never opaque tenant schema names.

## Organisation lifecycle

1. A verified user submits an organisation name and server-generated slug.
2. The backend creates `public.organisations` in `provisioning`.
3. The backend creates the organisation membership for the creator.
4. The trusted backend invokes `public.provision_tenant_schema(organisation_id)`.
5. Provisioning clones tables, constraints, RLS policies and grants into the opaque schema.
6. Only after successful provisioning is the organisation changed to `active`.
7. Failure rolls back all registry and provisioning changes.

## Provisioning invariants

- Schema names match `tenant_[a-z0-9_]{1,48}`.
- The registry table is the only resolver from organisation ID to schema name.
- Provisioning is callable only by `service_role`; application code still requires a verified creator.
- A tenant schema cannot be reused or replaced after provisioning.
- Organisation closure does not permit cross-tenant reads or schema reuse.
- Plugin migrations extend tenant schemas only through separately reviewed, versioned migration definitions.

## Request context

The backend resolves an organisation only by:

1. A server-authenticated user.
2. A route or resource identifier.
3. An active organisation membership.
4. A database permission check.

The organisation ID or project ID in a request is not accepted as a substitute for membership or a permission grant.

## Tenant data access

Tenant records require RLS policies, a verified subject and a permission appropriate to the resource scope:

- Organisation-level operations require organisation membership plus the matching permission.
- Project-level operations require project scope or an explicit organisation-wide `read_all`/`manage_all` grant.
- Team and resource operations require matching scoped role assignments.
- Unknown organisation, project or tenant context is denied.

## Isolation boundaries

- Public tables isolate through RLS and permission helpers.
- Tenant tables isolate through schema separation, RLS and scope-aware policies.
- AI retrieval metadata and vectors must carry organisation and project identifiers.
- Background jobs must carry cryptographically opaque tenant context and re-authorize against the registry.
- Plugins receive only injected platform interfaces and cannot discover or traverse raw schema names.

## Failure mode

Tenant provisioning or data access failures are deny-by-default. A missing schema, inactive membership or missing permission produces no partial data response.
