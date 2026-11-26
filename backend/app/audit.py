import json
from uuid import UUID, uuid4

from sqlalchemy import text

from app.database import engine
from app.security import AuthIdentity, set_request_subject


def record_audit_event(
    identity: AuthIdentity,
    organisation_id: UUID,
    action: str,
    target_type: str,
    outcome: str,
    target_id: UUID | None = None,
    reason: str | None = None,
    metadata: dict | None = None,
) -> UUID:
    event_id = uuid4()
    with engine.begin() as connection:
        set_request_subject(connection, identity.user_id)
        connection.execute(
            text(
                """
                INSERT INTO public.audit_events
                    (id, actor_user_id, actor_type, organisation_id, project_id,
                     action, target_type, target_id, outcome, reason,
                     correlation_id, metadata)
                VALUES
                    (:id, CAST(:user_id AS uuid), 'user', :organisation_id, NULL,
                     :action, :target_type, :target_id, :outcome, :reason,
                     :correlation_id, CAST(:metadata AS jsonb))
                """
            ),
            {
                "id": event_id,
                "user_id": identity.user_id,
                "organisation_id": organisation_id,
                "action": action,
                "target_type": target_type,
                "target_id": target_id,
                "outcome": outcome,
                "reason": reason,
                "correlation_id": event_id,
                "metadata": json.dumps(metadata or {}),
            },
        )
    return event_id
