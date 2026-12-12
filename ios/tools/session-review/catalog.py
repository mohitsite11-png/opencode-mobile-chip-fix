"""Stable native state addresses shared by the operator and capture exporter."""
DEVICE = "8551E9D9-7768-4AFF-BC5D-7EFFF9FC5662"
TITLES = {
    "intro": "The composer",
    "markdown": "Markdown & code",
    "tool-running": "Tool in progress",
    "tool-completed": "Completed tool",
    "permission": "Permission review",
    "question": "A clarifying question",
    "complete": "The finished answer",
    "error": "Tool failure",
    "long": "Long conversation",
    "subagent": "Delegated task",
    "history": "Paged history",
}


def checkpoint(address):
    key = address.removeprefix("session/")
    if key not in TITLES:
        raise ValueError(f"Unknown state {address!r}; run lab.py catalog")
    return key


def states():
    return [{"id": f"session/{key}", "title": title,
             "appearances": ["light", "dark"],
             "reproduce": f"python3 tools/session-review/lab.py reproduce session/{key}"}
            for key, title in TITLES.items()]
