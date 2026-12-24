"""Lyrics into the reader's language, line by line (24 Dec 2026).

The apps asked Google for the whole song as one text, and one language was found for all of it: a Hindi song with English
lines was "English" and not a line was translated, and Punjabi in Latin letters was read as Hindi. Here:
  each line's language is found, all lines in one request, so the English ones in a Hindi song are left alone;
  the song's language is JioSaavn's word for it (every song there is labelled), which tells Punjabi from Hindi;
  a line in Latin letters is put in its own script first (Google Input Tools). Of 24 made-up Hindi and Punjabi lines, 23 came
  out better so than asked as they stood, and nothing in a wrong answer shows that it is wrong ("udaas", sad, was "happy").
Google has no Haryanvi: such a line is read as Hindi, and shows nothing when that fails."""
import asyncio
import logging
import unicodedata

import httpx

from music_backend.core.http_client import SharedClient
from music_backend.services.cache import SearchCache
from music_backend.services.matching import normalise
from music_backend.sources import SourceUnavailable, jiosaavn

logger = logging.getLogger(__name__)

LINES_URL = "https://translate.googleapis.com/translate_a/t"
TEXT_URL = "https://translate.googleapis.com/translate_a/single"
SCRIPT_URL = "https://inputtools.google.com/request"
# JioSaavn's label -> Google's code. Haryanvi and Rajasthani have none: Hindi is the nearest it knows
LANGUAGES = {"hindi": "hi", "haryanvi": "hi", "rajasthani": "hi", "punjabi": "pa", "urdu": "ur", "marathi": "mr", "gujarati": "gu",
             "bengali": "bn", "tamil": "ta", "telugu": "te", "kannada": "kn", "malayalam": "ml", "bhojpuri": "bho", "english": "en"}
OWN_SCRIPT = {"hi", "pa", "ur", "mr", "gu", "bn", "ta", "te", "kn", "ml"}       # those Input Tools writes
HINGLISH = "hi-Latn"            # Hindi in Latin letters, as most people text it
SCRIPT_WORDS = 36               # words Input Tools writes of one request; it drops the rest and says "SUCCESS"
LEFT_OVER = 1 / 3               # a "translation" with this share of the line's own words in it is not one

# a long song is ~15 script requests: a few at a time
http = SharedClient(timeout=8, headers={"User-Agent": "Mozilla/5.0"}, limits=httpx.Limits(max_connections=6))
kept = SearchCache(seconds=7 * 86400, entries=300)          # a song's translation, per target language


async def google(texts: list[str], source: str, target: str) -> list[tuple[str, str]]:
    """Each text's translation and language, in one request."""
    r = await http.client.post(LINES_URL, params={"client": "gtx", "sl": source, "tl": target, "format": "text"}, data={"q": texts})
    r.raise_for_status()
    # with the language given, the reply is the translations alone
    return [(row[0], row[1]) if isinstance(row, list) else (row, source) for row in r.json()]


async def own_script(texts: list[str], language: str) -> list[str | None]:
    """Lines typed in Latin letters, in the language's own script: "mera ghar" is मेरा घर. None for one that could not be."""
    batches: list[list[str]] = []
    for text in texts:
        if not batches or sum(len(t.split()) for t in batches[-1]) + len(text.split()) > SCRIPT_WORDS:
            batches.append([])
        batches[-1].append(text)

    async def write(batch: list[str]) -> list[str | None]:
        try:
            r = await http.client.get(SCRIPT_URL, params={"text": "\n".join(batch), "itc": f"{language}-t-i0-und", "num": 1, "cp": 0,
                                                          "cs": 1, "ie": "utf-8", "oe": "utf-8"})
            state, parts = r.raise_for_status().json()
            lines = " ".join(part[1][0] for part in parts).split("\n") if state == "SUCCESS" else []
        except (httpx.HTTPError, ValueError, LookupError, TypeError) as e:
            logger.info("translate: some lines could not be put in their script: %s", type(e).__name__)
            lines = []
        return lines if len(lines) == len(batch) else [None] * len(batch)
    short = [batch for batch in batches if sum(len(t.split()) for t in batch) <= SCRIPT_WORDS]
    written = dict(zip((t for batch in short for t in batch), (l for lines in await asyncio.gather(*map(write, short)) for l in lines)))
    return [written.get(text) for text in texts]


async def romanized(texts: list[str]) -> list[str]:
    """Each text in Hindi, in Latin letters."""
    r = await http.client.post(TEXT_URL, params={"client": "gtx", "sl": "auto", "tl": "hi", "dt": ["t", "rm"]}, data={"q": "\n".join(texts)})
    r.raise_for_status()
    lines = "".join(chunk[2] for chunk in r.json()[0] if chunk[0] is None and chunk[2]).split("\n")
    if len(lines) != len(texts):
        raise ValueError("the lines did not match")
    return lines


async def song_language(title: str, artists: list[str]) -> str | None:
    """Google's code for the song's language, from JioSaavn; None when it does not have the song."""
    try:
        return LANGUAGES.get(await jiosaavn.language_of(title, artists) or "")
    except Exception:
        return None                                         # each line's own language is still known


def latin(text: str) -> bool:
    letters = [c for c in text if c.isalpha()]
    return bool(letters) and sum("LATIN" in unicodedata.name(c, "") for c in letters) > len(letters) / 2


def read_well(line: str, result: str) -> bool:
    """Whether `result` is a translation and not the line handed back, whole or in large part."""
    ours, theirs = set(normalise(line).split()), normalise(result).split()
    return bool(theirs) and sum(word in ours for word in theirs) < len(theirs) * LEFT_OVER


async def translate(title: str, artists: list[str], lines: list[str], target: str) -> tuple[list[str], bool]:
    """Each line's translation ('' for a gap, a line already in the target, or one that could not be read), and whether
    the lyrics are in the target language already. Raises SourceUnavailable when Google does not answer."""
    texts = list(dict.fromkeys(line.strip() for line in lines if line.strip()))
    if not texts:
        return [], True

    base = target.split("-")[0]

    async def ask() -> dict[str, str] | None:
        """{line: translation}; None when the lyrics are in the target language."""
        found, song = await asyncio.gather(google(texts, "auto", "en" if target == HINGLISH else target), song_language(title, artists))
        spoken = {}
        for text, (_, language) in zip(texts, found):
            language = language.split("-")[0]
            spoken[text] = song if song in OWN_SCRIPT and latin(text) and language != "en" else language

        def there(text: str) -> bool:
            """Whether the line is what the reader asked for already: their language, in their letters."""
            return spoken[text] == base and (latin(text) if target == HINGLISH else not latin(text) or base not in OWN_SCRIPT)
        wanted = [text for text in texts if not there(text)]
        written: dict[str, str] = {}
        for language in {spoken[text] for text in wanted} & OWN_SCRIPT:
            typed = [text for text in wanted if spoken[text] == language and latin(text)]
            written |= {t: w for t, w in zip(typed, await own_script(typed, language)) if w}
        if target == HINGLISH:
            asked = [written.get(text, text) for text in wanted]
            return dict(zip(wanted, await romanized(asked))) if wanted else None
        done = {text: result for text, (result, _) in zip(texts, found) if text in wanted and read_well(text, result)}
        for language in {spoken[text] for text in written}:
            lines = [text for text in written if spoken[text] == language]
            if language == base:                            # their own language, now in their own letters
                done |= {text: written[text] for text in lines}
                continue
            for text, (result, _) in zip(lines, await google([written[text] for text in lines], language, target)):
                if read_well(written[text], result):
                    done[text] = result
        # a stray "yeah" is heard as anything: with nothing to show and most of it theirs, it is in their language
        return done if done or len(wanted) * 2 > len(texts) else None

    try:
        done = await kept((normalise(title), tuple(texts), target), ask)
    except (httpx.HTTPError, ValueError, LookupError, TypeError) as e:
        raise SourceUnavailable(f"Google Translate: {type(e).__name__}") from e
    return ([], True) if done is None else ([done.get(line.strip(), "") for line in lines], False)
