#!/usr/bin/env python3
"""Classify whether a failed Claude Code GitHub Action run hit usage/token limits.

Reads Claude's execution output JSON (single object, JSON array, or JSONL) and
prints `fallback=true` or `fallback=false` to stdout with a diagnostic to stderr.
"""

import json
import os
import sys

USAGE_PATTERNS = (
    "hit your limit",
    "usage limit",
    "rate limit",
    "out of usage",
    "out of tokens",
    "out of credits",
    "credit balance",
    "insufficient credits",
    "quota",
    "too many requests",
    "status 429",
    "http 429",
    "error 429",
    "529",
    "overloaded",
    "capacity",
    "billing",
    "spending limit",
    "usage cap",
    "limit reached",
    "resets ",
)


def _parse_records(raw: str) -> list[dict]:
    text = raw.strip()
    if not text:
        return []
    try:
        parsed = json.loads(text)
        if isinstance(parsed, dict):
            return [parsed]
        if isinstance(parsed, list):
            return [item for item in parsed if isinstance(item, dict)]
    except json.JSONDecodeError:
        pass

    records = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(item, dict):
            records.append(item)
    return records


def _iter_strings(obj) -> list[str]:
    out: list[str] = []
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, list):
        for item in obj:
            out.extend(_iter_strings(item))
    elif isinstance(obj, dict):
        for val in obj.values():
            out.extend(_iter_strings(val))
    return out


def should_fallback(path: str) -> tuple[bool, str]:
    """Return (should_fallback, diagnostic_reason) for a Claude output file."""
    if not path or not os.path.isfile(path):
        return False, f"Claude execution output not found at {path!r}"

    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            raw = f.read()
    except OSError as exc:
        return False, f"Failed to read {path!r}: {exc}"

    records = _parse_records(raw)
    if not records:
        lower = raw.lower()
        for pat in USAGE_PATTERNS:
            if pat in lower:
                return True, f"raw output matched usage pattern {pat!r}"
        return False, "no parseable JSON records and no usage pattern in raw output"

    for rec in records:
        candidate_fields = [
            rec.get("result"),
            rec.get("error"),
            rec.get("message"),
            rec.get("errors"),
            rec.get("subtype"),
            rec.get("stop_reason"),
            rec.get("text"),
            rec.get("content"),
        ]
        haystack = "\n".join(_iter_strings(candidate_fields)).lower()
        for pat in USAGE_PATTERNS:
            if pat in haystack:
                return True, f"matched usage/limit pattern {pat!r}"

    for rec in records:
        if rec.get("type") == "result" and rec.get("is_error") is True:
            cost = rec.get("total_cost_usd") or 0
            turns = rec.get("num_turns") or 0
            model_usage = rec.get("modelUsage")
            if cost == 0 and turns <= 1 and not model_usage:
                return (
                    True,
                    "zero-cost turn-1 error with empty modelUsage (usage/quota exhaustion signature)",
                )

    return False, "non-usage failure or no matching signature"


def main(argv: list[str]) -> int:
    path = argv[1] if len(argv) > 1 else ""
    fallback, reason = should_fallback(path)
    print(f"fallback={'true' if fallback else 'false'}")
    print(reason, file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
