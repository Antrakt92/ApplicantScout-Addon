"""Create cumulative GitHub release notes validated against an exact tag."""

from __future__ import annotations

import argparse
import re
from datetime import date
from pathlib import Path

_GITHUB_LIMIT = 125_000
_SHORTENED_LIMIT = 120_000
_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
_SEMVER = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
_SEMVER_TAG = re.compile(rf"^v(?P<version>{_SEMVER})$")
_LEVEL_TWO_HEADING = re.compile(r"(?m)^ {0,3}##[ \t]+(?P<title>\S[^\n]*?)[ \t]*$")
_UNRELEASED = re.compile(r"^\[?Unreleased\b", re.IGNORECASE)
_FENCE = re.compile(r" {0,3}(`{3,}|~{3,})(.*)")
_INLINE_MARKER = re.compile(r"(?<!\\)(?:`+|<!--)|-->")
_RELEASE_HEADING = re.compile(
    rf"^(?P<version>{_SEMVER})[ \t]+-[ \t]+\S.*$"
)


class ReleaseNotesError(ValueError):
    """The changelog cannot produce notes for the requested exact tag."""


def _section_headings(text: str) -> list[re.Match[str]]:
    # Keep offsets in the original text so the GitHub link lands on the right line.
    headings = []
    fence = ""
    comment = False
    for line in re.finditer(r"[^\n]+", text):
        body = line.group()
        delimiter = _FENCE.match(body)
        if fence:
            if delimiter and delimiter[1].startswith(fence) and not delimiter[2].strip():
                fence = ""
            continue
        if not comment:
            if delimiter and (delimiter[1][0] == "~" or "`" not in delimiter[2]):
                fence = delimiter[1]
                continue
            heading = _LEVEL_TWO_HEADING.match(text, line.start())
            if heading:
                headings.append(heading)
        # A comment can start after visible copy. Literal markers in code stay inert.
        inline = ""
        for marker in _INLINE_MARKER.finditer(body):
            token = marker.group()
            if comment:
                comment = token != "-->"
            elif token.startswith("`"):
                if not inline or token == inline:
                    inline = "" if inline else token
            elif not inline and token == "<!--":
                comment = True
    if comment or fence:
        raise ReleaseNotesError("Unclosed HTML comment or code fence in CHANGELOG")
    return headings


def _release_day(title: str) -> str:
    # Headings use English months even on machines with another locale.
    label = title.split()[2]
    try:
        day, month, year = label.split("-")
        if not re.fullmatch(r"[0-9]{2}-[A-Za-z]{3}-[0-9]{4}", label):
            raise ValueError
        date(int(year), _MONTHS.index(month) + 1, int(day))
    except ValueError as exc:
        raise ReleaseNotesError(f"Expected DD-MMM-YYYY in release heading: {title}") from exc
    return label


def _units(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


def _github_notes(text: str, tag: str, headings: list[re.Match[str]]) -> str:
    start = headings[0].start()
    full = text[start:].rstrip() + "\n"
    if _units(full) <= _GITHUB_LIMIT:
        return full

    # A day can occur again later. A cut is safe only when every day in
    # the prefix has ended, including any intervening dates.
    days = [_release_day(heading["title"]) for heading in headings]
    last = {day: index for index, day in enumerate(days)}
    through = 0
    line = 1 + text.count("\n", 0, start)
    used = 0
    best = None
    for index in range(1, len(headings)):
        through = max(through, last[days[index - 1]])
        stop = headings[index].start()
        section = text[headings[index - 1].start() : stop]
        line += section.count("\n")
        prefix_size = used + _units(section.rstrip())
        used += _units(section)
        if index <= through:
            continue
        link = (
            f"\n\n[Continue from {days[index]}](https://github.com/Antrakt92/"
            f"ApplicantScout-Addon/blob/{tag}/CHANGELOG.md?plain=1#L{line})\n"
        )
        total = prefix_size + _units(link)
        if total > _SHORTENED_LIMIT:
            if best is None and total <= _GITHUB_LIMIT:
                best = (stop, link)
            break
        best = (stop, link)

    if best is None:
        raise ReleaseNotesError(
            f"Cannot fit the first complete release day and link within {_GITHUB_LIMIT} UTF-16 units"
        )
    stop, link = best
    return text[start:stop].rstrip() + link


def extract_release_notes(changelog: str, tag: str) -> str:
    """Validate the tag and return cumulative GitHub notes without future work."""
    tag_match = _SEMVER_TAG.fullmatch(tag)
    if tag_match is None:
        raise ReleaseNotesError(
            "release tag must use exact vMAJOR.MINOR.PATCH format"
        )
    target_version = tag_match.group("version")

    normalized = changelog.replace("\r\n", "\n").replace("\r", "\n")
    headings = _section_headings(normalized)
    unreleased = [
        heading for heading in headings if _UNRELEASED.match(heading["title"])
    ]
    if len(unreleased) > 1:
        raise ReleaseNotesError(
            "CHANGELOG may contain at most one level-two Unreleased section"
        )
    if unreleased and headings[0] is not unreleased[0]:
        raise ReleaseNotesError(
            "Unreleased must be the first level-two CHANGELOG section"
        )

    releases: list[tuple[re.Match[str], re.Match[str]]] = []
    # Release preparation may promote Unreleased directly into the dated entry.
    # When retained, future work stays excluded from the exact release copy.
    for heading in headings[1 if unreleased else 0 :]:
        release = _RELEASE_HEADING.fullmatch(heading.group("title"))
        if release is None:
            raise ReleaseNotesError(
                "every level-two section except optional Unreleased must be a versioned release"
            )
        releases.append((heading, release))

    if not releases:
        raise ReleaseNotesError("CHANGELOG has no released version section")
    current_heading, current_release = releases[0]
    current_version = current_release.group("version")
    if current_version != target_version:
        raise ReleaseNotesError(
            f"CHANGELOG top release is {current_version}, expected {target_version}"
        )
    if sum(
        release.group("version") == target_version for _, release in releases
    ) != 1:
        raise ReleaseNotesError(
            f"CHANGELOG must contain exactly one release section for {target_version}"
        )

    end = releases[1][0].start() if len(releases) > 1 else len(normalized)
    section = normalized[current_heading.start() : end].strip()
    # A comment can start on the title line and extend into the release copy.
    visible_section = re.sub(r"<!--.*?-->", "", section, flags=re.DOTALL)
    if not any(
        line.strip()
        and not line.lstrip().startswith("#")
        and re.fullmatch(r"[ \t]{0,3}(?:[-*_][ \t]*){3,}", line) is None
        for line in visible_section.splitlines()[1:]
    ):
        raise ReleaseNotesError(
            f"CHANGELOG release section {target_version} has no release copy"
        )
    return _github_notes(normalized, tag, [heading for heading, _ in releases])


def write_release_notes(
    changelog_path: Path,
    output_path: Path,
    tag: str,
) -> None:
    notes = extract_release_notes(
        changelog_path.read_text(encoding="utf-8"),
        tag,
    )
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(notes, encoding="utf-8", newline="\n")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--changelog", type=Path, default=Path("CHANGELOG.md"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--tag", required=True)
    args = parser.parse_args()

    write_release_notes(args.changelog, args.output, args.tag)
    print(f"Created exact-version release notes: {args.output.resolve()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
