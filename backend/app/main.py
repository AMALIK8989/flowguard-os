import json
from uuid import UUID

from fastapi import Depends, FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field
from sqlalchemy import text
from sqlalchemy.exc import SQLAlchemyError

from app.audit import record_audit_event
from app.config import get_settings
from app.database import engine
from app.security import AuthIdentity, get_current_identity, set_request_subject
from app.tenancy import (
    establish_tenant_context,
    provision_organisation,
    resolve_organisation,
)

settings = get_settings()
app = FastAPI(
    title="FLOWGUARD API",
    version="0.1.0",
    docs_url="/api/docs",
    openapi_url="/api/openapi.json",
)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["http://localhost:5173", "http://127.0.0.1:5173"],
    allow_credentials=True,
    allow_methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"],
    allow_headers=["Authorization", "Content-Type"],
)


class OrganisationCreate(BaseModel):
    name: str = Field(min_length=2, max_length=100)


class AuthenticatedUser(BaseModel):
    user_id: str
    email: str | None
    role: str | None


class OrganisationCreated(BaseModel):
    organisation_id: str
    status: str


class OrganisationSummary(BaseModel):
    organisation_id: str
    name: str
    slug: str
    status: str
    membership_status: str


class OrganisationSettingsUpdate(BaseModel):
    timezone: str = Field(default="UTC", max_length=64)
    locale: str = Field(default="en", max_length=16)
    settings: dict = Field(default_factory=dict)


class OrganisationSettingsResponse(BaseModel):
    timezone: str
    locale: str
    settings: dict


class ProjectCreate(BaseModel):
    name: str = Field(min_length=2, max_length=200)
    description: str = Field(default="", max_length=2000)
    status: str = Field(
        default="planned",
        pattern="^(planned|active|on_hold|completed|cancelled)$",
    )


class ProjectResponse(BaseModel):
    id: str
    name: str
    description: str
    status: str


class MemberInvite(BaseModel):
    user_id: str
    role_key: str = Field(default="member", max_length=64)


class MemberResponse(BaseModel):
    membership_id: str
    user_id: str
    status: str


@app.get("/health", tags=["operations"])
def health() -> dict[str, str]:
    return {"status": "ok", "service": settings.app_name}


@app.get("/api/v1/health", tags=["operations"])
def private_api_health() -> dict[str, str]:
    return {"status": "ok", "api": "private"}


@app.get("/public/api/v1/health", tags=["operations"])
def public_api_health() -> dict[str, str]:
    return {"status": "ok", "api": "public"}


@app.get("/health/ready", tags=["operations"])
def readiness() -> dict[str, str]:
    try:
        with engine.connect() as connection:
            connection.execute(text("SELECT 1"))
    except SQLAlchemyError as exc:
        return {"status": "degraded", "database": "unavailable", "detail": str(exc)}
    return {"status": "ready", "database": "ok"}


@app.get("/api/v1/me", response_model=AuthenticatedUser, tags=["identity"])
def get_authenticated_user(
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> AuthenticatedUser:
    return AuthenticatedUser(
        user_id=identity.user_id,
        email=identity.email,
        role=identity.role,
    )


@app.post(
    "/api/v1/organisations",
    response_model=OrganisationCreated,
    status_code=201,
    tags=["organisations"],
)
def create_organisation(
    payload: OrganisationCreate,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> OrganisationCreated:
    try:
        context = provision_organisation(identity, payload.name)
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except SQLAlchemyError as exc:
        raise HTTPException(
            status_code=409,
            detail="Organisation could not be provisioned",
        ) from exc
    return OrganisationCreated(
        organisation_id=str(context.organisation_id),
        status="active",
    )


@app.get(
    "/api/v1/organisations",
    response_model=list[OrganisationSummary],
    tags=["organisations"],
)
def list_organisations(
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> list[OrganisationSummary]:
    with engine.connect() as connection:
        set_request_subject(connection, identity.user_id)
        rows = connection.execute(
            text(
                """
                SELECT o.id, o.name, o.slug, o.status, m.status AS membership_status
                FROM public.organisations o
                JOIN public.organisation_memberships m
                  ON m.organisation_id = o.id
                 AND m.user_id = CAST(:user_id AS uuid)
                WHERE m.status = 'active'
                ORDER BY o.created_at DESC
                """
            ),
            {"user_id": identity.user_id},
        )
        return [
            OrganisationSummary(
                organisation_id=str(row.id),
                name=row.name,
                slug=row.slug,
                status=row.status,
                membership_status=row.membership_status,
            )
            for row in rows
        ]


def require_organisation_permission(
    connection,
    identity: AuthIdentity,
    organisation_id: UUID,
    permission: str,
) -> None:
    set_request_subject(connection, identity.user_id)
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
        {"organisation_id": organisation_id, "permission": permission},
    ).scalar_one()
    if not allowed:
        raise HTTPException(status_code=403, detail="Permission denied")


@app.get(
    "/api/v1/organisations/{organisation_id}/settings",
    response_model=OrganisationSettingsResponse,
)
def get_organisation_settings(
    organisation_id: UUID,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> OrganisationSettingsResponse:
    context = resolve_organisation(organisation_id, identity)
    with engine.begin() as connection:
        require_organisation_permission(
            connection,
            identity,
            organisation_id,
            "organisation.settings.read",
        )
        establish_tenant_context(connection, identity, context)
        row = connection.execute(
            text(
                """
                SELECT timezone, locale, settings
                FROM organisation_settings
                WHERE organisation_id = :organisation_id
                """
            ),
            {"organisation_id": organisation_id},
        ).first()
    if row is None:
        raise HTTPException(status_code=404, detail="Organisation settings not found")
    return OrganisationSettingsResponse(
        timezone=row.timezone,
        locale=row.locale,
        settings=row.settings,
    )


@app.put(
    "/api/v1/organisations/{organisation_id}/settings",
    response_model=OrganisationSettingsResponse,
)
def update_organisation_settings(
    organisation_id: UUID,
    payload: OrganisationSettingsUpdate,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> OrganisationSettingsResponse:
    context = resolve_organisation(organisation_id, identity)
    with engine.begin() as connection:
        require_organisation_permission(
            connection,
            identity,
            organisation_id,
            "organisation.settings.manage",
        )
        establish_tenant_context(connection, identity, context)
        row = connection.execute(
            text(
                """
                INSERT INTO organisation_settings
                    (organisation_id, timezone, locale, settings, updated_at)
                VALUES
                    (:organisation_id, :timezone, :locale,
                     CAST(:settings AS jsonb), now())
                ON CONFLICT (organisation_id) DO UPDATE
                SET timezone = excluded.timezone,
                    locale = excluded.locale,
                    settings = excluded.settings,
                    updated_at = now()
                RETURNING timezone, locale, settings
                """
            ),
            {
                "organisation_id": organisation_id,
                "timezone": payload.timezone,
                "locale": payload.locale,
                "settings": json.dumps(payload.settings),
            },
        ).first()
    record_audit_event(
        identity,
        organisation_id,
        "organisation.settings.update",
        "organisation",
        "success",
        organisation_id,
    )
    if row is None:
        raise HTTPException(status_code=500, detail="Organisation settings update failed")
    return OrganisationSettingsResponse(
        timezone=row.timezone,
        locale=row.locale,
        settings=row.settings,
    )


@app.get(
    "/api/v1/organisations/{organisation_id}/projects",
    response_model=list[ProjectResponse],
)
def list_projects(
    organisation_id: UUID,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> list[ProjectResponse]:
    context = resolve_organisation(organisation_id, identity)
    with engine.begin() as connection:
        require_organisation_permission(
            connection,
            identity,
            organisation_id,
            "projects.read",
        )
        establish_tenant_context(connection, identity, context)
        rows = connection.execute(
            text(
                """
                SELECT id, name, description, status
                FROM projects
                WHERE organisation_id = :organisation_id
                ORDER BY created_at DESC
                """
            ),
            {"organisation_id": organisation_id},
        )
        return [
            ProjectResponse(
                id=str(row.id),
                name=row.name,
                description=row.description,
                status=row.status,
            )
            for row in rows
        ]


@app.post(
    "/api/v1/organisations/{organisation_id}/projects",
    response_model=ProjectResponse,
    status_code=201,
)
def create_project(
    organisation_id: UUID,
    payload: ProjectCreate,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> ProjectResponse:
    context = resolve_organisation(organisation_id, identity)
    with engine.begin() as connection:
        require_organisation_permission(
            connection,
            identity,
            organisation_id,
            "projects.create",
        )
        establish_tenant_context(connection, identity, context)
        row = connection.execute(
            text(
                """
                INSERT INTO projects
                    (organisation_id, name, description, status)
                VALUES
                    (:organisation_id, :name, :description, :status)
                RETURNING id, name, description, status
                """
            ),
            {
                "organisation_id": organisation_id,
                "name": payload.name,
                "description": payload.description,
                "status": payload.status,
            },
        ).first()
    if row is None:
        raise HTTPException(status_code=500, detail="Project creation failed")
    record_audit_event(
        identity,
        organisation_id,
        "project.create",
        "project",
        "success",
        row.id,
    )
    return ProjectResponse(
        id=str(row.id),
        name=row.name,
        description=row.description,
        status=row.status,
    )


@app.get(
    "/api/v1/organisations/{organisation_id}/members",
    response_model=list[MemberResponse],
)
def list_members(
    organisation_id: UUID,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> list[MemberResponse]:
    resolve_organisation(organisation_id, identity)
    with engine.begin() as connection:
        require_organisation_permission(
            connection,
            identity,
            organisation_id,
            "memberships.read",
        )
        rows = connection.execute(
            text(
                """
                SELECT id, user_id, status
                FROM public.organisation_memberships
                WHERE organisation_id = :organisation_id
                ORDER BY created_at DESC
                """
            ),
            {"organisation_id": organisation_id},
        )
        return [
            MemberResponse(
                membership_id=str(row.id),
                user_id=str(row.user_id),
                status=row.status,
            )
            for row in rows
        ]


@app.post(
    "/api/v1/organisations/{organisation_id}/members",
    response_model=MemberResponse,
    status_code=201,
)
def invite_member(
    organisation_id: UUID,
    payload: MemberInvite,
    identity: AuthIdentity = Depends(get_current_identity),  # noqa: B008
) -> MemberResponse:
    resolve_organisation(organisation_id, identity)
    with engine.begin() as connection:
        require_organisation_permission(
            connection,
            identity,
            organisation_id,
            "memberships.manage",
        )
        row = connection.execute(
            text(
                """
                INSERT INTO public.organisation_memberships
                    (organisation_id, user_id, status, invited_by)
                VALUES
                    (:organisation_id, CAST(:user_id AS uuid),
                     'invited', CAST(:inviter_id AS uuid))
                ON CONFLICT (organisation_id, user_id) DO UPDATE
                SET status = CASE
                        WHEN public.organisation_memberships.status = 'removed'
                        THEN 'invited'
                        ELSE public.organisation_memberships.status
                    END,
                    invited_by = CAST(:inviter_id AS uuid)
                RETURNING id, user_id, status
                """
            ),
            {
                "organisation_id": organisation_id,
                "user_id": payload.user_id,
                "inviter_id": identity.user_id,
            },
        ).first()
    if row is None:
        raise HTTPException(status_code=500, detail="Membership invitation failed")
    record_audit_event(
        identity,
        organisation_id,
        "membership.invite",
        "membership",
        "success",
        row.id,
        metadata={"invited_user_id": payload.user_id, "role_key": payload.role_key},
    )
    return MemberResponse(
        membership_id=str(row.id),
        user_id=str(row.user_id),
        status=row.status,
    )
