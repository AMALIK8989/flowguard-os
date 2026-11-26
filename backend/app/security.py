from dataclasses import dataclass
from functools import lru_cache

import httpx
import jwt
from fastapi import Depends, HTTPException
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from jwt import PyJWKSet
from sqlalchemy import text

from app.config import get_settings
from app.database import engine

bearer_scheme = HTTPBearer(auto_error=False)


@dataclass(frozen=True)
class AuthIdentity:
    user_id: str
    email: str | None
    role: str | None
    assurance_level: str | None


@lru_cache
def get_jwks_jwt_secret() -> str:
    settings = get_settings()
    return settings.supabase_jwt_secret


@lru_cache
def get_jwk_set() -> PyJWKSet:
    settings = get_settings()
    url = settings.supabase_jwks_url or (
        f"{settings.supabase_url.rstrip('/')}/auth/v1/.well-known/jwks.json"
    )
    with httpx.Client(timeout=10) as client:
        response = client.get(url)
        response.raise_for_status()
        return PyJWKSet.from_dict(response.json())


def verify_access_token(token: str) -> dict:
    settings = get_settings()
    unverified_header = jwt.get_unverified_header(token)
    kid = unverified_header.get("kid")
    key = None

    try:
        key = get_jwk_set()[kid] if kid else None
    except (KeyError, httpx.HTTPError):
        key = None

    options = {
        "verify_signature": True,
        "verify_exp": True,
        "verify_aud": True,
        "verify_iss": True,
    }
    issuer = f"{settings.supabase_url.rstrip('/')}/auth/v1"

    if key is not None:
        return jwt.decode(
            token,
            key=key.key,
            algorithms=[unverified_header.get("alg", "RS256")],
            audience="authenticated",
            issuer=issuer,
            options=options,
        )

    secret = get_jwks_jwt_secret()
    if not secret:
        raise HTTPException(status_code=401, detail="Unable to verify access token")
    return jwt.decode(
        token,
        key=secret,
        algorithms=["HS256"],
        audience="authenticated",
        issuer=issuer,
        options=options,
    )


def get_current_identity(
    credentials: HTTPAuthorizationCredentials | None = Depends(bearer_scheme),  # noqa: B008
) -> AuthIdentity:
    if credentials is None or credentials.scheme.lower() != "bearer":
        raise HTTPException(
            status_code=401,
            detail="Bearer access token required",
            headers={"WWW-Authenticate": "Bearer"},
        )

    try:
        claims = verify_access_token(credentials.credentials)
    except HTTPException:
        raise
    except jwt.PyJWTError as exc:
        raise HTTPException(
            status_code=401,
            detail="Invalid or expired access token",
            headers={"WWW-Authenticate": "Bearer"},
        ) from exc

    user_id = claims.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="Access token has no subject")

    with engine.connect() as connection:
        profile = connection.execute(
            text(
                "SELECT status FROM public.users "
                "WHERE id = CAST(:user_id AS uuid)"
            ),
            {"user_id": user_id},
        ).first()
    if profile is None:
        raise HTTPException(status_code=403, detail="User profile is unavailable")
    if profile.status != "active":
        raise HTTPException(status_code=403, detail="User account is not active")

    return AuthIdentity(
        user_id=user_id,
        email=claims.get("email"),
        role=claims.get("role"),
        assurance_level=claims.get("aal"),
    )


def set_request_subject(connection, user_id: str) -> None:
    connection.execute(
        text("SELECT set_config('request.jwt.claim.sub', :user_id, true)"),
        {"user_id": user_id},
    )


def require_internal_mfa(identity: AuthIdentity) -> AuthIdentity:
    if identity.role not in {"service_role", "platform", "supabase_admin"}:
        raise HTTPException(status_code=403, detail="Platform staff role required")
    if identity.assurance_level != "aal2":
        raise HTTPException(
            status_code=403,
            detail="MFA with assurance level aal2 required",
        )
    return identity
