"""Drawer rows with long titles, for the drawer's title fade."""
import copy
import time


def seed_long_titles(fixture):
    """Drawer rows whose titles overrun the row, running, unread and idle, beside short ones."""
    now = int(time.time() * 1000)
    sessions = [
        ("ses_lab_long_1", "Streaming Markdown Profiling with Instruments and signposts", True, False),
        ("ses_lab_long_2", "Taelin’s infinite-chat compaction experiment and its notes", False, False),
        ("ses_lab_long_3", "Why the drawer feels laggy when you scroll it quickly", False, True),
        ("ses_lab_long_4", "Short title", True, False),
        ("ses_lab_long_5", "Public-site audit fixes", False, False),
        ("ses_lab_long_6", "Fix sign-in after a password reset on the iPad split view", True, False),
        ("ses_lab_long_7", "Review the release notes before the next TestFlight build goes out", False, False),
    ]
    with fixture.condition:
        for index, (identifier, title, running, unread) in enumerate(sessions):
            idle = now - (index + 1) * 1000
            fixture.other_sessions[identifier] = {
                "title": title, "updated": idle, "idle": idle,
                "viewed": idle - 60_000 if unread else idle, "running": running,
            }
            fixture.push("session.created", {"sessionID": identifier})
            if running:
                fixture.push("session.execution.started", {"sessionID": identifier})
        return {"otherSessions": copy.deepcopy(fixture.other_sessions)}


def seed_many(fixture, count):
    """`count` older, read drawer rows below the rest, so the list runs several screens long."""
    now = int(time.time() * 1000)
    with fixture.condition:
        for index in range(1, count + 1):
            identifier = f"ses_lab_many_{index}"
            idle = now - 3_600_000 - index * 1000
            is_new = identifier not in fixture.other_sessions
            fixture.other_sessions[identifier] = {
                "title": f"Older session {index}", "updated": idle, "idle": idle, "viewed": idle, "running": False,
            }
            if is_new:
                fixture.push("session.created", {"sessionID": identifier})
        return {"otherSessions": copy.deepcopy(fixture.other_sessions)}
