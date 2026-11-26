# Supabase database schema baseline

The Supabase migration is
[20261125200000_initial_schema.sql](../supabase/migrations/20261125200000_initial_schema.sql).
It creates the shared platform tables in `public` and a private tenant-schema
blueprint (`tenant_template`). Core tables cover identity profiles, permissions/RBAC,
organisations, projects, operational workflows, integrations, plugins, APIs, billing,
audit, AI metadata, jobs, schedules and events.

## Supabase Auth

Supabase Auth's `auth.users` is the identity source of truth. `public.users` is only an
application profile, keyed by and cascading from `auth.users.id`; a trigger creates and
synchronizes that profile. Supabase Auth owns passwords, identities, sessions, MFA, OTP,
recovery and password-reset lifecycle. FLOWGUARD does not duplicate those credentials or
authentication tables.

RLS policies use `auth.uid()` from the verified Supabase JWT. `public.has_permission(...)`
checks that identity against active organisation membership, role grants and resource scope.
Organisation membership alone does not grant access to private projects. An explicit
organisation-wide `*.read_all` permission is required for cross-project reads.

## Permission model

- `public.permissions` is the permission catalogue.
- `public.roles` and `public.role_permissions` define roles and permissions.
- `public.role_assignments` binds users to platform, organisation, team, project or resource
  scopes. Project-level assignments are required for private project access unless an explicit
  `*.read_all` permission is granted at organisation scope.
- `public.has_permission(...)` is the security-definer helper used by RLS policies.
- Organisation entitlements and user permissions are separate controls.

The permission catalogue is seeded by the migration. Role definitions, initial membership,
bootstrap administrator assignment and entitlements must be provisioned by trusted server-side
code; the migration creates no default administrator.

## Supabase grants, schema exposure and RLS

The migration revokes Data API access from `anon`, grants authenticated table privileges, and
relies on RLS policies for row access. Tables with no matching authenticated policy are
default-deny. Keep `service_role` credentials server-side because that Supabase role bypasses
RLS. Review exposed schemas in Supabase API settings; do not expose `tenant_template` or
per-organisation schemas through the Data API.

If FastAPI connects directly to Postgres rather than making a PostgREST request, `auth.uid()`
will only resolve a user after trusted backend code validates the Supabase access token and
sets the corresponding transaction-local Supabase JWT claim context. Never set identity from
unverified request fields. Do not use the service-role key for user-scoped database operations
that are expected to rely on RLS.

`tenant_template` is a private schema blueprint, not an organisation's data schema.
`public.provision_tenant_schema(organisation_id)` clones its tables, foreign keys, helper
function, RLS policies and grants into the opaque schema recorded for an organisation. Only
Supabase `service_role` can call the function; backend code must still authorize provisioning
and transition the organisation lifecycle. Do not expose schema names to browser clients.
Plugin-specific tables belong in separately versioned and reviewed plugin migrations.

The migration uses Supabase's existing `auth` schema and requires PostgreSQL 15+.
It has passed PostgreSQL grammar parsing and static RLS coverage checks, but has not yet been
applied or tested against a Supabase project. Run it in a disposable Supabase environment
first and add pgTAP tests for cross-user, cross-organisation, project-scope and CRUD denial
cases before marking the integration VERIFIED.
