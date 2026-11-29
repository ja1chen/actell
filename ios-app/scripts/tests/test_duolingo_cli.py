#!/usr/bin/env python3
"""Offline unit tests for Duolingo CLI using a real subprocess mock `actell` binary on PATH."""
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SKILL_SCRIPTS = Path(__file__).resolve().parents[2] / "PhoneAgent/Skills/Examples/duolingo-cli/scripts"
sys.path.insert(0, str(SKILL_SCRIPTS))


def _make_translation_obs(source: str, selected: list[str], available: list[str], check_enabled: bool = True) -> dict:
    nodes = [
        {"nodeId": "root", "identifier": "challenge_translate", "visible": True, "frame": {"x": 0, "y": 80, "width": 390, "height": 700}},
        {"nodeId": "src", "parentId": "root", "label": source, "visible": True, "nativeAttributes": {"5003": "Duolingo.HintableTextView"}, "frame": {"x": 20, "y": 120, "width": 350, "height": 40}},
        {"nodeId": "bank", "parentId": "root", "visible": True, "nativeAttributes": {"5003": "Duolingo.WordBankView"}, "frame": {"x": 10, "y": 220, "width": 370, "height": 420}},
        {"nodeId": "ans", "parentId": "bank", "visible": True, "nativeAttributes": {"5003": "Duolingo.LinedConstructionView"}, "frame": {"x": 15, "y": 230, "width": 360, "height": 140}},
        {"nodeId": "chk", "parentId": "root", "identifier": "challenge_check_button", "label": "检查", "visible": True, "traits": "1" if check_enabled else "257", "frame": {"x": 20, "y": 720, "width": 350, "height": 50}},
    ]
    for i, word in enumerate(selected):
        nodes.append({
            "nodeId": f"sel_{i}", "parentId": "bank", "label": word, "visible": True, "traits": "1",
            "nativeAttributes": {"5003": "Duolingo.RoundedRectTapTokenView"},
            "frame": {"x": 20 + (i % 4) * 80, "y": 240 + (i // 4) * 55, "width": 65, "height": 40},
        })
    for i, word in enumerate(available):
        nodes.append({
            "nodeId": f"avail_{i}", "parentId": "bank", "label": word, "visible": True, "traits": "1",
            "nativeAttributes": {"5003": "Duolingo.RoundedRectTapTokenView"},
            "frame": {"x": 20 + (i % 4) * 80, "y": 460 + (i // 4) * 55, "width": 65, "height": 40},
        })
    return {
        "accessibility": {"status": "available", "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42}, "nodes": nodes},
        "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
    }


def _make_match_obs(left: list[str], right: list[str]) -> dict:
    nodes = [{"nodeId": "m", "identifier": "challenge_match", "visible": True, "frame": {"x": 0, "y": 80, "width": 390, "height": 700}}]
    for i, w in enumerate(left):
        nodes.append({"nodeId": f"l_{i}", "identifier": f"pair_tile_left_{i}", "label": w, "visible": True, "traits": "1", "frame": {"x": 20, "y": 180 + i * 70, "width": 150, "height": 50}})
    for i, w in enumerate(right):
        nodes.append({"nodeId": f"r_{i}", "identifier": f"pair_tile_right_{i}", "label": w, "visible": True, "traits": "1", "frame": {"x": 210, "y": 180 + i * 70, "width": 150, "height": 50}})
    return {
        "accessibility": {"status": "available", "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42}, "nodes": nodes},
        "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
    }


def _make_grading_obs(correction: str) -> dict:
    return {
        "accessibility": {
            "status": "available",
            "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
            "nodes": [
                {"nodeId": "corr", "identifier": "grading_banner_correct_answer", "label": correction, "visible": True, "frame": {"x": 20, "y": 640, "width": 350, "height": 40}},
                {"nodeId": "cont", "identifier": "grading_banner_continue", "label": "继续", "visible": True, "traits": "1", "frame": {"x": 20, "y": 720, "width": 350, "height": 50}},
            ],
        },
        "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
    }


def _make_complete_obs() -> dict:
    return {
        "accessibility": {
            "status": "available",
            "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
            "nodes": [
                {"nodeId": "screen", "identifier": "session_complete_screen", "visible": True, "traits": "0", "frame": {"x": 0, "y": 0, "width": 390, "height": 844}},
                {"nodeId": "btn", "identifier": "session_complete_continue", "label": "领取经验", "visible": True, "traits": "1", "frame": {"x": 20, "y": 720, "width": 350, "height": 50}},
            ],
        },
        "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
    }


def _make_generic_obs(title: str, button: str = "继续") -> dict:
    return {
        "accessibility": {
            "status": "available",
            "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
            "nodes": [
                {"nodeId": "title", "label": title, "visible": True, "traits": "64", "frame": {"x": 80, "y": 200, "width": 230, "height": 40}},
                {"nodeId": "btn", "label": button, "visible": True, "traits": "1", "frame": {"x": 20, "y": 720, "width": 350, "height": 50}},
            ],
        },
        "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
    }


MOCK_ACTELL_SCRIPT = """#!/usr/bin/env python3
import json, os, sys

state_path = os.environ["MOCK_ACTELL_STATE"]
with open(state_path, "r", encoding="utf-8") as f:
    state = json.load(f)

tool = sys.argv[1]
raw = sys.stdin.read().strip() if len(sys.argv) == 2 else sys.argv[2]
payload = json.loads(raw or "{}")
state["log"].append({"tool": tool, "payload": payload})

def save():
    with open(state_path, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False)

if tool == "wait":
    save()
    print(json.dumps({"ok": True, "tool": "wait", "data": {"status": "completed"}}))
    sys.exit(0)

if tool == "observe":
    idx = state["obs_idx"]
    obs = state["observations"][min(idx, len(state["observations"]) - 1)]
    state["obs_idx"] = idx + 1
    save()
    print(json.dumps({"ok": True, "tool": "observe", "data": obs}, ensure_ascii=False))
    sys.exit(0)

if tool == "llm":
    idx = state["llm_idx"]
    reply = state["llm_replies"][min(idx, len(state["llm_replies"]) - 1)]
    state["llm_idx"] = idx + 1
    save()
    if isinstance(reply, dict) and "__error__" in reply:
        err = reply["__error__"]
        print(json.dumps({"ok": False, "tool": "llm", "error": err}, ensure_ascii=False))
        sys.exit(int(err.get("exit_code", 2)))
    print(json.dumps({"ok": True, "tool": "llm", "data": {"text": json.dumps(reply, ensure_ascii=False), "json": reply}}, ensure_ascii=False))
    sys.exit(0)

if tool == "tap":
    tap_num = state["tap_count"] + 1
    state["tap_count"] = tap_num
    fail_on = state.get("fail_unknown_on_tap")
    save()
    if fail_on and tap_num == fail_on:
        print(json.dumps({"ok": False, "tool": "tap", "error": {"code": "outcome_unknown", "outcome_kind": "outcome_unknown", "message": "Tap delivery unknown", "retryable": False}}))
        sys.exit(6)
    print(json.dumps({"ok": True, "tool": "tap", "data": {"status": "acknowledged"}}))
    sys.exit(0)

if tool == "launch_app":
    save()
    print(json.dumps({"ok": True, "tool": "launch_app", "data": {"bundle_id": payload.get("bundle_id"), "pid": 42, "status": "acknowledged"}}))
    sys.exit(0)

print(json.dumps({"ok": False, "tool": tool, "error": {"code": "unknown_tool", "outcome_kind": "validation_failed", "message": "Unknown", "retryable": False}}))
sys.exit(2)
"""


class DuolingoCLITests(unittest.TestCase):
    def _run_cli(self, scenario: dict, extra_args: list[str] | None = None) -> tuple[dict, list[dict]]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            mock_bin = tmp_dir / "actell"
            mock_bin.write_text(MOCK_ACTELL_SCRIPT, encoding="utf-8")
            mock_bin.chmod(mock_bin.stat().st_mode | stat.S_IXUSR)

            state_file = tmp_dir / "state.json"
            state = {"obs_idx": 0, "llm_idx": 0, "tap_count": 0, "log": [], **scenario}
            state_file.write_text(json.dumps(state, ensure_ascii=False), encoding="utf-8")

            env = dict(os.environ)
            env["PATH"] = f"{tmp_dir}:{env.get('PATH', '')}"
            env["MOCK_ACTELL_STATE"] = str(state_file)
            cmd = [
                sys.executable, str(SKILL_SCRIPTS / "duolingo_cli.py"),
                "--goal", "完成当前多邻国课程", "--tap-interval-ms", "0", "--settle-ms", "0",
                "--trace-path", str(tmp_dir / "trace.jsonl"),
            ]
            if extra_args:
                cmd.extend(extra_args)
            proc = subprocess.run(cmd, capture_output=True, text=True, env=env)
            self.assertIn(proc.returncode, (0, 1), proc.stderr)
            result = json.loads(proc.stdout)
            final_state = json.loads(state_file.read_text(encoding="utf-8"))
            trace_file = tmp_dir / "trace.jsonl"
            if trace_file.exists():
                result["_trace_lines"] = [json.loads(l) for l in trace_file.read_text(encoding="utf-8").splitlines() if l.strip()]
            return result, final_state["log"]

    def test_word_tile_translation_single_llm_consecutive_taps_and_complete(self):
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "香蕉", "喜欢"]),
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], ["香蕉"]),
                _make_grading_obs("我喜欢苹果"),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
                {"action": "complete", "summary": "课程已完成"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_calls"], 1)  # 1 for translation; session_complete stops deterministically without LLM
        self.assertEqual(result["stats"]["llm_retries"], 0)
        taps = [entry["payload"] for entry in log if entry["tool"] == "tap"]
        # 3 consecutive word tiles + 1 check + 1 grading continue = 5 taps total
        self.assertEqual(len(taps), 5)
        self.assertIn("我", taps[0]["description"])
        self.assertIn("喜欢", taps[1]["description"])
        self.assertIn("苹果", taps[2]["description"])
        self.assertIn("Submit", taps[3]["description"])
        self.assertIn("Continue", taps[4]["description"])

    def test_cantonese_translation_assist_refusal_retries_and_succeeds(self):
        # Exact scenario from real Cantonese lesson where model initially pedantically refused "扶梯" <-> "電梯".
        tiles = ["傾緊電話", "請問", "邊度", "電梯", "唔該", "喺", "唔係"]
        answer = ["唔該", "請問", "電梯", "喺", "邊度"]
        remaining = ["傾緊電話", "唔係"]
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("打扰一下，请问扶梯在哪里？", [], tiles, check_enabled=False),
                _make_translation_obs("打扰一下，请问扶梯在哪里？", answer, remaining, check_enabled=True),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "assist", "reason": "没有表示“扶梯”的词块；“電梯”通常指升降机。"},
                {"action": "solve", "tiles": answer},
                {"action": "complete", "summary": "已完成"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_retries"], 1)
        llm_calls = [e["payload"] for e in log if e["tool"] == "llm"]
        self.assertEqual(len(llm_calls), 2)  # 2 for translation retry; session_complete uses 0 LLM calls
        first_user = json.loads(llm_calls[0]["messages"][0]["content"])
        self.assertTrue(first_user["answerGuaranteedInAllTiles"])
        second_user = json.loads(llm_calls[1]["messages"][0]["content"])
        self.assertIn("retryFeedback", second_user)
        self.assertIn("GUARANTEED", second_user["retryFeedback"]["instruction"])
        taps = [entry["payload"]["description"] for entry in log if entry["tool"] == "tap"]
        self.assertEqual(len(taps), 6)  # 5 tiles + Submit

    def test_invalid_tile_subset_retries_with_diff_and_recovers(self):
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], []),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "爱", "苹果"]},
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
                {"action": "complete", "summary": "Done"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_retries"], 1)
        llm_calls = [e["payload"] for e in log if e["tool"] == "llm"]
        second_user = json.loads(llm_calls[1]["messages"][0]["content"])
        self.assertIn("爱", second_user["retryFeedback"]["issue"])

    def test_invalid_llm_subset_exhausts_bounded_retries_and_escalates_without_tapping(self):
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我"]),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "不存在的词"]},
                {"action": "solve", "tiles": ["我", "还是不存在"]},
                {"action": "solve", "tiles": ["我", "仍然不存在"]},
            ],
        })
        self.assertEqual(result["status"], "assist")
        self.assertEqual(result["stats"]["llm_calls"], 3)
        self.assertEqual(result["stats"]["llm_retries"], 2)
        self.assertEqual(result["screen"]["source_text"], "I like apples")
        self.assertEqual([e for e in log if e["tool"] == "tap"], [])

    def test_animation_lag_before_verify_reobserves_without_extra_tap(self):
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
                # Fast first verify catches animation mid-flight (2 of 3 tiles visible).
                _make_translation_obs("I like apples", ["我", "喜欢"], ["苹果"]),
                # Re-observe after brief settle sees all 3 tiles landed without needing an extra tap.
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], []),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
                {"action": "complete", "summary": "Done"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["tap_retries"], 0)
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertEqual(len(taps), 4)  # 3 initial + 1 Submit (no duplicate 3rd tap)

    def test_dropped_tap_during_burst_recovers_with_bounded_alignment(self):
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
                # Simulate the 3rd tap ("苹果") truly dropped: both verify reads show only 2 tiles.
                _make_translation_obs("I like apples", ["我", "喜欢"], ["苹果"]),
                _make_translation_obs("I like apples", ["我", "喜欢"], ["苹果"]),
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], []),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
                {"action": "complete", "summary": "Done"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["tap_retries"], 1)
        self.assertEqual(result["stats"]["llm_calls"], 1)  # 1 for translation; 0 extra for dropped tap or session_complete
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertEqual(len(taps), 5)  # 3 initial + 1 missing tile + 1 Submit

    def test_post_submit_transition_polls_without_duplicate_llm_call(self):
        submitted = _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], [])
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
                submitted,  # verify before Check
                submitted,  # 1st fast poll while grading banner animates in
                submitted,  # 2nd fast poll while grading banner animates in
                _make_grading_obs("我喜欢苹果"),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
                {"action": "complete", "summary": "Done"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_calls"], 1)  # Did NOT re-call LLM during banner animation or session_complete
        self.assertEqual(len([e for e in log if e["tool"] == "tap"]), 5)

    def test_outcome_unknown_mid_sequence_aborts_immediately_without_tapping_check(self):
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
            ],
            "fail_unknown_on_tap": 2,
        })
        self.assertEqual(result["status"], "outcome_unknown")
        taps = [entry for entry in log if entry["tool"] == "tap"]
        self.assertEqual(len(taps), 2)  # Stopped right at tap #2; did NOT tap tile #3 or Check!

    def test_pair_matching_assist_and_invalid_pair_retry_and_recover(self):
        result, log = self._run_cli({
            "observations": [
                _make_match_obs(["apple", "cat"], ["猫", "苹果"]),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "assist", "reason": "uncertain"},
                {"action": "solve", "pairs": [["apple", "苹果"], ["apple", "猫"]]},
                {"action": "solve", "pairs": [["apple", "苹果"], ["cat", "猫"]]},
                {"action": "complete", "summary": "Done"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_retries"], 2)
        taps = [entry["payload"]["description"] for entry in log if entry["tool"] == "tap"]
        self.assertEqual(taps, ["Tap left 'apple'", "Tap right '苹果'", "Tap left 'cat'", "Tap right '猫'"])

    def test_invalid_json_and_unknown_generic_target_retry_then_recover(self):
        result, log = self._run_cli({
            "observations": [
                _make_generic_obs("选择一个选项", "确认"),
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"__error__": {"code": "invalid_json_output", "outcome_kind": "validation_failed", "message": "Not JSON", "exit_code": 2}},
                {"action": "tap", "target_id": "nonexistent_target"},
                {"action": "tap", "target_id": "target_0", "reason": "点击确认"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_retries"], 2)

    def test_generic_deliberate_assist_does_not_retry(self):
        result, log = self._run_cli({
            "observations": [
                _make_generic_obs("Super 限时优惠"),
            ],
            "llm_replies": [
                {"action": "assist", "reason": "Unexpected promo popup"},
            ],
        })
        self.assertEqual(result["status"], "assist")
        self.assertEqual(result["stats"]["llm_calls"], 1)
        self.assertEqual(result["stats"]["llm_retries"], 0)

    def test_listening_and_speaking_skip_plus_confirm_handled_without_llm(self):
        # Exact 2-step flow observed on device (L86 -> L83): "现在不做听力题" -> "将跳过本单元的所有听力练习" + container/button "继续"
        listen_obs = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "c", "identifier": "challenge_listen_tap", "visible": False, "frame": {"x": 16, "y": 164, "width": 361, "height": 517}},
                    {"nodeId": "h", "label": "选择听到的内容", "visible": True, "traits": "64", "frame": {"x": 16, "y": 120, "width": 361, "height": 28}},
                    {"nodeId": "skip", "label": "现在不做听力题", "visible": True, "traits": "1", "frame": {"x": 40, "y": 698, "width": 310, "height": 40}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        listen_confirm_obs = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "c", "identifier": "challenge_listen_tap", "visible": False, "frame": {"x": 16, "y": 164, "width": 361, "height": 517}},
                    {"nodeId": "h", "label": "选择听到的内容", "visible": True, "traits": "64", "frame": {"x": 16, "y": 120, "width": 361, "height": 28}},
                    {"nodeId": "msg", "label": "将跳过本单元的所有听力练习", "visible": True, "traits": "64", "frame": {"x": 16, "y": 653, "width": 312, "height": 28}},
                    {"nodeId": "wrap", "label": "继续", "visible": True, "traits": "0", "frame": {"x": 16, "y": 698, "width": 361, "height": 104}},
                    {"nodeId": "undo", "label": "撤销", "visible": True, "traits": "1", "frame": {"x": 16, "y": 698, "width": 361, "height": 48}},
                    {"nodeId": "cont", "identifier": "challenge_check_button", "label": "继续", "visible": True, "traits": "1", "frame": {"x": 16, "y": 754, "width": 361, "height": 48}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        speak_obs = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "c", "identifier": "challenge_speak", "visible": False, "frame": {"x": 16, "y": 164, "width": 361, "height": 517}},
                    {"nodeId": "h", "label": "读出这句话", "visible": True, "traits": "64", "frame": {"x": 16, "y": 120, "width": 361, "height": 28}},
                    {"nodeId": "skip", "label": "现在不能说", "visible": True, "traits": "1", "frame": {"x": 40, "y": 698, "width": 310, "height": 40}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        speak_confirm_obs = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "msg", "label": "将跳过本单元的所有口语练习", "visible": True, "traits": "64", "frame": {"x": 16, "y": 653, "width": 312, "height": 28}},
                    {"nodeId": "cont", "identifier": "challenge_check_button", "label": "继续", "visible": True, "traits": "1", "frame": {"x": 16, "y": 754, "width": 361, "height": 48}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        result, log = self._run_cli({
            "observations": [listen_obs, listen_confirm_obs, speak_obs, speak_confirm_obs, _make_complete_obs()],
            "llm_replies": [],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_calls"], 0)
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertEqual(len(taps), 4)
        self.assertIn("现在不做听力题", taps[0])
        self.assertIn("继续", taps[1])
        self.assertIn("现在不能说", taps[2])
        self.assertIn("继续", taps[3])

    def test_mid_lesson_record_and_generic_encouragement_never_false_complete(self):
        # 1) "新纪录 x51" + "继续" auto-continues deterministically (0 LLM calls).
        # 2) Even an unrecognized mid-lesson encouragement screen rejects premature LLM `complete` and continues.
        record_obs = _make_generic_obs("获得新纪录 x51！", "继续")
        encouragement_obs = _make_generic_obs("太棒了，继续保持！", "继续")
        result, log = self._run_cli({
            "observations": [
                record_obs,
                encouragement_obs,
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "complete", "summary": "课程结束"},  # Premature on mid-lesson screen -> must be rejected!
                {"action": "tap", "target_id": "target_0", "reason": "点击继续"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_calls"], 2)  # Only for encouragement_obs + retry (0 for record_obs, 0 for session_complete)
        self.assertEqual(result["stats"]["llm_retries"], 1)
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertEqual(len(taps), 2)
        self.assertIn("Continue mid-lesson milestone", taps[0])
        self.assertIn("点击继续", taps[1])

    def test_home_screen_starts_lesson_deterministically_and_stops_on_return(self):
        # 1) Home screen without popover -> taps path_active_lesson (0 LLM calls).
        # 2) Home screen with BOTH path_active_lesson AND path_lesson_start_button -> taps ONLY path_lesson_start_button (never re-taps path_active_lesson to close popover!).
        # 3) Low-energy modal -> taps free "带着 14 能量开始" (0 LLM calls, ignores Super trial).
        # 4) Enters lesson -> returns to home screen -> stops deterministically as completed (0 LLM calls, never starts 2nd lesson).
        home_closed = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "t1", "identifier": "tab_skill_tree", "label": "学习", "visible": True, "traits": "1", "frame": {"x": 10, "y": 780, "width": 60, "height": 40}},
                    {"nodeId": "t2", "label": "课程选项卡", "visible": True, "traits": "1", "frame": {"x": 80, "y": 60, "width": 80, "height": 30}},
                    {"nodeId": "t3", "label": "连胜选项卡", "visible": True, "traits": "1", "frame": {"x": 180, "y": 60, "width": 80, "height": 30}},
                    {"nodeId": "node", "identifier": "path_active_lesson", "label": "开始学习 2 个单元里的第 2 单元", "visible": True, "traits": "1", "frame": {"x": 150, "y": 380, "width": 90, "height": 90}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        home_popover = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": list(home_closed["accessibility"]["nodes"]) + [
                    {"nodeId": "start", "identifier": "path_lesson_start_button", "label": "开始 +25 经验", "visible": True, "traits": "1", "frame": {"x": 40, "y": 500, "width": 310, "height": 50}},
                    {"nodeId": "leg", "label": "晋升传奇 +40 经验", "visible": True, "traits": "1", "frame": {"x": 40, "y": 560, "width": 310, "height": 50}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        low_energy = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "msg", "label": "能量不够诶！开始这个单元前先补补能量吧～", "visible": True, "traits": "64", "frame": {"x": 20, "y": 200, "width": 350, "height": 60}},
                    {"nodeId": "promo", "label": "免费体验 1 个月", "visible": True, "traits": "1", "frame": {"x": 20, "y": 690, "width": 350, "height": 50}},
                    {"nodeId": "free", "label": "带着 \u200e14\u200e 能量开始", "visible": True, "traits": "1", "frame": {"x": 20, "y": 754, "width": 350, "height": 50}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        result, log = self._run_cli({
            "observations": [
                home_closed,
                home_popover,
                low_energy,
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], []),
                home_closed,  # Back on home screen AFTER completing a lesson -> must stop immediately!
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_calls"], 1)  # ONLY the translation question called LLM!
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertIn("Open active lesson", taps[0])
        self.assertIn("Start lesson ('开始 +25 经验')", taps[1])
        self.assertIn("Start lesson with current energy", taps[2])

    def test_reused_challenge_check_button_continue_taps_immediately_without_llm_or_polls(self):
        # Exact device structure (duolingo-good-loop line 181): after submitting a translation,
        # Duolingo keeps challenge_translate + WordBankView visible and switches `challenge_check_button`
        # from "检查" to enabled "继续" instead of creating `grading_banner_continue`.
        post_submit_continue = _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], ["香蕉"])
        for n in post_submit_continue["accessibility"]["nodes"]:
            if n.get("identifier") == "challenge_check_button":
                n["label"] = "继续"
                n["traits"] = "1"  # enabled button
        post_submit_continue["accessibility"]["nodes"].append(
            {"nodeId": "praise", "label": "完美修正！", "visible": True, "traits": "64", "frame": {"x": 20, "y": 660, "width": 200, "height": 32}}
        )
        # Unanswered single-choice has `challenge_check_button` labeled "继续" but DISABLED (traits & 256 != 0).
        unanswered_single_choice = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "c", "identifier": "challenge_assist", "visible": False, "frame": {"x": 0, "y": 80, "width": 390, "height": 700}},
                    {"nodeId": "exit", "label": "退出", "visible": True, "traits": "1", "frame": {"x": 14, "y": 74, "width": 44, "height": 44}},
                    {"nodeId": "h", "label": "选择正确的翻译", "visible": True, "traits": "64", "frame": {"x": 20, "y": 120, "width": 300, "height": 28}},
                    {"nodeId": "q", "label": "打扰一下", "visible": True, "traits": "64", "frame": {"x": 20, "y": 180, "width": 200, "height": 30}},
                    {"nodeId": "opt0", "label": "唔該", "visible": True, "traits": "1", "frame": {"x": 20, "y": 300, "width": 350, "height": 50}},
                    {"nodeId": "opt1", "label": "腸粉", "visible": True, "traits": "1", "frame": {"x": 20, "y": 370, "width": 350, "height": 50}},
                    {"nodeId": "chk", "identifier": "challenge_check_button", "label": "继续", "visible": True, "traits": "257", "frame": {"x": 20, "y": 720, "width": 350, "height": 50}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "香蕉", "喜欢"]),
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], ["香蕉"]),
                post_submit_continue,
                unanswered_single_choice,
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "solve", "tiles": ["我", "喜欢", "苹果"]},
                {"action": "select", "option_id": "opt_0", "text": "唔該"},
            ],
        })
        self.assertEqual(result["status"], "completed")
        # 1 LLM for translation + 1 LLM for single-choice; 0 extra LLM calls or polls for post-submit "继续"
        self.assertEqual(result["stats"]["llm_calls"], 2)
        self.assertEqual(result["stats"]["llm_retries"], 0)
        # Verify NO image_paths are ever sent in `actell llm`, observe always uses accessibility, and "退出" is stripped from single-choice options
        llm_calls = [entry["payload"] for entry in log if entry["tool"] == "llm"]
        for entry in log:
            if entry["tool"] == "observe":
                self.assertEqual(entry["payload"].get("mode"), "accessibility")
            if entry["tool"] == "llm":
                for msg in entry["payload"].get("messages", []):
                    self.assertNotIn("image_paths", msg)
        choice_payload = json.loads(llm_calls[1]["messages"][0]["content"])
        self.assertEqual(choice_payload["question"], "打扰一下")
        self.assertEqual([o["text"] for o in choice_payload["options"]], ["唔該", "腸粉"])
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertIn("Continue after grading ('继续')", taps[4])
        self.assertEqual(taps[5], "Select option '唔該'")

    def test_single_choice_cross_checks_id_text_submits_check_and_binds_corrections(self):
        # Tests: (1) option_id/text mismatch triggers bounded retry before tapping;
        # (2) select-then-check single choice taps option then Check with 0 extra LLM calls;
        # (3) wrong grading correction binds "打扰一下 => 唔該" for the retry screen;
        # (4) post-submit transition poll avoids re-tapping while grading banner animates in.
        choice_before = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "c", "identifier": "challenge_assist", "visible": True, "frame": {"x": 0, "y": 80, "width": 390, "height": 700}},
                    {"nodeId": "h", "label": "选择正确的翻译", "visible": True, "traits": "64", "frame": {"x": 20, "y": 120, "width": 300, "height": 28}},
                    {"nodeId": "q", "label": "打扰一下", "visible": True, "traits": "64", "frame": {"x": 20, "y": 180, "width": 200, "height": 30}},
                    {"nodeId": "opt0", "label": "唔該", "visible": True, "traits": "1", "frame": {"x": 20, "y": 300, "width": 350, "height": 50}},
                    {"nodeId": "opt1", "label": "腸粉", "visible": True, "traits": "1", "frame": {"x": 20, "y": 370, "width": 350, "height": 50}},
                    {"nodeId": "chk", "identifier": "challenge_check_button", "label": "检查", "visible": True, "traits": "257", "frame": {"x": 20, "y": 720, "width": 350, "height": 50}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        choice_selected = json.loads(json.dumps(choice_before))
        choice_selected["accessibility"]["nodes"][4]["traits"] = "1025"  # selected + button
        choice_selected["accessibility"]["nodes"][5]["traits"] = "1"  # Check enabled
        result, log = self._run_cli({
            "observations": [
                choice_before,
                choice_selected,  # verify after tapping option -> auto-taps Check!
                choice_selected,  # brief post-submit poll while grading banner animates in
                _make_grading_obs("唔該"),  # records "打扰一下 => 唔該"
                choice_before,  # question appears again in review -> receives bound correction!
                _make_complete_obs(),
            ],
            "llm_replies": [
                {"action": "select", "option_id": "opt_0", "text": "腸粉"},  # ID/text mismatch -> must retry!
                {"action": "select", "option_id": "opt_1", "text": "腸粉"},  # taps opt_1 then Check
                {"action": "select", "option_id": "opt_0", "text": "唔該"},  # second time sees bound correction
            ],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["llm_retries"], 1)
        self.assertEqual(result["stats"]["wrong_answers"], 1)
        llm_calls = [e["payload"] for e in log if e["tool"] == "llm"]
        last_choice_payload = json.loads(llm_calls[-1]["messages"][0]["content"])
        self.assertIn("打扰一下 => 唔該", last_choice_payload["recentCorrections"])
        taps = [e["payload"]["description"] for e in log if e["tool"] == "tap"]
        self.assertEqual(taps[:3], ["Select option '腸粉'", "Submit choice '腸粉'", "Continue after grading ('继续')"])
        self.assertEqual(taps[3], "Select option '唔該'")

    def test_selection_unavailable_rebinds_internally_with_launch_app_and_continues(self):
        unavail = {"accessibility": {"status": "unavailable", "reason": "selection_unavailable"}}
        result, log = self._run_cli({
            "observations": [
                unavail,
                unavail,
                unavail,
                _make_complete_obs(),
            ],
            "llm_replies": [],
        })
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["stats"]["rebinds"], 1)
        self.assertEqual(result["stats"]["llm_calls"], 0)
        launches = [e["payload"] for e in log if e["tool"] == "launch_app"]
        self.assertEqual(len(launches), 1)
        self.assertEqual(launches[0]["bundle_id"], "com.duolingo.DuolingoMobile")

    def test_step_trace_writes_timing_only_to_log_and_keeps_stdout_stats_lean(self):
        empty_transition = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.duolingo.DuolingoMobile", "pid": 42},
                "nodes": [
                    {"nodeId": "lbl", "label": "正在加载下一题…", "visible": True, "traits": "64", "frame": {"x": 40, "y": 400, "width": 310, "height": 30}},
                ],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        result, _ = self._run_cli({
            "observations": [empty_transition, empty_transition, _make_complete_obs()],
            "llm_replies": [],
        })
        self.assertEqual(result["status"], "completed")
        # Keep stdout tool return lean so trace details never bloat LLM context.
        for key in ("timing_ms", "slow_steps", "empty_generic_samples", "trace_path", "by_kind"):
            self.assertNotIn(key, result["stats"])
        trace_lines = result.get("_trace_lines", [])
        self.assertEqual(trace_lines[0]["event"], "run_start")
        run_end = trace_lines[-1]
        self.assertEqual(run_end["event"], "run_end")
        self.assertIn("observe", run_end["timing_ms"])
        self.assertEqual(run_end["by_kind"], {"generic": 2, "session_complete": 1})
        self.assertEqual(len(run_end["empty_generic_samples"]), 1)
        self.assertIn("正在加载下一题", run_end["empty_generic_samples"][0]["preview"])
        step_recs = [r for r in trace_lines if "step" in r]
        self.assertEqual(len(step_recs), 3)
        self.assertEqual(step_recs[0]["action"], "empty_generic_poll_1")
        self.assertEqual(step_recs[1]["action"], "empty_generic_poll_2")

    def test_pid_reuse_and_center_fallback_on_unavailable_or_app_switch(self):
        # 1) Without --pid: first observe omits pid (center-first), captures pid=42, subsequent observes pass pid=42.
        obs_no_bundle = _make_complete_obs()
        obs_no_bundle["accessibility"]["application"] = {"pid": 42, "bundleId": None}
        result, log = self._run_cli({
            "observations": [
                _make_translation_obs("I like apples", [], ["苹果", "我", "喜欢"]),
                _make_translation_obs("I like apples", ["我", "喜欢", "苹果"], []),
                obs_no_bundle,
            ],
            "llm_replies": [{"action": "solve", "tiles": ["我", "喜欢", "苹果"]}],
        })
        self.assertEqual(result["status"], "completed")
        obs_payloads = [e["payload"] for e in log if e["tool"] == "observe"]
        self.assertNotIn("pid", obs_payloads[0])
        self.assertEqual(obs_payloads[1].get("pid"), 42)
        self.assertEqual(obs_payloads[2].get("pid"), 42)

        # 2) With --pid: starts directly with explicit pid, and on unavailable immediately clears pid
        #    and re-checks center hit-test so manual app switching is caught as wrong_app.
        other_app = {
            "accessibility": {
                "status": "available",
                "application": {"bundleId": "com.apple.mobilesafari", "pid": 999},
                "nodes": [],
            },
            "input_coordinates": {"status": "available", "bounds": {"x": 0, "y": 0, "width": 390, "height": 844}},
        }
        result2, log2 = self._run_cli(
            {
                "observations": [
                    {"accessibility": {"status": "unavailable", "reason": "root_failed"}},
                    other_app,
                ],
                "llm_replies": [],
            },
            extra_args=["--pid", "777"],
        )
        self.assertEqual(result2["status"], "assist")
        obs_payloads2 = [e["payload"] for e in log2 if e["tool"] == "observe"]
        self.assertEqual(obs_payloads2[0].get("pid"), 777)
        self.assertNotIn("pid", obs_payloads2[1])


if __name__ == "__main__":
    unittest.main()
