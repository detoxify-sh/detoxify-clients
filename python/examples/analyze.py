"""Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.

DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
"""

import dataclasses
import json
import os

from detoxify_sh import DEFAULT_BASE_URL, Detoxify, DetoxifyError

with Detoxify(base_url=os.environ.get("DETOXIFY_BASE_URL") or DEFAULT_BASE_URL) as detoxify:
    try:
        result = detoxify.analyze(os.environ.get("DETOXIFY_TEXT", "hello"))
        print(json.dumps({"ok": True, "model": result.model, "scores": dataclasses.asdict(result.scores)}))
    except DetoxifyError as error:
        print(json.dumps({"ok": False, "class": type(error).__name__, "code": error.code, "status": error.status}))
