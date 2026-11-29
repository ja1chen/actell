"""Portable client for invoking Actell host capabilities via `actell <tool> [<json>]`.

Uses only Python's standard library `subprocess` + `json`, so the same scripts run
unchanged on macOS/Linux (against a mock `actell` binary on PATH) and inside Actell's
embedded iOS Python runtime (via the virtual subprocess short-circuit).
"""
import json
import subprocess
import time
from dataclasses import dataclass, field
from typing import Any, Optional

EXIT_SUCCESS = 0
EXIT_VALIDATION_FAILED = 2
EXIT_DENIED = 3
EXIT_BUDGET_EXCEEDED = 4
EXIT_INFRASTRUCTURE_FAILURE = 5
EXIT_OUTCOME_UNKNOWN = 6
EXIT_CANCELLED = 130


class ActellError(RuntimeError):
    def __init__(self, tool: str, exit_code: int, code: str, outcome_kind: str, message: str):
        super().__init__(f"actell {tool} failed (exit={exit_code}, kind={outcome_kind}): {message}")
        self.tool = tool
        self.exit_code = exit_code
        self.code = code
        self.outcome_kind = outcome_kind
        self.message = message

    @property
    def is_outcome_unknown(self) -> bool:
        return self.exit_code == EXIT_OUTCOME_UNKNOWN or self.outcome_kind == "outcome_unknown"

    @property
    def is_cancelled(self) -> bool:
        return self.exit_code == EXIT_CANCELLED or self.outcome_kind == "cancelled"

    @property
    def is_budget_exceeded(self) -> bool:
        return self.exit_code == EXIT_BUDGET_EXCEEDED or self.outcome_kind == "budget_exceeded"

    @property
    def is_denied(self) -> bool:
        return self.exit_code == EXIT_DENIED or self.outcome_kind == "denied"

    @property
    def is_invalid_json(self) -> bool:
        return self.code in ("invalid_json_output", "invalid_json_object")

    @property
    def is_transient_provider_error(self) -> bool:
        return self.tool == "llm" and self.code == "provider_error"


@dataclass
class ActellClient:
    command: str = "actell"
    default_timeout: Optional[float] = None
    timing_ms: dict[str, int] = field(default_factory=dict)
    call_counts: dict[str, int] = field(default_factory=dict)

    def call(self, tool: str, payload: Optional[dict[str, Any]] = None,
             timeout: Optional[float] = None) -> dict[str, Any]:
        body = json.dumps(payload or {}, ensure_ascii=False)
        effective_timeout = timeout if timeout is not None else self.default_timeout
        started = time.monotonic()
        completed = subprocess.run(
            [self.command, tool],
            input=body,
            capture_output=True,
            text=True,
            timeout=effective_timeout,
        )
        elapsed_ms = int(round((time.monotonic() - started) * 1000))
        self.timing_ms[tool] = self.timing_ms.get(tool, 0) + elapsed_ms
        self.call_counts[tool] = self.call_counts.get(tool, 0) + 1
        raw_out = (completed.stdout or "").strip()
        parsed: dict[str, Any] = {}
        if raw_out:
            try:
                decoded = json.loads(raw_out)
                if isinstance(decoded, dict):
                    parsed = decoded
            except json.JSONDecodeError:
                parsed = {}

        if completed.returncode == EXIT_SUCCESS and parsed.get("ok") is True:
            data = parsed.get("data")
            return data if isinstance(data, dict) else {"value": data}

        error = parsed.get("error") if isinstance(parsed.get("error"), dict) else {}
        code = str(error.get("code") or f"exit_{completed.returncode}")
        outcome_kind = str(error.get("outcome_kind") or (
            "outcome_unknown" if completed.returncode == EXIT_OUTCOME_UNKNOWN else
            "cancelled" if completed.returncode == EXIT_CANCELLED else
            "budget_exceeded" if completed.returncode == EXIT_BUDGET_EXCEEDED else
            "denied" if completed.returncode == EXIT_DENIED else
            "validation_failed" if completed.returncode == EXIT_VALIDATION_FAILED else
            "infrastructure_failure"
        ))
        message = str(error.get("message") or (completed.stderr or "").strip() or raw_out or "Unknown error")
        raise ActellError(tool, completed.returncode, code, outcome_kind, message)

    def observe(
        self,
        mode: str = "accessibility",
        save_image_path: Optional[str] = None,
        pid: Optional[int] = None,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {"mode": mode}
        if save_image_path:
            payload["save_image_path"] = save_image_path
        if pid is not None and int(pid) > 0:
            payload["pid"] = int(pid)
        return self.call("observe", payload)

    def tap(self, x: float, y: float, description: str) -> dict[str, Any]:
        return self.call("tap", {"x": x, "y": y, "description": description})

    def wait(self, duration_ms: int, description: str = "Wait briefly") -> dict[str, Any]:
        return self.call("wait", {"duration_ms": int(duration_ms), "description": description})

    def launch_app(self, bundle_id: str, description: str = "Open app") -> dict[str, Any]:
        return self.call("launch_app", {"bundle_id": bundle_id, "description": description})

    def llm_json(self, system: str, prompt: Optional[str] = None,
                 messages: Optional[list[dict[str, Any]]] = None,
                 image_paths: Optional[list[str]] = None,
                 max_tokens: int = 512) -> dict[str, Any]:
        if messages is not None:
            payload_messages = messages
        else:
            user_msg: dict[str, Any] = {"role": "user", "content": prompt or ""}
            if image_paths:
                user_msg["image_paths"] = image_paths
            payload_messages = [user_msg]
        data = self.call("llm", {
            "system": system,
            "messages": payload_messages,
            "max_tokens": max_tokens,
            "response_format": "json",
        })
        result = data.get("json")
        if not isinstance(result, dict):
            raise ActellError("llm", EXIT_VALIDATION_FAILED, "invalid_json_object",
                              "validation_failed", "Expected JSON object from LLM.")
        return result
