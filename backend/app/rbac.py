from uuid import UUID

from fastapi import Depends, HTTPException
from sqlalchemy import text

from app.database import engine
from app.security import AuthIdentity, get_current_identity, set_request_subject
from app.tenancy import OrganisationContext


def require_permission(
    permission: str,
    organisation_id: UUID,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
    project_id: UUID | None = None,
    resource_type: str | None = None,
    resource_id: UUID | None = None,
) -> OrganisationContext:
    raise HTTPException(
        status_code=500,
        detail="Use permission dependency factory",
    )


def permission_dependency(
    permission: str,
    *,
    project_id_field: str | None = None,
):
    def dependency(
        organisation_id: UUID,
        identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
    ) -> OrganisationContext:
        with engine.begin() as connection:
            set_request_subject(connection, identity.user_id)
            context_row = connection.execute(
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
            if context_row is None:
                raise HTTPException(status_code=404, detail="Organisation not found")

            allowed = connection.execute(
                text(
                    """
                    SELECT public.has_permission(
                        :organisation_id,
                        :permission,
                        NULL,
                        NULL,
                        NULL
                    )
                    """
                ),
                {"organisation_id": str(organisation_id), "permission": permission},
            ).scalar_one()

        if not allowed:
            raise HTTPException(status_code=403, detail="Permission denied")
        return OrganisationContext(
            organisation_id=context_row.id,
            schema_name=context_row.schema_name,
            membership_status=context_row.status,
        )

    return dependency
