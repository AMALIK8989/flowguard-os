from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def test_liveness_health() -> None:
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "ok"


def test_private_api_health() -> None:
    response = client.get("/api/v1/health")
    assert response.status_code == 200
    assert response.json()["api"] == "private"


def test_public_api_health() -> None:
    response = client.get("/public/api/v1/health")
    assert response.status_code == 200
    assert response.json()["api"] == "public"
