"""A display picture, checked and cleaned (19 Dec 2026).

The apps shrink a chosen photo to a small square and send a JPEG or a PNG. The server does not decode it (an image
library on a 1 GB server, for something done a few times a year, and a decoder is the part of such a library that has
had the security holes); it reads the file's own structure, which is a list of segments (JPEG) or chunks (PNG):

- checks the kind, the size in pixels (32 to 512 on a side) and that the picture's data is there;
- drops every segment or chunk that is not needed to show the picture: a phone's JPEG carries where it was taken (EXIF's
  GPS), the camera, the time, and a PNG's text chunks carry whatever the program wrote. What stays is what draws it.
"""
import struct

MAX_BYTES = 150 * 1024
MIN_SIDE, MAX_SIDE = 32, 512


class BadImage(Exception):
    """The reason, in words for the person (the endpoint's 400)."""


class UnknownKind(Exception):
    """Not a JPEG or a PNG (the endpoint's 415)."""


def clean(data: bytes) -> tuple[bytes, str]:
    """The picture without what it carries besides its pixels, and its content type; BadImage or UnknownKind."""
    if data[:3] == b"\xff\xd8\xff":
        return _jpeg(data), "image/jpeg"
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return _png(data), "image/png"
    raise UnknownKind("Use a JPEG or a PNG picture.")


def _size_ok(width: int, height: int) -> None:
    if not (MIN_SIDE <= width <= MAX_SIDE and MIN_SIDE <= height <= MAX_SIDE):
        raise BadImage(f"The picture is {width}×{height}: it should be between {MIN_SIDE} and {MAX_SIDE} pixels on a side.")


# JPEG segments kept: JFIF (E0) and Adobe's colour flag (EE), what draws it (tables, frame, scan), and the restart
# interval. Dropped: E1 (EXIF, XMP), E2 (colour profile), E3-ED and EF (camera and editor notes, Photoshop), FE (comments)
_JPEG_KEEP = {0xE0, 0xEE, 0xDB, 0xC4, 0xDD, 0xCC} | set(range(0xC0, 0xC0 + 16))


def _jpeg(data: bytes) -> bytes:
    out, i, frame = bytearray(b"\xff\xd8"), 2, None
    while True:
        if i + 4 > len(data) or data[i] != 0xFF:
            raise BadImage("The picture is damaged: it has no image data.")
        marker = data[i + 1]
        if marker == 0xFF:                                   # padding before a marker
            i += 1
            continue
        length = struct.unpack(">H", data[i + 2:i + 4])[0]
        if length < 2 or i + 2 + length > len(data):
            raise BadImage("The picture is damaged: it ends too soon.")
        segment = data[i:i + 2 + length]
        if marker in range(0xC0, 0xD0) and marker not in (0xC4, 0xC8, 0xCC):    # a frame header: sizes and precision
            if length < 8 or segment[4] != 8:
                raise BadImage("This kind of JPEG cannot be shown.")
            frame = (struct.unpack(">H", segment[7:9])[0], struct.unpack(">H", segment[5:7])[0])
        if marker == 0xDA:                                   # the scan: the picture's data follows, to the end
            if frame is None or len(data) - (i + 2 + length) < 2:
                raise BadImage("The picture is damaged: it has no image data.")
            _size_ok(*frame)
            return bytes(out + segment + data[i + 2 + length:])
        if marker in _JPEG_KEEP:
            out += segment
        i += 2 + length


_PNG_KEEP = {b"IHDR", b"PLTE", b"tRNS", b"IDAT", b"IEND"}


def _png(data: bytes) -> bytes:
    out, i, seen_ihdr, seen_idat, seen_end = bytearray(data[:8]), 8, False, False, False
    while i + 12 <= len(data) and not seen_end:
        length = struct.unpack(">I", data[i:i + 4])[0]
        kind = data[i + 4:i + 8]
        if i + 12 + length > len(data):
            raise BadImage("The picture is damaged: it ends too soon.")
        chunk = data[i:i + 12 + length]
        if not seen_ihdr:
            if kind != b"IHDR" or length != 13:
                raise BadImage("The picture is damaged.")
            _size_ok(*struct.unpack(">II", data[i + 8:i + 16]))
            seen_ihdr = True
        seen_idat |= kind == b"IDAT"
        seen_end = kind == b"IEND"
        if kind in _PNG_KEEP:
            out += chunk
        i += 12 + length
    if not (seen_ihdr and seen_idat and seen_end):
        raise BadImage("The picture is damaged: it has no image data.")
    return bytes(out)
