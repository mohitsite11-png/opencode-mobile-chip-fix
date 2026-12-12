"""Conservative, lexical Liquid Glass checks; not a Swift type/layout checker."""
from __future__ import annotations

import re


# Reserved for fix/picker-interactions: reported on OC-515, never a file-wide exemption.
# Delete this fingerprint when ComposerBanner uses a bounded radius.
DEFERRED = {
    ("OpenCode/Session/ComposerViews.swift",
     ".openCodeGlass(in: .rect(cornerRadius: 28), interactive: true)"): 1,
}


def code_only(source: str) -> str:
    """Mask strings and comments, preserving offsets, including nested block comments."""
    out = list(source)
    i = 0
    while i < len(source):
        start = i
        if source.startswith("//", i):
            end = source.find("\n", i)
            i = len(source) if end < 0 else end
        elif source.startswith("/*", i):
            depth = 1
            i += 2
            while i < len(source) and depth:
                if source.startswith("/*", i):
                    depth += 1
                    i += 2
                elif source.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    i += 1
        elif source[i] == '"':
            quote = '"""' if source.startswith('"""', i) else '"'
            i += len(quote)
            while i < len(source):
                if source[i] == "\\":
                    i += 2
                elif source.startswith(quote, i):
                    i += len(quote)
                    break
                else:
                    i += 1
        else:
            i += 1
            continue
        for n in range(start, min(i, len(source))):
            if out[n] != "\n":
                out[n] = " "
    return "".join(out)


CALL = re.compile(r"\.(\w+)\s*\(")
NUMBER = r"(-?\d+(?:\.\d+)?)(?![\w.])"


def calls(code: str):
    """Read complete parenthesized calls so multiline modifiers have the same checks."""
    cursor = 0
    while match := CALL.search(code, cursor):
        depth, end = 1, match.end()
        while end < len(code) and depth:
            depth += (code[end] == "(") - (code[end] == ")")
            end += 1
        if depth:
            break
        yield match.group(1), code[match.end():end - 1], match.start(), end
        cursor = end


def glass_kind(name: str, args: str) -> tuple[bool, bool]:
    if name == "openCodeGlass":
        interactive = re.search(r"\binteractive:\s*(?!false\b)\w", args) is not None
        return True, interactive
    if name == "glassEffect":
        return True, re.search(r"\.interactive\s*\(", args) is not None
    if name == "openCodeGlassCircle":
        return True, True
    if name in ("openCodePrimaryButton", "openCodeSecondaryButton"):
        return True, True
    return (True, True) if name == "buttonStyle" and re.search(r"\.glass(?:Prominent)?\b", args) else (False, False)


def check_liquid_glass(rel: str, lines: list[str], errors: list[str]) -> None:
    source = "\n".join(lines)
    code = code_only(source)
    chain: list[tuple[str, str]] = []
    previous_end = 0
    used_deferred: dict[tuple[str, str], int] = {}
    for name, args, start, end in calls(code):
        if code[previous_end:start].strip():
            chain = []
        previous_end = end
        line = code.count("\n", 0, start) + 1

        def fail(message: str) -> None:
            errors.append(f"{rel}:{line}: [liquid-glass] {message}")

        is_glass, interactive = glass_kind(name, args)
        earlier_glass = [glass_kind(n, a) for n, a in chain]
        if is_glass and any(g for g, _ in earlier_glass):
            fail("Two glass treatments in one modifier chain; keep one surface.")
        if name in ("clipShape", "clipped", "mask") and any(i for _, i in earlier_glass):
            fail("Clip content before applying interactive glass, not the finished press effect.")
        if name == "openCodeTapTarget":
            minimum = re.search(r"\bminSize:\s*" + NUMBER + r"\s*(?:,|$)", args)
            if minimum and float(minimum[1]) < 44:
                fail("A glass/icon target must be at least 44 pt; omit minSize or raise it.")
        if is_glass:
            radius = re.search(r"\bcornerRadius:\s*" + NUMBER + r"\s*(?:,|\))", args)
            if radius:
                dimensions = {}
                for n, a in chain:
                    if n == "frame":
                        for axis in ("width", "height"):
                            size = re.search(r"\b(?:" + axis + "|min" + axis.title() + r"):\s*" + NUMBER + r"\s*(?:,|$)", a)
                            if size:
                                dimensions[axis] = float(size[1])
                if dimensions and float(radius[1]) > min(dimensions.values()) / 2:
                    fingerprint = (rel, re.sub(r"\s+", " ", source[start:end]))
                    used_deferred[fingerprint] = used_deferred.get(fingerprint, 0) + 1
                    if used_deferred[fingerprint] > DEFERRED.get(fingerprint, 0):
                        fail("Corner radius exceeds half a declared side/minimum. Use capsule/circle or GlassGeometry.radius with the drawn bounds.")
        chain.append((name, args))
