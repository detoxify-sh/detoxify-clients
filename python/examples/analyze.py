"""Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.

DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. With DETOXIFY_EXAMPLE_ENVIRONMENT
set, the text is submitted to be scored later (which needs a paid plan) and the result waited
for, in place of a call that waits.
"""

import dataclasses
import json
import os

from detoxify_sh import DEFAULT_BASE_URL, Detoxify, DetoxifyError

text = os.environ.get("DETOXIFY_TEXT", "hello")
environment = os.environ.get("DETOXIFY_EXAMPLE_ENVIRONMENT")

with Detoxify(base_url=os.environ.get("DETOXIFY_BASE_URL") or DEFAULT_BASE_URL) as detoxify:
    try:
        if environment:
            id = detoxify.submit(text, environment=environment).id
            waited = detoxify.wait_for_result(id)
            if waited.result is not None:
                scores = dataclasses.asdict(waited.result.scores)
                print(json.dumps({"ok": True, "id": id, "model": waited.result.model, "scores": scores}))
            else:
                code = waited.error.code if waited.error is not None else None
                print(json.dumps({"ok": False, "id": id, "class": "DetoxifyError", "code": code, "status": None}))
        else:
            result = detoxify.analyze(text)
            print(json.dumps({"ok": True, "model": result.model, "scores": dataclasses.asdict(result.scores)}))
    except DetoxifyError as error:
        print(json.dumps({"ok": False, "class": type(error).__name__, "code": error.code, "status": error.status}))
