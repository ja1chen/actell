#!/usr/bin/env python3
"""Duolingo automation CLI built on portable `actell <tool>` subprocess calls.

Solves word-tile translation and pair-matching challenges with ONE LLM call
followed by consecutive taps, avoiding per-tap model round trips, with bounded
retries when a model hesitates on closed-world tile/match exercises or returns
invalid output.
"""
import argparse
import json
import sys
import time
from collections import Counter
from typing import Any, Callable, Optional

from actell_client import ActellClient, ActellError
from parser import (
    DUOLINGO_BUNDLE_ID,
    ParsedScreen,
    compute_translation_tap_plan,
    format_sentence,
    parse_observation,
)

TRANSLATION_SYSTEM = """You solve Duolingo word-tile translation exercises.
Given sourceText and allTiles (the complete, verified multiset of word tiles on screen), output
the exact ordered tile list that accurately translates sourceText.
Guaranteed domain invariants:
- This screen is a valid Duolingo word-tile exercise: a complete, accepted answer ALWAYS exists
  using ONLY exact tiles from allTiles.
- Duolingo courses frequently use regional, dialectal, colloquial, or broader course vocabulary
  equivalents (for example Cantonese/regional mappings such as 扶梯 <-> 電梯, or idiomatic
  equivalents when a literal dictionary word is not in allTiles). Always map each meaning to
  the closest matching tile(s) present in allTiles rather than refusing over lexical nuance.
- Use ONLY exact strings from allTiles (respecting multiplicity); never invent, split, or edit tiles.
- Exclude distractor tiles and preserve all required meaning (politeness, negation, tense, question words).
- Respond with JSON ONLY:
  {"action": "solve", "tiles": ["word1", "word2", ...]}
  Only return {"action": "assist", "reason": "..."} if sourceText or allTiles is literally empty
  or corrupted (never merely because a synonym or dialectal word is not a literal match).
"""

MATCH_SYSTEM = """You solve Duolingo 1-to-1 word-pair matching exercises.
Guaranteed domain invariants:
- This screen is a valid Duolingo matching exercise: leftTiles and rightTiles ALWAYS form a
  complete 1-to-1 bijection where every left tile pairs with exactly one right tile.
- Accept regional, dialectal, colloquial, and Duolingo-course-idiomatic equivalents; use
  elimination across the remaining tiles when a correspondence is approximate or idiomatic.
- Use ONLY exact strings from leftTiles and rightTiles, each appearing exactly once.
- Respond with JSON ONLY:
  {"action": "solve", "pairs": [["left1", "right1"], ...]}
  Only return {"action": "assist", "reason": "..."} if the tile lists are literally corrupted.
"""

SINGLE_CHOICE_SYSTEM = """You solve Duolingo single-choice translation and language comprehension questions.
Given `instruction`, `question`, and `options`, choose the single option that accurately translates or answers `question`.
Guaranteed domain invariants:
- Exactly ONE option in `options` is the correct answer.
- Pay careful attention to language direction (e.g. Mandarin <-> Cantonese, Chinese <-> English),
  exact meaning, negation, politeness, and Duolingo course regional/colloquial vocabulary
  (e.g. Cantonese terms like 唔該, 喺, 邊度, 唔知, 扶梯 <-> 電梯).
- If `recentCorrections` contains a verified correction for this exact `question` (format: "<question> => <answer>"),
  ALWAYS select the option matching that verified answer.
- Compare all options and use elimination before choosing; never guess by position.
- Respond with JSON ONLY:
  {"action": "select", "option_id": "<exact id from options>", "text": "<exact text of that option>"}
  Only return {"action": "assist", "reason": "..."} if `question` or `options` is literally empty or corrupted.
"""

GENERIC_SYSTEM = """You control a Duolingo iOS screen while honoring the user's goal and stopping boundary.
Rules:
- Pay strict attention to enteredLesson and isHomeScreen:
  * If enteredLesson is false and isHomeScreen is true, the lesson has NOT started yet. Do NOT return complete! If a standard start button ("开始 +... 经验", "Start") is visible, tap ONLY that start button (NEVER re-tap "开始学习..." which closes the popover). Avoid "晋升传奇" / legendary unless explicitly requested.
  * On a low-energy start prompt (e.g. "能量不够" with "带着 ... 能量开始"), tap the free "带着 ... 能量开始" / "Start with ... energy" button; NEVER tap Super free trials, gem refills, or ads.
  * Mid-lesson encouragement, streak, combo, or new-record banners (e.g. "新纪录 x51", "连续答对 5 题", "太棒了") are NOT the end of the lesson! Tap "继续" / "Continue" to keep going.
  * ONLY return {"action": "complete", "summary": "..."} when enteredLesson is true AND isHomeScreen is true (returned to home after finishing the lesson). Actual lesson-end XP summary screens are already detected automatically by the script.
- NEVER tap Read text aloud / audio playback controls, purchases, or trials.
- For single-choice or multiple-choice questions, a valid answer is guaranteed among the visible option targets (including regional, dialectal, or colloquial equivalents); select the best matching target rather than requesting assist over lexical nuance. If an option already has selected=true and an enabled check button is present, tap the check button.
- Return {"action": "wait"} ONLY for a visible transition.
- Return {"action": "assist", "reason": "..."} for editable wrong answers, ads/promotions without a clear safe close control, or genuine non-quiz ambiguity.
- Otherwise return {"action": "tap", "target_id": "<id from targets>", "reason": "short action label"}.
Respond with JSON ONLY.
"""


def _sleep_ms(client: ActellClient, ms: int) -> None:
    if ms <= 0:
        return
    # Sleep locally in short slices so tiny inter-tap delays avoid host IPC/MainActor
    # round-trip overhead while remaining promptly cancellable by the Python trace hook.
    started = time.monotonic()
    remaining = ms / 1000.0
    while remaining > 0:
        chunk = min(remaining, 0.05)
        time.sleep(chunk)
        remaining -= chunk
    client.timing_ms["sleep"] = client.timing_ms.get("sleep", 0) + int(round((time.monotonic() - started) * 1000))


def _describe_tile_mismatch(planned: list[str], all_tiles: list[str]) -> str:
    if not planned:
        return "Planned tile list was empty."
    want = Counter(planned)
    have = Counter(all_tiles)
    unknown = [w for w in planned if have[w] == 0]
    excess = [f"{w} (requested {c}, available {have[w]})" for w, c in want.items() if have[w] > 0 and c > have[w]]
    parts = []
    if unknown:
        parts.append(f"tiles not in allTiles: {unknown!r}")
    if excess:
        parts.append(f"tile multiplicity exceeded: {', '.join(excess)}")
    if not parts:
        return f"Planned tiles {planned!r} cannot be formed from visible enabled tiles {all_tiles!r}."
    return "; ".join(parts) + "."


def _call_llm_json_with_retry(
    client: ActellClient,
    system: str,
    base_payload: dict[str, Any],
    stats: dict[str, int],
    max_retries: int,
    settle_ms: int,
    validator: Any,
) -> tuple[Optional[Any], Optional[str]]:
    """Call `actell llm` with bounded retries on refusal, validation error, invalid JSON, or transient provider error.

    `validator(decision)` returns `(validated_value, None, None)` on success, or
    `(None, retry_feedback_dict_or_none, final_assist_reason)` on failure.
    If `retry_feedback_dict_or_none` is None, stop immediately without retrying
    (used when `assist` is genuinely deliberate on generic screens).
    """
    retry_feedback: Optional[dict[str, Any]] = None
    last_reason = "Model could not produce a valid decision."

    for attempt in range(max_retries + 1):
        payload = dict(base_payload)
        if retry_feedback is not None:
            payload["retryFeedback"] = retry_feedback
        prompt = json.dumps(payload, ensure_ascii=False)
        try:
            decision = client.llm_json(system, prompt)
            stats["llm_calls"] += 1
        except ActellError as exc:
            if exc.is_cancelled or exc.is_budget_exceeded or exc.is_outcome_unknown or exc.is_denied:
                raise
            if (exc.is_invalid_json or exc.is_transient_provider_error) and attempt < max_retries:
                stats["llm_retries"] += 1
                if exc.is_transient_provider_error:
                    _sleep_ms(client, min(max(settle_ms, 300), 1000))
                    retry_feedback = {
                        "attempt": attempt + 2,
                        "issue": f"Previous model call failed transiently: {exc.message}",
                        "instruction": "Retry and respond with valid JSON matching the required schema.",
                    }
                else:
                    retry_feedback = {
                        "attempt": attempt + 2,
                        "issue": f"Previous output was not a valid JSON object: {exc.message}",
                        "instruction": "Respond with a single raw JSON object only, with no markdown prose or extra text.",
                    }
                continue
            raise

        value, feedback, reason = validator(decision)
        if value is not None:
            return value, None

        last_reason = reason or last_reason
        if feedback is None or attempt >= max_retries:
            return None, last_reason

        stats["llm_retries"] += 1
        retry_feedback = {
            "attempt": attempt + 2,
            "previousResponse": decision,
            **feedback,
        }

    return None, last_reason


def _solve_translation(
    client: ActellClient,
    screen: ParsedScreen,
    goal: str,
    corrections_memory: list[str],
    tap_interval_ms: int,
    settle_ms: int,
    max_llm_retries: int,
    stats: dict[str, int],
    observe_fn: Optional[Callable[[], dict[str, Any]]] = None,
) -> tuple[str, Optional[str]]:
    read_obs = observe_fn or (lambda: client.observe(mode="accessibility"))
    all_tiles = [t.text for t in screen.selected_tiles] + [t.text for t in screen.available_tiles]
    base_payload: dict[str, Any] = {
        "goal": goal,
        "sourceText": screen.source_text,
        "allTiles": all_tiles,
        "currentlyEntered": [t.text for t in screen.selected_tiles],
        "recentCorrections": corrections_memory[-5:],
        "answerGuaranteedInAllTiles": True,
    }
    if screen.reading_order:
        base_payload["readingOrder"] = screen.reading_order

    def validate(decision: dict[str, Any]) -> tuple[Optional[tuple[list[str], list[tuple[str, Any]]]], Optional[dict[str, Any]], Optional[str]]:
        if decision.get("action") != "solve" or not isinstance(decision.get("tiles"), list):
            reason = str(decision.get("reason") or "Model requested assistance on translation question.")
            feedback = {
                "issue": f"Rejected non-solve/assist decision: {reason}",
                "instruction": (
                    "All visible word tiles on screen have been verified complete. This Duolingo "
                    "word-tile exercise is GUARANTEED to have a valid answer using ONLY exact strings "
                    "from allTiles. Accept regional, dialectal, colloquial, or broader course terms "
                    "(e.g. Cantonese/regional equivalents) and map every required meaning to the best "
                    "matching tile in allTiles. Do NOT return assist; output {\"action\": \"solve\", \"tiles\": [...]} now."
                ),
            }
            return None, feedback, reason

        planned = [str(w) for w in decision["tiles"]]
        steps = compute_translation_tap_plan(screen.selected_tiles, screen.available_tiles, planned)
        if steps is None:
            mismatch = _describe_tile_mismatch(planned, all_tiles)
            feedback = {
                "issue": mismatch,
                "instruction": (
                    "Every item in 'tiles' MUST be an exact string copied from allTiles without "
                    "exceeding each tile's available count. Output {\"action\": \"solve\", \"tiles\": [...]}."
                ),
            }
            return None, feedback, f"Planned tiles {planned!r} are not a valid subset of visible tiles {all_tiles!r}."
        return (planned, steps), None, None

    validated, assist_reason = _call_llm_json_with_retry(
        client,
        TRANSLATION_SYSTEM,
        base_payload,
        stats=stats,
        max_retries=max_llm_retries,
        settle_ms=settle_ms,
        validator=validate,
    )
    if validated is None:
        return "assist", assist_reason

    planned, steps = validated

    # Execute removals (if needed) or full consecutive append burst in one go.
    had_removals = any(kind == "remove" for kind, _ in steps)
    for idx, (kind, tile) in enumerate(steps):
        desc = f"Remove tile '{tile.text}'" if kind == "remove" else f"Tap tile '{tile.text}'"
        client.tap(tile.center.x, tile.center.y, desc)
        stats["taps"] += 1
        if idx + 1 < len(steps) and tap_interval_ms > 0:
            _sleep_ms(client, tap_interval_ms)

    if had_removals:
        # Removed tiles returned to the word bank with new positions; re-observe and append consecutively.
        _sleep_ms(client, max(tap_interval_ms, 60))
        refreshed = parse_observation(read_obs())
        if refreshed.kind != "word_tile_translation" or refreshed.source_text != screen.source_text:
            return "continue", None
        append_steps = compute_translation_tap_plan(refreshed.selected_tiles, refreshed.available_tiles, planned)
        if append_steps is None or any(kind == "remove" for kind, _ in append_steps):
            return "assist", "Could not align remaining tiles after removing mismatched prefix."
        for idx, (_, tile) in enumerate(append_steps):
            client.tap(tile.center.x, tile.center.y, f"Tap tile '{tile.text}'")
            stats["taps"] += 1
            if idx + 1 < len(append_steps) and tap_interval_ms > 0:
                _sleep_ms(client, tap_interval_ms)

    # Fast pure-AX verification before pressing Check so we never submit a half-filled answer.
    verify_delay_ms = max(tap_interval_ms, 60) if tap_interval_ms > 0 else 0
    _sleep_ms(client, verify_delay_ms)
    verify = parse_observation(read_obs())
    if verify.kind != "word_tile_translation":
        return "continue", None
    entered = [t.text for t in verify.selected_tiles]
    # If the last fast tap is still mid-animation, re-observe once before sending any corrective tap.
    if entered != planned and verify.source_text == screen.source_text:
        _sleep_ms(client, max(settle_ms, 120) if (tap_interval_ms > 0 or settle_ms > 0) else 0)
        verify = parse_observation(read_obs())
        if verify.kind != "word_tile_translation":
            return "continue", None
        entered = [t.text for t in verify.selected_tiles]
    if entered != planned and verify.source_text == screen.source_text:
        fix_steps = compute_translation_tap_plan(verify.selected_tiles, verify.available_tiles, planned)
        if fix_steps and all(kind == "append" for kind, _ in fix_steps):
            stats["tap_retries"] += 1
            for idx, (_, tile) in enumerate(fix_steps):
                client.tap(tile.center.x, tile.center.y, f"Tap tile '{tile.text}'")
                stats["taps"] += 1
                if idx + 1 < len(fix_steps) and tap_interval_ms > 0:
                    _sleep_ms(client, tap_interval_ms)
            _sleep_ms(client, verify_delay_ms)
            verify = parse_observation(read_obs())
            if verify.kind != "word_tile_translation":
                return "continue", None
            entered = [t.text for t in verify.selected_tiles]

    if entered != planned:
        return "assist", f"Answer mismatch after consecutive taps: entered={entered!r}, planned={planned!r}."
    if verify.check_button is None:
        return "assist", "Check button is unavailable after entering the planned translation."
    client.tap(verify.check_button.center.x, verify.check_button.center.y, f"Submit '{format_sentence(planned)}'")
    stats["taps"] += 1
    return "submitted", json.dumps([screen.source_text, planned], ensure_ascii=False)


def _solve_match(
    client: ActellClient,
    screen: ParsedScreen,
    goal: str,
    tap_interval_ms: int,
    settle_ms: int,
    max_llm_retries: int,
    stats: dict[str, int],
) -> tuple[str, Optional[str]]:
    left_words = [t.text for t in screen.left_tiles]
    right_words = [t.text for t in screen.right_tiles]
    left_map = {t.text: t for t in screen.left_tiles}
    right_map = {t.text: t for t in screen.right_tiles}
    base_payload = {
        "goal": goal,
        "leftTiles": left_words,
        "rightTiles": right_words,
        "bijectionGuaranteed": True,
    }

    def validate(decision: dict[str, Any]) -> tuple[Optional[list[tuple[Any, Any]]], Optional[dict[str, Any]], Optional[str]]:
        raw_pairs = decision.get("pairs")
        if decision.get("action") != "solve" or not isinstance(raw_pairs, list):
            reason = str(decision.get("reason") or "Model requested assistance on pair matching.")
            feedback = {
                "issue": f"Rejected non-solve/assist decision: {reason}",
                "instruction": (
                    "This Duolingo matching screen is GUARANTEED to be a complete 1-to-1 bijection "
                    "between leftTiles and rightTiles. Use elimination and accept regional/colloquial "
                    "equivalents. Output {\"action\": \"solve\", \"pairs\": [[left, right], ...]} now."
                ),
            }
            return None, feedback, reason

        if len(raw_pairs) != len(left_words):
            reason = f"Expected exactly {len(left_words)} pairs, got {len(raw_pairs)}."
            feedback = {
                "issue": reason,
                "instruction": f"Provide exactly {len(left_words)} unique pairs covering every item in leftTiles and rightTiles once.",
            }
            return None, feedback, reason

        used_left: set[str] = set()
        used_right: set[str] = set()
        resolved: list[tuple[Any, Any]] = []
        for pair in raw_pairs:
            if not isinstance(pair, list) or len(pair) != 2:
                reason = "Malformed pair in LLM response."
                feedback = {
                    "issue": reason,
                    "instruction": "Each entry in 'pairs' must be a 2-element list [leftWord, rightWord] using exact strings from leftTiles and rightTiles.",
                }
                return None, feedback, reason
            lw, rw = str(pair[0]), str(pair[1])
            if lw not in left_map or rw not in right_map or lw in used_left or rw in used_right:
                reason = f"Invalid or duplicate pair ({lw!r}, {rw!r})."
                feedback = {
                    "issue": reason,
                    "instruction": "Use ONLY exact strings from leftTiles and rightTiles with no duplicates, pairing every left tile to a unique right tile.",
                }
                return None, feedback, reason
            used_left.add(lw)
            used_right.add(rw)
            resolved.append((left_map[lw], right_map[rw]))
        return resolved, None, None

    resolved, assist_reason = _call_llm_json_with_retry(
        client,
        MATCH_SYSTEM,
        base_payload,
        stats=stats,
        max_retries=max_llm_retries,
        settle_ms=settle_ms,
        validator=validate,
    )
    if resolved is None:
        return "assist", assist_reason

    pair_gap_ms = max(tap_interval_ms, 50) if tap_interval_ms > 0 else 0
    for idx, (lt, rt) in enumerate(resolved):
        client.tap(lt.center.x, lt.center.y, f"Tap left '{lt.text}'")
        stats["taps"] += 1
        _sleep_ms(client, tap_interval_ms)
        client.tap(rt.center.x, rt.center.y, f"Tap right '{rt.text}'")
        stats["taps"] += 1
        if idx + 1 < len(resolved):
            _sleep_ms(client, pair_gap_ms)
    return "continue", None


def _solve_single_choice(
    client: ActellClient,
    screen: ParsedScreen,
    goal: str,
    corrections_memory: list[str],
    tap_interval_ms: int,
    settle_ms: int,
    max_llm_retries: int,
    stats: dict[str, Any],
    observe_fn: Optional[Callable[[], dict[str, Any]]] = None,
) -> tuple[str, Optional[str]]:
    read_obs = observe_fn or (lambda: client.observe(mode="accessibility"))
    options_by_id = {opt.target_id: opt for opt in screen.choice_options}
    option_list = [
        {"id": opt.target_id, "text": opt.label, "selected": opt.selected}
        for opt in screen.choice_options
    ]
    base_payload: dict[str, Any] = {
        "goal": goal,
        "instruction": screen.instruction_text,
        "question": screen.source_text,
        "options": option_list,
        "recentCorrections": corrections_memory[-5:],
        "answerGuaranteedInOptions": True,
    }

    def validate(decision: dict[str, Any]) -> tuple[Optional[Any], Optional[dict[str, Any]], Optional[str]]:
        if decision.get("action") != "select":
            reason = str(decision.get("reason") or "Model requested assistance on single-choice question.")
            feedback = {
                "issue": f"Rejected non-select decision: {reason}",
                "instruction": (
                    "Exactly ONE option in `options` is guaranteed to be the correct answer. "
                    "Accept regional/Cantonese/colloquial course equivalents and use elimination. "
                    'Output {"action": "select", "option_id": "<id>", "text": "<exact text>"} now.'
                ),
            }
            return None, feedback, reason

        option_id = str(decision.get("option_id") or "")
        chosen_text = decision.get("text")
        target = options_by_id.get(option_id)
        if target is None:
            reason = f"Unknown option_id {option_id!r}."
            feedback = {
                "issue": reason,
                "instruction": f"Choose an exact option_id and matching text from {option_list!r}.",
            }
            return None, feedback, reason
        if isinstance(chosen_text, str) and chosen_text.strip() and chosen_text.strip() != target.label:
            reason = f"option_id {option_id!r} has text {target.label!r}, not {chosen_text!r}."
            feedback = {
                "issue": reason,
                "instruction": (
                    "Ensure `option_id` and `text` refer to the SAME entry in `options`: "
                    f"{option_list!r}."
                ),
            }
            return None, feedback, reason
        return target, None, None

    chosen, assist_reason = _call_llm_json_with_retry(
        client,
        SINGLE_CHOICE_SYSTEM,
        base_payload,
        stats=stats,
        max_retries=max_llm_retries,
        settle_ms=settle_ms,
        validator=validate,
    )
    if chosen is None:
        return "assist", assist_reason

    # If the chosen option is already selected and Check is enabled, submit directly.
    if chosen.selected and screen.check_button is not None:
        client.tap(screen.check_button.center.x, screen.check_button.center.y, f"Submit choice '{chosen.label}'")
        stats["taps"] += 1
        return "submitted", json.dumps([screen.source_text, [o.label for o in screen.choice_options]], ensure_ascii=False)

    client.tap(chosen.center.x, chosen.center.y, f"Select option '{chosen.label}'")
    stats["taps"] += 1

    # Select-then-check single-choice variant: automatically submit once Check becomes enabled (0 extra LLM calls).
    if screen.has_check_control:
        verify_delay_ms = max(tap_interval_ms, 80) if (tap_interval_ms > 0 or settle_ms > 0) else 0
        _sleep_ms(client, verify_delay_ms)
        refreshed = parse_observation(read_obs())
        if refreshed.kind == "single_choice" and refreshed.source_text == screen.source_text and refreshed.check_button is not None:
            client.tap(refreshed.check_button.center.x, refreshed.check_button.center.y, f"Submit choice '{chosen.label}'")
            stats["taps"] += 1
        elif refreshed.kind != "single_choice":
            return "continue", None

    return "submitted", json.dumps([screen.source_text, [o.label for o in screen.choice_options]], ensure_ascii=False)


def _assist_result(reason: Optional[str], stats: dict[str, Any], screen: Optional[ParsedScreen] = None) -> dict[str, Any]:
    out: dict[str, Any] = {
        "status": "assist",
        "reason": reason or "Assistance requested.",
        "stats": stats,
    }
    if screen is not None:
        summary: dict[str, Any] = {"kind": screen.kind}
        if screen.source_text:
            summary["source_text"] = screen.source_text
        if screen.selected_tiles or screen.available_tiles:
            summary["all_tiles"] = [t.text for t in screen.selected_tiles] + [t.text for t in screen.available_tiles]
        elif screen.choice_options:
            summary["options"] = [o.label for o in screen.choice_options]
        elif screen.left_tiles or screen.right_tiles:
            summary["left_tiles"] = [t.text for t in screen.left_tiles]
            summary["right_tiles"] = [t.text for t in screen.right_tiles]
        out["screen"] = summary
    return out


class _StepTracer:
    """Lightweight JSONL step tracer + summary collector for diagnosing stalls."""

    def __init__(self, trace_path: Optional[str], slow_threshold_ms: int = 1500):
        self.trace_path = trace_path or None
        self.slow_threshold_ms = slow_threshold_ms
        self.run_started = time.monotonic()
        self.slow_steps: list[dict[str, Any]] = []
        self.empty_generic_samples: list[dict[str, Any]] = []
        self._fp = None
        if self.trace_path:
            try:
                self._fp = open(self.trace_path, "w", encoding="utf-8")
                self._write({"event": "run_start", "unix_ms": int(time.time() * 1000)})
            except OSError:
                self._fp = None
                self.trace_path = None

    def _write(self, record: dict[str, Any]) -> None:
        if self._fp is None:
            return
        try:
            self._fp.write(json.dumps(record, ensure_ascii=False) + "\n")
            self._fp.flush()
        except OSError:
            pass

    def snapshot_client(self, client: ActellClient) -> tuple[dict[str, int], dict[str, int]]:
        return dict(client.timing_ms), dict(client.call_counts)

    def record_step(
        self,
        step: int,
        step_started: float,
        before_ms: dict[str, int],
        before_n: dict[str, int],
        client: ActellClient,
        screen: Optional[ParsedScreen],
        action: str,
    ) -> None:
        now = time.monotonic()
        step_ms = int(round((now - step_started) * 1000))
        t_ms = int(round((now - self.run_started) * 1000))
        obs_ms = client.timing_ms.get("observe", 0) - before_ms.get("observe", 0)
        obs_n = client.call_counts.get("observe", 0) - before_n.get("observe", 0)
        llm_ms = client.timing_ms.get("llm", 0) - before_ms.get("llm", 0)
        llm_n = client.call_counts.get("llm", 0) - before_n.get("llm", 0)
        tap_ms = client.timing_ms.get("tap", 0) - before_ms.get("tap", 0)
        tap_n = client.call_counts.get("tap", 0) - before_n.get("tap", 0)
        sleep_ms = client.timing_ms.get("sleep", 0) - before_ms.get("sleep", 0)
        kind = screen.kind if screen is not None else "error"
        if screen is None:
            targets_n = 0
            preview = ""
        else:
            targets_n = len(screen.choice_options or screen.available_tiles or screen.left_tiles or screen.targets)
            raw_preview = screen.reason if screen.kind == "unavailable" else screen.reading_order.replace("\n", " // ")
            preview = raw_preview[:90]
        rec = {
            "step": step,
            "t_ms": t_ms,
            "step_ms": step_ms,
            "kind": kind,
            "action": action,
            "targets_n": targets_n,
            "obs_ms": obs_ms,
            "obs_n": obs_n,
            "llm_ms": llm_ms,
            "llm_n": llm_n,
            "tap_ms": tap_ms,
            "tap_n": tap_n,
            "sleep_ms": sleep_ms,
            "preview": preview,
        }
        self._write(rec)
        if step_ms >= self.slow_threshold_ms:
            self.slow_steps.append(rec)
        if kind == "generic" and targets_n == 0 and len(self.empty_generic_samples) < 8:
            if not self.empty_generic_samples or self.empty_generic_samples[-1]["preview"] != preview:
                self.empty_generic_samples.append({
                    "step": step,
                    "t_ms": t_ms,
                    "obs_ms": obs_ms,
                    "preview": preview,
                })

    def finalize(self, client: ActellClient, by_kind: dict[str, int], status: str) -> None:
        total_ms = int(round((time.monotonic() - self.run_started) * 1000))
        timing_summary = {
            "total": total_ms,
            "observe": client.timing_ms.get("observe", 0),
            "llm": client.timing_ms.get("llm", 0),
            "tap": client.timing_ms.get("tap", 0),
            "launch_app": client.timing_ms.get("launch_app", 0),
            "sleep": client.timing_ms.get("sleep", 0),
        }
        summary: dict[str, Any] = {
            "event": "run_end",
            "status": status,
            "timing_ms": timing_summary,
            "by_kind": by_kind,
        }
        if self.slow_steps:
            summary["slow_steps"] = sorted(self.slow_steps, key=lambda r: r["step_ms"], reverse=True)[:8]
        if self.empty_generic_samples:
            summary["empty_generic_samples"] = self.empty_generic_samples
        self._write(summary)
        if self._fp is not None:
            try:
                self._fp.close()
            except OSError:
                pass
            self._fp = None


def run_loop(
    client: ActellClient,
    goal: str,
    max_steps: int = 160,
    tap_interval_ms: int = 35,
    settle_ms: int = 120,
    max_llm_retries: int = 2,
    trace_path: Optional[str] = "duolingo_trace.jsonl",
    initial_pid: Optional[int] = None,
) -> dict[str, Any]:
    stats: dict[str, Any] = {
        "steps": 0,
        "llm_calls": 0,
        "llm_retries": 0,
        "taps": 0,
        "tap_retries": 0,
        "rebinds": 0,
        "wrong_answers": 0,
    }
    by_kind: dict[str, int] = {}
    tracer = _StepTracer(trace_path)
    corrections_memory: list[str] = []
    target_pid: Optional[int] = initial_pid if (initial_pid is not None and initial_pid > 0) else None
    empty_reads = 0
    empty_generic_reads = 0
    rebind_attempts = 0
    max_rebinds = 2
    seen_translation_attempts: dict[str, int] = {}
    seen_choice_attempts: dict[str, int] = {}
    last_submitted_translation: Optional[str] = None
    last_submitted_choice: Optional[str] = None
    last_question_source: Optional[str] = None
    post_submit_polls = 0
    last_home_action: Optional[str] = None
    home_wait_polls = 0
    home_start_taps = 0
    entered_lesson = False

    def observe_ax() -> dict[str, Any]:
        nonlocal target_pid
        used_pid = target_pid
        obs = client.observe(mode="accessibility", pid=used_pid)
        ax = obs.get("accessibility") if isinstance(obs.get("accessibility"), dict) else {}
        if ax.get("status") != "available" and used_pid is not None:
            # Explicit-PID observation failed (e.g. app exited/restarted or switched):
            # clear cached PID and re-verify foreground via center hit-test once.
            target_pid = None
            obs = client.observe(mode="accessibility")
            ax = obs.get("accessibility") if isinstance(obs.get("accessibility"), dict) else {}
        if ax.get("status") == "available":
            app = ax.get("application") if isinstance(ax.get("application"), dict) else {}
            bundle_id = app.get("bundleId")
            pid = app.get("pid")
            if bundle_id == DUOLINGO_BUNDLE_ID and isinstance(pid, int) and not isinstance(pid, bool) and pid > 0:
                target_pid = pid
            elif bundle_id and bundle_id != DUOLINGO_BUNDLE_ID:
                target_pid = None
        return obs

    def finish(result: dict[str, Any]) -> dict[str, Any]:
        tracer.finalize(client, by_kind, str(result.get("status") or "unknown"))
        return result

    step = 0
    step_started = time.monotonic()
    before_ms, before_n = tracer.snapshot_client(client)
    screen: Optional[ParsedScreen] = None

    try:
        for step in range(1, max_steps + 1):
            step_started = time.monotonic()
            before_ms, before_n = tracer.snapshot_client(client)
            screen = None
            stats["steps"] = step
            obs = observe_ax()
            screen = parse_observation(obs)
            by_kind[screen.kind] = by_kind.get(screen.kind, 0) + 1

            if screen.in_lesson:
                entered_lesson = True
                last_home_action = None
                home_wait_polls = 0

            if screen.kind != "generic" or screen.targets:
                empty_generic_reads = 0

            if screen.kind == "wrong_app":
                target_pid = None
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "wrong_app")
                return finish(_assist_result(screen.reason, stats, screen))

            if screen.kind == "unavailable":
                empty_reads += 1
                if (
                    empty_reads == 3
                    and rebind_attempts < max_rebinds
                    and screen.reason in ("selection_unavailable", "accessibility_unavailable")
                ):
                    receipt = client.launch_app(DUOLINGO_BUNDLE_ID, "Rebind Duolingo accessibility target")
                    launched_pid = receipt.get("pid") if isinstance(receipt, dict) else None
                    if isinstance(launched_pid, int) and not isinstance(launched_pid, bool) and launched_pid > 0:
                        target_pid = launched_pid
                    rebind_attempts += 1
                    stats["rebinds"] += 1
                    empty_reads = 0
                    _sleep_ms(client, max(settle_ms, 200) if settle_ms > 0 else 0)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "rebind_launch_app")
                    continue
                if empty_reads <= 6:
                    _sleep_ms(client, max(settle_ms, 120) if settle_ms > 0 else 0)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"unavailable_poll_{empty_reads}")
                    continue
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "unavailable_assist")
                return finish(_assist_result(f"Accessibility unavailable: {screen.reason}", stats, screen))

            empty_reads = 0

            if screen.kind == "session_complete":
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "session_complete")
                return finish({
                    "status": "completed",
                    "summary": "当前课程已完成，已到达课程结算/经验领取页面，未开启下一课。",
                    "stats": stats,
                })

            if screen.kind == "low_energy_start" and screen.lesson_start_button is not None:
                if entered_lesson:
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "low_energy_after_lesson_assist")
                    return finish(_assist_result("Encountered low-energy prompt after already entering a lesson.", stats, screen))
                if last_home_action == "low_energy_start" and home_wait_polls < 3:
                    home_wait_polls += 1
                    _sleep_ms(client, max(settle_ms, 200) if settle_ms > 0 else 0)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"low_energy_wait_{home_wait_polls}")
                    continue
                if home_start_taps >= 6:
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "low_energy_limit_assist")
                    return finish(_assist_result("Exceeded bounded attempts starting lesson from low-energy prompt.", stats, screen))
                client.tap(
                    screen.lesson_start_button.center.x,
                    screen.lesson_start_button.center.y,
                    f"Start lesson with current energy ('{screen.lesson_start_button.label}')",
                )
                stats["taps"] += 1
                home_start_taps += 1
                last_home_action = "low_energy_start"
                home_wait_polls = 0
                _sleep_ms(client, max(settle_ms, 450) if settle_ms > 0 else 0)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "tap_low_energy_start")
                continue

            if screen.kind == "home_screen":
                if entered_lesson:
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "home_complete")
                    return finish({
                        "status": "completed",
                        "summary": "当前课程已完成并返回多邻国主页，未开启下一课。",
                        "stats": stats,
                    })
                if screen.lesson_start_button is not None:
                    if last_home_action == "lesson_start" and home_wait_polls < 3:
                        home_wait_polls += 1
                        _sleep_ms(client, max(settle_ms, 200) if settle_ms > 0 else 0)
                        tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"home_start_wait_{home_wait_polls}")
                        continue
                    if home_start_taps >= 6:
                        tracer.record_step(step, step_started, before_ms, before_n, client, screen, "home_start_limit_assist")
                        return finish(_assist_result("Exceeded bounded attempts starting lesson from home screen.", stats, screen))
                    client.tap(
                        screen.lesson_start_button.center.x,
                        screen.lesson_start_button.center.y,
                        f"Start lesson ('{screen.lesson_start_button.label}')",
                    )
                    stats["taps"] += 1
                    home_start_taps += 1
                    last_home_action = "lesson_start"
                    home_wait_polls = 0
                    _sleep_ms(client, max(settle_ms, 450) if settle_ms > 0 else 0)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "tap_lesson_start")
                    continue
                if screen.active_lesson_button is not None:
                    if last_home_action == "active_lesson" and home_wait_polls < 2:
                        home_wait_polls += 1
                        _sleep_ms(client, max(settle_ms, 200) if settle_ms > 0 else 0)
                        tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"home_active_wait_{home_wait_polls}")
                        continue
                    if home_start_taps >= 6:
                        tracer.record_step(step, step_started, before_ms, before_n, client, screen, "home_active_limit_assist")
                        return finish(_assist_result("Exceeded bounded attempts opening active lesson popover.", stats, screen))
                    client.tap(
                        screen.active_lesson_button.center.x,
                        screen.active_lesson_button.center.y,
                        f"Open active lesson ('{screen.active_lesson_button.label}')",
                    )
                    stats["taps"] += 1
                    home_start_taps += 1
                    last_home_action = "active_lesson"
                    home_wait_polls = 0
                    _sleep_ms(client, max(settle_ms, 350) if settle_ms > 0 else 0)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "tap_active_lesson")
                    continue
                # Fallback to generic if home screen has no recognizable standard start button.

            if screen.kind == "milestone_continue" and screen.continue_button is not None:
                last_submitted_translation = None
                last_submitted_choice = None
                post_submit_polls = 0
                client.tap(
                    screen.continue_button.center.x,
                    screen.continue_button.center.y,
                    f"Continue mid-lesson milestone ('{screen.continue_button.label}')",
                )
                stats["taps"] += 1
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "tap_milestone_continue")
                continue

            if screen.kind == "grading_banner":
                last_submitted_translation = None
                last_submitted_choice = None
                post_submit_polls = 0
                if screen.corrections:
                    stats["wrong_answers"] += 1
                for c in screen.corrections:
                    entry = f"{last_question_source} => {c}" if last_question_source else c
                    if entry not in corrections_memory:
                        corrections_memory.append(entry)
                last_question_source = None
                if screen.continue_button is None:
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "grading_no_continue_assist")
                    return finish(_assist_result("Grading banner has no unique continue button.", stats, screen))
                client.tap(
                    screen.continue_button.center.x,
                    screen.continue_button.center.y,
                    f"Continue after grading ('{screen.continue_button.label}')",
                )
                stats["taps"] += 1
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "tap_grading_continue")
                continue

            if screen.kind == "audio_skip" and screen.skip_button is not None:
                last_submitted_translation = None
                last_submitted_choice = None
                last_question_source = None
                post_submit_polls = 0
                client.tap(screen.skip_button.center.x, screen.skip_button.center.y, f"Skip audio ('{screen.skip_button.label}')")
                stats["taps"] += 1
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "tap_audio_skip")
                continue

            if screen.kind == "word_tile_translation":
                last_submitted_choice = None
                submitted_sig = json.dumps([screen.source_text, [t.text for t in screen.selected_tiles]], ensure_ascii=False)
                if last_submitted_translation == submitted_sig and post_submit_polls < 6:
                    # Grading banner is still animating in after Check was tapped; poll briefly without re-running LLM.
                    post_submit_polls += 1
                    _sleep_ms(client, settle_ms)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"translation_post_submit_poll_{post_submit_polls}")
                    continue
                last_submitted_translation = None
                post_submit_polls = 0
                last_question_source = screen.source_text
                q_key = json.dumps([screen.source_text, sorted(t.text for t in screen.selected_tiles + screen.available_tiles)], ensure_ascii=False)
                seen_translation_attempts[q_key] = seen_translation_attempts.get(q_key, 0) + 1
                if seen_translation_attempts[q_key] > 2:
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "translation_repeat_assist")
                    return finish(_assist_result(f"Repeated attempts on translation '{screen.source_text}'.", stats, screen))
                outcome, detail = _solve_translation(
                    client, screen, goal, corrections_memory, tap_interval_ms, settle_ms, max_llm_retries, stats,
                    observe_fn=observe_ax,
                )
                if outcome == "assist":
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "translation_assist")
                    return finish(_assist_result(detail, stats, screen))
                if outcome == "submitted":
                    last_submitted_translation = detail
                    post_submit_polls = 0
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"translation_{outcome}")
                continue

            if screen.kind == "single_choice":
                last_submitted_translation = None
                choice_sig = json.dumps([screen.source_text, [o.label for o in screen.choice_options]], ensure_ascii=False)
                if last_submitted_choice == choice_sig and post_submit_polls < 5:
                    # Grading banner is still animating in after tapping an option/Check; poll briefly without re-tapping.
                    post_submit_polls += 1
                    _sleep_ms(client, settle_ms)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"choice_post_submit_poll_{post_submit_polls}")
                    continue
                last_submitted_choice = None
                post_submit_polls = 0
                last_question_source = screen.source_text
                seen_choice_attempts[choice_sig] = seen_choice_attempts.get(choice_sig, 0) + 1
                if seen_choice_attempts[choice_sig] > 3:
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "choice_repeat_assist")
                    return finish(_assist_result(f"Repeated attempts on single-choice '{screen.source_text}'.", stats, screen))
                outcome, detail = _solve_single_choice(
                    client, screen, goal, corrections_memory, tap_interval_ms, settle_ms, max_llm_retries, stats,
                    observe_fn=observe_ax,
                )
                if outcome == "assist":
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "choice_assist")
                    return finish(_assist_result(detail, stats, screen))
                if outcome == "submitted":
                    last_submitted_choice = detail
                    post_submit_polls = 0
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"choice_{outcome}")
                continue

            last_submitted_translation = None
            last_submitted_choice = None
            post_submit_polls = 0

            if screen.kind == "word_pair_match":
                last_question_source = None
                outcome, reason = _solve_match(
                    client, screen, goal, tap_interval_ms, settle_ms, max_llm_retries, stats
                )
                if outcome == "assist":
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, "match_assist")
                    return finish(_assist_result(reason, stats, screen))
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"match_{outcome}")
                continue

            # Generic screen (other exercises, unknown popups, etc.).
            if not screen.targets:
                empty_generic_reads += 1
                if empty_generic_reads == 3 and target_pid is not None:
                    # Re-verify foreground via center hit-test in case the user switched apps.
                    target_pid = None
                if empty_generic_reads <= 20:
                    _sleep_ms(client, max(settle_ms, 120) if settle_ms > 0 else 0)
                    tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"empty_generic_poll_{empty_generic_reads}")
                    continue
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "empty_generic_assist")
                return finish(_assist_result("No actionable controls found on screen.", stats, screen))

            target_ids = [t.target_id for t in screen.targets]
            base_payload = {
                "goal": goal,
                "enteredLesson": entered_lesson,
                "isHomeScreen": screen.is_home_screen,
                "readingOrder": screen.reading_order,
                "targets": [
                    {
                        "id": t.target_id,
                        "label": t.label,
                        "row": t.row + 1 if t.row >= 0 else None,
                        "identifier": t.identifier,
                        **({"selected": True} if t.selected else {}),
                    }
                    for t in screen.targets
                ],
                "recentCorrections": corrections_memory[-5:],
            }

            def validate_generic(decision: dict[str, Any]) -> tuple[Optional[dict[str, Any]], Optional[dict[str, Any]], Optional[str]]:
                action = decision.get("action")
                if action == "complete":
                    if not entered_lesson and screen.is_home_screen:
                        reason = "Cannot declare lesson complete on the home screen before entering any lesson."
                        feedback = {
                            "issue": reason,
                            "instruction": (
                                "enteredLesson is false and isHomeScreen is true: no lesson has started yet. "
                                "Do NOT return complete. Tap the active unit node or standard start button "
                                "(e.g. '开始学习...' or '开始 +... 经验') from targets to enter the lesson."
                            ),
                        }
                        return None, feedback, reason
                    if not screen.is_home_screen and not screen.is_session_complete:
                        reason = "Cannot declare lesson complete on a mid-lesson/interstitial screen (not session_complete and not home)."
                        feedback = {
                            "issue": reason,
                            "instruction": (
                                "This screen is NOT the lesson completion screen (isSessionComplete=false, isHomeScreen=false). "
                                "Mid-lesson combo/streak/new-record celebrations (such as '新纪录 x51' or '连续答对') are NOT the end "
                                "of the lesson. Tap the '继续' / 'Continue' button from targets to continue the current lesson."
                            ),
                        }
                        return None, feedback, reason
                    return decision, None, None
                if action == "wait":
                    return decision, None, None
                if action == "assist":
                    # On generic screens (ads, promotions, editable errors), deliberate assist is valid.
                    return None, None, str(decision.get("reason") or "Model requested assistance.")
                if action == "tap":
                    target_id = str(decision.get("target_id") or "")
                    target = next((t for t in screen.targets if t.target_id == target_id), None)
                    if target is not None:
                        return {"action": "tap", "target": target, "reason": str(decision.get("reason") or f"Tap '{target.label}'")}, None, None
                    reason = f"Model selected unknown target '{target_id}'."
                    feedback = {
                        "issue": reason,
                        "instruction": f"Choose a valid target_id from {target_ids!r}, or return complete / wait / assist.",
                    }
                    return None, feedback, reason
                reason = f"Unsupported action {action!r}."
                feedback = {
                    "issue": reason,
                    "instruction": "Return JSON with action in {'tap', 'wait', 'complete', 'assist'}.",
                }
                return None, feedback, reason

            validated, assist_reason = _call_llm_json_with_retry(
                client,
                GENERIC_SYSTEM,
                base_payload,
                stats=stats,
                max_retries=max_llm_retries,
                settle_ms=settle_ms,
                validator=validate_generic,
            )
            if validated is None:
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "generic_assist")
                return finish(_assist_result(assist_reason, stats, screen))

            action = validated["action"]
            if action == "complete":
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "generic_complete")
                return finish({"status": "completed", "summary": str(validated.get("summary") or "Lesson completed."), "stats": stats})
            if action == "wait":
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, "generic_wait")
                continue
            if action == "tap":
                target = validated["target"]
                client.tap(target.center.x, target.center.y, validated["reason"])
                stats["taps"] += 1
                _sleep_ms(client, settle_ms)
                tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"generic_tap:{target.label[:20]}")
                continue

        return finish({"status": "budget_reached", "reason": f"Reached max_steps={max_steps}.", "stats": stats})
    except ActellError as exc:
        if step > 0:
            tracer.record_step(step, step_started, before_ms, before_n, client, screen, f"error:{exc.code}")
        if exc.is_outcome_unknown:
            return finish({"status": "outcome_unknown", "reason": exc.message, "tool": exc.tool, "stats": stats})
        if exc.is_cancelled:
            return finish({"status": "cancelled", "reason": exc.message, "stats": stats})
        if exc.is_budget_exceeded:
            return finish({"status": "budget_reached", "reason": exc.message, "stats": stats})
        return finish({"status": "assist", "reason": exc.message, "tool": exc.tool, "stats": stats})


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Automate a Duolingo lesson using Actell host CLI tools.")
    parser.add_argument("--goal", required=True, help="Full user goal and stopping boundary.")
    parser.add_argument("--max-steps", type=int, default=160, help="Maximum observation rounds (default: 160).")
    parser.add_argument("--tap-interval-ms", type=int, default=35, help="Delay between consecutive taps in ms (default: 35).")
    parser.add_argument("--settle-ms", type=int, default=120, help="Delay after submitting or page transition in ms (default: 120).")
    parser.add_argument("--llm-retries", type=int, default=2, help="Bounded retries per screen on LLM refusal/invalid output (default: 2).")
    parser.add_argument("--pid", type=int, default=None, help="Optional known Duolingo process PID (e.g. from launch_app) to reuse directly.")
    parser.add_argument("--trace-path", default="duolingo_trace.jsonl", help="Path for per-step JSONL timing trace (empty to disable).")
    args = parser.parse_args(argv)

    client = ActellClient()
    result = run_loop(
        client,
        goal=args.goal,
        max_steps=max(1, args.max_steps),
        tap_interval_ms=max(0, args.tap_interval_ms),
        settle_ms=max(0, args.settle_ms),
        max_llm_retries=max(0, min(args.llm_retries, 5)),
        trace_path=(args.trace_path or None),
        initial_pid=args.pid,
    )
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result.get("status") in ("completed", "assist", "budget_reached") else 1


if __name__ == "__main__":
    raise SystemExit(main())
