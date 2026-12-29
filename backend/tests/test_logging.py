"""What the server writes to its log about the people using it: nothing that says who or where they are (README, Privacy)."""
import logging

import pytest

from music_backend import main  # noqa: F401  (importing it sets the log up)


@pytest.mark.parametrize("line, more", [('%s - "WebSocket %s" [accepted]', ()), ('%s - "WebSocket %s" 403', ()), ('%s - "WebSocket %s" %d', (500,))])
def test_a_live_connection_is_logged_without_the_address_or_the_ticket(line, more):
    logger = logging.getLogger("uvicorn.error")
    record = logger.makeRecord(logger.name, logging.INFO, "f", 1, line, ("203.0.113.7:5000", "/ws/jam?ticket=secret&room_id=1", *more), None)
    assert logger.filter(record)
    said = record.getMessage()
    assert "/ws/jam" in said and "203.0.113.7" not in said and "secret" not in said


def test_other_lines_are_left_as_they_are():
    logger = logging.getLogger("uvicorn.error")
    record = logger.makeRecord(logger.name, logging.INFO, "f", 1, "Started server process [%s] on %s", (7, "x?y"), None)
    assert logger.filter(record) and record.getMessage() == "Started server process [7] on x?y"
