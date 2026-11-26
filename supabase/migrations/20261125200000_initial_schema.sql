-- FLOWGUARD Supabase initial schema migration.
-- Apply as a Supabase database administrator to a new Supabase project.
-- Supabase Auth (auth.users and auth.uid()) is the identity authority.
-- This creates platform tables in public and a tenant-schema blueprint.
-- Tenant schemas are private to the FastAPI backend and must be provisioned by
-- trusted migrations using opaque names resolved from public.organisations.
--
-- RLS policies identify end users with auth.uid(), which reads the verified
-- Supabase JWT subject. Organisation membership and scoped roles are checked
-- against database records; no browser-supplied organisation/project/role
-- claim is trusted. Keep the Supabase service_role key server-side: it bypasses
-- RLS. Revoke Data API grants from anon and only grant authenticated access to
-- the tables/policies actually intended for browser access.

BEGIN;

CREATE SCHEMA IF NOT EXISTS public;
CREATE SCHEMA IF NOT EXISTS tenant_template;

-- ---------------------------------------------------------------------------
-- Shared identity, tenant registry, RBAC, entitlements and platform records
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.users (
    id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    email text,
    display_name text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'active'
        CHECK (status IN ('invited', 'active', 'suspended', 'deleted')),
    email_verified_at timestamptz,
    last_login_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS users_email_lower_uq
    ON public.users (lower(email)) WHERE email IS NOT NULL AND email <> '';

CREATE OR REPLACE FUNCTION public.sync_auth_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
    INSERT INTO public.users (id, email, display_name, email_verified_at)
    VALUES (
        NEW.id,
        NEW.email,
        coalesce(NEW.raw_user_meta_data ->> 'display_name', ''),
        NEW.email_confirmed_at
    )
    ON CONFLICT (id) DO UPDATE
       SET email = excluded.email,
           email_verified_at = excluded.email_verified_at,
           updated_at = now();
    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS flowguard_sync_auth_user_profile ON auth.users;
CREATE TRIGGER flowguard_sync_auth_user_profile
    AFTER INSERT OR UPDATE OF email, email_confirmed_at, raw_user_meta_data
    ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.sync_auth_user_profile();

INSERT INTO public.users (id, email, display_name, email_verified_at)
SELECT id, email, coalesce(raw_user_meta_data ->> 'display_name', ''), email_confirmed_at
FROM auth.users
ON CONFLICT (id) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.user_contacts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    contact_type text NOT NULL CHECK (contact_type IN ('email', 'phone')),
    contact_value text NOT NULL,
    is_primary boolean NOT NULL DEFAULT false,
    verified_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (user_id, contact_type, contact_value)
);
CREATE UNIQUE INDEX IF NOT EXISTS user_contacts_one_primary_uq
    ON public.user_contacts (user_id, contact_type) WHERE is_primary;

CREATE TABLE IF NOT EXISTS public.security_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    organisation_id uuid,
    event_type text NOT NULL,
    outcome text NOT NULL CHECK (outcome IN ('success', 'failure', 'blocked', 'review')),
    ip_address inet,
    user_agent text,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS security_events_user_time_idx
    ON public.security_events (user_id, occurred_at DESC);

CREATE TABLE IF NOT EXISTS public.organisations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    slug text NOT NULL UNIQUE,
    schema_name text NOT NULL UNIQUE
        CHECK (schema_name ~ '^tenant_[a-z0-9_]{1,48}$'),
    status text NOT NULL DEFAULT 'provisioning'
        CHECK (status IN ('provisioning', 'active', 'suspended', 'closed')),
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz
);

CREATE TABLE IF NOT EXISTS public.organisation_memberships (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    status text NOT NULL DEFAULT 'active'
        CHECK (status IN ('invited', 'active', 'suspended', 'removed')),
    joined_at timestamptz,
    invited_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, user_id)
);
CREATE INDEX IF NOT EXISTS organisation_memberships_user_idx
    ON public.organisation_memberships (user_id, status);

CREATE TABLE IF NOT EXISTS public.roles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE CASCADE,
    role_key text NOT NULL,
    name text NOT NULL,
    role_type text NOT NULL CHECK (role_type IN ('platform', 'system', 'organisation')),
    description text NOT NULL DEFAULT '',
    is_system boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (
        (role_type = 'platform' AND organisation_id IS NULL)
        OR (role_type IN ('system', 'organisation') AND organisation_id IS NOT NULL)
    ),
    UNIQUE NULLS NOT DISTINCT (organisation_id, role_key)
);

CREATE TABLE IF NOT EXISTS public.permissions (
    permission_key text PRIMARY KEY,
    description text NOT NULL DEFAULT '',
    domain text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.role_permissions (
    role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    permission_key text NOT NULL REFERENCES public.permissions(permission_key) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (role_id, permission_key)
);

-- A role assignment at project/resource scope is the canonical membership
-- grant for that scope. Organisation membership alone never grants private
-- project access. Team membership records below support team-scoped grants.
CREATE TABLE IF NOT EXISTS public.role_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE CASCADE,
    scope_type text NOT NULL
        CHECK (scope_type IN ('platform', 'organisation', 'team', 'project', 'resource')),
    scope_id uuid,
    resource_type text,
    assigned_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    is_active boolean NOT NULL DEFAULT true,
    starts_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (
        (scope_type = 'platform' AND organisation_id IS NULL AND scope_id IS NULL)
        OR (scope_type = 'organisation' AND organisation_id IS NOT NULL
            AND scope_id = organisation_id)
        OR (scope_type IN ('team', 'project') AND organisation_id IS NOT NULL
            AND scope_id IS NOT NULL)
        OR (scope_type = 'resource' AND organisation_id IS NOT NULL
            AND scope_id IS NOT NULL AND resource_type IS NOT NULL)
    )
);
CREATE INDEX IF NOT EXISTS role_assignments_user_scope_idx
    ON public.role_assignments (user_id, organisation_id, scope_type, scope_id)
    WHERE is_active;

CREATE TABLE IF NOT EXISTS public.team_memberships (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    team_id uuid NOT NULL,
    user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    status text NOT NULL DEFAULT 'active'
        CHECK (status IN ('active', 'suspended', 'removed')),
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, team_id, user_id)
);
CREATE INDEX IF NOT EXISTS team_memberships_user_idx
    ON public.team_memberships (user_id, organisation_id, status);

CREATE OR REPLACE FUNCTION public.has_permission(
    p_organisation_id uuid,
    p_permission_key text,
    p_project_id uuid DEFAULT NULL,
    p_resource_type text DEFAULT NULL,
    p_resource_id uuid DEFAULT NULL
) RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
    WITH request_context AS (
        SELECT (select auth.uid()) AS user_id
    )
    SELECT EXISTS (
        SELECT 1
        FROM request_context ctx
        JOIN public.role_assignments assignment
          ON assignment.user_id = ctx.user_id
         AND assignment.is_active
         AND assignment.starts_at <= now()
         AND (assignment.expires_at IS NULL OR assignment.expires_at > now())
        JOIN public.roles r ON r.id = assignment.role_id
        JOIN public.role_permissions permission_grant ON permission_grant.role_id = r.id
        WHERE permission_grant.permission_key IN (p_permission_key, p_permission_key || '_all')
          AND (
              (
                  r.role_type = 'platform'
                  AND assignment.scope_type = 'platform'
                  AND p_permission_key LIKE 'platform.%'
              )
              OR (
                  r.role_type IN ('system', 'organisation')
                  AND p_permission_key NOT LIKE 'platform.%'
                  AND assignment.organisation_id = p_organisation_id
                  AND EXISTS (
                      SELECT 1
                      FROM public.organisation_memberships membership
                      WHERE membership.organisation_id = p_organisation_id
                        AND membership.user_id = ctx.user_id
                        AND membership.status = 'active'
                  )
                  AND (
                      (assignment.scope_type = 'organisation'
                       AND assignment.scope_id = p_organisation_id
                       AND p_project_id IS NULL
                       AND permission_grant.permission_key = p_permission_key)
                      OR (assignment.scope_type = 'organisation'
                          AND assignment.scope_id = p_organisation_id
                          AND p_project_id IS NOT NULL
                          AND permission_grant.permission_key = p_permission_key || '_all')
                      OR (assignment.scope_type = 'project'
                          AND assignment.scope_id = p_project_id
                          AND p_project_id IS NOT NULL
                          AND permission_grant.permission_key = p_permission_key)
                      OR (assignment.scope_type = 'resource'
                          AND assignment.scope_id = p_resource_id
                          AND assignment.resource_type = p_resource_type
                          AND p_resource_id IS NOT NULL
                          AND permission_grant.permission_key = p_permission_key)
                      OR (assignment.scope_type = 'team'
                          AND assignment.scope_id IN (
                              SELECT membership.team_id
                              FROM public.team_memberships membership
                              WHERE membership.organisation_id = p_organisation_id
                                AND membership.user_id = ctx.user_id
                                AND membership.status = 'active'
                          )
                          AND p_project_id IS NULL
                          AND permission_grant.permission_key = p_permission_key)
                  )
              )
          )
    )
$function$;

CREATE OR REPLACE FUNCTION public.validate_role_assignment()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    assigned_role_type text;
    assigned_role_organisation uuid;
BEGIN
    SELECT role_type, organisation_id
      INTO assigned_role_type, assigned_role_organisation
      FROM public.roles
     WHERE id = NEW.role_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'role does not exist';
    END IF;

    IF assigned_role_type = 'platform' THEN
        IF NEW.scope_type <> 'platform' OR NEW.organisation_id IS NOT NULL THEN
            RAISE EXCEPTION 'platform roles require platform scope';
        END IF;
    ELSIF assigned_role_organisation IS DISTINCT FROM NEW.organisation_id
          OR NEW.scope_type = 'platform' THEN
        RAISE EXCEPTION 'role assignment organisation does not match role';
    END IF;

    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS role_assignments_validate_role ON public.role_assignments;
CREATE TRIGGER role_assignments_validate_role
    BEFORE INSERT OR UPDATE OF role_id, organisation_id, scope_type
    ON public.role_assignments
    FOR EACH ROW EXECUTE FUNCTION public.validate_role_assignment();

INSERT INTO public.permissions (permission_key, description, domain) VALUES
    ('organisations.read', 'Read organisation profile and settings', 'organisations'),
    ('organisations.manage', 'Manage organisation profile and settings', 'organisations'),
    ('organisation.settings.read', 'Read organisation settings', 'organisations'),
    ('organisation.settings.manage', 'Manage organisation settings', 'organisations'),
    ('memberships.read', 'Read organisation memberships', 'identity_access'),
    ('memberships.manage', 'Invite and manage organisation memberships', 'identity_access'),
    ('rbac.roles.read', 'Read organisation roles and permissions', 'identity_access'),
    ('rbac.roles.manage', 'Manage organisation roles and permissions', 'identity_access'),
    ('rbac.assignments.read', 'Read scoped role assignments', 'identity_access'),
    ('rbac.assignments.manage', 'Manage scoped role assignments', 'identity_access'),
    ('teams.read', 'Read teams and departments', 'teams'),
    ('teams.manage', 'Manage teams and departments', 'teams'),
    ('projects.read', 'Read explicitly assigned projects', 'projects'),
    ('projects.read_all', 'Read all projects in an organisation', 'projects'),
    ('projects.create', 'Create projects', 'projects'),
    ('projects.manage', 'Manage assigned projects', 'projects'),
    ('projects.manage_all', 'Manage all projects in an organisation', 'projects'),
    ('tasks.read', 'Read assigned tasks', 'tasks'),
    ('tasks.read_all', 'Read all organisation tasks', 'tasks'),
    ('tasks.create', 'Create tasks', 'tasks'),
    ('tasks.manage', 'Manage assigned tasks', 'tasks'),
    ('commitments.read', 'Read commitments', 'commitments'),
    ('commitments.read_all', 'Read all organisation commitments', 'commitments'),
    ('commitments.create', 'Create commitments', 'commitments'),
    ('commitments.manage', 'Manage commitments', 'commitments'),
    ('risks.read', 'Read risks', 'risks'),
    ('risks.read_all', 'Read all organisation risks', 'risks'),
    ('risks.create', 'Create risks', 'risks'),
    ('risks.manage', 'Manage risks', 'risks'),
    ('tickets.read', 'Read assigned project tickets', 'ticketing'),
    ('tickets.read_all', 'Read all organisation tickets', 'ticketing'),
    ('tickets.create', 'Create tickets', 'ticketing'),
    ('tickets.manage', 'Manage tickets', 'ticketing'),
    ('tickets.comment', 'Comment on accessible tickets', 'ticketing'),
    ('conversations.read', 'Read permitted conversations', 'conversations'),
    ('conversations.read_all', 'Read all organisation conversations', 'conversations'),
    ('conversations.create', 'Create conversations', 'conversations'),
    ('conversations.manage', 'Manage permitted conversations', 'conversations'),
    ('knowledge.read', 'Read permitted knowledge and memory', 'knowledge'),
    ('knowledge.manage', 'Manage permitted knowledge and memory', 'knowledge'),
    ('documents.read', 'Read permitted documents', 'documents'),
    ('documents.read_all', 'Read all organisation documents', 'documents'),
    ('documents.manage', 'Upload, update and delete permitted documents', 'documents'),
    ('workflows.read', 'Read permitted workflows', 'workflows'),
    ('workflows.read_all', 'Read all organisation workflows', 'workflows'),
    ('workflows.create', 'Create workflows', 'workflows'),
    ('workflows.manage', 'Manage permitted workflows', 'workflows'),
    ('workflows.execute', 'Execute permitted workflows', 'workflows'),
    ('integrations.read', 'Read permitted integrations', 'integrations'),
    ('integrations.manage', 'Manage permitted integrations', 'integrations'),
    ('integrations.sync', 'Run permitted integration synchronisation', 'integrations'),
    ('approvals.read', 'Read permitted approval requests', 'approvals'),
    ('approvals.read_all', 'Read all organisation approval requests', 'approvals'),
    ('approvals.request', 'Request an approval', 'approvals'),
    ('approvals.manage', 'Create and manage approval requests', 'approvals'),
    ('approvals.decide', 'Approve or reject permitted requests', 'approvals'),
    ('events.read', 'Read permitted operational events', 'events'),
    ('events.write', 'Record permitted operational events', 'events'),
    ('notifications.read', 'Read own permitted notifications', 'notifications'),
    ('notifications.send', 'Send permitted notifications', 'notifications'),
    ('schedules.read', 'Read permitted schedules', 'scheduler'),
    ('schedules.read_all', 'Read all organisation schedules', 'scheduler'),
    ('schedules.create', 'Create permitted schedules', 'scheduler'),
    ('schedules.manage', 'Manage permitted schedules', 'scheduler'),
    ('schedules.execute', 'Execute permitted scheduled work', 'scheduler'),
    ('jobs.read', 'Read tenant job metadata', 'jobs'),
    ('ai.executions.read', 'Read permitted AI execution metadata', 'ai'),
    ('ai.execute', 'Execute permitted AI operations', 'ai'),
    ('locations.read', 'Read permitted business locations', 'locations'),
    ('locations.create', 'Create permitted business locations', 'locations'),
    ('locations.manage', 'Manage permitted business locations', 'locations'),
    ('plugins.read', 'Read enabled plugin metadata', 'plugins'),
    ('plugins.configuration.read', 'Read tenant plugin configuration', 'plugins'),
    ('plugins.configuration.manage', 'Manage tenant plugin configuration', 'plugins'),
    ('plugins.records.read', 'Read plugin-owned records', 'plugins'),
    ('plugins.records.write', 'Manage plugin-owned records', 'plugins'),
    ('audit.read', 'Read organisation audit events', 'audit'),
    ('audit.write', 'Write organisation audit events', 'audit'),
    ('billing.read', 'Read organisation billing information', 'billing'),
    ('entitlements.read', 'Read organisation entitlements', 'entitlements'),
    ('usage.read', 'Read organisation usage totals', 'metering'),
    ('developer_apps.read', 'Read developer applications', 'developer_platform'),
    ('developer_apps.manage', 'Manage developer applications and keys', 'developer_platform'),
    ('api.usage.read', 'Read public API usage', 'developer_platform'),
    ('webhooks.read', 'Read webhook endpoint delivery metadata', 'developer_platform'),
    ('webhooks.manage', 'Manage webhook endpoints', 'developer_platform'),
    ('platform.rbac.read', 'Read platform roles and permissions', 'platform'),
    ('platform.rbac.manage', 'Manage platform roles and permissions', 'platform'),
    ('platform.security.read', 'Read platform security events', 'platform'),
    ('platform.security.manage', 'Manage platform security controls', 'platform'),
    ('platform.usage.read', 'Read platform usage aggregates', 'platform'),
    ('platform.plugins.manage', 'Manage global plugin catalogue and lifecycle', 'platform'),
    ('platform.plugins.audit.read', 'Read plugin administration audit events', 'platform'),
    ('platform.integrations.manage', 'Manage integration provider catalogue', 'platform'),
    ('platform.ai.configure', 'Configure platform AI provider policies', 'platform'),
    ('platform.services.configure', 'Configure shared platform services', 'platform'),
    ('platform.audit.read', 'Read platform audit metadata', 'platform'),
    ('platform.support_access.manage', 'Manage scoped support-access grants', 'platform'),
    ('platform.jobs.read', 'Read platform job and schedule metadata', 'platform'),
    ('platform.organisations.read', 'Read permitted platform organisation metadata', 'platform'),
    ('platform.billing.read', 'Read platform billing metadata', 'platform')
ON CONFLICT (permission_key) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.plans (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plan_key text NOT NULL UNIQUE,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.plan_entitlements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plan_id uuid NOT NULL REFERENCES public.plans(id) ON DELETE CASCADE,
    entitlement_key text NOT NULL,
    enabled boolean NOT NULL DEFAULT true,
    limit_value bigint CHECK (limit_value IS NULL OR limit_value >= 0),
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    UNIQUE (plan_id, entitlement_key)
);

CREATE TABLE IF NOT EXISTS public.subscriptions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    plan_id uuid NOT NULL REFERENCES public.plans(id) ON DELETE RESTRICT,
    status text NOT NULL
        CHECK (status IN ('trialing', 'active', 'past_due', 'paused', 'cancelled', 'expired')),
    billing_period_start timestamptz,
    billing_period_end timestamptz,
    trial_ends_at timestamptz,
    cancelled_at timestamptz,
    provider_customer_ref text,
    provider_subscription_ref text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS subscriptions_org_status_idx
    ON public.subscriptions (organisation_id, status);

CREATE TABLE IF NOT EXISTS public.invoices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE RESTRICT,
    subscription_id uuid REFERENCES public.subscriptions(id) ON DELETE SET NULL,
    invoice_number text NOT NULL UNIQUE,
    status text NOT NULL CHECK (status IN ('draft', 'issued', 'paid', 'void', 'overdue')),
    currency char(3) NOT NULL,
    subtotal numeric(24, 8) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
    total numeric(24, 8) NOT NULL DEFAULT 0 CHECK (total >= 0),
    period_start timestamptz,
    period_end timestamptz,
    issued_at timestamptz,
    due_at timestamptz,
    paid_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.invoice_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id uuid NOT NULL REFERENCES public.invoices(id) ON DELETE CASCADE,
    description text NOT NULL,
    quantity numeric(24, 8) NOT NULL CHECK (quantity >= 0),
    unit text NOT NULL,
    unit_price numeric(24, 8) NOT NULL CHECK (unit_price >= 0),
    amount numeric(24, 8) NOT NULL CHECK (amount >= 0),
    source_ref text
);

CREATE TABLE IF NOT EXISTS public.billing_disputes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    invoice_id uuid REFERENCES public.invoices(id) ON DELETE SET NULL,
    opened_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    status text NOT NULL CHECK (status IN ('open', 'under_review', 'resolved', 'rejected')),
    reason text NOT NULL,
    resolution text,
    created_at timestamptz NOT NULL DEFAULT now(),
    resolved_at timestamptz
);

CREATE TABLE IF NOT EXISTS public.organisation_entitlements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    entitlement_key text NOT NULL,
    enabled boolean NOT NULL,
    limit_value bigint CHECK (limit_value IS NULL OR limit_value >= 0),
    source text NOT NULL CHECK (source IN ('plan', 'override', 'restriction')),
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    changed_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    reason text,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, entitlement_key, source)
);

CREATE TABLE IF NOT EXISTS public.usage_ledger (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    project_id uuid,
    usage_type text NOT NULL CHECK (usage_type IN ('api', 'ai', 'storage', 'compute', 'transfer', 'module')),
    operation text NOT NULL,
    quantity numeric(24, 8) NOT NULL CHECK (quantity >= 0),
    unit text NOT NULL,
    provider_cost numeric(24, 8) CHECK (provider_cost IS NULL OR provider_cost >= 0),
    currency char(3),
    idempotency_key text NOT NULL UNIQUE,
    source_ref text,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS usage_ledger_org_time_idx
    ON public.usage_ledger (organisation_id, occurred_at DESC);

CREATE TABLE IF NOT EXISTS public.plugin_catalog (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plugin_key text NOT NULL UNIQUE,
    publisher text NOT NULL,
    display_name text NOT NULL,
    description text NOT NULL DEFAULT '',
    lifecycle_state text NOT NULL
        CHECK (lifecycle_state IN ('draft', 'published', 'suspended', 'deprecated', 'retired')),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.plugin_versions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plugin_id uuid NOT NULL REFERENCES public.plugin_catalog(id) ON DELETE CASCADE,
    version text NOT NULL,
    compatibility_range text NOT NULL,
    manifest jsonb NOT NULL,
    manifest_hash text NOT NULL,
    lifecycle_state text NOT NULL
        CHECK (lifecycle_state IN ('draft', 'published', 'suspended', 'deprecated', 'retired')),
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (plugin_id, version)
);

CREATE TABLE IF NOT EXISTS public.plugin_dependencies (
    plugin_version_id uuid NOT NULL REFERENCES public.plugin_versions(id) ON DELETE CASCADE,
    dependency_plugin_id uuid NOT NULL REFERENCES public.plugin_catalog(id) ON DELETE RESTRICT,
    version_range text NOT NULL,
    PRIMARY KEY (plugin_version_id, dependency_plugin_id)
);

CREATE TABLE IF NOT EXISTS public.plan_plugin_entitlements (
    plan_id uuid NOT NULL REFERENCES public.plans(id) ON DELETE CASCADE,
    plugin_id uuid NOT NULL REFERENCES public.plugin_catalog(id) ON DELETE CASCADE,
    enabled boolean NOT NULL DEFAULT true,
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    PRIMARY KEY (plan_id, plugin_id)
);

CREATE TABLE IF NOT EXISTS public.organisation_plugins (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    plugin_id uuid NOT NULL REFERENCES public.plugin_catalog(id) ON DELETE RESTRICT,
    plugin_version_id uuid REFERENCES public.plugin_versions(id) ON DELETE RESTRICT,
    state text NOT NULL
        CHECK (state IN ('entitled', 'active', 'disabled', 'suspended', 'read_only')),
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    changed_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    reason text,
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, plugin_id)
);

CREATE TABLE IF NOT EXISTS public.plugin_admin_audit (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plugin_id uuid REFERENCES public.plugin_catalog(id) ON DELETE SET NULL,
    plugin_version_id uuid REFERENCES public.plugin_versions(id) ON DELETE SET NULL,
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    actor_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    action text NOT NULL,
    previous_state jsonb,
    new_state jsonb,
    reason text NOT NULL,
    outcome text NOT NULL CHECK (outcome IN ('success', 'failure', 'denied')),
    occurred_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.plugin_health_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plugin_id uuid NOT NULL REFERENCES public.plugin_catalog(id) ON DELETE CASCADE,
    plugin_version_id uuid REFERENCES public.plugin_versions(id) ON DELETE SET NULL,
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    health_status text NOT NULL CHECK (health_status IN ('healthy', 'degraded', 'failed')),
    error_code text,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.api_applications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    owner_user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
    name text NOT NULL,
    environment text NOT NULL CHECK (environment IN ('test', 'live')),
    status text NOT NULL CHECK (status IN ('pending', 'active', 'suspended', 'revoked')),
    allowed_origins text[] NOT NULL DEFAULT '{}',
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.api_credentials (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    application_id uuid NOT NULL REFERENCES public.api_applications(id) ON DELETE CASCADE,
    credential_type text NOT NULL CHECK (credential_type IN ('publishable', 'secret')),
    key_prefix text NOT NULL,
    verifier_hash text,
    environment text NOT NULL CHECK (environment IN ('test', 'live')),
    status text NOT NULL CHECK (status IN ('active', 'expired', 'revoked')),
    expires_at timestamptz,
    last_used_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    revoked_at timestamptz,
    CHECK (
        (credential_type = 'publishable' AND verifier_hash IS NULL)
        OR (credential_type = 'secret' AND verifier_hash IS NOT NULL)
    ),
    UNIQUE (key_prefix)
);

CREATE TABLE IF NOT EXISTS public.api_scopes (
    scope_key text PRIMARY KEY,
    description text NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS public.api_credential_scopes (
    credential_id uuid NOT NULL REFERENCES public.api_credentials(id) ON DELETE CASCADE,
    scope_key text NOT NULL REFERENCES public.api_scopes(scope_key) ON DELETE CASCADE,
    PRIMARY KEY (credential_id, scope_key)
);

CREATE TABLE IF NOT EXISTS public.oauth_authorization_grants (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    application_id uuid NOT NULL REFERENCES public.api_applications(id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    scope_keys text[] NOT NULL DEFAULT '{}',
    redirect_uri text NOT NULL,
    state_hash text NOT NULL,
    pkce_challenge text,
    status text NOT NULL CHECK (status IN ('pending', 'approved', 'denied', 'expired')),
    expires_at timestamptz NOT NULL,
    approved_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.oauth_refresh_tokens (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    grant_id uuid NOT NULL REFERENCES public.oauth_authorization_grants(id) ON DELETE CASCADE,
    token_hash text NOT NULL UNIQUE,
    replaced_by uuid REFERENCES public.oauth_refresh_tokens(id) ON DELETE SET NULL,
    issued_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz
);

CREATE TABLE IF NOT EXISTS public.api_usage (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    application_id uuid REFERENCES public.api_applications(id) ON DELETE SET NULL,
    credential_id uuid REFERENCES public.api_credentials(id) ON DELETE SET NULL,
    endpoint text NOT NULL,
    operation text NOT NULL,
    environment text NOT NULL CHECK (environment IN ('test', 'live')),
    status_code integer NOT NULL CHECK (status_code BETWEEN 100 AND 599),
    billable_units numeric(24, 8) NOT NULL DEFAULT 0 CHECK (billable_units >= 0),
    idempotency_key text NOT NULL UNIQUE,
    occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS api_usage_org_time_idx
    ON public.api_usage (organisation_id, occurred_at DESC);

CREATE TABLE IF NOT EXISTS public.webhook_endpoints (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    application_id uuid REFERENCES public.api_applications(id) ON DELETE CASCADE,
    endpoint_url text NOT NULL,
    secret_ref text NOT NULL,
    subscribed_events text[] NOT NULL DEFAULT '{}',
    status text NOT NULL CHECK (status IN ('active', 'paused', 'disabled')),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.webhook_deliveries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    endpoint_id uuid NOT NULL REFERENCES public.webhook_endpoints(id) ON DELETE CASCADE,
    event_id uuid NOT NULL,
    attempt integer NOT NULL DEFAULT 0 CHECK (attempt >= 0),
    status text NOT NULL CHECK (status IN ('queued', 'delivering', 'delivered', 'failed', 'dead_letter')),
    next_attempt_at timestamptz,
    delivered_at timestamptz,
    response_status integer,
    error_code text,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (endpoint_id, event_id)
);

CREATE TABLE IF NOT EXISTS public.integration_providers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_key text NOT NULL UNIQUE,
    display_name text NOT NULL,
    capabilities jsonb NOT NULL DEFAULT '{}'::jsonb,
    is_enabled boolean NOT NULL DEFAULT false,
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    credential_ref text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.ai_provider_configs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    environment text NOT NULL CHECK (environment IN ('platform', 'business')),
    provider_key text NOT NULL,
    model_policy jsonb NOT NULL DEFAULT '{}'::jsonb,
    credential_ref text NOT NULL,
    monthly_budget numeric(24, 8) CHECK (monthly_budget IS NULL OR monthly_budget >= 0),
    is_enabled boolean NOT NULL DEFAULT false,
    updated_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (environment, provider_key)
);

CREATE TABLE IF NOT EXISTS public.service_configs (
    config_key text PRIMARY KEY,
    config_value jsonb NOT NULL DEFAULT '{}'::jsonb,
    secret_ref text,
    updated_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.audit_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    actor_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    actor_type text NOT NULL CHECK (actor_type IN ('user', 'service', 'agent', 'system')),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    project_id uuid,
    action text NOT NULL,
    target_type text NOT NULL,
    target_id uuid,
    outcome text NOT NULL CHECK (outcome IN ('success', 'failure', 'denied')),
    reason text,
    correlation_id uuid,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS audit_events_org_time_idx
    ON public.audit_events (organisation_id, occurred_at DESC);

CREATE TABLE IF NOT EXISTS public.support_access_grants (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    support_user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
    approved_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    purpose text NOT NULL,
    scopes text[] NOT NULL,
    starts_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (expires_at > starts_at)
);

CREATE TABLE IF NOT EXISTS public.platform_support_cases (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    assigned_to uuid REFERENCES public.users(id) ON DELETE SET NULL,
    subject text NOT NULL,
    status text NOT NULL CHECK (status IN ('open', 'in_progress', 'waiting', 'resolved', 'closed')),
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'critical')),
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    resolved_at timestamptz
);

CREATE TABLE IF NOT EXISTS public.platform_job_records (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    project_id uuid,
    job_type text NOT NULL,
    contract_version integer NOT NULL CHECK (contract_version > 0),
    status text NOT NULL
        CHECK (status IN ('queued', 'running', 'succeeded', 'failed', 'cancelled', 'dead_letter')),
    initiator_type text NOT NULL CHECK (initiator_type IN ('user', 'service', 'agent', 'system')),
    initiator_id uuid,
    plugin_id uuid REFERENCES public.plugin_catalog(id) ON DELETE SET NULL,
    idempotency_key text NOT NULL UNIQUE,
    correlation_id uuid NOT NULL DEFAULT gen_random_uuid(),
    payload_ref text,
    attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
    scheduled_for timestamptz,
    started_at timestamptz,
    finished_at timestamptz,
    error_code text,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS platform_job_records_queue_idx
    ON public.platform_job_records (status, scheduled_for, created_at);

CREATE TABLE IF NOT EXISTS public.platform_job_attempts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    job_id uuid NOT NULL REFERENCES public.platform_job_records(id) ON DELETE CASCADE,
    attempt_number integer NOT NULL CHECK (attempt_number > 0),
    worker_id text,
    status text NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'abandoned')),
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    error_code text,
    UNIQUE (job_id, attempt_number)
);

CREATE TABLE IF NOT EXISTS public.scheduled_tasks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid,
    owner_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    job_type text NOT NULL,
    schedule_definition jsonb NOT NULL,
    timezone text NOT NULL DEFAULT 'UTC',
    status text NOT NULL CHECK (status IN ('active', 'paused', 'cancelled', 'disabled')),
    missed_run_policy text NOT NULL DEFAULT 'skip'
        CHECK (missed_run_policy IN ('skip', 'run_once', 'catch_up')),
    idempotency_key text NOT NULL UNIQUE,
    next_run_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.transactional_outbox (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    aggregate_type text NOT NULL,
    aggregate_id uuid NOT NULL,
    event_type text NOT NULL,
    event_version integer NOT NULL DEFAULT 1 CHECK (event_version > 0),
    payload jsonb NOT NULL,
    idempotency_key text NOT NULL UNIQUE,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'publishing', 'published', 'failed')),
    occurred_at timestamptz NOT NULL DEFAULT now(),
    published_at timestamptz
);
CREATE INDEX IF NOT EXISTS transactional_outbox_pending_idx
    ON public.transactional_outbox (occurred_at) WHERE status IN ('pending', 'failed');

CREATE TABLE IF NOT EXISTS public.webhook_inbox (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_key text NOT NULL,
    external_event_id text NOT NULL,
    organisation_id uuid REFERENCES public.organisations(id) ON DELETE SET NULL,
    event_type text NOT NULL,
    payload_ref text,
    status text NOT NULL DEFAULT 'received'
        CHECK (status IN ('received', 'processing', 'processed', 'rejected', 'failed')),
    received_at timestamptz NOT NULL DEFAULT now(),
    processed_at timestamptz,
    UNIQUE (provider_key, external_event_id)
);

-- ---------------------------------------------------------------------------
-- Tenant schema template. Run versioned tenant migrations against each opaque
-- tenant schema. Tenant-owned rows retain organisation_id for defence in depth.
-- ---------------------------------------------------------------------------

SET LOCAL search_path = tenant_template, public;

CREATE TABLE IF NOT EXISTS tenant_template.organisation_settings (
    organisation_id uuid PRIMARY KEY REFERENCES public.organisations(id) ON DELETE CASCADE,
    timezone text NOT NULL DEFAULT 'UTC',
    locale text NOT NULL DEFAULT 'en',
    settings jsonb NOT NULL DEFAULT '{}'::jsonb,
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.departments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, name)
);

CREATE TABLE IF NOT EXISTS tenant_template.teams (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    department_id uuid REFERENCES tenant_template.departments(id) ON DELETE SET NULL,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, name)
);

CREATE TABLE IF NOT EXISTS tenant_template.projects (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'planned'
        CHECK (status IN ('planned', 'active', 'on_hold', 'completed', 'cancelled')),
    priority text NOT NULL DEFAULT 'normal'
        CHECK (priority IN ('low', 'normal', 'high', 'critical')),
    owner_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    manager_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    start_date date,
    due_date date,
    completed_at timestamptz,
    health_status text NOT NULL DEFAULT 'unknown'
        CHECK (health_status IN ('unknown', 'healthy', 'at_risk', 'critical')),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CHECK (due_date IS NULL OR start_date IS NULL OR due_date >= start_date)
);
CREATE INDEX IF NOT EXISTS tenant_projects_org_status_idx
    ON tenant_template.projects (organisation_id, status);

CREATE TABLE IF NOT EXISTS tenant_template.project_teams (
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid NOT NULL REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    team_id uuid NOT NULL REFERENCES tenant_template.teams(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (project_id, team_id)
);

CREATE TABLE IF NOT EXISTS tenant_template.workflows (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'active', 'archived')),
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.workflow_versions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    workflow_id uuid NOT NULL REFERENCES tenant_template.workflows(id) ON DELETE CASCADE,
    version_number integer NOT NULL CHECK (version_number > 0),
    definition jsonb NOT NULL,
    published_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (workflow_id, version_number)
);

CREATE TABLE IF NOT EXISTS tenant_template.workflow_stages (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    workflow_version_id uuid NOT NULL REFERENCES tenant_template.workflow_versions(id) ON DELETE CASCADE,
    stage_key text NOT NULL,
    name text NOT NULL,
    position integer NOT NULL CHECK (position >= 0),
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    UNIQUE (workflow_version_id, stage_key),
    UNIQUE (workflow_version_id, position)
);

CREATE TABLE IF NOT EXISTS tenant_template.workflow_transitions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    workflow_version_id uuid NOT NULL REFERENCES tenant_template.workflow_versions(id) ON DELETE CASCADE,
    from_stage_id uuid NOT NULL REFERENCES tenant_template.workflow_stages(id) ON DELETE CASCADE,
    to_stage_id uuid NOT NULL REFERENCES tenant_template.workflow_stages(id) ON DELETE CASCADE,
    transition_key text NOT NULL,
    conditions jsonb NOT NULL DEFAULT '{}'::jsonb,
    UNIQUE (workflow_version_id, transition_key)
);

CREATE TABLE IF NOT EXISTS tenant_template.workflow_executions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    workflow_version_id uuid NOT NULL REFERENCES tenant_template.workflow_versions(id) ON DELETE RESTRICT,
    current_stage_id uuid REFERENCES tenant_template.workflow_stages(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'running'
        CHECK (status IN ('running', 'completed', 'failed', 'cancelled')),
    started_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz
);

CREATE TABLE IF NOT EXISTS tenant_template.workflow_execution_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    execution_id uuid NOT NULL REFERENCES tenant_template.workflow_executions(id) ON DELETE CASCADE,
    event_type text NOT NULL,
    actor_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.tasks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    title text NOT NULL,
    description text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'open'
        CHECK (status IN ('open', 'in_progress', 'blocked', 'completed', 'cancelled')),
    priority text NOT NULL DEFAULT 'normal'
        CHECK (priority IN ('low', 'normal', 'high', 'critical')),
    assignee_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    due_at timestamptz,
    completed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tenant_tasks_project_status_idx
    ON tenant_template.tasks (organisation_id, project_id, status);

CREATE TABLE IF NOT EXISTS tenant_template.commitments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE SET NULL,
    title text NOT NULL,
    description text NOT NULL DEFAULT '',
    source text NOT NULL DEFAULT 'manual',
    source_evidence jsonb NOT NULL DEFAULT '[]'::jsonb,
    responsible_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    due_at timestamptz,
    confidence numeric(5, 4) CHECK (confidence IS NULL OR confidence BETWEEN 0 AND 1),
    verification_status text NOT NULL DEFAULT 'unverified'
        CHECK (verification_status IN ('unverified', 'verified', 'rejected')),
    delivery_status text NOT NULL DEFAULT 'open'
        CHECK (delivery_status IN ('open', 'in_progress', 'delivered', 'missed', 'cancelled')),
    risk_level text NOT NULL DEFAULT 'unknown'
        CHECK (risk_level IN ('unknown', 'low', 'medium', 'high', 'critical')),
    created_at timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz
);

CREATE TABLE IF NOT EXISTS tenant_template.risks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE SET NULL,
    commitment_id uuid REFERENCES tenant_template.commitments(id) ON DELETE SET NULL,
    risk_type text NOT NULL,
    description text NOT NULL,
    severity text NOT NULL CHECK (severity IN ('low', 'medium', 'high', 'critical')),
    probability numeric(5, 4) CHECK (probability IS NULL OR probability BETWEEN 0 AND 1),
    impact numeric(5, 4) CHECK (impact IS NULL OR impact BETWEEN 0 AND 1),
    evidence jsonb NOT NULL DEFAULT '[]'::jsonb,
    suggested_resolution text,
    owner_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'mitigating', 'resolved', 'accepted')),
    detected_at timestamptz NOT NULL DEFAULT now(),
    resolved_at timestamptz
);

CREATE TABLE IF NOT EXISTS tenant_template.tickets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE SET NULL,
    ticket_number bigint GENERATED ALWAYS AS IDENTITY,
    title text NOT NULL,
    description text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'open'
        CHECK (status IN ('open', 'in_progress', 'waiting', 'resolved', 'closed')),
    priority text NOT NULL DEFAULT 'normal'
        CHECK (priority IN ('low', 'normal', 'high', 'critical')),
    requester_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    assignee_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    sla_due_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz,
    UNIQUE (organisation_id, ticket_number)
);

CREATE TABLE IF NOT EXISTS tenant_template.ticket_comments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE SET NULL,
    ticket_id uuid NOT NULL REFERENCES tenant_template.tickets(id) ON DELETE CASCADE,
    author_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    body text NOT NULL,
    visibility text NOT NULL DEFAULT 'internal' CHECK (visibility IN ('internal', 'requester')),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.conversations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    title text,
    environment text NOT NULL CHECK (environment IN ('business', 'project')),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    archived_at timestamptz
);

CREATE TABLE IF NOT EXISTS tenant_template.conversation_messages (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    conversation_id uuid NOT NULL REFERENCES tenant_template.conversations(id) ON DELETE CASCADE,
    sequence_number bigint NOT NULL CHECK (sequence_number > 0),
    speaker text NOT NULL CHECK (speaker IN ('user', 'assistant', 'tool', 'system')),
    body text NOT NULL,
    safe_metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (conversation_id, sequence_number)
);

CREATE TABLE IF NOT EXISTS tenant_template.message_resource_refs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    message_id uuid NOT NULL REFERENCES tenant_template.conversation_messages(id) ON DELETE CASCADE,
    resource_type text NOT NULL,
    resource_id uuid NOT NULL,
    reference_kind text NOT NULL DEFAULT 'evidence',
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.organisation_memory (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    memory_key text NOT NULL,
    content text NOT NULL,
    source_refs jsonb NOT NULL DEFAULT '[]'::jsonb,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    expires_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, memory_key)
);

CREATE TABLE IF NOT EXISTS tenant_template.project_memory (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid NOT NULL REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    memory_key text NOT NULL,
    content text NOT NULL,
    source_refs jsonb NOT NULL DEFAULT '[]'::jsonb,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    expires_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (project_id, memory_key)
);

CREATE TABLE IF NOT EXISTS tenant_template.documents (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    uploaded_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    filename text NOT NULL,
    media_type text NOT NULL,
    byte_size bigint NOT NULL CHECK (byte_size >= 0),
    storage_object_key text NOT NULL,
    checksum_sha256 text,
    status text NOT NULL DEFAULT 'uploaded'
        CHECK (status IN ('uploaded', 'scanning', 'processing', 'indexed', 'failed', 'deleted')),
    retention_until timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);
CREATE INDEX IF NOT EXISTS tenant_documents_project_status_idx
    ON tenant_template.documents (organisation_id, project_id, status);

CREATE TABLE IF NOT EXISTS tenant_template.document_chunks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    document_id uuid NOT NULL REFERENCES tenant_template.documents(id) ON DELETE CASCADE,
    chunk_index integer NOT NULL CHECK (chunk_index >= 0),
    text_content text NOT NULL,
    qdrant_point_id text,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (document_id, chunk_index)
);

CREATE TABLE IF NOT EXISTS tenant_template.integration_connections (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    team_id uuid REFERENCES tenant_template.teams(id) ON DELETE SET NULL,
    provider_key text NOT NULL,
    connection_scope text NOT NULL CHECK (connection_scope IN ('personal', 'team', 'organisation')),
    connected_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    external_account_ref text,
    granted_scopes text[] NOT NULL DEFAULT '{}',
    credential_ref text NOT NULL,
    status text NOT NULL CHECK (status IN ('active', 'expired', 'error', 'revoked', 'disabled')),
    can_read boolean NOT NULL DEFAULT true,
    can_write boolean NOT NULL DEFAULT false,
    token_expires_at timestamptz,
    last_sync_at timestamptz,
    last_attempt_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CHECK (
        (connection_scope = 'personal' AND connected_by IS NOT NULL)
        OR (connection_scope = 'team' AND team_id IS NOT NULL)
        OR connection_scope = 'organisation'
    )
);

CREATE TABLE IF NOT EXISTS tenant_template.integration_permissions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    connection_id uuid NOT NULL REFERENCES tenant_template.integration_connections(id) ON DELETE CASCADE,
    principal_type text NOT NULL CHECK (principal_type IN ('user', 'team', 'agent')),
    principal_id uuid NOT NULL,
    permission_key text NOT NULL,
    granted_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (connection_id, principal_type, principal_id, permission_key)
);

CREATE TABLE IF NOT EXISTS tenant_template.integration_sync_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    connection_id uuid NOT NULL REFERENCES tenant_template.integration_connections(id) ON DELETE CASCADE,
    status text NOT NULL CHECK (status IN ('queued', 'running', 'succeeded', 'failed', 'cancelled')),
    started_at timestamptz,
    finished_at timestamptz,
    records_read bigint NOT NULL DEFAULT 0 CHECK (records_read >= 0),
    records_written bigint NOT NULL DEFAULT 0 CHECK (records_written >= 0),
    error_code text,
    correlation_id uuid NOT NULL DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.approvals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    requested_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    action_type text NOT NULL,
    target_type text NOT NULL,
    target_id uuid,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled', 'expired')),
    reason text NOT NULL,
    requested_at timestamptz NOT NULL DEFAULT now(),
    resolved_at timestamptz
);

CREATE TABLE IF NOT EXISTS tenant_template.approval_decisions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    approval_id uuid NOT NULL REFERENCES tenant_template.approvals(id) ON DELETE CASCADE,
    decided_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    decision text NOT NULL CHECK (decision IN ('approved', 'rejected')),
    comment text,
    decided_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.operational_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE SET NULL,
    source_type text NOT NULL,
    source_id uuid,
    resource_type text,
    resource_id uuid,
    event_type text NOT NULL,
    actor_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    provenance jsonb NOT NULL DEFAULT '{}'::jsonb,
    safe_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tenant_operational_events_project_time_idx
    ON tenant_template.operational_events (organisation_id, project_id, occurred_at DESC);

CREATE TABLE IF NOT EXISTS tenant_template.notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    notification_type text NOT NULL,
    title text NOT NULL,
    body text NOT NULL DEFAULT '',
    resource_type text,
    resource_id uuid,
    read_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tenant_notifications_inbox_idx
    ON tenant_template.notifications (user_id, created_at DESC) WHERE read_at IS NULL;

CREATE TABLE IF NOT EXISTS tenant_template.schedules (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    plugin_key text,
    owner_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    job_type text NOT NULL,
    definition jsonb NOT NULL,
    timezone text NOT NULL DEFAULT 'UTC',
    missed_run_policy text NOT NULL DEFAULT 'skip'
        CHECK (missed_run_policy IN ('skip', 'run_once', 'catch_up')),
    overlap_policy text NOT NULL DEFAULT 'skip'
        CHECK (overlap_policy IN ('skip', 'queue', 'allow')),
    status text NOT NULL DEFAULT 'active'
        CHECK (status IN ('active', 'paused', 'cancelled', 'disabled')),
    next_run_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.schedule_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    schedule_id uuid NOT NULL REFERENCES tenant_template.schedules(id) ON DELETE CASCADE,
    idempotency_key text NOT NULL UNIQUE,
    status text NOT NULL CHECK (status IN ('queued', 'running', 'succeeded', 'failed', 'skipped', 'cancelled')),
    scheduled_for timestamptz NOT NULL,
    started_at timestamptz,
    finished_at timestamptz,
    attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
    error_code text,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.ai_executions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    conversation_id uuid REFERENCES tenant_template.conversations(id) ON DELETE SET NULL,
    initiating_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    agent_key text,
    agent_version text,
    provider_key text NOT NULL,
    model_key text NOT NULL,
    operation text NOT NULL,
    input_tokens bigint CHECK (input_tokens IS NULL OR input_tokens >= 0),
    output_tokens bigint CHECK (output_tokens IS NULL OR output_tokens >= 0),
    provider_cost numeric(24, 8) CHECK (provider_cost IS NULL OR provider_cost >= 0),
    customer_units numeric(24, 8) CHECK (customer_units IS NULL OR customer_units >= 0),
    status text NOT NULL CHECK (status IN ('started', 'succeeded', 'failed', 'blocked')),
    latency_ms bigint CHECK (latency_ms IS NULL OR latency_ms >= 0),
    correlation_id uuid NOT NULL DEFAULT gen_random_uuid(),
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    error_code text
);

CREATE TABLE IF NOT EXISTS tenant_template.locations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    location_type text NOT NULL CHECK (location_type IN ('office', 'project_site', 'customer_site', 'asset')),
    label text NOT NULL,
    latitude numeric(10, 7) NOT NULL CHECK (latitude BETWEEN -90 AND 90),
    longitude numeric(10, 7) NOT NULL CHECK (longitude BETWEEN -180 AND 180),
    precision_meters numeric(12, 2) CHECK (precision_meters IS NULL OR precision_meters >= 0),
    collected_for text NOT NULL,
    retention_until timestamptz,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.plugin_configurations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    plugin_key text NOT NULL,
    configuration jsonb NOT NULL DEFAULT '{}'::jsonb,
    updated_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organisation_id, plugin_key)
);

CREATE TABLE IF NOT EXISTS tenant_template.plugin_records (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE CASCADE,
    plugin_key text NOT NULL,
    record_type text NOT NULL,
    record_data jsonb NOT NULL,
    created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS tenant_template.audit_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organisation_id uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
    project_id uuid REFERENCES tenant_template.projects(id) ON DELETE SET NULL,
    actor_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    actor_type text NOT NULL CHECK (actor_type IN ('user', 'service', 'agent', 'system')),
    action text NOT NULL,
    target_type text NOT NULL,
    target_id uuid,
    outcome text NOT NULL CHECK (outcome IN ('success', 'failure', 'denied')),
    reason text,
    correlation_id uuid,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tenant_audit_events_org_time_idx
    ON tenant_template.audit_events (organisation_id, occurred_at DESC);

-- ---------------------------------------------------------------------------
-- RLS authorization helper and tenant row policies
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION tenant_template.can_access(
    p_organisation_id uuid,
    p_permission_key text,
    p_project_id uuid DEFAULT NULL,
    p_resource_type text DEFAULT NULL,
    p_resource_id uuid DEFAULT NULL
) RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $function$
    SELECT auth.uid() IS NOT NULL
       AND p_organisation_id IS NOT NULL
       AND public.has_permission(
            p_organisation_id,
            p_permission_key,
            p_project_id,
            p_resource_type,
            p_resource_id
       )
$function$;

-- Organisation-scoped tables: project_id is NULL and membership+permission
-- must be present. Project-owned rows require project/resource-scoped access.
ALTER TABLE tenant_template.organisation_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.organisation_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY organisation_settings_access ON tenant_template.organisation_settings
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'organisation.settings.read'));
CREATE POLICY organisation_settings_write ON tenant_template.organisation_settings
    FOR ALL USING (tenant_template.can_access(organisation_id, 'organisation.settings.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'organisation.settings.manage'));

ALTER TABLE tenant_template.departments ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.departments FORCE ROW LEVEL SECURITY;
CREATE POLICY departments_access ON tenant_template.departments
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'teams.read'));
CREATE POLICY departments_write ON tenant_template.departments
    FOR ALL USING (tenant_template.can_access(organisation_id, 'teams.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'teams.manage'));

ALTER TABLE tenant_template.teams ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.teams FORCE ROW LEVEL SECURITY;
CREATE POLICY teams_access ON tenant_template.teams
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'teams.read'));
CREATE POLICY teams_write ON tenant_template.teams
    FOR ALL USING (tenant_template.can_access(organisation_id, 'teams.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'teams.manage'));

ALTER TABLE tenant_template.projects ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.projects FORCE ROW LEVEL SECURITY;
CREATE POLICY projects_access ON tenant_template.projects
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'projects.read', id, 'project', id));
CREATE POLICY projects_insert ON tenant_template.projects
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'projects.create'));
CREATE POLICY projects_update ON tenant_template.projects
    FOR UPDATE
    USING (tenant_template.can_access(organisation_id, 'projects.manage', id, 'project', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'projects.manage', id, 'project', id));
CREATE POLICY projects_delete ON tenant_template.projects
    FOR DELETE USING (tenant_template.can_access(organisation_id, 'projects.manage', id, 'project', id));

ALTER TABLE tenant_template.project_teams ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.project_teams FORCE ROW LEVEL SECURITY;
CREATE POLICY project_teams_access ON tenant_template.project_teams
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'projects.read', project_id, 'project', project_id));
CREATE POLICY project_teams_write ON tenant_template.project_teams
    FOR ALL USING (tenant_template.can_access(organisation_id, 'projects.manage', project_id, 'project', project_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'projects.manage', project_id, 'project', project_id));

ALTER TABLE tenant_template.workflows ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.workflows FORCE ROW LEVEL SECURITY;
CREATE POLICY workflows_access ON tenant_template.workflows
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'workflows.read', project_id, 'workflow', id));
CREATE POLICY workflows_write ON tenant_template.workflows
    FOR ALL USING (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow', id));
CREATE POLICY workflows_create ON tenant_template.workflows
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.create', project_id, 'workflow', id));

ALTER TABLE tenant_template.workflow_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.workflow_versions FORCE ROW LEVEL SECURITY;
CREATE POLICY workflow_versions_access ON tenant_template.workflow_versions
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'workflows.read', project_id, 'workflow_version', id));
CREATE POLICY workflow_versions_write ON tenant_template.workflow_versions
    FOR ALL USING (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_version', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_version', id));

ALTER TABLE tenant_template.workflow_stages ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.workflow_stages FORCE ROW LEVEL SECURITY;
CREATE POLICY workflow_stages_access ON tenant_template.workflow_stages
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'workflows.read', project_id, 'workflow_stage', id));
CREATE POLICY workflow_stages_write ON tenant_template.workflow_stages
    FOR ALL USING (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_stage', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_stage', id));

ALTER TABLE tenant_template.workflow_transitions ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.workflow_transitions FORCE ROW LEVEL SECURITY;
CREATE POLICY workflow_transitions_access ON tenant_template.workflow_transitions
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'workflows.read', project_id, 'workflow_transition', id));
CREATE POLICY workflow_transitions_write ON tenant_template.workflow_transitions
    FOR ALL USING (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_transition', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_transition', id));

ALTER TABLE tenant_template.workflow_executions ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.workflow_executions FORCE ROW LEVEL SECURITY;
CREATE POLICY workflow_executions_access ON tenant_template.workflow_executions
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'workflows.read', project_id, 'workflow_execution', id));
CREATE POLICY workflow_executions_write ON tenant_template.workflow_executions
    FOR ALL USING (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_execution', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.manage', project_id, 'workflow_execution', id));

ALTER TABLE tenant_template.workflow_execution_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.workflow_execution_events FORCE ROW LEVEL SECURITY;
CREATE POLICY workflow_execution_events_access ON tenant_template.workflow_execution_events
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'workflows.read', project_id, 'workflow_execution_event', id));
CREATE POLICY workflow_execution_events_write ON tenant_template.workflow_execution_events
    FOR ALL USING (tenant_template.can_access(organisation_id, 'workflows.execute', project_id, 'workflow_execution_event', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'workflows.execute', project_id, 'workflow_execution_event', id));

ALTER TABLE tenant_template.tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.tasks FORCE ROW LEVEL SECURITY;
CREATE POLICY tasks_access ON tenant_template.tasks
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'tasks.read', project_id, 'task', id));
CREATE POLICY tasks_write ON tenant_template.tasks
    FOR ALL USING (tenant_template.can_access(organisation_id, 'tasks.manage', project_id, 'task', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'tasks.manage', project_id, 'task', id));
CREATE POLICY tasks_create ON tenant_template.tasks
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'tasks.create', project_id, 'task', id));

ALTER TABLE tenant_template.commitments ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.commitments FORCE ROW LEVEL SECURITY;
CREATE POLICY commitments_access ON tenant_template.commitments
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'commitments.read', project_id, 'commitment', id));
CREATE POLICY commitments_write ON tenant_template.commitments
    FOR ALL USING (tenant_template.can_access(organisation_id, 'commitments.manage', project_id, 'commitment', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'commitments.manage', project_id, 'commitment', id));
CREATE POLICY commitments_create ON tenant_template.commitments
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'commitments.create', project_id, 'commitment', id));

ALTER TABLE tenant_template.risks ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.risks FORCE ROW LEVEL SECURITY;
CREATE POLICY risks_access ON tenant_template.risks
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'risks.read', project_id, 'risk', id));
CREATE POLICY risks_write ON tenant_template.risks
    FOR ALL USING (tenant_template.can_access(organisation_id, 'risks.manage', project_id, 'risk', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'risks.manage', project_id, 'risk', id));
CREATE POLICY risks_create ON tenant_template.risks
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'risks.create', project_id, 'risk', id));

ALTER TABLE tenant_template.tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.tickets FORCE ROW LEVEL SECURITY;
CREATE POLICY tickets_access ON tenant_template.tickets
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'tickets.read', project_id, 'ticket', id));
CREATE POLICY tickets_write ON tenant_template.tickets
    FOR ALL USING (tenant_template.can_access(organisation_id, 'tickets.manage', project_id, 'ticket', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'tickets.manage', project_id, 'ticket', id));
CREATE POLICY tickets_create ON tenant_template.tickets
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'tickets.create', project_id, 'ticket', id));

ALTER TABLE tenant_template.ticket_comments ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.ticket_comments FORCE ROW LEVEL SECURITY;
CREATE POLICY ticket_comments_access ON tenant_template.ticket_comments
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'tickets.read', project_id, 'ticket', ticket_id));
CREATE POLICY ticket_comments_write ON tenant_template.ticket_comments
    FOR ALL USING (tenant_template.can_access(organisation_id, 'tickets.comment', project_id, 'ticket', ticket_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'tickets.comment', project_id, 'ticket', ticket_id));

ALTER TABLE tenant_template.conversations ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.conversations FORCE ROW LEVEL SECURITY;
CREATE POLICY conversations_access ON tenant_template.conversations
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'conversations.read', project_id, 'conversation', id));
CREATE POLICY conversations_write ON tenant_template.conversations
    FOR ALL USING (tenant_template.can_access(organisation_id, 'conversations.manage', project_id, 'conversation', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'conversations.manage', project_id, 'conversation', id));
CREATE POLICY conversations_create ON tenant_template.conversations
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'conversations.create', project_id, 'conversation', id));

ALTER TABLE tenant_template.conversation_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.conversation_messages FORCE ROW LEVEL SECURITY;
CREATE POLICY conversation_messages_access ON tenant_template.conversation_messages
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'conversations.read', project_id, 'conversation', conversation_id));
CREATE POLICY conversation_messages_write ON tenant_template.conversation_messages
    FOR ALL USING (tenant_template.can_access(organisation_id, 'conversations.manage', project_id, 'conversation', conversation_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'conversations.manage', project_id, 'conversation', conversation_id));

ALTER TABLE tenant_template.message_resource_refs ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.message_resource_refs FORCE ROW LEVEL SECURITY;
CREATE POLICY message_resource_refs_access ON tenant_template.message_resource_refs
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'conversations.read', project_id, resource_type, resource_id));
CREATE POLICY message_resource_refs_write ON tenant_template.message_resource_refs
    FOR ALL USING (tenant_template.can_access(organisation_id, 'conversations.manage', project_id, resource_type, resource_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'conversations.manage', project_id, resource_type, resource_id));

ALTER TABLE tenant_template.organisation_memory ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.organisation_memory FORCE ROW LEVEL SECURITY;
CREATE POLICY organisation_memory_access ON tenant_template.organisation_memory
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'knowledge.read'));
CREATE POLICY organisation_memory_write ON tenant_template.organisation_memory
    FOR ALL USING (tenant_template.can_access(organisation_id, 'knowledge.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'knowledge.manage'));

ALTER TABLE tenant_template.project_memory ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.project_memory FORCE ROW LEVEL SECURITY;
CREATE POLICY project_memory_access ON tenant_template.project_memory
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'knowledge.read', project_id, 'project_memory', id));
CREATE POLICY project_memory_write ON tenant_template.project_memory
    FOR ALL USING (tenant_template.can_access(organisation_id, 'knowledge.manage', project_id, 'project_memory', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'knowledge.manage', project_id, 'project_memory', id));

ALTER TABLE tenant_template.documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.documents FORCE ROW LEVEL SECURITY;
CREATE POLICY documents_access ON tenant_template.documents
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'documents.read', project_id, 'document', id));
CREATE POLICY documents_write ON tenant_template.documents
    FOR ALL USING (tenant_template.can_access(organisation_id, 'documents.manage', project_id, 'document', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'documents.manage', project_id, 'document', id));

ALTER TABLE tenant_template.document_chunks ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.document_chunks FORCE ROW LEVEL SECURITY;
CREATE POLICY document_chunks_access ON tenant_template.document_chunks
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'documents.read', project_id, 'document', document_id));
CREATE POLICY document_chunks_write ON tenant_template.document_chunks
    FOR ALL USING (tenant_template.can_access(organisation_id, 'documents.manage', project_id, 'document', document_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'documents.manage', project_id, 'document', document_id));

ALTER TABLE tenant_template.integration_connections ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.integration_connections FORCE ROW LEVEL SECURITY;
CREATE POLICY integration_connections_access ON tenant_template.integration_connections
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'integrations.read'));
CREATE POLICY integration_connections_write ON tenant_template.integration_connections
    FOR ALL USING (tenant_template.can_access(organisation_id, 'integrations.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'integrations.manage'));

ALTER TABLE tenant_template.integration_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.integration_permissions FORCE ROW LEVEL SECURITY;
CREATE POLICY integration_permissions_access ON tenant_template.integration_permissions
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'integrations.read'));
CREATE POLICY integration_permissions_write ON tenant_template.integration_permissions
    FOR ALL USING (tenant_template.can_access(organisation_id, 'integrations.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'integrations.manage'));

ALTER TABLE tenant_template.integration_sync_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.integration_sync_runs FORCE ROW LEVEL SECURITY;
CREATE POLICY integration_sync_runs_access ON tenant_template.integration_sync_runs
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'integrations.read'));
CREATE POLICY integration_sync_runs_write ON tenant_template.integration_sync_runs
    FOR ALL USING (tenant_template.can_access(organisation_id, 'integrations.sync'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'integrations.sync'));

ALTER TABLE tenant_template.approvals ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.approvals FORCE ROW LEVEL SECURITY;
CREATE POLICY approvals_access ON tenant_template.approvals
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'approvals.read', project_id, 'approval', id));
CREATE POLICY approvals_write ON tenant_template.approvals
    FOR ALL USING (tenant_template.can_access(organisation_id, 'approvals.manage', project_id, 'approval', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'approvals.manage', project_id, 'approval', id));
CREATE POLICY approvals_request ON tenant_template.approvals
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'approvals.request', project_id, 'approval', id));

ALTER TABLE tenant_template.approval_decisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.approval_decisions FORCE ROW LEVEL SECURITY;
CREATE POLICY approval_decisions_access ON tenant_template.approval_decisions
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'approvals.read', project_id, 'approval', approval_id));
CREATE POLICY approval_decisions_write ON tenant_template.approval_decisions
    FOR ALL USING (tenant_template.can_access(organisation_id, 'approvals.decide', project_id, 'approval', approval_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'approvals.decide', project_id, 'approval', approval_id));

ALTER TABLE tenant_template.operational_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.operational_events FORCE ROW LEVEL SECURITY;
CREATE POLICY operational_events_access ON tenant_template.operational_events
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'events.read', project_id, resource_type, resource_id));
CREATE POLICY operational_events_write ON tenant_template.operational_events
    FOR ALL USING (tenant_template.can_access(organisation_id, 'events.write', project_id, resource_type, resource_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'events.write', project_id, resource_type, resource_id));

ALTER TABLE tenant_template.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.notifications FORCE ROW LEVEL SECURITY;
CREATE POLICY notifications_access ON tenant_template.notifications
    FOR SELECT USING (
        user_id = (select auth.uid())
        AND tenant_template.can_access(organisation_id, 'notifications.read', project_id, resource_type, resource_id)
    )
;
CREATE POLICY notifications_write ON tenant_template.notifications
    FOR INSERT WITH CHECK (
        tenant_template.can_access(organisation_id, 'notifications.send', project_id, resource_type, resource_id)
    );
CREATE POLICY notifications_update_own ON tenant_template.notifications
    FOR UPDATE
    USING (user_id = (select auth.uid()))
    WITH CHECK (user_id = (select auth.uid()));

ALTER TABLE tenant_template.schedules ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.schedules FORCE ROW LEVEL SECURITY;
CREATE POLICY schedules_access ON tenant_template.schedules
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'schedules.read', project_id, 'schedule', id));
CREATE POLICY schedules_write ON tenant_template.schedules
    FOR ALL USING (tenant_template.can_access(organisation_id, 'schedules.manage', project_id, 'schedule', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'schedules.manage', project_id, 'schedule', id));
CREATE POLICY schedules_create ON tenant_template.schedules
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'schedules.create', project_id, 'schedule', id));

ALTER TABLE tenant_template.schedule_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.schedule_runs FORCE ROW LEVEL SECURITY;
CREATE POLICY schedule_runs_access ON tenant_template.schedule_runs
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'schedules.read', project_id, 'schedule', schedule_id));
CREATE POLICY schedule_runs_write ON tenant_template.schedule_runs
    FOR ALL USING (tenant_template.can_access(organisation_id, 'schedules.execute', project_id, 'schedule', schedule_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'schedules.execute', project_id, 'schedule', schedule_id));

ALTER TABLE tenant_template.ai_executions ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.ai_executions FORCE ROW LEVEL SECURITY;
CREATE POLICY ai_executions_access ON tenant_template.ai_executions
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'ai.executions.read', project_id, 'conversation', conversation_id));
CREATE POLICY ai_executions_write ON tenant_template.ai_executions
    FOR ALL USING (tenant_template.can_access(organisation_id, 'ai.execute', project_id, 'conversation', conversation_id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'ai.execute', project_id, 'conversation', conversation_id));

ALTER TABLE tenant_template.locations ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.locations FORCE ROW LEVEL SECURITY;
CREATE POLICY locations_access ON tenant_template.locations
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'locations.read', project_id, 'location', id));
CREATE POLICY locations_write ON tenant_template.locations
    FOR ALL USING (tenant_template.can_access(organisation_id, 'locations.manage', project_id, 'location', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'locations.manage', project_id, 'location', id));
CREATE POLICY locations_create ON tenant_template.locations
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'locations.create', project_id, 'location', id));

ALTER TABLE tenant_template.plugin_configurations ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.plugin_configurations FORCE ROW LEVEL SECURITY;
CREATE POLICY plugin_configurations_access ON tenant_template.plugin_configurations
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'plugins.configuration.read'));
CREATE POLICY plugin_configurations_write ON tenant_template.plugin_configurations
    FOR ALL USING (tenant_template.can_access(organisation_id, 'plugins.configuration.manage'))
    WITH CHECK (tenant_template.can_access(organisation_id, 'plugins.configuration.manage'));

ALTER TABLE tenant_template.plugin_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.plugin_records FORCE ROW LEVEL SECURITY;
CREATE POLICY plugin_records_access ON tenant_template.plugin_records
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'plugins.records.read', project_id, 'plugin_record', id));
CREATE POLICY plugin_records_write ON tenant_template.plugin_records
    FOR ALL USING (tenant_template.can_access(organisation_id, 'plugins.records.write', project_id, 'plugin_record', id))
    WITH CHECK (tenant_template.can_access(organisation_id, 'plugins.records.write', project_id, 'plugin_record', id));

ALTER TABLE tenant_template.audit_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_template.audit_events FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_audit_events_read ON tenant_template.audit_events
    FOR SELECT USING (tenant_template.can_access(organisation_id, 'audit.read', project_id, target_type, target_id));
CREATE POLICY tenant_audit_events_insert ON tenant_template.audit_events
    FOR INSERT WITH CHECK (tenant_template.can_access(organisation_id, 'audit.write', project_id, target_type, target_id));

-- ---------------------------------------------------------------------------
-- Public-schema RLS. Tables without a matching policy are intentionally
-- inaccessible to the runtime role (default deny); grant access narrowly.
-- ---------------------------------------------------------------------------

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;
CREATE POLICY users_self_read ON public.users
    FOR SELECT USING (id = (select auth.uid()));
CREATE POLICY users_self_update ON public.users
    FOR UPDATE USING (id = (select auth.uid()))
    WITH CHECK (id = (select auth.uid()));

ALTER TABLE public.user_contacts ENABLE ROW LEVEL SECURITY;
CREATE POLICY user_contacts_self ON public.user_contacts
    USING (user_id = (select auth.uid()))
    WITH CHECK (user_id = (select auth.uid()));

ALTER TABLE public.security_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY security_events_read ON public.security_events
    FOR SELECT USING (
        user_id = (select auth.uid())
        OR public.has_permission(organisation_id, 'platform.security.read')
    );
ALTER TABLE public.organisations ENABLE ROW LEVEL SECURITY;
CREATE POLICY organisations_read ON public.organisations
    FOR SELECT USING (
        public.has_permission(id, 'organisations.read')
        OR public.has_permission(id, 'platform.organisations.read')
    );
CREATE POLICY organisations_update ON public.organisations
    FOR UPDATE USING (public.has_permission(id, 'organisations.manage'))
    WITH CHECK (public.has_permission(id, 'organisations.manage'));

ALTER TABLE public.organisation_memberships ENABLE ROW LEVEL SECURITY;
CREATE POLICY organisation_memberships_read ON public.organisation_memberships
    FOR SELECT USING (
        user_id = (select auth.uid())
        OR public.has_permission(organisation_id, 'memberships.read')
    );
CREATE POLICY organisation_memberships_manage ON public.organisation_memberships
    FOR ALL USING (public.has_permission(organisation_id, 'memberships.manage'))
    WITH CHECK (public.has_permission(organisation_id, 'memberships.manage'));

ALTER TABLE public.roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY roles_read ON public.roles
    FOR SELECT USING (
        is_system
        OR (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'rbac.roles.read'))
        OR (role_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.read'))
    );
CREATE POLICY roles_manage ON public.roles
    FOR ALL USING (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'rbac.roles.manage'))
        OR (role_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.manage'))
    )
    WITH CHECK (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'rbac.roles.manage'))
        OR (role_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.manage'))
    );

ALTER TABLE public.permissions ENABLE ROW LEVEL SECURITY;
CREATE POLICY permissions_read ON public.permissions FOR SELECT USING (true);

ALTER TABLE public.role_permissions ENABLE ROW LEVEL SECURITY;
CREATE POLICY role_permissions_read ON public.role_permissions FOR SELECT USING (
    EXISTS (
        SELECT 1 FROM public.roles r
        WHERE r.id = role_id
          AND (
              r.is_system
              OR (r.organisation_id IS NOT NULL AND public.has_permission(r.organisation_id, 'rbac.roles.read'))
              OR (r.role_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.read'))
          )
    )
);
CREATE POLICY role_permissions_manage ON public.role_permissions
    FOR ALL USING (
        EXISTS (
            SELECT 1 FROM public.roles r
            WHERE r.id = role_id
              AND (
                  (r.organisation_id IS NOT NULL AND public.has_permission(r.organisation_id, 'rbac.roles.manage'))
                  OR (r.role_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.manage'))
              )
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.roles r
            WHERE r.id = role_id
              AND (
                  (r.organisation_id IS NOT NULL AND public.has_permission(r.organisation_id, 'rbac.roles.manage'))
                  OR (r.role_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.manage'))
              )
        )
    );

ALTER TABLE public.role_assignments ENABLE ROW LEVEL SECURITY;
CREATE POLICY role_assignments_read ON public.role_assignments
    FOR SELECT USING (
        user_id = (select auth.uid())
        OR (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'rbac.assignments.read'))
        OR (scope_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.read'))
    );
CREATE POLICY role_assignments_manage ON public.role_assignments
    FOR ALL USING (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'rbac.assignments.manage'))
        OR (scope_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.manage'))
    )
    WITH CHECK (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'rbac.assignments.manage'))
        OR (scope_type = 'platform' AND public.has_permission(NULL, 'platform.rbac.manage'))
    );

ALTER TABLE public.team_memberships ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_memberships_read ON public.team_memberships
    FOR SELECT USING (
        user_id = (select auth.uid())
        OR public.has_permission(organisation_id, 'teams.read')
    );
CREATE POLICY team_memberships_manage ON public.team_memberships
    FOR ALL USING (public.has_permission(organisation_id, 'teams.manage'))
    WITH CHECK (public.has_permission(organisation_id, 'teams.manage'));

-- Default-deny platform tables are intentionally isolated behind trusted
-- backend services until a narrowly scoped public policy is added.
ALTER TABLE public.plans ENABLE ROW LEVEL SECURITY;
CREATE POLICY plans_read ON public.plans FOR SELECT USING (is_active);
ALTER TABLE public.plan_entitlements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.subscriptions ENABLE ROW LEVEL SECURITY;
CREATE POLICY subscriptions_read ON public.subscriptions
    FOR SELECT USING (public.has_permission(organisation_id, 'billing.read'));
ALTER TABLE public.invoices ENABLE ROW LEVEL SECURITY;
CREATE POLICY invoices_read ON public.invoices
    FOR SELECT USING (
        public.has_permission(organisation_id, 'billing.read')
        OR public.has_permission(organisation_id, 'platform.billing.read')
    );
ALTER TABLE public.invoice_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY invoice_items_read ON public.invoice_items
    FOR SELECT USING (
        EXISTS (
            SELECT 1 FROM public.invoices invoice
            WHERE invoice.id = invoice_id
              AND (
                  public.has_permission(invoice.organisation_id, 'billing.read')
                  OR public.has_permission(invoice.organisation_id, 'platform.billing.read')
              )
        )
    );
ALTER TABLE public.billing_disputes ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_disputes_read ON public.billing_disputes
    FOR SELECT USING (
        public.has_permission(organisation_id, 'billing.read')
        OR public.has_permission(organisation_id, 'platform.billing.read')
    );
ALTER TABLE public.organisation_entitlements ENABLE ROW LEVEL SECURITY;
CREATE POLICY organisation_entitlements_read ON public.organisation_entitlements
    FOR SELECT USING (public.has_permission(organisation_id, 'entitlements.read'));
ALTER TABLE public.usage_ledger ENABLE ROW LEVEL SECURITY;
CREATE POLICY usage_ledger_read ON public.usage_ledger
    FOR SELECT USING (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'usage.read'))
        OR public.has_permission(NULL, 'platform.usage.read')
    );
ALTER TABLE public.plugin_catalog ENABLE ROW LEVEL SECURITY;
CREATE POLICY plugin_catalog_read ON public.plugin_catalog
    FOR SELECT USING (
        lifecycle_state = 'published'
        OR public.has_permission(NULL, 'platform.plugins.manage')
    );
ALTER TABLE public.plugin_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.plugin_dependencies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.plan_plugin_entitlements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organisation_plugins ENABLE ROW LEVEL SECURITY;
CREATE POLICY organisation_plugins_read ON public.organisation_plugins
    FOR SELECT USING (
        public.has_permission(organisation_id, 'plugins.read')
        OR public.has_permission(NULL, 'platform.plugins.manage')
    );
ALTER TABLE public.plugin_admin_audit ENABLE ROW LEVEL SECURITY;
CREATE POLICY plugin_admin_audit_read ON public.plugin_admin_audit
    FOR SELECT USING (public.has_permission(NULL, 'platform.plugins.audit.read'));
ALTER TABLE public.plugin_health_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY plugin_health_events_read ON public.plugin_health_events
    FOR SELECT USING (
        public.has_permission(NULL, 'platform.plugins.manage')
        OR (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'plugins.read'))
    );
ALTER TABLE public.api_applications ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_applications_read ON public.api_applications
    FOR SELECT USING (public.has_permission(organisation_id, 'developer_apps.read'));
CREATE POLICY api_applications_manage ON public.api_applications
    FOR ALL USING (public.has_permission(organisation_id, 'developer_apps.manage'))
    WITH CHECK (public.has_permission(organisation_id, 'developer_apps.manage'));
ALTER TABLE public.api_credentials ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_credentials_access ON public.api_credentials
    FOR ALL USING (
        EXISTS (
            SELECT 1 FROM public.api_applications application
            WHERE application.id = application_id
              AND public.has_permission(application.organisation_id, 'developer_apps.manage')
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.api_applications application
            WHERE application.id = application_id
              AND public.has_permission(application.organisation_id, 'developer_apps.manage')
        )
    );
ALTER TABLE public.api_scopes ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_scopes_read ON public.api_scopes FOR SELECT USING (true);
ALTER TABLE public.api_credential_scopes ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_credential_scopes_access ON public.api_credential_scopes
    FOR ALL USING (
        EXISTS (
            SELECT 1
            FROM public.api_credentials credential
            JOIN public.api_applications application ON application.id = credential.application_id
            WHERE credential.id = credential_id
              AND public.has_permission(application.organisation_id, 'developer_apps.manage')
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM public.api_credentials credential
            JOIN public.api_applications application ON application.id = credential.application_id
            WHERE credential.id = credential_id
              AND public.has_permission(application.organisation_id, 'developer_apps.manage')
        )
    );
ALTER TABLE public.oauth_authorization_grants ENABLE ROW LEVEL SECURITY;
CREATE POLICY oauth_grants_read ON public.oauth_authorization_grants
    FOR SELECT USING (
        user_id = (select auth.uid())
        OR public.has_permission(organisation_id, 'developer_apps.manage')
    );
ALTER TABLE public.oauth_refresh_tokens ENABLE ROW LEVEL SECURITY;
CREATE POLICY oauth_refresh_tokens_access ON public.oauth_refresh_tokens
    FOR ALL USING (
        EXISTS (
            SELECT 1 FROM public.oauth_authorization_grants grant_record
            WHERE grant_record.id = grant_id
              AND (
                  grant_record.user_id = (select auth.uid())
                  OR public.has_permission(grant_record.organisation_id, 'developer_apps.manage')
              )
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.oauth_authorization_grants grant_record
            WHERE grant_record.id = grant_id
              AND (
                  grant_record.user_id = (select auth.uid())
                  OR public.has_permission(grant_record.organisation_id, 'developer_apps.manage')
              )
        )
    );
ALTER TABLE public.api_usage ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_usage_read ON public.api_usage
    FOR SELECT USING (
        public.has_permission(organisation_id, 'api.usage.read')
        OR public.has_permission(NULL, 'platform.usage.read')
    );
ALTER TABLE public.webhook_endpoints ENABLE ROW LEVEL SECURITY;
CREATE POLICY webhook_endpoints_access ON public.webhook_endpoints
    FOR ALL USING (public.has_permission(organisation_id, 'webhooks.manage'))
    WITH CHECK (public.has_permission(organisation_id, 'webhooks.manage'));
ALTER TABLE public.webhook_deliveries ENABLE ROW LEVEL SECURITY;
CREATE POLICY webhook_deliveries_read ON public.webhook_deliveries
    FOR SELECT USING (
        EXISTS (
            SELECT 1 FROM public.webhook_endpoints endpoint
            WHERE endpoint.id = endpoint_id
              AND public.has_permission(endpoint.organisation_id, 'webhooks.read')
        )
    );
ALTER TABLE public.integration_providers ENABLE ROW LEVEL SECURITY;
CREATE POLICY integration_providers_read ON public.integration_providers
    FOR SELECT USING (is_enabled OR public.has_permission(NULL, 'platform.integrations.manage'));
ALTER TABLE public.ai_provider_configs ENABLE ROW LEVEL SECURITY;
CREATE POLICY ai_provider_configs_read ON public.ai_provider_configs
    FOR SELECT USING (
        (environment = 'platform' AND public.has_permission(NULL, 'platform.ai.configure'))
        OR (environment = 'business' AND public.has_permission(NULL, 'platform.ai.configure'))
    );
ALTER TABLE public.service_configs ENABLE ROW LEVEL SECURITY;
CREATE POLICY service_configs_read ON public.service_configs
    FOR SELECT USING (public.has_permission(NULL, 'platform.services.configure'));
ALTER TABLE public.audit_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY audit_events_read ON public.audit_events
    FOR SELECT USING (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'audit.read'))
        OR public.has_permission(NULL, 'platform.audit.read')
    );
ALTER TABLE public.support_access_grants ENABLE ROW LEVEL SECURITY;
CREATE POLICY support_access_grants_read ON public.support_access_grants
    FOR SELECT USING (
        support_user_id = (select auth.uid())
        OR public.has_permission(NULL, 'platform.support_access.manage')
    );
ALTER TABLE public.platform_support_cases ENABLE ROW LEVEL SECURITY;
CREATE POLICY platform_support_cases_read ON public.platform_support_cases
    FOR SELECT USING (public.has_permission(NULL, 'platform.support_access.manage'));
ALTER TABLE public.platform_job_records ENABLE ROW LEVEL SECURITY;
CREATE POLICY platform_job_records_read ON public.platform_job_records
    FOR SELECT USING (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'jobs.read'))
        OR public.has_permission(NULL, 'platform.jobs.read')
    );
ALTER TABLE public.platform_job_attempts ENABLE ROW LEVEL SECURITY;
CREATE POLICY platform_job_attempts_read ON public.platform_job_attempts
    FOR SELECT USING (
        EXISTS (
            SELECT 1 FROM public.platform_job_records job
            WHERE job.id = job_id
              AND (
                  (job.organisation_id IS NOT NULL AND public.has_permission(job.organisation_id, 'jobs.read'))
                  OR public.has_permission(NULL, 'platform.jobs.read')
              )
        )
    );
ALTER TABLE public.scheduled_tasks ENABLE ROW LEVEL SECURITY;
CREATE POLICY scheduled_tasks_read ON public.scheduled_tasks
    FOR SELECT USING (
        (organisation_id IS NOT NULL AND public.has_permission(organisation_id, 'schedules.read'))
        OR public.has_permission(NULL, 'platform.jobs.read')
    );
ALTER TABLE public.transactional_outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.webhook_inbox ENABLE ROW LEVEL SECURITY;

-- Provision a real per-organisation schema from the private tenant template.
-- Only the trusted backend service_role may invoke this function. Schema names
-- come from the validated organisations row, never from a client argument.
CREATE OR REPLACE FUNCTION public.provision_tenant_schema(p_organisation_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    target_schema name;
    tenant_table record;
    foreign_key record;
    tenant_policy record;
    policy_command text;
    policy_using text;
    policy_check text;
    policy_ddl text;
    tenant_helper_ddl text;
BEGIN
    SELECT schema_name
      INTO target_schema
      FROM public.organisations
     WHERE id = p_organisation_id
       AND status = 'provisioning'
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'organisation is missing or not in provisioning state';
    END IF;

    IF target_schema !~ '^tenant_[a-z0-9_]{1,48}$'
       OR EXISTS (
           SELECT 1 FROM pg_catalog.pg_namespace
           WHERE nspname = target_schema
       ) THEN
        RAISE EXCEPTION 'invalid or already provisioned tenant schema';
    END IF;

    EXECUTE pg_catalog.format('CREATE SCHEMA %I', target_schema);

    SELECT pg_catalog.pg_get_functiondef(p.oid)
      INTO tenant_helper_ddl
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'tenant_template'
       AND p.proname = 'can_access'
       AND p.pronargs = 5;

    IF tenant_helper_ddl IS NULL THEN
        RAISE EXCEPTION 'tenant authorization helper is missing';
    END IF;

    EXECUTE pg_catalog.replace(
        tenant_helper_ddl,
        'tenant_template.',
        pg_catalog.format('%I.', target_schema)
    );

    FOR tenant_table IN
        SELECT c.relname, c.relrowsecurity, c.relforcerowsecurity
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'tenant_template'
          AND c.relkind = 'r'
        ORDER BY c.relname
    LOOP
        EXECUTE pg_catalog.format(
            'CREATE TABLE %I.%I (LIKE tenant_template.%I INCLUDING ALL)',
            target_schema,
            tenant_table.relname,
            tenant_table.relname
        );

        IF tenant_table.relrowsecurity THEN
            EXECUTE pg_catalog.format(
                'ALTER TABLE %I.%I ENABLE ROW LEVEL SECURITY',
                target_schema,
                tenant_table.relname
            );
        END IF;
        IF tenant_table.relforcerowsecurity THEN
            EXECUTE pg_catalog.format(
                'ALTER TABLE %I.%I FORCE ROW LEVEL SECURITY',
                target_schema,
                tenant_table.relname
            );
        END IF;

        FOR tenant_policy IN
            SELECT polname,
                   polcmd,
                   polroles,
                   pg_catalog.pg_get_expr(polqual, polrelid) AS using_expression,
                   pg_catalog.pg_get_expr(polwithcheck, polrelid) AS check_expression
            FROM pg_catalog.pg_policy
            WHERE polrelid = pg_catalog.format(
                'tenant_template.%I', tenant_table.relname
            )::pg_catalog.regclass
            ORDER BY polname
        LOOP
            IF tenant_policy.polroles <> ARRAY[0::oid] THEN
                RAISE EXCEPTION 'tenant policies must not specify database roles';
            END IF;

            policy_command := CASE tenant_policy.polcmd
                WHEN '*' THEN 'ALL'
                WHEN 'r' THEN 'SELECT'
                WHEN 'a' THEN 'INSERT'
                WHEN 'w' THEN 'UPDATE'
                WHEN 'd' THEN 'DELETE'
                ELSE NULL
            END;
            IF policy_command IS NULL THEN
                RAISE EXCEPTION 'unsupported tenant policy command';
            END IF;

            policy_ddl := pg_catalog.format(
                'CREATE POLICY %I ON %I.%I FOR %s',
                tenant_policy.polname,
                target_schema,
                tenant_table.relname,
                policy_command
            );
            policy_using := tenant_policy.using_expression;
            policy_check := tenant_policy.check_expression;

            IF policy_using IS NOT NULL THEN
                policy_ddl := policy_ddl || pg_catalog.format(
                    ' USING (%s)',
                    pg_catalog.replace(
                        policy_using,
                        'tenant_template.',
                        pg_catalog.format('%I.', target_schema)
                    )
                );
            END IF;
            IF policy_check IS NOT NULL THEN
                policy_ddl := policy_ddl || pg_catalog.format(
                    ' WITH CHECK (%s)',
                    pg_catalog.replace(
                        policy_check,
                        'tenant_template.',
                        pg_catalog.format('%I.', target_schema)
                    )
                );
            END IF;
            EXECUTE policy_ddl;
        END LOOP;
    END LOOP;

    -- Add foreign keys only after every tenant table exists. The template
    -- contains cross-table references whose alphabetic table order can place
    -- a referencing table before the referenced table.
    FOR tenant_table IN
        SELECT c.relname
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'tenant_template'
          AND c.relkind = 'r'
        ORDER BY c.relname
    LOOP
        FOR foreign_key IN
            SELECT conname, pg_catalog.pg_get_constraintdef(oid) AS definition
            FROM pg_catalog.pg_constraint
            WHERE conrelid = pg_catalog.format(
                'tenant_template.%I', tenant_table.relname
            )::pg_catalog.regclass
              AND contype = 'f'
        LOOP
            EXECUTE pg_catalog.format(
                'ALTER TABLE %I.%I ADD CONSTRAINT %I %s',
                target_schema,
                tenant_table.relname,
                foreign_key.conname,
                pg_catalog.replace(
                    foreign_key.definition,
                    'tenant_template.',
                    pg_catalog.format('%I.', target_schema)
                )
            );
        END LOOP;
    END LOOP;

    EXECUTE pg_catalog.format('GRANT USAGE ON SCHEMA %I TO authenticated, service_role', target_schema);
    EXECUTE pg_catalog.format(
        'GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA %I TO authenticated',
        target_schema
    );
    EXECUTE pg_catalog.format(
        'GRANT ALL ON ALL TABLES IN SCHEMA %I TO service_role',
        target_schema
    );
    EXECUTE pg_catalog.format(
        'GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA %I TO authenticated, service_role',
        target_schema
    );

    RETURN target_schema::text;
END;
$function$;

-- Supabase Data API grants and default privileges. RLS policies remain the
-- row-level authority. Client roles get no anonymous access; tables with no
-- matching policy remain default-deny for authenticated users. Keep
-- service_role credentials on trusted servers only because it bypasses RLS.
REVOKE ALL ON SCHEMA public FROM anon;
GRANT USAGE ON SCHEMA public TO authenticated, service_role;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
REVOKE UPDATE ON public.users FROM authenticated;
GRANT SELECT ON public.users TO authenticated;
GRANT UPDATE (display_name, updated_at) ON public.users TO authenticated;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
REVOKE ALL ON SCHEMA tenant_template FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    REVOKE ALL ON TABLES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    REVOKE ALL ON SEQUENCES FROM anon, authenticated;

REVOKE ALL ON FUNCTION public.has_permission(uuid, text, uuid, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.has_permission(uuid, text, uuid, text, uuid)
    TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.sync_auth_user_profile() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.validate_role_assignment() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.provision_tenant_schema(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.provision_tenant_schema(uuid) TO service_role;

COMMIT;

