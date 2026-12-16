from __future__ import annotations

import re
from pathlib import Path

import pytest

from scripts.create_release_notes import (
    ReleaseNotesError,
    extract_release_notes,
    write_release_notes,
)


def _changelog(
    *,
    current_version: str = "1.2.3",
    current_copy: str = "- Fixed the current release.",
    older_version: str = "1.2.2",
) -> str:
    return (
        "# Changelog\n\n"
        "## Unreleased\n\n"
        "- Future work.\n\n"
        f"## {current_version} - 22-Jul-2026 - Current release\n\n"
        f"{current_copy}\n\n"
        f"## {older_version} - 21-Jul-2026 - Older release\n\n"
        "- Historical work.\n"
    )


def test_release_notes_include_complete_released_history():
    notes = extract_release_notes(_changelog(), "v1.2.3")

    assert notes.startswith("## 1.2.3 - 22-Jul-2026 - Current release\n")
    assert "Fixed the current release" in notes
    assert "Unreleased" not in notes
    assert "Future work" not in notes
    assert "1.2.2" in notes
    assert "Historical work" in notes
    assert notes.count("\n## ") == 1
    assert notes.endswith("\n")


@pytest.mark.parametrize(
    ("opening", "closing"),
    [("<!--", "-->"), ("```markdown", "```"), ("  ~~~~", "  ~~~~~")],
)
def test_examples_inside_unreleased_cannot_be_published(opening, closing):
    source = _changelog().replace(
        "- Future work.",
        f"{opening}\n## 2.0.0 - 23-Jul-2026\n- Hidden draft.\n{closing}",
    )
    with pytest.raises(ReleaseNotesError, match="top release is 1.2.3"):
        extract_release_notes(source, "v2.0.0")
    assert extract_release_notes(source, "v1.2.3") == extract_release_notes(
        _changelog(), "v1.2.3"
    )


@pytest.mark.parametrize(
    ("opening", "closing"),
    [("<!--", "-->"), ("````markdown\n```", "````"), ("~~~\n<!--", "~~~")],
)
def test_continuation_never_splits_markdown_examples(opening, closing):
    example = f"{opening}\n## 1.2.1 - 20-Jul-2026\n" + "b" * 6100 + f"\n{closing}"
    source = _changelog(current_copy="- " + "a" * 117_000 + "\n" + example)
    source += "c" * 9000
    expected_line = source.splitlines().index("## 1.2.2 - 21-Jul-2026 - Older release") + 1
    notes = extract_release_notes(source.replace("\n", "\r\n"), "v1.2.3")
    assert example + "\n\n[Continue from 21-Jul-2026]" in notes
    assert notes.endswith(f"?plain=1#L{expected_line})\n")


def test_comment_opened_in_title_cannot_substitute_for_current_copy():
    source = _changelog(current_copy="- Hidden copy.\n-->").replace(
        "Current release", "Current release <!--"
    )
    with pytest.raises(ReleaseNotesError, match="no release copy"):
        extract_release_notes(source, "v1.2.3")


def test_literal_comment_marker_and_nested_fence_do_not_hide_real_release():
    source = _changelog().replace(
        "- Future work.", "- Type `<!--` here. <!--\n~~~\n## Example\n-->"
    )
    assert extract_release_notes(source, "v1.2.3") == extract_release_notes(
        _changelog(), "v1.2.3"
    )


@pytest.mark.parametrize("opening", ["<!--", "```md", "~~~"])
def test_unterminated_block_cannot_hide_older_entries(opening):
    with pytest.raises(ReleaseNotesError, match="Unclosed"):
        extract_release_notes(_changelog(current_copy=f"- Copy.\n{opening}"), "v1.2.3")


def test_release_notes_writer_normalizes_newlines(tmp_path: Path):
    changelog = tmp_path / "CHANGELOG.md"
    output = tmp_path / "nested" / "release-notes.md"
    changelog.write_bytes(_changelog().replace("\n", "\r\n").encode())

    write_release_notes(changelog, output, "v1.2.3")

    assert output.read_bytes() == extract_release_notes(
        _changelog(), "v1.2.3"
    ).encode()


@pytest.mark.parametrize("with_older_release", [False, True])
def test_release_notes_accept_promoted_changelog_without_unreleased(with_older_release):
    changelog = _changelog().replace("## Unreleased\n\n- Future work.\n\n", "")
    if not with_older_release:
        changelog = changelog.split("## 1.2.2", 1)[0]

    notes = extract_release_notes(changelog, "v1.2.3")

    assert notes == changelog[changelog.index("## 1.2.3"):].strip() + "\n"


def test_release_notes_accept_empty_unreleased_section():
    changelog = _changelog().replace("- Future work.\n\n", "")
    assert extract_release_notes(changelog, "v1.2.3") == extract_release_notes(
        _changelog(), "v1.2.3"
    )


@pytest.mark.parametrize(
    "heading",
    [
        "  ## Unreleased",
        "## [Unreleased] ##",
        "## Unreleased <!-- TODO -->",
        "## Unreleased - upcoming",
    ],
)
def test_future_copy_is_only_allowed_before_the_first_release(heading):
    source = _changelog().replace("## Unreleased", heading)
    assert extract_release_notes(source, "v1.2.3") == extract_release_notes(
        _changelog(), "v1.2.3"
    )
    released = _changelog().split("- Future work.\n\n")[1]
    with pytest.raises(ReleaseNotesError, match="Unreleased must be the first"):
        extract_release_notes(released + f"\n{heading}\n- Future work.", "v1.2.3")


@pytest.mark.parametrize("indent", [" ", "  ", "   "])
def test_indented_release_belongs_to_the_same_calendar_day(indent):
    source = _changelog().replace("## 1.2.2", indent + "## 1.2.2")
    source += "\n## 1.2.1 - 21-Jul-2026\n- " + "x" * 125_000
    notes = extract_release_notes(source, "v1.2.3")
    assert "1.2.2" not in notes
    assert "[Continue from 21-Jul-2026]" in notes
    assert notes.endswith("CHANGELOG.md?plain=1#L11)\n")


def test_real_repository_release_notes_keep_complete_history_when_it_fits(tmp_path: Path):
    root = Path(__file__).resolve().parents[1]
    toc = (root / "ApplicantScout.toc").read_text(encoding="utf-8")
    version = re.search(r"(?m)^## Version: ([0-9]+\.[0-9]+\.[0-9]+)$", toc)
    assert version is not None
    output = tmp_path / "release-notes.md"

    write_release_notes(root / "CHANGELOG.md", output, f"v{version.group(1)}")

    notes = output.read_text(encoding="utf-8")
    assert notes.startswith(f"## {version.group(1)} - ")
    changelog = (root / "CHANGELOG.md").read_text(encoding="utf-8")
    current_start = changelog.index(f"## {version.group(1)} - ")
    older_heading = re.search(
        r"(?m)^## [0-9]+\.[0-9]+\.[0-9]+ - ",
        changelog[current_start + 1 :],
    )
    assert older_heading is not None
    released = changelog[current_start:].strip() + "\n"
    if len(released.encode("utf-16-le")) <= 250_000:
        assert notes == released
    else:
        assert len(notes.encode("utf-16-le")) <= 250_000
        prefix, link = notes.rsplit("\n\n[Continue from ", 1)
        line = int(link.split("#L")[1].removesuffix(")\n"))
        assert prefix == "\n".join(changelog.split("\n")[:line - 1])[current_start:].rstrip()
        assert link.split("]")[0] in changelog.split("\n")[line - 1]
    assert "Paired release with ApplicantScout Companion" in notes


def test_github_limit_counts_final_newline_and_non_bmp_characters():
    source = _changelog(current_copy="- 🔥")
    released = source[source.index("## 1.2.3"):]
    padding = "x" * (124_999 - len(released.encode("utf-16-le")) // 2) + "\n"
    assert extract_release_notes(source + padding, "v1.2.3") == released + padding


def test_github_overflow_preserves_source_and_links_to_first_omitted_line(tmp_path: Path):
    source = _changelog(current_copy="- 🔥")
    released = source[source.index("## 1.2.3"):]
    source += "x" * (125_000 - len(released.encode("utf-16-le")) // 2) + "\n"
    changelog = tmp_path / "CHANGELOG.md"
    original = source.replace("\n", "\r\n").encode()
    changelog.write_bytes(original)
    output = tmp_path / "notes.md"
    write_release_notes(changelog, output, "v1.2.3")
    assert changelog.read_bytes() == original
    assert output.read_bytes() == (
        "## 1.2.3 - 22-Jul-2026 - Current release\n\n- 🔥\n\n"
        "[Continue from 21-Jul-2026](https://github.com/Antrakt92/ApplicantScout-Addon/"
        "blob/v1.2.3/CHANGELOG.md?plain=1#L11)\n"
    ).encode()


def test_github_keeps_maximum_complete_dates_even_if_a_day_is_noncontiguous():
    source = _changelog() + (
        "\n## 1.2.1 - 20-Jul-2026 - Earlier release\n\n- First.\n"
        "\n## 1.2.0 - 19-Jul-2026 - Interleaved date\n\n- Second.\n"
        "\n## 1.1.9 - 20-Jul-2026 - Same day\n\n- " + "x" * 130_000 + "\n"
    )
    expected = source[source.index("## 1.2.3"):source.index("## 1.2.1")]
    assert extract_release_notes(source, "v1.2.3") == (
        expected + "[Continue from 20-Jul-2026](https://github.com/Antrakt92/"
        "ApplicantScout-Addon/blob/v1.2.3/CHANGELOG.md?plain=1#L15)\n"
    )


def test_github_preserves_oversized_first_day_in_available_headroom():
    source = _changelog(current_copy="x" * 122_000).replace("21-Jul", "22-Jul")
    source += "\n## 1.2.1 - 21-Jul-2026 - Older\n\n- " + "y" * 5000
    notes = extract_release_notes(source, "v1.2.3")
    assert 120_000 < len(notes) <= 125_000
    assert "## 1.2.2" in notes
    assert "[Continue from 21-Jul-2026]" in notes


@pytest.mark.parametrize("extra", [0, 1])
def test_github_budget_includes_the_link(extra: int):
    source = _changelog()
    link = (
        "[Continue from 20-Jul-2026](https://github.com/Antrakt92/"
        "ApplicantScout-Addon/blob/v1.2.3/CHANGELOG.md?plain=1#L15)\n"
    )
    budget = 120_000 + extra
    released = source[source.index("## 1.2.3"):]
    padding = "x" * (budget - len(released + "\n" + link))
    source = source.replace("Historical work.", padding + "Historical work.")
    source += "\n## 1.2.1 - 20-Jul-2026 - Older\n\n- " + "y" * 6000
    notes = extract_release_notes(source, "v1.2.3")
    if extra:
        assert "## 1.2.2" not in notes
        assert "[Continue from 21-Jul-2026]" in notes
    else:
        assert len(notes) == 120_000
        assert notes.endswith(link)


def test_github_fails_when_first_day_would_need_splitting():
    source = _changelog(current_copy="x" * 124_930).replace("21-Jul", "22-Jul")
    with pytest.raises(ReleaseNotesError, match="125000"):
        extract_release_notes(source, "v1.2.3")


def test_github_fails_when_link_would_overflow_even_at_first_day():
    source = _changelog(current_copy="x" * 124_900) + "y" * 500
    with pytest.raises(ReleaseNotesError, match="125000"):
        extract_release_notes(source, "v1.2.3")


@pytest.mark.parametrize("bad_day", ["31-Feb-2026", "21-Foo-2026", "undated"])
def test_github_rejects_ambiguous_day_boundaries_when_shortening(bad_day):
    source = _changelog().replace("21-Jul-2026", bad_day) + "x" * 130_000
    with pytest.raises(ReleaseNotesError, match="DD-MMM-YYYY"):
        extract_release_notes(source, "v1.2.3")


@pytest.mark.parametrize("tag", ["1.2.3", "v01.2.3", "v1.2.3-beta"])
def test_release_notes_reject_noncanonical_tag(tag: str):
    with pytest.raises(ReleaseNotesError, match="exact vMAJOR"):
        extract_release_notes(_changelog(), tag)


@pytest.mark.parametrize(
    ("changelog", "tag", "message"),
    [
        (_changelog(current_version="1.2.4"), "v1.2.3", "top release is 1.2.4"),
        (_changelog(), "v1.2.2", "top release is 1.2.3"),
        (_changelog(), "v1.2.4", "top release is 1.2.3"),
        (_changelog(current_copy="### Fixed"), "v1.2.3", "no release copy"),
        (
            _changelog(current_copy="<!-- TODO: write notes -->\n\n---"),
            "v1.2.3",
            "no release copy",
        ),
        (
            _changelog() + "\n## 1.2.3 - 20-Jul-2026 - Duplicate\n\n- Copy.\n",
            "v1.2.3",
            "exactly one release section",
        ),
        (
            _changelog().replace("## Unreleased", "## Planned"),
            "v1.2.3",
            "every level-two section",
        ),
        (
            _changelog() + "\n## Unreleased\n\n- More future work.\n",
            "v1.2.3",
            "at most one level-two Unreleased",
        ),
        (
            _changelog().replace("## Unreleased\n\n- Future work.\n\n", "")
            + "\n## Unreleased\n\n- Future work.\n",
            "v1.2.3",
            "Unreleased must be the first",
        ),
        ("# Changelog\n", "v1.2.3", "no released version"),
        ("# Changelog\n\n## Unreleased\n", "v1.2.3", "no released version"),
        (
            _changelog().replace("## Unreleased\n\n- Future work.\n\n", ""),
            "v1.2.2",
            "top release is 1.2.3",
        ),
        (
            _changelog().replace("## Unreleased\n\n- Future work.\n\n", "")
            + "\n## 1.2.3 - 20-Jul-2026 - Duplicate\n\n- Copy.\n",
            "v1.2.3",
            "exactly one release section",
        ),
        (
            _changelog().replace(
                "## 1.2.2 - 21-Jul-2026 - Older release",
                "## Historical notes",
            ),
            "v1.2.3",
            "every level-two section",
        ),
    ],
)
def test_release_notes_reject_ambiguous_or_wrong_version_copy(
    changelog: str,
    tag: str,
    message: str,
):
    with pytest.raises(ReleaseNotesError, match=message):
        extract_release_notes(changelog, tag)
