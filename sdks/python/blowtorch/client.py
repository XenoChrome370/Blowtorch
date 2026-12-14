"""Thin typed wrappers over the `bt` CLI contract.

The daemon speaks one NDJSON object per command. This client spawns `bt --json`,
parses the single response line, and returns it as a dict. On failure it raises
`BlowtorchError` carrying the contract's `code`, `hint`, and exit status.
"""

from __future__ import annotations

import json
import os
import subprocess
from typing import Any, Mapping, Optional, Sequence

__all__ = [
    "BlowtorchError",
    "run",
    "ignite",
    "beam",
    "click",
    "flicker",
    "snuff",
    "gauge",
    "ash_stats",
    "locate",
    "act",
    "forms",
    "monitor",
    "collect",
    "diagnose",
    "memory_list",
    "memory_learn",
    "memory_forget",
    "approvals_list",
    "approvals_decide",
]


class BlowtorchError(RuntimeError):
    """A `{"ok": false}` response from the daemon."""

    def __init__(self, code: str, message: str, hint: Optional[str], exit_code: int, payload: Mapping[str, Any]):
        super().__init__(message)
        self.code = code
        self.hint = hint
        self.exit_code = exit_code
        self.payload = payload


def run(
    verb: str,
    args: Sequence[str] = (),
    *,
    flags: Optional[Sequence[str]] = None,
    binary: str = "bt",
    env: Optional[Mapping[str, str]] = None,
    timeout: Optional[float] = None,
) -> dict[str, Any]:
    """Run one verb and return its response object."""

    command = [binary, "--json", verb, *args, *(flags or [])]
    process_env = dict(os.environ)
    if env:
        process_env.update(env)
    try:
        completed = subprocess.run(
            command,
            capture_output=True,
            text=True,
            env=process_env,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as error:
        # The contract's timeout code exits 2; surface it the same way the CLI
        # does instead of leaking subprocess.TimeoutExpired.
        payload = {
            "ok": False,
            "error": {
                "code": "timeout",
                "message": f"bt did not answer within {timeout}s",
                "hint": "raise timeout or check the daemon with bt logs",
            },
        }
        raise BlowtorchError(
            code="timeout",
            message=payload["error"]["message"],
            hint=payload["error"]["hint"],
            exit_code=2,
            payload=payload,
        ) from error
    except FileNotFoundError as error:
        payload = {
            "ok": False,
            "error": {
                "code": "daemon_unavailable",
                "message": f"could not run {binary}: {error}",
                "hint": "install bt or pass binary=/path/to/bt",
            },
        }
        raise BlowtorchError(
            code="daemon_unavailable",
            message=payload["error"]["message"],
            hint=payload["error"]["hint"],
            exit_code=6,
            payload=payload,
        ) from error

    line = completed.stdout.strip().splitlines()
    payload: dict[str, Any]
    if line:
        try:
            payload = json.loads(line[-1])
        except json.JSONDecodeError:
            payload = {"ok": False, "error": {"code": "internal_error", "message": completed.stderr.strip()}}
    else:
        payload = {
            "ok": False,
            "error": {"code": "daemon_unavailable", "message": completed.stderr.strip() or "bt returned no output"},
        }

    if not payload.get("ok", False):
        error = payload.get("error", {})
        raise BlowtorchError(
            code=error.get("code", "internal_error"),
            message=error.get("message", "command failed"),
            hint=error.get("hint"),
            exit_code=completed.returncode,
            payload=payload,
        )
    return payload


def ignite(url: str, *, nozzle: Optional[str] = None, **options: Any) -> dict[str, Any]:
    flags: list[str] = []
    if nozzle:
        flags += ["--nozzle", nozzle]
    return run("ignite", [url], flags=flags, **options)


def beam(session: str, **options: Any) -> dict[str, Any]:
    return run("read", [session], **options)


def click(session: str, block: str, **options: Any) -> dict[str, Any]:
    return run("click", [session, block], **options)


def flicker(session: str, *, since: Optional[str] = None, **options: Any) -> dict[str, Any]:
    flags = ["--since", since] if since else []
    return run("flicker", [session], flags=flags, **options)


def snuff(session: str, **options: Any) -> dict[str, Any]:
    return run("snuff", [session], **options)


def gauge(**options: Any) -> dict[str, Any]:
    return run("gauge", **options)


def ash_stats(**options: Any) -> dict[str, Any]:
    return run("ash", ["stats"], **options)


def locate(
    session: str,
    *,
    role: Optional[str] = None,
    name: Optional[str] = None,
    text: Optional[str] = None,
    href: Optional[str] = None,
    fuzzy: bool = False,
    nth: Optional[int] = None,
    memory: bool = False,
    **options: Any,
) -> dict[str, Any]:
    flags = _semantic_flags(role, name, text, href, fuzzy, nth, memory)
    return run("locate", [session], flags=flags, **options)


def act(
    session: str,
    *,
    role: Optional[str] = None,
    name: Optional[str] = None,
    text: Optional[str] = None,
    href: Optional[str] = None,
    action: str = "click",
    value: Optional[str] = None,
    key: Optional[str] = None,
    files: Optional[Sequence[str]] = None,
    fuzzy: bool = False,
    nth: Optional[int] = None,
    memory: bool = False,
    learn: bool = False,
    approval_id: Optional[str] = None,
    requires_approval: bool = False,
    reason: Optional[str] = None,
    **options: Any,
) -> dict[str, Any]:
    flags = _semantic_flags(role, name, text, href, fuzzy, nth, memory)
    flags += ["--action", action]
    if value is not None:
        flags += ["--value", value]
    if key is not None:
        flags += ["--key", key]
    for path in files or []:
        flags += ["--file", path]
    if learn:
        flags.append("--learn")
    if approval_id:
        flags += ["--approval", approval_id]
    if requires_approval:
        flags.append("--require-approval")
    if reason:
        flags += ["--reason", reason]
    return run("act", [session], flags=flags, **options)


def forms(session: str, *, form: Optional[str] = None, **options: Any) -> dict[str, Any]:
    flags = ["--form", form] if form else []
    return run("forms", [session], flags=flags, **options)


def monitor(
    session: str,
    *,
    until_text: Optional[str] = None,
    until_gone: Optional[str] = None,
    until_changed: Optional[str] = None,
    until_url: Optional[str] = None,
    until_title: Optional[str] = None,
    any_change: bool = False,
    poll_ms: Optional[int] = None,
    max_polls: Optional[int] = None,
    timeout_ms: Optional[int] = None,
    **options: Any,
) -> dict[str, Any]:
    flags: list[str] = []
    for flag, value in (
        ("--until-text", until_text),
        ("--until-gone", until_gone),
        ("--until-changed", until_changed),
        ("--until-url", until_url),
        ("--until-title", until_title),
    ):
        if value is not None:
            flags += [flag, value]
    if any_change:
        flags.append("--until-any-change")
    if poll_ms is not None:
        flags += ["--poll", f"{poll_ms}ms"]
    if max_polls is not None:
        flags += ["--max-polls", str(max_polls)]
    if timeout_ms is not None:
        flags += ["--timeout", f"{timeout_ms}ms"]
    return run("monitor", [session], flags=flags, **options)


def collect(
    urls: Sequence[str],
    *,
    concurrency: Optional[int] = None,
    max_blocks: Optional[int] = None,
    max_chars: Optional[int] = None,
    keep: bool = False,
    nozzle: Optional[str] = None,
    ignore_robots: bool = False,
    **options: Any,
) -> dict[str, Any]:
    flags: list[str] = []
    if concurrency is not None:
        flags += ["--concurrency", str(concurrency)]
    if max_blocks is not None:
        flags += ["--max-blocks", str(max_blocks)]
    if max_chars is not None:
        flags += ["--max-chars", str(max_chars)]
    if keep:
        flags.append("--keep")
    if nozzle:
        flags += ["--nozzle", nozzle]
    if ignore_robots:
        flags.append("--ignore-robots")
    return run("collect", list(urls), flags=flags, **options)


def diagnose(session: str, **options: Any) -> dict[str, Any]:
    return run("diagnose", [session], **options)


def memory_list(**options: Any) -> dict[str, Any]:
    return run("memory", ["list"], **options)


def memory_learn(session: str, **options: Any) -> dict[str, Any]:
    return run("memory", ["learn", session], **options)


def memory_forget(host: str, *, key: Optional[str] = None, **options: Any) -> dict[str, Any]:
    flags = ["--key", key] if key else []
    return run("memory", ["forget", host], flags=flags, **options)


def approvals_list(**options: Any) -> dict[str, Any]:
    return run("approvals", ["list"], **options)


def approvals_decide(
    approval_id: str,
    *,
    approve: bool = True,
    note: Optional[str] = None,
    **options: Any,
) -> dict[str, Any]:
    flags = ["--note", note] if note else []
    return run("approvals", ["approve" if approve else "reject", approval_id], flags=flags, **options)


def _semantic_flags(
    role: Optional[str],
    name: Optional[str],
    text: Optional[str],
    href: Optional[str],
    fuzzy: bool,
    nth: Optional[int],
    memory: bool,
) -> list[str]:
    flags: list[str] = []
    if role:
        flags += ["--role", role]
    if name:
        flags += ["--name", name]
    if text:
        flags += ["--text", text]
    if href:
        flags += ["--href", href]
    if fuzzy:
        flags.append("--fuzzy")
    if nth is not None:
        flags += ["--nth", str(nth)]
    if memory:
        flags.append("--memory")
    return flags
