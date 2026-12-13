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
    completed = subprocess.run(
        command,
        capture_output=True,
        text=True,
        env=process_env,
        timeout=timeout,
    )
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
