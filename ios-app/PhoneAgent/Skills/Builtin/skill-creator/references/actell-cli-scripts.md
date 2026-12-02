# Scripting Device and Model Workflows with `actell`

Read this reference when creating or updating a skill that drives repetitive iPhone workflows through local Python scripts instead of turning every tap into a separate conversation turn.

## When to build a CLI-backed skill

Use a script-backed skill when the workflow benefits from:
- Repetitive `observe -> parse -> decide -> act` loops inside one `bash` invocation.
- Local Accessibility (AX) tree parsing, geometry filtering, or deterministic pre-submit validation.
- Planning a multi-step action sequence in one model call and executing consecutive taps directly.

Keep short, exploratory, or one-off visual workflows as plain Markdown guidance in `SKILL.md`.

## Recommended package layout

Place user skills under `~/Documents/skills/<skill-name>/`:

```text
<skill-name>/
├── SKILL.md
├── references/          # optional .md / .markdown / .txt documentation
└── scripts/
    ├── actell_client.py # thin subprocess wrapper around `actell`
    ├── parser.py        # local AX/state parser and validators
    └── run_cli.py       # main CLI loop printing one final JSON result
```

- `SKILL.md` should instruct the agent to use the `directory` returned by `load_skill` as the command's `workdir` and run scripts by relative path (for example `python3 scripts/run_cli.py ...`), explain the `status` values printed to `stdout`, and state clear stopping boundaries.
- Scripts run inside Actell's embedded Python 3 runtime (standard library plus preinstalled Pillow and NumPy; no runtime `pip install`).

## Calling Actell host tools from Python

Invoke host capabilities through Python's standard library `subprocess` targeting the `actell` CLI:

```python
import json, subprocess

def call_actell(tool: str, payload: dict | None = None, timeout: float | None = None) -> tuple[int, dict]:
    proc = subprocess.run(
        ["actell", tool],
        input=json.dumps(payload or {}, ensure_ascii=False),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    body = json.loads(proc.stdout) if proc.stdout.strip() else {}
    return proc.returncode, body
```

Runtime rules to respect:
- **Virtual `subprocess` short-circuit**: Inside embedded Python, `subprocess.run` / `Popen` / `call` / `check_call` / `check_output` only support `actell`. Calling any other binary raises `OSError(ENOSYS)`, and shell pipelines, redirections, or command substitutions (`|`, `>`, `$(...)`) are unsupported.
- **Same CLI in `bash`**: Direct shell commands also support `actell --list`, `actell <tool> '<json>'`, `actell <tool> -` (stdin), and `actell <tool> --file <path>`.
- **Offline testability**: Because scripts use only stdlib `subprocess` and `json`, they can be tested unchanged outside iOS by placing a mock `actell` executable on `PATH`.

## Available host tools

Run `actell --list` to confirm the tools enabled in the current session.

### Device tools

- `observe`: `{"mode": "accessibility" | "screenshot" | "both", "pid": <optional positive int>, "save_image_path": "<optional>", "description": "<optional>"}`
  - Prefer `"accessibility"` when structured UI text and frames are sufficient; use `"screenshot"` or `"both"` when visual layout is required.
  - Optional `"pid"` targets a known app PID directly (bypassing display-center hit-test). Scripts that capture a PID from `launch_app` or an initial center-hit `observe` can pass `"pid"` on subsequent polls, and omit it to re-verify the foreground app if an explicit-PID read fails.
  - When an image is captured, the host writes it under the conversation workspace (or `save_image_path`) and returns `image_path` and `image_mime_type`.
  - Coordinate space follows the latest `observe`: use AX logical points inside `input_coordinates.bounds` for `accessibility` mode, and screenshot pixels (`width` x `height`) when an image is included. Each `observe` replaces the previous coordinate reference; consecutive taps reuse the latest observation.
- `tap`: `{"x": <number>, "y": <number>, "description": "<short public label>"}`
- `drag`: `{"from_x": <n>, "from_y": <n>, "to_x": <n>, "to_y": <n>, "duration_ms": 100..2000, "description": "<label>"}`
- `type_text`: `{"text": "<UTF-8 <= 8192 bytes>", "description": "<label>"}` (uses clipboard paste; never pass credentials)
- `home`: `{"description": "<label>"}`
- `launch_app`: `{"bundle_id": "<exact bundle id>", "description": "<label>", "arguments": ["<optional>"]}`
- `list_apps`: `{"query": "<optional | alternation>", "description": "<optional>"}`
- `wait`: `{"duration_ms": 1..3000, "description": "<optional>"}`

### Stateless model proxy (`llm`)

Use `actell llm` to run structured sub-decisions through the active conversation's model provider without exposing credentials to scripts:

```json
{
  "system": "Brief task instructions.",
  "messages": [
    {"role": "user", "content": "...", "image_paths": ["actell_observations/frame.jpg"]}
  ],
  "response_format": "json",
  "max_tokens": 512
}
```

- Accepts either `messages` (array of `user` / `assistant` / `system` objects) or `prompt` (string) plus optional `image_paths` (up to 8 PNG/JPEG/WebP files, at most 8 MiB each, relative to the working directory or absolute).
- When `response_format` is `"json"`, the host validates and extracts the parsed value into `data.json` (returning exit code `2` with `code: "invalid_json_output"` if parsing fails).

## Response envelope and exit codes

Every `actell` invocation prints a single JSON object to `stdout`:
- Success (`exit 0`): `{"ok": true, "tool": "<name>", "data": {...}}`
- Failure: `{"ok": false, "tool": "<name>", "error": {"code": "...", "outcome_kind": "...", "message": "...", "retryable": false}}`

Deterministic exit codes:
- `0`: success
- `2`: `validation_failed` (invalid payload, unknown tool, or non-JSON `llm` output)
- `3`: `denied` (authorization denied or capability unavailable)
- `4`: `budget_exceeded` (host per-command device action or LLM call budget reached)
- `5`: `infrastructure_failure` (provider or transport error)
- `6`: `outcome_unknown` (a dispatched device mutation's delivery or effect is unknown)
- `130`: `cancelled` (user stopped the run or `bash` timed out)

## Safety, retries, and speed design patterns

1. **Abort immediately on non-retryable exits**: Never retry `outcome_unknown` (`6`), `cancelled` (`130`), `denied` (`3`), or `budget_exceeded` (`4`). Stop immediately and report the status to `stdout` so the main conversation can inspect fresh screen state before acting.
2. **Validate before acting**: Check LLM outputs locally against the current AX targets or candidate set before tapping. For irreversible actions (submit, confirm, delete), re-observe AX after consecutive taps to verify the expected UI state first.
3. **Bounded retries on recoverable LLM issues**: On screens with a structurally guaranteed closed-world answer set, state that invariant clearly in the system prompt and allow bounded retries (for example 1–2 retries) on invalid JSON, out-of-set outputs, or transient `provider_error`, feeding back the exact mismatch in the retry prompt. Do not force retries when a generic screen legitimately asks for human/main-session assistance (such as unknown popups, purchases, or ambiguous errors).
4. **Prevent runaway loops and respect timeouts**:
   - Require a `--max-steps` cap and track repeated states to break edit/retry cycles.
   - Enforce explicit stopping boundaries (for example stop once the requested unit/task finishes; never auto-start the next one).
   - For multi-minute runs, instruct `SKILL.md` callers to pass appropriate `bash` timeouts: `bash` defaults `maxTimeoutMs` to `300000` (5 minutes) and allows raising both `maxTimeoutMs` and `timeoutMs` up to `3600000` (1 hour) when needed.
5. **Fast pacing without blocking cancellation**: For short inter-tap pauses (tens of milliseconds), prefer local chunked `time.sleep` (for example <= 50 ms slices) instead of calling `actell wait`, avoiding host round-trip overhead while keeping Python's cancellation trace responsive. Re-observe once if a fast burst catches a UI animation mid-flight before sending corrective taps.
6. **Clean handoff output**: End every script run by printing one compact JSON object to `stdout`, for example:
   `{"status": "completed" | "assist" | "outcome_unknown" | "budget_reached" | "cancelled", "reason": "...", "stats": {...}}`
   so the main conversation can immediately decide whether to finish, take over one step, or resume the script.
