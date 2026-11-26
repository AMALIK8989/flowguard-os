from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from uuid import uuid4

from fastapi.testclient import TestClient
from sqlalchemy import text

from app.database import engine
from app.main import app
from app.security import AuthIdentity, get_jwk_set
from app.tenancy import OrganisationContext, establish_tenant_context

client = TestClient(app)


def test_supabase_jwks_url_is_configured() -> None:
    with engine.connect() as connection:
        assert connection.execute(text("SELECT 1")).scalar_one() == 1

    jwks = get_jwk_set()
    assert len(jwks.keys) > 0


def test_private_identity_endpoint_requires_bearer_token() -> None:
    response = client.get("/api/v1/me")
    assert response.status_code == 401
    assert response.headers["www-authenticate"] == "Bearer"


def test_database_permission_helper_defaults_deny() -> None:
    unknown_user = str(uuid4())
    unknown_org = str(uuid4())

    with engine.begin() as connection:
        connection.execute(
            text("SELECT set_config('request.jwt.claim.sub', :user_id, true)"),
            {"user_id": unknown_user},
        )
        allowed = connection.execute(
            text(
                """
                SELECT public.has_permission(
                    :organisation_id,
                    'organisations.manage',
                    NULL,
                    NULL,
                    NULL
                )
                """
            ),
            {"organisation_id": unknown_org},
        ).scalar_one()

    assert allowed is False


def test_live_initial_schema_and_tenant_template() -> None:
    with engine.connect() as connection:
        organisations_exists = connection.execute(
            text("SELECT to_regclass('public.organisations') IS NOT NULL")
        ).scalar_one()
        public_table_count = connection.execute(
            text(
                "SELECT count(*) FROM information_schema.tables "
                "WHERE table_schema = 'public'"
            )
        ).scalar_one()
        template_helper_exists = connection.execute(
            text(
                "SELECT to_regprocedure("
                "'tenant_template.can_access(uuid,text,uuid,text,uuid)'"
                ") IS NOT NULL"
            )
        ).scalar_one()

    assert organisations_exists is True
    assert public_table_count >= 45
    assert template_helper_exists is True


def test_tenant_schema_provisioning_and_cleanup() -> None:
    suffix = uuid4().hex[:12]
    slug = f"test-{suffix}"
    schema_name = f"tenant_{suffix}"

    with engine.begin() as connection:
        organisation_id = connection.execute(
            text(
                """
                INSERT INTO public.organisations
                    (name, slug, schema_name, status)
                VALUES (:name, :slug, :schema_name, 'provisioning')
                RETURNING id
                """
            ),
            {
                "name": f"Security test {suffix}",
                "slug": slug,
                "schema_name": schema_name,
            },
        ).scalar_one()

        provisioned = connection.execute(
            text("SELECT public.provision_tenant_schema(:organisation_id)"),
            {"organisation_id": organisation_id},
        ).scalar_one()

        schema_exists = connection.execute(
            text("SELECT to_regnamespace(:schema_name) IS NOT NULL"),
            {"schema_name": provisioned},
        ).scalar_one()
        tenant_table_count = connection.execute(
            text(
                "SELECT count(*) FROM information_schema.tables "
                "WHERE table_schema = :schema_name"
            ),
            {"schema_name": provisioned},
        ).scalar_one()

        connection.execute(
            text(
                "DELETE FROM public.organisations "
                "WHERE id = :organisation_id"
            ),
            {"organisation_id": organisation_id},
        )
        connection.exec_driver_sql(
            f'DROP SCHEMA IF EXISTS "{schema_name}" CASCADE'
        )

    assert provisioned == schema_name
    assert schema_exists is True
    assert tenant_table_count >= 30


def test_owner_role_bootstrap_requires_active_membership() -> None:
    suffix = uuid4().hex[:12]
    user_id = uuid4()
    organisation_id = uuid4()
    slug = f"owner-{suffix}"
    schema_name = f"tenant_{suffix}"

    with engine.begin() as connection:
        connection.execute(
            text(
                """
                INSERT INTO auth.users
                    (id, email, aud, role, raw_app_meta_data, raw_user_meta_data)
                VALUES
                    (:user_id, :email, 'authenticated', 'authenticated', '{}', '{}')
                """
            ),
            {"user_id": user_id, "email": f"{suffix}@example.test"},
        )
        connection.execute(
            text(
                """
                INSERT INTO public.organisations
                    (id, name, slug, schema_name, status, created_by)
                VALUES
                    (:organisation_id, :name, :slug, :schema_name, 'provisioning', :user_id)
                """
            ),
            {
                "organisation_id": organisation_id,
                "name": f"Owner test {suffix}",
                "slug": slug,
                "schema_name": schema_name,
                "user_id": user_id,
            },
        )
        connection.execute(
            text(
                """
                INSERT INTO public.organisation_memberships
                    (organisation_id, user_id, status, joined_at)
                VALUES (:organisation_id, :user_id, 'active', now())
                """
            ),
            {"organisation_id": organisation_id, "user_id": user_id},
        )
        provisioned_schema = connection.execute(
            text("SELECT public.provision_tenant_schema(:organisation_id)"),
            {"organisation_id": organisation_id},
        ).scalar_one()

        owner_role_id = connection.execute(
            text(
                """
                INSERT INTO public.roles
                    (organisation_id, role_key, name, role_type, is_system)
                VALUES
                    (:organisation_id, 'organisation_owner', 'Organisation Owner',
                     'organisation', true)
                ON CONFLICT (organisation_id, role_key)
                DO UPDATE SET name = excluded.name
                RETURNING id
                """
            ),
            {"organisation_id": organisation_id},
        ).scalar_one()
        connection.execute(
            text(
                """
                INSERT INTO public.role_assignments
                    (role_id, user_id, organisation_id, scope_type, scope_id, assigned_by)
                VALUES
                    (:role_id, :user_id, :organisation_id, 'organisation',
                     :organisation_id, :user_id)
                """
            ),
            {
                "role_id": owner_role_id,
                "user_id": user_id,
                "organisation_id": organisation_id,
            },
        )

        assignment_count = connection.execute(
            text(
                """
                SELECT count(*)
                FROM public.role_assignments
                WHERE role_id = :role_id
                  AND user_id = :user_id
                  AND is_active
                  AND scope_type = 'organisation'
                """
            ),
            {"role_id": owner_role_id, "user_id": user_id},
        ).scalar_one()

        connection.execute(
            text("DELETE FROM public.organisations WHERE id = :organisation_id"),
            {"organisation_id": organisation_id},
        )
        connection.execute(
            text("DELETE FROM auth.users WHERE id = :user_id"),
            {"user_id": user_id},
        )
        connection.exec_driver_sql(
            f'DROP SCHEMA IF EXISTS "{schema_name}" CASCADE'
        )

    assert provisioned_schema == schema_name
    assert assignment_count == 1


def test_concurrent_connection_pool_tenant_context_isolation() -> None:
    organisation_a = OrganisationContext(
        organisation_id=uuid4(),
        schema_name="tenant_pool_a",
        membership_status="active",
    )
    organisation_b = OrganisationContext(
        organisation_id=uuid4(),
        schema_name="tenant_pool_b",
        membership_status="active",
    )
    barrier = Barrier(2)

    def read_context(context: OrganisationContext) -> tuple[str, str]:
        identity = AuthIdentity(
            user_id=str(uuid4()),
            email=None,
            role="authenticated",
            assurance_level="aal1",
        )
        with engine.begin() as connection:
            establish_tenant_context(connection, identity, context)
            barrier.wait(timeout=10)
            organisation_id = connection.execute(
                text(
                    "SELECT current_setting("
                    "'flowguard.organisation_id', true)"
                )
            ).scalar_one()
            tenant_schema = connection.execute(
                text(
                    "SELECT current_setting("
                    "'flowguard.tenant_schema', true)"
                )
            ).scalar_one()
        return organisation_id, tenant_schema

    with ThreadPoolExecutor(max_workers=2) as executor:
        a_future = executor.submit(read_context, organisation_a)
        b_future = executor.submit(read_context, organisation_b)
        results = {
            "a": a_future.result(timeout=20),
            "b": b_future.result(timeout=20),
        }

    assert results["a"] == (
        str(organisation_a.organisation_id),
        organisation_a.schema_name,
    )
    assert results["b"] == (
        str(organisation_b.organisation_id),
        organisation_b.schema_name,
    )
    assert results["a"][0] != results["b"][0]
