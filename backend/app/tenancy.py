from dataclasses import dataclass
from re import sub
from uuid import UUID

from fastapi import Depends, HTTPException
from sqlalchemy import text

from app.database import engine
from app.security import AuthIdentity, get_current_identity, set_request_subject


@dataclass(frozen=True)
class OrganisationContext:
    organisation_id: UUID
    schema_name: str
    membership_status: str


def slugify(value: str) -> str:
    slug = sub(r"[^a-z0-9]+", "-", value.lower()).strip("-")
    if not slug:
        raise ValueError("Organisation slug must contain letters or digits")
    return slug[:48]


def resolve_organisation(
    organisation_id: UUID,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> OrganisationContext:
    with engine.begin() as connection:
        set_request_subject(connection, identity.user_id)
        row = connection.execute(
            text(
                """
                SELECT o.id, o.schema_name, m.status
                FROM public.organisations o
                JOIN public.organisation_memberships m
                  ON m.organisation_id = o.id
                 AND m.user_id = :user_id
                WHERE o.id = :organisation_id
                  AND o.status = 'active'
                  AND m.status = 'active'
                """
            ),
            {"organisation_id": str(organisation_id), "user_id": identity.user_id},
        ).first()
    if row is None:
        raise HTTPException(status_code=404, detail="Organisation not found")
    return OrganisationContext(
        organisation_id=row.id,
        schema_name=row.schema_name,
        membership_status=row.status,
    )


def establish_tenant_context(
    connection,
    identity: AuthIdentity,
    organisation: OrganisationContext,
) -> None:
    set_request_subject(connection, identity.user_id)
    connection.execute(
        text(
            "SELECT set_config('flowguard.organisation_id', :organisation_id, true)"
        ),
        {"organisation_id": str(organisation.organisation_id)},
    )
    connection.execute(
        text(
            "SELECT set_config('flowguard.tenant_schema', :schema_name, true)"
        ),
        {"schema_name": organisation.schema_name},
    )
    connection.execute(
        text(
            "SELECT set_config("
            "'search_path', "
            ":search_path, "
            "true)"
        ),
        {
            "search_path": (
                f"{organisation.schema_name}, public"
                if organisation.schema_name
                else "public"
            )
        },
    )


def provision_organisation(
    identity: AuthIdentity,
    name: str,
) -> OrganisationContext:
    slug = slugify(name)
    schema_name = f"tenant_{slug[:40]}"

    with engine.begin() as connection:
        set_request_subject(connection, identity.user_id)
        row = connection.execute(
            text(
                """
                INSERT INTO public.organisations
                    (name, slug, schema_name, status, created_by)
                VALUES (:name, :slug, :schema_name, 'provisioning', :user_id)
                RETURNING id
                """
            ),
            {
                "name": name,
                "slug": slug,
                "schema_name": schema_name,
                "user_id": identity.user_id,
            },
        ).first()
        if row is None:
            raise RuntimeError("Organisation insert failed")
        organisation_id = row.id

        connection.execute(
            text(
                """
                INSERT INTO public.organisation_memberships
                    (organisation_id, user_id, status, joined_at)
                VALUES (:organisation_id, :user_id, 'active', now())
                """
            ),
            {"organisation_id": organisation_id, "user_id": identity.user_id},
        )
        provisioned_schema = connection.execute(
            text("SELECT public.provision_tenant_schema(:organisation_id)"),
            {"organisation_id": organisation_id},
        ).scalar_one()

        owner_role_id = connection.execute(
            text(
                """
                INSERT INTO public.roles
                    (organisation_id, role_key, name, role_type, description, is_system)
                VALUES
                    (:organisation_id, 'organisation_owner', 'Organisation Owner',
                     'organisation', 'Full organisation and tenant administration', true)
                ON CONFLICT (organisation_id, role_key)
                DO UPDATE SET
                    name = excluded.name,
                    description = excluded.description,
                    is_system = true
                RETURNING id
                """
            ),
            {"organisation_id": organisation_id},
        ).scalar_one()

        connection.execute(
            text(
                """
                INSERT INTO public.role_permissions (role_id, permission_key)
                SELECT :role_id, permission_key
                FROM public.permissions
                ON CONFLICT DO NOTHING
                """
            ),
            {"role_id": owner_role_id},
        )
        connection.execute(
            text(
                """
                INSERT INTO public.role_assignments
                    (role_id, user_id, organisation_id, scope_type, scope_id, assigned_by)
                VALUES
                    (:role_id, :user_id, :organisation_id, 'organisation',
                     :organisation_id, :user_id)
                ON CONFLICT DO NOTHING
                """
            ),
            {
                "role_id": owner_role_id,
                "user_id": identity.user_id,
                "organisation_id": organisation_id,
            },
        )
        connection.execute(
            text(
                """
                UPDATE public.organisations
                SET status = 'active', updated_at = now()
                WHERE id = :organisation_id
                """
            ),
            {"organisation_id": organisation_id},
        )

    return OrganisationContext(
        organisation_id=organisation_id,
        schema_name=provisioned_schema,
        membership_status="active",
    )
