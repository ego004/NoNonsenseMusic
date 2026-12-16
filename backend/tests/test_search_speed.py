"""What makes a search slow that does not have to: asking the sources again for what they just answered, and a second
search of plain YouTube for a word that is only half typed (17 Dec: 627-790 ms more)."""
import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from music_backend.services.matching import coverage, to_song
from music_backend.sources import jiosaavn, youtube, ytmusic
from conftest import TEST_URL, sign_up

pytestmark = pytest.mark.usefixtures("trust_client_listings")


class Source:
    """A source's song search that counts what it was asked; `fail` makes the next so many calls raise."""
    def __init__(self, *titles, fail=0):
        self.asked, self.titles, self.fail = [], titles, fail

    async def __call__(self, query):
        self.asked.append(query)
        if self.fail:
            self.fail -= 1
            raise TimeoutError
        return [Listing(source="jiosaavn", id=f"speed-{i}", title=title, artists=["Alex"], album=None, duration=200,
                        popularity=None) for i, title in enumerate(self.titles)]


async def nothing(query):
    return []


async def no_top_result(query):
    return None


@pytest.fixture
def sources(monkeypatch):
    for module in (jiosaavn, ytmusic, youtube):
        monkeypatch.setattr(module, "search", nothing)
        monkeypatch.setattr(module, "search_artists", nothing)
    for module in (jiosaavn, ytmusic):
        monkeypatch.setattr(module, "search_albums", nothing)
    monkeypatch.setattr(ytmusic, "top_result", no_top_result)

    def put(module, source):
        monkeypatch.setattr(module, "search", source)
        return source
    return put


@pytest.fixture
def client(monkeypatch, sources):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as client:
        sign_up(client)
        yield client


def search(client, q, **params):
    r = client.get("/search", params={"q": q, **params})
    assert r.status_code == 200, r.text
    return [s["title"] for s in r.json()["songs"]]


def test_the_same_search_again_does_not_ask_the_sources(client, sources):
    saavn = sources(jiosaavn, Source("Blinding Lights"))
    assert search(client, "blinding lights") == search(client, "Blinding Lights ") == ["Blinding Lights"]
    assert search(client, "blinding lights", filter="songs") == ["Blinding Lights"]   # the Songs tab: already answered
    assert len(saavn.asked) == 1


def test_a_source_that_failed_is_asked_again(client, sources):
    saavn = sources(jiosaavn, Source("Blinding Lights", fail=1))
    assert search(client, "blinding lights") == []
    assert search(client, "blinding lights") == ["Blinding Lights"]
    assert len(saavn.asked) == 2


def test_a_half_typed_word_does_not_search_plain_youtube_as_well(client, sources):
    sources(jiosaavn, Source("Blinding Lights"))
    videos = sources(youtube, Source())
    search(client, "blinding li")
    assert videos.asked == []
    search(client, "blinding sunrise")                                               # a word the music sources lack
    assert videos.asked == ["blinding sunrise"]


def test_an_answer_of_nothing_is_kept_too(client, sources, monkeypatch):
    asked = []

    async def no_card(query):
        asked.append(query)          # YouTube Music has no top result for most searches, and it takes 400 ms to say so
        return None
    monkeypatch.setattr(ytmusic, "top_result", no_card)
    search(client, "kesariya"), search(client, "kesariya")
    assert len(asked) == 1


def test_a_half_typed_artist_counts_as_that_artist():
    song = to_song([Listing(source="jiosaavn", id="u", title="Night", artists=["Alex Harper"], album=None, duration=200,
                            popularity=None)])
    assert coverage("alex harp", song, typing=True) == 1          # "alex" alone is half the name: under the 0.8 line
    assert coverage("alex zzzz", song, typing=True) < 0.8
