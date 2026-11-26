from celery import Celery

from app.config import get_settings

settings = get_settings()
celery_app = Celery(
    "flowguard",
    broker=settings.redis_url,
    backend=settings.redis_url,
)
celery_app.conf.update(task_track_started=True)
