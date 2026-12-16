"""What the server costs to run and to read from: compressed replies, and nothing heavy loaded before it is needed."""
import subprocess
import sys

import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from conftest import TEST_URL, sign_up

pytestmark = pytest.mark.usefixtures("trust_client_listings")


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as client:
        sign_up(client)
        yield client


def test_a_large_reply_is_compressed(client):
    # the library's replies are the large ones: 598 liked songs were 907 KB, 174 KB compressed (16 Dec)
    for i in range(20):
        song = Listing(source="jiosaavn", id=f"weight{i}", title=f"Weight {i}", artists=["Alex"], album="Scales",
                       duration=200 + i, popularity=None)
        assert client.post("/liked", json={"listings": [song.model_dump()]}).status_code == 200
    r = client.get("/liked", headers={"Accept-Encoding": "gzip"})
    assert r.headers.get("content-encoding") == "gzip" and len(r.json()) == 20


def test_a_small_reply_is_sent_as_it_is(client):
    r = client.get("/health", headers={"Accept-Encoding": "gzip"})
    assert r.json() == {"status": "ok"} and "content-encoding" not in r.headers


def test_starting_the_server_does_not_load_yt_dlp():
    # 6 MB of the server's 78, and a hosted server never looks a YouTube link up (17 Dec). A fresh interpreter: other tests load it here
    loaded = subprocess.run([sys.executable, "-c", "import sys, music_backend.main; print('yt_dlp' in sys.modules)"],
                            capture_output=True, text=True, check=True).stdout.strip()
    assert loaded == "False"
