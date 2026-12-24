"""Test matching across sources: normalisation, artist and album comparison, grouping, ranking, and merging."""
import pytest

import json
from pathlib import Path

from music_backend.services.matching import (albums_by_name, artists_by_name, artists_match, by_relevance, coverage, group_listings, interleave,
                                merge_youtube, normalise, pick_best, rank_albums, rank_artists, rank_songs, same_artist, same_recording,
                                same_video, to_song)
from music_backend.sources import jiosaavn, ytmusic
from music_backend.models import ArtistRef, Listing


def make(title, artists, duration, source="jiosaavn", popularity=None):
    """Build a Listing with only the fields the matcher reads; the rest take harmless values."""
    return Listing(source=source, id=f"{title}-{duration}", title=title, artists=artists, album=None, duration=duration, popularity=popularity)


def test_smoke():
    assert 1 == 1


# ---------- normalise ----------

def test_normalise_removes_accents():
    assert normalise("ROSALÍA") == "rosalia"


def test_normalise_turns_punctuation_into_spaces():
    assert normalise('Tum Hi Ho (From "Aashiqui 2")') == "tum hi ho from aashiqui 2"


def test_normalise_collapses_spaces():
    assert normalise("  Blinding   Lights ") == "blinding lights"


def test_normalise_keeps_bracket_words():
    # the words inside brackets must survive: they are what tells a remix from the original
    assert normalise("Blinding Lights (Major Lazer Remix)") == "blinding lights major lazer remix"


# ---------- artists_match ----------

def test_artists_match_subset_list():
    assert artists_match(["Mithoon", "Arijit Singh"], ["Arijit Singh"])


def test_artists_match_shorter_name_inside_longer():
    assert artists_match(["Pritam"], ["Pritam Chakraborty"])


def test_artists_match_longer_name_on_the_left():
    assert artists_match(["Pritam Chakraborty"], ["Pritam"])


def test_artists_match_typo():
    assert artists_match(["The Weeknd"], ["the weekend"])


def test_artists_match_accented_and_plain():
    assert artists_match(["ROSALÍA"], ["Rosalia"])


def test_artists_different_people():
    assert not artists_match(["The Weeknd"], ["Loi"])


def test_artists_empty_list():
    assert not artists_match([], ["Loi"])


def test_artists_blank_name_matches_nobody():
    # "" normalises to no words, and an empty set is a subset of every set
    assert not artists_match([""], ["Loi"])


# ---------- same_recording ----------

def test_same_recording_across_sources():
    assert same_recording(make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd"], 202, "ytmusic"))


def test_remix_is_not_the_original():
    assert not same_recording(make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights (Major Lazer Remix)", ["The Weeknd"], 198))


def test_cover_is_not_the_original():
    assert not same_recording(make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["Loi"], 148))


def test_artist_subset_still_same_recording():
    assert same_recording(make("Tum Hi Ho", ["Mithoon", "Arijit Singh"], 262), make("Tum Hi Ho", ["Arijit Singh"], 262, "ytmusic"))


def test_four_seconds_apart_is_same_recording():
    # JioSaavn lists Blinding Lights at both 200 s and 204 s, so a 4 s gap still counts as the same recording
    assert same_recording(make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd"], 204))


def test_too_far_apart_in_duration():
    # the two Rosalia remix edits: same title and artists, 11 s apart
    assert not same_recording(make("Blinding Lights (Remix)", ["The Weeknd", "Rosalia"], 206), make("Blinding Lights (Remix)", ["The Weeknd", "Rosalia"], 217))


@pytest.mark.xfail(reason="known hole: a remix whose title has no marker looks identical; needs audio fingerprinting")
def test_unmarked_remix_known_limitation():
    assert not same_recording(make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd", "Major Lazer"], 198))


# ---------- interleave ----------

def test_interleave_equal_lengths():
    assert interleave([["j1", "j2"], ["y1", "y2"]]) == ["j1", "y1", "j2", "y2"]


def test_interleave_first_longer():
    assert interleave([["j1", "j2", "j3"], ["y1"]]) == ["j1", "y1", "j2", "j3"]


def test_interleave_second_longer():
    assert interleave([["j1"], ["y1", "y2", "y3"]]) == ["j1", "y1", "y2", "y3"]


def test_interleave_one_empty():
    assert interleave([[], ["y1", "y2"]]) == ["y1", "y2"]


def test_interleave_both_empty():
    assert interleave([[], []]) == []


def test_interleave_three_sources():
    assert interleave([["j1", "j2"], ["y1"], ["t1", "t2"]]) == ["j1", "y1", "t1", "j2", "t2"]


def test_interleave_no_sources():
    assert interleave([]) == []


# ---------- group_listings ----------

def test_group_listings_trace():
    w200, w202 = make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd"], 202, "ytmusic")
    loi, w206 = make("Blinding Lights", ["Loi"], 148, "ytmusic"), make("Blinding Lights", ["The Weeknd"], 206)
    # w206 is 6 s from the group's first listing (w200), so it starts its own group
    assert group_listings([w200, w202, loi, w206]) == [[w200, w202], [loi], [w206]]


def test_group_listings_empty():
    assert group_listings([]) == []


def test_group_listings_on_real_samples():
    samples = Path(__file__).parent.parent / "samples"
    if not samples.is_dir():                                         # raw API replies are not published with the repository
        pytest.skip("backend/samples/ is not in the repo (raw API dumps)")
    js = [jiosaavn.to_listing(r) for r in json.loads((samples / "jiosaavn_search.json").read_text())["results"]]
    yt = [ytmusic.to_listing(r) for r in ytmusic.song_rows(json.loads((samples / "ytmusic_search.json").read_text()))]
    groups = group_listings(interleave([js, yt]))
    weeknd_group = next(g for g in groups if any(l.id == "fW-Mxsnu" for l in g))
    assert any(l.id == "J7p4bzqLvCw" for l in weeknd_group), "The Weeknd's JioSaavn 200 s and YouTube Music 202 s listings should share a group"


# ---------- pick_best ----------

def test_pick_best_prefers_jiosaavn():
    js, yt = make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd"], 202, "ytmusic", popularity=3_600_000_000)
    assert pick_best([yt, js]) is js


def test_pick_best_higher_popularity_within_source():
    low, high = make("Blinding Lights", ["The Weeknd"], 200, popularity=10), make("Blinding Lights", ["The Weeknd"], 201, popularity=20)
    assert pick_best([low, high]) is high


def test_pick_best_missing_popularity_counts_as_zero():
    unknown, known = make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd"], 201, popularity=5)
    assert pick_best([unknown, known]) is known


def test_pick_best_closest_to_median_breaks_ties():
    a, b, c = (make("Blinding Lights", ["The Weeknd"], d, popularity=7) for d in (200, 204, 201))
    assert pick_best([a, b, c]) is c


def test_pick_best_returns_one_listing():
    group = [make("Blinding Lights", ["The Weeknd"], 200)]
    assert pick_best(group) is group[0]


# ---------- to_song ----------

def test_to_song_takes_details_from_best_and_keeps_all_listings():
    js, yt = make("Blinding Lights", ["The Weeknd"], 200), make("Blinding Lights", ["The Weeknd"], 202, "ytmusic")
    song = to_song([yt, js])
    assert song.best is js and song.duration == 200 and song.listings == [yt, js]


# ---------- RRF ranking ----------

def test_song_found_by_both_sources_outranks_one_offs():
    js = [make("Blinding Lights", ["The Weeknd"], 200), make("Starboy", ["The Weeknd"], 230)]
    yt = [make("Blinded by the Lights", ["The Streets"], 406, "ytmusic"), make("Blinding Lights", ["The Weeknd"], 202, "ytmusic")]
    songs = rank_songs([js, yt])
    assert [s.title for s in songs][0] == "Blinding Lights"
    assert len(songs[0].listings) == 2


def test_many_copies_collect_more_votes():
    copies = [make("Blinding Lights", ["The Weeknd"], 204) for _ in range(5)]
    for i, c in enumerate(copies):
        c.id = f"copy-{i}"
    js = copies + [make("Starboy", ["The Weeknd"], 230)]
    yt = [make("Starboy", ["The Weeknd"], 231, "ytmusic")]
    songs = rank_songs([js, yt])
    assert songs[0].title == "Blinding Lights"


def test_both_sources_report_the_explicit_version():
    samples = Path(__file__).parent.parent / "samples"
    if not samples.is_dir():                                         # raw API replies are not published with the repository
        pytest.skip("backend/samples/ is not in the repo (raw API dumps)")
    raw_js = json.loads((samples / "jiosaavn_search.json").read_text())["results"]
    js = [jiosaavn.to_listing(r) for r in raw_js]
    assert [l.explicit for l in js] == [r["explicit_content"] == "1" for r in raw_js]   # "1" / "0" on every result
    assert any(l.explicit for l in js) and not all(l.explicit for l in js)
    rows = ytmusic.song_rows(json.loads((samples / "ytmusic_search.json").read_text()))
    yt = [ytmusic.to_listing(r) for r in rows]
    assert sum(l.explicit for l in yt) == 1                                 # the one row with the E badge
    assert all(l.explicit is not None for l in yt)                        # no badge: the clean (or only) version


# ---------- plain YouTube videos matched against music-source songs ----------

def video(title, artists, duration):
    """Build a Listing for a plain YouTube video."""
    return make(title, artists, duration, "youtube")


def test_same_video_exact_title():
    assert same_video(make("Blinding Lights", ["The Weeknd"], 200),
                      video("Blinding Lights", ["The Weeknd"], 202))


def test_same_video_title_with_prefix_and_official_suffix():
    # two title shapes: the album title, or "The Weeknd - Blinding Lights (Official Video)" (4:23 = 263 s)
    assert same_video(make("Blinding Lights", ["The Weeknd"], 200),
                      video("The Weeknd - Blinding Lights (Official Video)", ["The Weeknd"], 263))


def test_same_video_different_song_is_not_matched():
    assert not same_video(make("Blinding Lights", ["The Weeknd"], 200),
                          video("The Weeknd - Starboy", ["The Weeknd"], 230))


def test_same_video_artist_mismatch_is_not_matched():
    assert not same_video(make("Halo", ["Beyoncé"], 261),
                          video("Halo Reach Main Theme", ["Marty O'Donnell"], 265))


def test_same_video_beyond_the_duration_window_is_not_matched():
    # a 10-hour loop shares the words and the artist but is not a playback fallback for the song
    assert not same_video(make("Blinding Lights", ["The Weeknd"], 200),
                          video("Blinding Lights (10 Hour Loop)", ["The Weeknd"], 36000))


def test_merge_matching_video_adds_a_fallback_listing_not_a_second_row():
    songs = rank_songs([[make("Blinding Lights", ["The Weeknd"], 200)]])
    merged = merge_youtube(songs, [video("The Weeknd - Blinding Lights (Official Video)", ["The Weeknd"], 263)])
    assert [s.title for s in merged] == ["Blinding Lights"]
    assert [l.source for l in merged[0].listings] == ["jiosaavn", "youtube"]   # youtube last: fallback only
    assert merged[0].best.source == "jiosaavn"                                 # preference unchanged


def test_merge_a_new_video_goes_after_every_music_song():
    songs = rank_songs([[make("Blinding Lights", ["The Weeknd"], 200),
                         make("Starboy", ["The Weeknd"], 230)]])
    merged = merge_youtube(songs, [video("The Weeknd - After Hours (Official Video)", ["The Weeknd"], 250)])
    assert [s.title for s in merged] == ["Blinding Lights", "Starboy", "The Weeknd - After Hours (Official Video)"]
    assert merged[-1].score == 0                                               # below every RRF score


def test_merge_with_no_new_videos_keeps_the_ranking():
    songs = rank_songs([[make("Blinding Lights", ["The Weeknd"], 200)]])
    assert merge_youtube(songs, []) == songs


# ---------- album and artist fusion ----------

def album_ref(source, id, title, artists, year=None):
    from music_backend.models import AlbumRef
    return AlbumRef(source=source, id=id, title=title, artists=artists, year=year)


def artist_ref(source, id, name):
    from music_backend.models import ArtistRef
    return ArtistRef(source=source, id=id, name=name)


def test_rank_albums_finds_the_same_album_on_both_sources():
    js = [album_ref("jiosaavn", "a1", "After Hours", ["The Weeknd"], 2020)]
    yt = [album_ref("ytmusic", "MPREb_1", "After Hours", ["The Weeknd"], 2020)]
    albums = rank_albums([js, yt])
    assert len(albums) == 1
    assert [l.source for l in albums[0].listings] == ["jiosaavn", "ytmusic"]
    assert albums[0].best.source == "jiosaavn"
    assert albums[0].year == 2020


def test_rank_albums_does_not_merge_different_artists_same_title():
    # many albums share a title ("Greatest Hits"): the artists must still match
    js = [album_ref("jiosaavn", "a1", "Greatest Hits", ["Cher"])]
    yt = [album_ref("ytmusic", "b1", "Greatest Hits", ["Madonna"])]
    assert len(rank_albums([js, yt])) == 2


def test_rank_albums_found_on_two_sources_outranks_a_one_off():
    both = [album_ref("jiosaavn", "a1", "After Hours", ["The Weeknd"]),
            album_ref("jiosaavn", "a2", "Starboy", ["The Weeknd"])]
    yt = [album_ref("ytmusic", "MPREb_1", "After Hours", ["The Weeknd"])]
    albums = rank_albums([both, yt])
    assert albums[0].title == "After Hours"           # two votes beat one
    assert albums[1].title == "Starboy"


def test_rank_artists_merges_a_topic_channel_into_the_artist():
    js = [artist_ref("jiosaavn", "615155", "The Weeknd")]
    yt = [artist_ref("ytmusic", "UC1", "The Weeknd")]
    ytchannels = [artist_ref("youtube", "UC2", "The Weeknd - Topic")]
    artists = rank_artists([js, yt, ytchannels])
    assert len(artists) == 1
    assert [l.source for l in artists[0].listings] == ["jiosaavn", "ytmusic", "youtube"]


def test_rank_artists_keeps_different_people_apart():
    js = [artist_ref("jiosaavn", "1", "Arijit Singh"), artist_ref("jiosaavn", "2", "Pritam")]
    assert len(rank_artists([js])) == 2


# ---------- a search's ranking (#25): typos, an artist's own songs, play counts, YouTube Music's top result ----------
# Titles, artists, lengths and play counts as the sources answered a server in India on 15 Oct.

def yt(title, artists, duration, plays, id=None):
    listing = make(title, artists, duration, "ytmusic", plays)
    listing.id = id or listing.id
    return listing


def song(title, artists, duration=200):
    return to_song([make(title, artists, duration)])


@pytest.mark.parametrize("query,title,artist", [
    ("tadipar", "Tadipaar", "MC STAN"),
    ("kesriya", "Kesariya", "Arijit Singh"),
    ("blinding light", "Blinding Lights", "The Weeknd"),
    ("shap of you", "Shape of You", "Ed Sheeran"),
])
def test_a_typo_still_finds_the_song(query, title, artist):
    assert coverage(query, song(title, [artist])) == 1


def test_a_short_word_and_a_far_one_must_be_typed_as_they_are():
    assert coverage("tum hi ho", song("Tum Ho", ["Mohit Chauhan"])) == pytest.approx(2 / 3)     # "hi" is not "ho"
    assert coverage("kodak black", song("What It Is (Block Boy)", ["Doechii"])) == 0            # "black" is not "block"


def test_an_artists_own_songs_come_before_the_songs_they_are_featured_on():
    featured = song("Wake Up in the Sky", ["Gucci Mane", "Bruno Mars", "Kodak Black"])
    in_title = song("Drowning (feat. Kodak Black)", ["A Boogie Wit da Hoodie"])
    own = song("Skrt", ["Kodak Black"])
    assert by_relevance([featured, in_title, own], "kodak black") == [own, featured, in_title]
    # the title names the song itself: "KODAK" (King, with Seedhe Maut) leads for "kodak", follows for "seedhe maut"
    kodak, nanchaku = song("KODAK", ["King", "Seedhe Maut"]), song("Nanchaku", ["Seedhe Maut", "MC STAN"])
    assert by_relevance([featured, kodak], "kodak") == [kodak, featured]
    assert by_relevance([kodak, nanchaku], "seedhe maut") == [nanchaku, kodak]


def test_a_song_played_far_more_goes_before_a_namesake_the_sources_put_first():
    # "tadipar": JioSaavn and YouTube Music both put Dj Pamya's "Tadipar" first, and so did YouTube Music's top result
    namesake = yt("Tadipar", ["Dj Pamya", "Ajay Gaikwad"], 321, 870_000, id="tYBWs43tbhY")
    stan = yt("Tadipaar", ["MC Stan"], 467, 40_000_000)
    jiosaavn_list = [make("Tadipar", ["Ajay Gaikwad", "Dj Pamya"], 320, popularity=1990),
                     make("Ek Din Pyaar (Tadipaar)", ["MC STAN"], 186, popularity=28_105_072),
                     make("Tadipaar", ["MC STAN"], 466, popularity=1_268_799)]
    card = yt("Tadipar", ["Dj Pamya", "Ajay Gaikwad"], 321, None, id="tYBWs43tbhY")     # a song card: no plays
    songs = rank_songs([jiosaavn_list, [namesake, stan]], plays=True, top=card)
    assert [s.title for s in songs[:2]] == ["Tadipaar", "Tadipar"]


def test_a_top_result_youtube_music_has_only_as_a_video_goes_first():
    # "pasoori": three copies of a 3,500-play lofi mix collect more votes than one copy of a billion-view video
    lofi = [make("Pasoori (Lofi Mix)", ["Unico Vibe A1"], 153, popularity=233),
            make("Pasoori (Lofi Mix)", ["Unico Vibe A1"], 154, popularity=234)]
    others = [make("Pasoori", ["whoszerowavey"], 165, popularity=50), make("Pasoori", ["Zed70"], 153, popularity=1065)]
    yt_list = [yt("Pasoori (Lofi Mix)", ["Unico Vibe A1"], 153, 3500), yt("Pasoori", ["whoszerowavey"], 165, 76_000)]
    video = yt("Pasoori", ["Shae Gill", "Ali Sethi"], 277, 1_000_000_000, id="5Eqb_-j3FDA")
    songs = rank_songs([lofi + others, yt_list], plays=True, top=video)
    assert songs[0].best is video
    assert songs[1].title == "Pasoori (Lofi Mix)" and len(songs[1].listings) == 3


def test_a_music_video_of_a_song_found_is_one_more_copy_not_a_second_row():
    # "blinding lights": the top result is the official video, 4:23 against the song's 3:20
    video = yt("Blinding Lights", ["The Weeknd"], 263, 1_000_000_000, id="4NRXx6U8ABQ")
    songs = rank_songs([[make("Blinding Lights", ["The Weeknd"], 200, popularity=38_465_714)],
                        [yt("Blinding Lights", ["The Weeknd"], 202, 3_600_000_000)]], plays=True, top=video)
    assert len(songs) == 1
    assert songs[0].listings[-1] is video and songs[0].best.source == "jiosaavn"     # a fallback, never the pick


def test_an_upload_whose_title_is_part_of_a_songs_is_its_own_song():
    # "nav mad" (24 Oct): YouTube Music's top result, NAV's unreleased "Mad" (an upload), joined "Why You Mad" by
    # Nav Tyler as its video: "mad" is in "why you mad", and NAV's name is part of Nav Tyler's
    upload = yt("Mad", ["NAV"], 273, 124_000, id="mad")
    songs = rank_songs([[make("Why You Mad", ["Nav Tyler"], 214, popularity=4_000)]], plays=True, top=upload)
    assert [(s.title, s.artists, len(s.listings)) for s in songs] == [("Mad", ["NAV"], 1), ("Why You Mad", ["Nav Tyler"], 1)]


def test_a_video_joins_a_song_whose_title_has_more_in_brackets():
    video = yt("Tum Hi Ho (Official Video)", ["Arijit Singh"], 290, 900_000_000, id="v")
    songs = rank_songs([[make('Tum Hi Ho (From "Aashiqui 2")', ["Arijit Singh", "Mithoon"], 262, popularity=9_000_000)]],
                       plays=True, top=video)
    assert len(songs) == 1 and songs[0].listings[-1] is video


def test_a_word_of_an_artists_name_counts_for_its_share_of_the_name():
    nav_tyler = to_song([make("Why You Mad", ["Nav Tyler"], 214)])
    assert coverage("nav mad", nav_tyler) == 0.75                 # half of Nav Tyler, and the title's "mad"
    assert coverage("nav mad", to_song([make("Mad", ["NAV"], 273)])) == 1.0
    assert coverage("weeknd blinding lights", to_song([make("Blinding Lights", ["The Weeknd"], 200)])) > 0.8


def test_a_top_result_without_plays_is_a_vote_not_first():
    # a song card says no plays; missing from the songs list, nothing could outplay it
    card = yt("Faded (feat. Future)", ["Mike WiLL Made-It"], 240, None)
    walker = [make("Faded", ["Alan Walker"], 212, popularity=136_779_454), yt("Faded", ["Alan Walker"], 213, 5_900_000_000)]
    songs = rank_songs([[walker[0]], [walker[1]]], plays=True, top=card)
    assert [s.title for s in songs] == ["Faded", "Faded (feat. Future)"]


def test_radio_and_imports_keep_the_sources_order():
    station = [yt("Save Your Tears", ["The Weeknd"], 216, 10), yt("STAY", ["The Kid LAROI"], 142, 2_000_000_000)]
    assert [s.title for s in rank_songs([station])] == ["Save Your Tears", "STAY"]


def test_the_artist_named_as_typed_comes_first():
    # "mc stan" (15 Oct): JioSaavn's first artist was a list of four other people
    artists = rank_artists([[artist_ref("jiosaavn", "1", "Roderick Frank Standish, James Derrick Richard Standish"),
                             artist_ref("jiosaavn", "2", "MC STAN")],
                            [artist_ref("ytmusic", "UC1", "Emiway Bantai")]])
    assert [a.name for a in artists_by_name(artists, "mc stan")] == ["MC STAN", "Roderick Frank Standish, James Derrick Richard Standish", "Emiway Bantai"]
    # named as typed before a name that only has it (two artists: neither name is part of the other)
    exact = rank_artists([[artist_ref("jiosaavn", "3", "Dheeraj Tadipar"), artist_ref("jiosaavn", "4", "Tadipaar")]])
    assert [a.name for a in artists_by_name(exact, "tadipaar")] == ["Tadipaar", "Dheeraj Tadipar"]


# ---------- the artist typed is the artist shown (23 Dec) ----------

def named_artist(source: str, name: str) -> ArtistRef:
    return ArtistRef(source=source, id=f"{source}-{name}", name=name)


def pictured(name: str) -> ArtistRef:
    return ArtistRef(source="ytmusic", id=f"ytmusic-{name}", name=name, image=f"https://images.test/{name}.jpg")


def test_a_credit_line_with_no_picture_is_not_shown_beside_artists_that_have_one():
    """64% of the first six artists shown for 40 names (24 Dec): "Pritam & Arijit Singh", "Stan MC", never a real page."""
    ranked = rank_artists([[named_artist("jiosaavn", "Pritam & Arijit Singh"), named_artist("jiosaavn", "Arijit Singh AI")],
                           [pictured("Arijit Singh"), pictured("Atif Aslam")]])
    assert [a.name for a in artists_by_name(ranked, "arijit singh")] == ["Arijit Singh", "Atif Aslam"]


def test_the_artist_typed_is_shown_without_a_picture_and_so_is_everyone_when_nobody_has_one():
    small = rank_artists([[named_artist("jiosaavn", "Tadipaar"), named_artist("jiosaavn", "Tadipaar & Co")], [pictured("MC STAN")]])
    assert [a.name for a in artists_by_name(small, "tadipaar")] == ["Tadipaar", "MC STAN"]
    nobody = rank_artists([[named_artist("jiosaavn", "Dheeraj Tadipar"), named_artist("jiosaavn", "Tadipar Boys")]])
    assert len(artists_by_name(nobody, "tadipaar")) == 2


def test_an_artists_own_albums_come_before_albums_named_after_them():
    """"mc stan" (24 Dec): eight albums by other people with his name in the title, and none of his."""
    albums = rank_albums([[album_ref("ytmusic", "1", "The Mc Stan song", ["Akkiiionthebeat"]),
                           album_ref("ytmusic", "2", "Mc Stan Type Beat", ["Smoky Beats"]),
                           album_ref("ytmusic", "3", "Nanchaku", ["Seedhe Maut, MC STAN"]),
                           album_ref("ytmusic", "4", "INSAAN", ["MC STAN"])]])
    assert [a.title for a in albums_by_name(albums, "mc stan")] == ["INSAAN", "Nanchaku", "The Mc Stan song", "Mc Stan Type Beat"]


def test_when_an_artist_is_meant_an_album_only_named_after_them_is_not_theirs():
    albums = rank_albums([[album_ref("ytmusic", "1", "MC STAN", ["Nehgo Beats"]), album_ref("ytmusic", "2", "INSAAN", ["MC STAN"]),
                           album_ref("ytmusic", "3", "MC STAN", ["MC STAN"])]])
    assert [a.best.id for a in albums_by_name(albums, "mc stan", artist="MC STAN")] == ["2", "3", "1"]
    assert [a.best.id for a in albums_by_name(albums, "mc stan")] == ["1", "2", "3"]
    assert [a.best.id for a in albums_by_name(albums, "mc stann", artist="MC STAN")] == ["2", "3", "1"], "a typo YouTube Music reads"


def test_when_an_artist_is_meant_their_songs_come_before_songs_of_that_name():
    """"divine" (24 Dec): "Divine" by Bir came before every song by DIVINE."""
    song, own, shared = [rank_songs([[l]])[0] for l in (yt("Divine", ["Bir"], 180, 90), yt("Kohinoor", ["DIVINE"], 181, 80),
                                                        yt("Mere Gully Mein", ["Naezy", "DIVINE"], 182, 70))]
    assert [s.title for s in by_relevance([song, own, shared], "divine", artist="DIVINE")] == ["Kohinoor", "Mere Gully Mein", "Divine"]
    assert by_relevance([song, own, shared], "divine")[0] is song


def test_an_album_typed_keeps_its_place_beside_an_artist_of_that_name():
    albums = rank_albums([[album_ref("ytmusic", "1", "Starboy", ["The Weeknd"]), album_ref("ytmusic", "2", "Vol. 1", ["Starboy"]),
                           album_ref("ytmusic", "3", "Other", ["Someone"])]])
    assert [a.title for a in albums_by_name(albums, "starboy")] == ["Starboy", "Vol. 1", "Other"]
    assert [a.title for a in albums_by_name(albums, "something else")] == ["Starboy", "Vol. 1", "Other"]


def searched(query: str, jiosaavn: list[str], ytmusic: list[str]):
    return artists_by_name(rank_artists([[named_artist("jiosaavn", n) for n in jiosaavn],
                                         [named_artist("ytmusic", n) for n in ytmusic]]), query)


def test_an_artist_is_not_swallowed_by_a_duo_with_their_name_in_it():
    """JioSaavn lacks Destroy Lonely and answered "Destroy Lonely & Nezzus" first: he was joined to it and shown as it."""
    found = searched("destroy lonely", ["Destroy Lonely & Nezzus", "Destroyed Lonely", "DestroyLonely"], ["Destroy Lonely", "Ken Carson"])
    assert found[0].name == "Destroy Lonely"
    assert found[0].best.source == "ytmusic"
    assert "Destroy Lonely & Nezzus" in [a.name for a in found]        # still there, as itself


def test_a_one_name_artist_is_not_swallowed_by_a_full_name():
    found = searched("kankan", ["Kankan Dasgupta", "Kankana", "Kankanat Angkanajerathiti"], ["KANKAN", "Summrs"])
    assert found[0].name == "KANKAN"


def test_the_same_artist_from_both_sources_is_still_one():
    found = searched("mc stan", ["MC STAN", "Matthew Stanley McCroskey"], ["MC Stan", "Emiway Bantai"])
    assert [a.name for a in found].count("MC STAN") == 1
    assert {ref.source for ref in found[0].listings} == {"jiosaavn", "ytmusic"}


def test_a_topic_channel_is_its_artist():
    assert same_artist(named_artist("youtube", "The Weeknd - Topic"), named_artist("ytmusic", "The Weeknd"))
