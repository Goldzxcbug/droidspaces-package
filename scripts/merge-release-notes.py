#!/usr/bin/env python3
"""Merge Anland and Zygone sections inside a shared GitHub Release body."""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

VALID_SECTIONS = ("ANLAND", "ZYGONE")


def section_markers(section_name: str) -> tuple[str, str]:
    if section_name not in VALID_SECTIONS:
        raise ValueError(f"Unsupported section name: {section_name}")
    return (
        f"<!-- BEGIN {section_name} SECTION -->",
        f"<!-- END {section_name} SECTION -->",
    )


def _extract_marked_section(body: str, section_name: str) -> str | None:
    begin, end = section_markers(section_name)
    pattern = re.compile(
        re.escape(begin) + r"\r?\n?(.*?)\r?\n?" + re.escape(end),
        re.DOTALL,
    )
    match = pattern.search(body)
    if not match:
        return None
    return match.group(1).strip()


def _strip_leading_h1(text: str) -> str:
    lines = text.strip().splitlines()
    if lines and lines[0].startswith("# "):
        lines = lines[1:]
        while lines and not lines[0].strip():
            lines = lines[1:]
    return "\n".join(lines).strip()


def merge_release_notes(
    existing_body: str | None,
    section_name: str,
    section_content: str,
    title: str | None = None,
) -> str:
    """Merge a marked section into an existing Release body without clobbering the other section."""
    if section_name not in VALID_SECTIONS:
        raise ValueError(f"Unsupported section name: {section_name}")

    body = (existing_body or "").strip()
    sections: dict[str, str] = {}

    for name in VALID_SECTIONS:
        extracted = _extract_marked_section(body, name)
        if extracted is not None:
            sections[name] = extracted

    # Legacy release notes before marked sections existed belong to Anland.
    # When Zygone publishes first on such a release, preserve the legacy body
    # inside the ANLAND section instead of discarding it.
    if body and not sections and section_name == "ZYGONE":
        legacy = _strip_leading_h1(body)
        if legacy:
            sections["ANLAND"] = legacy

    sections[section_name] = section_content.strip()

    parts: list[str] = []
    if title:
        parts.append(f"# {title.strip()}")
    for name in VALID_SECTIONS:
        if name in sections and sections[name]:
            begin, end = section_markers(name)
            parts.append(f"{begin}\n{sections[name]}\n{end}")

    return "\n\n".join(parts) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Merge a marked ANLAND or ZYGONE section into GitHub Release notes."
    )
    parser.add_argument(
        "--existing",
        type=Path,
        default=None,
        help="Path to existing release body file (optional).",
    )
    parser.add_argument(
        "--section",
        required=True,
        choices=VALID_SECTIONS,
        help="Section identifier to update.",
    )
    parser.add_argument(
        "--content",
        required=True,
        type=Path,
        help="Path to markdown content for the target section.",
    )
    parser.add_argument(
        "--title",
        default="",
        help="Optional top-level release H1 title.",
    )
    parser.add_argument(
        "--output",
        required=True,
        type=Path,
        help="Output path for the merged markdown file.",
    )
    args = parser.parse_args(argv)

    existing_body = ""
    if args.existing is not None and args.existing.is_file():
        existing_body = args.existing.read_text(encoding="utf-8")

    section_content = args.content.read_text(encoding="utf-8")
    merged = merge_release_notes(
        existing_body=existing_body,
        section_name=args.section,
        section_content=section_content,
        title=args.title or None,
    )
    args.output.write_text(merged, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
