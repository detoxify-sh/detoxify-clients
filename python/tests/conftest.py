from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path
from typing import Any, Iterator

import pytest

CONFORMANCE = Path(__file__).resolve().parents[2] / "conformance"
CASES: dict[str, Any] = json.loads((CONFORMANCE / "cases.json").read_text("utf-8"))


@pytest.fixture(scope="session")
def server_url() -> Iterator[str]:
    """The shared conformance server (Node), or the one DETOXIFY_CONFORMANCE_URL names."""
    given = os.environ.get("DETOXIFY_CONFORMANCE_URL")
    if given:
        yield given
        return
    process = subprocess.Popen(
        ["node", str(CONFORMANCE / "server.mjs")], stdout=subprocess.PIPE, text=True
    )
    assert process.stdout is not None
    url = process.stdout.readline().strip()
    try:
        yield url
    finally:
        process.terminate()
        process.wait()
