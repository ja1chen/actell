"""Structured accessibility observation parser for Duolingo screens."""
import math
import re
from collections import Counter
from dataclasses import dataclass, field
from typing import Any, Optional

DUOLINGO_BUNDLE_ID = "com.duolingo.DuolingoMobile"
CONTINUE_RE = re.compile(
    r"^(继续|繼續|知道了|我知道了?|明白了|好的|continue|got it|ok(?:ay)?|next)$",
    re.IGNORECASE,
)
AUDIO_SKIP_RE = re.compile(
    r"(现在不做听力题|現在不做聽力題|现在不能听|現在不能聽|暂时不能听|暫時不能聽|跳过听力|跳過聽力|"
    r"现在不做口语题|現在不做口語題|现在不能说|現在不能說|现在不方便说|現在不方便說|暂时不能说|暫時不能說|跳过口语|跳過口語|"
    r"can't listen now|skip listening|can't speak now|skip speaking)",
    re.IGNORECASE,
)
GENERIC_SKIP_BUTTON_RE = re.compile(r"^(跳过|跳過|skip)$", re.IGNORECASE)
AUDIO_OR_SPEAK_PROMPT_RE = re.compile(
    r"(选择听到的内容|選擇聽到的內容|听录音|聽錄音|听一听|聽一聽|写下听到的|寫下聽到的|"
    r"读出这句话|讀出這句話|说出这句话|說出這句話|朗读这句话|朗讀這句話|"
    r"tap what you hear|type what you hear|speak this sentence|read this aloud)",
    re.IGNORECASE,
)
SKIP_CONFIRM_RE = re.compile(
    r"(将跳过.*(?:听力|口语|聽力|口語)|將跳過.*(?:听力|口语|聽力|口語)|"
    r"不再出现.*(?:听力|口语|聽力|口語)|不再出現.*(?:听力|口语|聽力|口語)|"
    r"(?:听力|口语|聽力|口語)(?:练习|練習|题|題)?已?(?:暂时|暫時)?关闭|"
    r"(?:listening|speaking)\s+exercises?\s+(?:are\s+)?(?:off|turned off|skipped|paused)|"
    r"won't see (?:listening|speaking))",
    re.IGNORECASE,
)
SESSION_COMPLETE_BUTTON_RE = re.compile(r"^(领取经验|領取經驗|claim xp)$", re.IGNORECASE)
SESSION_COMPLETE_TEXT_RE = re.compile(
    r"(课程完成|課程完成|单元完成|單元完成|lesson complete|practice complete|review complete)",
    re.IGNORECASE,
)
MID_LESSON_MILESTONE_RE = re.compile(
    r"(新纪录|新紀錄|连击|連擊|连续答对|連續答對|答对了?\s*\d+\s*题|答對了?\s*\d+\s*題|"
    r"\d+\s+in a row|combo|new record|personal best)",
    re.IGNORECASE,
)
PROMO_GUARD_RE = re.compile(
    r"(super|免费体验|免費體驗|免费试用|免費試用|宝石|寶石|广告|廣告|订阅|訂閱|free trial|gems|subscribe|upgrade)",
    re.IGNORECASE,
)
LEGENDARY_GUARD_RE = re.compile(r"(传奇|傳奇|legendary)", re.IGNORECASE)
LOW_ENERGY_START_BUTTON_RE = re.compile(
    r"^(带着\s*[\u200e\u200f]?\d+[\u200e\u200f]?\s*能量开始|帶著\s*[\u200e\u200f]?\d+[\u200e\u200f]?\s*能量開始|"
    r"start with\s+[\u200e\u200f]?\d+[\u200e\u200f]?\s+energy)$",
    re.IGNORECASE,
)
LESSON_START_BUTTON_RE = re.compile(
    r"^(开始\s*\+[\u200e\u200f]?\d+[\u200e\u200f]?\s*经验|開始\s*\+[\u200e\u200f]?\d+[\u200e\u200f]?\s*經驗|"
    r"start\s*\+[\u200e\u200f]?\d+[\u200e\u200f]?\s*xp|开始|開始|start)$",
    re.IGNORECASE,
)
ACTIVE_LESSON_NODE_RE = re.compile(r"^(开始学习|開始學習|start learning)", re.IGNORECASE)
SINGLE_CHOICE_HEADER_RE = re.compile(
    r"(选择正确的翻译|選擇正確的翻譯|选择正确的意思|選擇正確的意思|选出正确的|選出正確的|"
    r"选择正确选项|選擇正確選項|选择缺失的词|選擇缺失的詞|选词填空|選詞填空|"
    r"select the correct|choose the correct|which one of these|fill in the blank|complete the sentence)",
    re.IGNORECASE,
)
SINGLE_CHOICE_IDENT_PREFIXES = (
    "challenge_assist",
    "challenge_select",
    "challenge_gapFill",
    "challenge_dialogue",
    "challenge_readComprehension",
)
CHROME_LABELS = {
    "退出", "关闭", "關閉", "返回", "报错", "報錯", "去分享", "分享", "答疑解惑",
    "撤销", "撤銷", "切换至键盘", "切換至鍵盤", "错题", "錯題", "重练", "重練",
    "新", "单词", "單詞", "挑战", "挑戰", "题", "題", "检查", "檢查", "继续", "繼續",
    "close", "exit", "back", "report", "share", "undo", "check", "continue",
}
READ_ALOUD_RE = re.compile(
    r"(大声朗读|大聲朗讀|read text aloud|speak slowly|play audio|慢速)",
    re.IGNORECASE,
)
HOME_TAB_MARKERS = {
    "课程选项卡", "连胜选项卡", "能量选项卡", "特别任务", "个人档案", "订购",
    "課程選項卡", "連勝選項卡", "能量選項卡", "特別任務", "個人檔案",
    "Learn", "Quests", "Profile", "Shop", "Feed", "Leaderboards",
}
HAN_ONLY_RE = re.compile(r"^[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef0-9\s.,!?;:\"'()\-]+$")


@dataclass(frozen=True)
class Point:
    x: float
    y: float


@dataclass(frozen=True)
class Tile:
    text: str
    center: Point
    selected: bool
    enabled: bool
    frame: dict[str, float]


@dataclass(frozen=True)
class ActionTarget:
    target_id: str
    label: str
    center: Point
    identifier: str = ""
    row: int = -1
    selected: bool = False


@dataclass
class ParsedScreen:
    kind: str
    # Common
    reading_order: str = ""
    visible_text: list[str] = field(default_factory=list)
    targets: list[ActionTarget] = field(default_factory=list)
    reason: str = ""
    # Translation / single choice
    source_text: str = ""
    instruction_text: str = ""
    selected_tiles: list[Tile] = field(default_factory=list)
    available_tiles: list[Tile] = field(default_factory=list)
    choice_options: list[ActionTarget] = field(default_factory=list)
    check_button: Optional[ActionTarget] = None
    has_check_control: bool = False
    # Match
    left_tiles: list[Tile] = field(default_factory=list)
    right_tiles: list[Tile] = field(default_factory=list)
    # Grading / audio skip / lesson start
    corrections: list[str] = field(default_factory=list)
    continue_button: Optional[ActionTarget] = None
    skip_button: Optional[ActionTarget] = None
    lesson_start_button: Optional[ActionTarget] = None
    active_lesson_button: Optional[ActionTarget] = None
    # Navigation context
    is_home_screen: bool = False
    in_lesson: bool = False
    is_session_complete: bool = False


def _is_finite_frame(frame: Any) -> bool:
    if not isinstance(frame, dict):
        return False
    for key in ("x", "y", "width", "height"):
        val = frame.get(key)
        if not isinstance(val, (int, float)) or isinstance(val, bool) or not math.isfinite(val):
            return False
    return frame["width"] > 0 and frame["height"] > 0


def _contains(outer: dict[str, float], inner: dict[str, float], tol: float = 0.0) -> bool:
    if not (_is_finite_frame(outer) and _is_finite_frame(inner)):
        return False
    return (
        inner["x"] >= outer["x"] - tol
        and inner["y"] >= outer["y"] - tol
        and inner["x"] + inner["width"] <= outer["x"] + outer["width"] + tol
        and inner["y"] + inner["height"] <= outer["y"] + outer["height"] + tol
    )


def _center(frame: dict[str, float]) -> Point:
    return Point(frame["x"] + frame["width"] / 2.0, frame["y"] + frame["height"] / 2.0)


def _traits(node: dict[str, Any]) -> int:
    try:
        return int(str(node.get("traits") or "0"))
    except ValueError:
        return 0


def _is_enabled(node: dict[str, Any]) -> bool:
    return (_traits(node) & 256) == 0


def _is_button(node: dict[str, Any]) -> bool:
    return (_traits(node) & 3) != 0


def _is_selected(node: dict[str, Any]) -> bool:
    return (_traits(node) & 1024) != 0


def _class_name(node: dict[str, Any]) -> str:
    attrs = node.get("nativeAttributes")
    if isinstance(attrs, dict):
        return str(attrs.get("5003") or "")
    return ""


def _base_class(node: dict[str, Any]) -> str:
    attrs = node.get("nativeAttributes")
    if isinstance(attrs, dict):
        return str(attrs.get("5004") or "")
    return ""


def _is_descendant(node: dict[str, Any], ancestor_id: str, by_id: dict[str, dict[str, Any]]) -> bool:
    visited: set[str] = set()
    cur = node
    while cur and cur.get("parentId"):
        pid = cur["parentId"]
        if pid in visited:
            return False
        visited.add(pid)
        if pid == ancestor_id:
            return True
        cur = by_id.get(pid)
    return False


def format_sentence(words: list[str]) -> str:
    if words and all(HAN_ONLY_RE.match(w) for w in words):
        return "".join(words)
    return " ".join(words)


def is_valid_multiset_subset(candidate: list[str], pool: list[str]) -> bool:
    if not candidate:
        return False
    want = Counter(candidate)
    have = Counter(pool)
    return all(have[word] >= count for word, count in want.items())


def compute_translation_tap_plan(
    selected: list[Tile],
    available: list[Tile],
    planned_words: list[str],
) -> Optional[list[tuple[str, Tile]]]:
    """Compute minimal ordered tap sequence to turn `selected` into `planned_words`.

    Preserves the longest matching prefix in `selected`, removes mismatched selected
    tiles in reverse order (so earlier indices stay stable), and appends the remaining
    planned words from `available` (or newly freed tiles if a removed tile is reused).
    Returns None if `planned_words` is not achievable from the visible tiles.
    """
    all_words = [t.text for t in selected] + [t.text for t in available]
    if not is_valid_multiset_subset(planned_words, all_words):
        return None

    prefix = 0
    while prefix < len(selected) and prefix < len(planned_words) and selected[prefix].text == planned_words[prefix]:
        prefix += 1

    to_remove = selected[prefix:]
    # If any tile we must remove is disabled, we cannot safely edit it.
    if any(not tile.enabled for tile in to_remove):
        return None

    steps: list[tuple[str, Tile]] = []
    # Remove wrong suffix right-to-left.
    for tile in reversed(to_remove):
        steps.append(("remove", tile))

    # Build available pool after removals. Note: a removed tile returns to the word bank
    # at a different coordinate, so if we actually removed tiles we should stop after
    # removals and re-observe before tapping returned tiles; otherwise we can tap all
    # needed tiles from `available` directly in one consecutive burst!
    if to_remove:
        return steps

    remaining_pool = [t for t in available if t.enabled]
    used_indices: set[int] = set()
    for word in planned_words[prefix:]:
        match_idx = next(
            (i for i, t in enumerate(remaining_pool) if i not in used_indices and t.text == word),
            None,
        )
        if match_idx is None:
            return None
        used_indices.add(match_idx)
        steps.append(("append", remaining_pool[match_idx]))
    return steps


def _build_reading_order(nodes: list[dict[str, Any]], bounds: dict[str, float]) -> tuple[str, list[dict[str, Any]]]:
    items: list[dict[str, Any]] = []
    for node in nodes:
        if node.get("visible") is not True or node.get("externalProcessReference"):
            continue
        frame = node.get("frame")
        if not _contains(bounds, frame):
            continue
        if _base_class(node) in ("UIApplication", "UIWindow"):
            continue
        texts = []
        for key in ("label", "value"):
            val = node.get(key)
            if isinstance(val, str) and val.strip():
                t = val.strip()
                if t not in texts:
                    texts.append(t)
        for text in texts:
            if any(it["text"] == text and _contains(frame, it["frame"], 2.0) for it in items):
                continue
            items = [it for it in items if not (it["text"] == text and _contains(it["frame"], frame, 2.0))]
            items.append({"text": text, "frame": frame})
    items.sort(key=lambda it: (it["frame"]["y"], it["frame"]["x"]))
    rows: list[dict[str, Any]] = []
    for it in items:
        row = next((r for r in rows if abs(r["y"] - it["frame"]["y"]) <= 16.0), None)
        if row is None:
            row = {"y": it["frame"]["y"], "items": []}
            rows.append(row)
        row["items"].append(it)
    for r in rows:
        r["items"].sort(key=lambda it: it["frame"]["x"])
    lines = [
        f"Row {idx + 1}: " + " | ".join(f'"{it["text"]}"' for it in r["items"])
        for idx, r in enumerate(rows)
    ]
    return "\n".join(lines), rows


def parse_observation(obs: dict[str, Any]) -> ParsedScreen:
    ax = obs.get("accessibility")
    if not isinstance(ax, dict) or ax.get("status") != "available" or not isinstance(ax.get("nodes"), list):
        reason = ax.get("reason") if isinstance(ax, dict) else "accessibility_unavailable"
        return ParsedScreen(kind="unavailable", reason=str(reason or "accessibility_unavailable"))

    input_coords = obs.get("input_coordinates")
    bounds = input_coords.get("bounds") if isinstance(input_coords, dict) and input_coords.get("status") == "available" else None
    if not _is_finite_frame(bounds):
        return ParsedScreen(kind="unavailable", reason="input_coordinates_unavailable")

    app = ax.get("application")
    bundle_id = app.get("bundleId") if isinstance(app, dict) else None
    if bundle_id and bundle_id != DUOLINGO_BUNDLE_ID:
        return ParsedScreen(kind="wrong_app", reason=f"Foreground app is {bundle_id}, not Duolingo.")

    nodes: list[dict[str, Any]] = [n for n in ax["nodes"] if isinstance(n, dict)]
    by_id: dict[str, dict[str, Any]] = {
        str(n.get("nodeId") or n.get("id")): n
        for n in nodes
        if n.get("nodeId") or n.get("id")
    }

    def visible(n: dict[str, Any]) -> bool:
        return n.get("visible") is True and not n.get("externalProcessReference") and _contains(bounds, n.get("frame"))

    reading_order, rows = _build_reading_order(nodes, bounds)
    visible_text = [str(n["label"]).strip() for n in nodes if visible(n) and isinstance(n.get("label"), str) and n["label"].strip()]

    def _unique_button(candidates: list[dict[str, Any]]) -> Optional[dict[str, Any]]:
        if not candidates:
            return None
        buttons = [n for n in candidates if _is_button(n)]
        pool = buttons if buttons else candidates
        if len(pool) == 1:
            return pool[0]
        # Prefer explicit check/continue identifiers when wrappers share the same label.
        preferred = [
            n for n in pool
            if n.get("identifier") in ("challenge_check_button", "grading_banner_continue", "session_complete_continue")
        ]
        if len(preferred) == 1:
            return preferred[0]
        return None

    # 0. Explicit lesson completion summary screen (e.g. session_complete_screen / 领取经验).
    has_session_complete_ident = any(
        visible(n) and n.get("identifier") in ("session_complete_screen", "session_complete_continue")
        for n in nodes
    )
    has_claim_xp_button = any(
        visible(n) and _is_enabled(n) and _is_button(n) and isinstance(n.get("label"), str)
        and SESSION_COMPLETE_BUTTON_RE.match(n["label"].strip())
        for n in nodes
    )
    joined_visible = "\n".join(visible_text)
    has_challenge_ident = any(
        not n.get("externalProcessReference")
        and isinstance(n.get("identifier"), str)
        and (
            n["identifier"] in ("challenge_check_button", "challenge_translate", "challenge_match")
            or n["identifier"].startswith("challenge_")
        )
        and (visible(n) or n["identifier"].startswith("challenge_"))
        for n in nodes
    )
    home_marker_hits = sum(1 for text in set(visible_text) if text in HOME_TAB_MARKERS)
    if (
        has_session_complete_ident
        or has_claim_xp_button
        or (
            SESSION_COMPLETE_TEXT_RE.search(joined_visible)
            and not MID_LESSON_MILESTONE_RE.search(joined_visible)
            and not has_challenge_ident
            and home_marker_hits < 2
        )
    ):
        return ParsedScreen(
            kind="session_complete",
            reading_order=reading_order,
            visible_text=visible_text,
            is_session_complete=True,
            in_lesson=True,
        )

    # 0b. Low-energy start modal ("能量不够" + free "带着 X 能量开始" / "Start with X energy").
    # Checked before challenge parsers because Duolingo overlays this modal over a hidden challenge view.
    low_energy_candidates = [
        n for n in nodes
        if visible(n) and _is_enabled(n) and _is_button(n) and isinstance(n.get("label"), str)
        and LOW_ENERGY_START_BUTTON_RE.match(n["label"].strip())
    ]
    low_energy_btn = _unique_button(low_energy_candidates)
    if low_energy_btn is not None:
        return ParsedScreen(
            kind="low_energy_start",
            reading_order=reading_order,
            visible_text=visible_text,
            lesson_start_button=ActionTarget(
                "low_energy_start",
                low_energy_btn["label"].strip(),
                _center(low_energy_btn["frame"]),
                str(low_energy_btn.get("identifier") or ""),
            ),
            is_home_screen=False,
            in_lesson=False,
        )

    # 1a. Listening / speaking skip confirmation banner (e.g. "将跳过本单元的所有听力练习" -> "继续").
    # Checked before grading_banner so skip confirmations keep their explicit audio_skip kind even when
    # Duolingo reuses `challenge_check_button` as the enabled "继续" button.
    if SKIP_CONFIRM_RE.search(joined_visible):
        confirm_candidates = [
            n for n in nodes
            if visible(n) and _is_enabled(n) and isinstance(n.get("label"), str)
            and CONTINUE_RE.match(n["label"].strip())
        ]
        confirm_node = _unique_button(confirm_candidates)
        if confirm_node is not None:
            return ParsedScreen(
                kind="audio_skip",
                reading_order=reading_order,
                visible_text=visible_text,
                skip_button=ActionTarget(
                    "audio_skip_confirm",
                    confirm_node["label"].strip(),
                    _center(confirm_node["frame"]),
                    str(confirm_node.get("identifier") or ""),
                ),
                in_lesson=True,
            )

    # 1b. Grading banner (locked incorrect or post-submit continuation).
    # Duolingo frequently reuses `challenge_check_button` with enabled=True and label="继续"
    # after a correct answer or completed match instead of emitting `grading_banner_continue`.
    # Unanswered single-choice questions keep that button disabled (`_is_enabled == False`),
    # and unanswered translation questions label it "检查" / "Check".
    corrections = [
        str(n["label"]).strip()
        for n in nodes
        if visible(n) and n.get("identifier") == "grading_banner_correct_answer" and isinstance(n.get("label"), str) and n["label"].strip()
    ]
    grading_controls = [
        n for n in nodes
        if visible(n) and _is_enabled(n) and (
            n.get("identifier") == "grading_banner_continue"
            or (
                n.get("identifier") == "challenge_check_button"
                and _is_button(n)
                and isinstance(n.get("label"), str)
                and CONTINUE_RE.match(n["label"].strip())
            )
            or (corrections and _is_button(n) and isinstance(n.get("label"), str) and CONTINUE_RE.match(n["label"].strip()))
        )
    ]
    if corrections or grading_controls:
        cont = None
        chosen = _unique_button(grading_controls)
        if chosen is not None:
            cont = ActionTarget("feedback_continue", str(chosen.get("label") or "Continue"), _center(chosen["frame"]), str(chosen.get("identifier") or ""))
        return ParsedScreen(
            kind="grading_banner",
            reading_order=reading_order,
            visible_text=visible_text,
            corrections=corrections,
            continue_button=cont,
            in_lesson=True,
        )

    # 2. Listening / speaking challenge skip control ("现在不做听力题", "现在不能说", or "跳过" on audio/speak challenge).
    audio_skips = [
        n for n in nodes
        if visible(n) and _is_enabled(n) and isinstance(n.get("label"), str) and AUDIO_SKIP_RE.search(n["label"])
    ]
    skip_node = _unique_button(audio_skips)
    if skip_node is None:
        is_audio_or_speak_challenge = (
            any(
                not n.get("externalProcessReference")
                and isinstance(n.get("identifier"), str)
                and (n["identifier"].startswith("challenge_listen") or n["identifier"].startswith("challenge_speak"))
                for n in nodes
            )
            or bool(AUDIO_OR_SPEAK_PROMPT_RE.search(joined_visible))
        )
        if is_audio_or_speak_challenge:
            generic_skips = [
                n for n in nodes
                if visible(n) and _is_enabled(n) and isinstance(n.get("label"), str)
                and GENERIC_SKIP_BUTTON_RE.match(n["label"].strip())
            ]
            skip_node = _unique_button(generic_skips)
    if skip_node is not None:
        return ParsedScreen(
            kind="audio_skip",
            reading_order=reading_order,
            visible_text=visible_text,
            skip_button=ActionTarget("audio_skip", skip_node["label"].strip(), _center(skip_node["frame"]), str(skip_node.get("identifier") or "")),
            in_lesson=True,
        )

    # 3. Pair-matching challenge (challenge_match).
    if any(n.get("identifier") == "challenge_match" and not n.get("externalProcessReference") for n in nodes):
        left_nodes = sorted(
            [n for n in nodes if visible(n) and _is_enabled(n) and isinstance(n.get("identifier"), str)
             and re.match(r"^pair_tile_left_\d+$", n["identifier"]) and n.get("label")],
            key=lambda n: int(n["identifier"].split("_")[-1]),
        )
        right_nodes = sorted(
            [n for n in nodes if visible(n) and _is_enabled(n) and isinstance(n.get("identifier"), str)
             and re.match(r"^pair_tile_right_\d+$", n["identifier"]) and n.get("label")],
            key=lambda n: int(n["identifier"].split("_")[-1]),
        )
        if len(left_nodes) >= 2 and len(left_nodes) == len(right_nodes):
            return ParsedScreen(
                kind="word_pair_match",
                reading_order=reading_order,
                visible_text=visible_text,
                left_tiles=[Tile(str(n["label"]).strip(), _center(n["frame"]), False, True, n["frame"]) for n in left_nodes],
                right_tiles=[Tile(str(n["label"]).strip(), _center(n["frame"]), False, True, n["frame"]) for n in right_nodes],
                in_lesson=True,
            )

    # 4. Word-tile translation challenge (challenge_translate + WordBankView).
    def token_visible(n: dict[str, Any]) -> bool:
        if visible(n):
            return True
        nid = str(n.get("nodeId") or n.get("id") or "")
        return (
            bool(nid)
            and not n.get("externalProcessReference")
            and _contains(bounds, n.get("frame"))
            and any(_class_name(c).endswith("TransliterableLabel") and visible(c) and _is_descendant(c, nid, by_id) for c in nodes)
        )

    challenges = [
        n for n in nodes
        if n.get("identifier") == "challenge_translate" and not n.get("externalProcessReference")
        and any(_class_name(c).endswith(".RoundedRectTapTokenView") and c.get("label") and token_visible(c)
                and _is_descendant(c, str(n.get("nodeId") or n.get("id") or ""), by_id) for c in nodes)
    ]
    if len(challenges) == 1:
        challenge = challenges[0]
        challenge_id = str(challenge.get("nodeId") or challenge.get("id") or "")
        banks = [n for n in nodes if _class_name(n).endswith("WordBankView") and not n.get("externalProcessReference")
                 and _is_descendant(n, challenge_id, by_id)]
        if len(banks) == 1:
            bank = banks[0]
            bank_id = str(bank.get("nodeId") or bank.get("id") or "")
            answers = [n for n in nodes if _class_name(n).endswith("LinedConstructionView")
                       and not n.get("externalProcessReference") and _is_descendant(n, bank_id, by_id)]

            def source_visible(n: dict[str, Any]) -> bool:
                if visible(n):
                    return True
                nid = str(n.get("nodeId") or n.get("id") or "")
                return (
                    bool(nid)
                    and not n.get("externalProcessReference")
                    and _contains(bounds, n.get("frame"))
                    and any(_class_name(c).endswith("UITextViewParagraphElement") and visible(c) and _is_descendant(c, nid, by_id) for c in nodes)
                )

            sources = [
                n for n in nodes
                if _class_name(n).endswith(".HintableTextView") and n.get("label") and source_visible(n)
                and _is_descendant(n, challenge_id, by_id) and not _is_descendant(n, bank_id, by_id)
            ]
            checks = [
                n for n in nodes
                if n.get("identifier") == "challenge_check_button"
                and visible(n)
                and not (isinstance(n.get("label"), str) and CONTINUE_RE.match(n["label"].strip()))
            ]
            cards = [
                n for n in nodes
                if _class_name(n).endswith(".RoundedRectTapTokenView") and n.get("label")
                and token_visible(n) and _is_descendant(n, bank_id, by_id)
            ]
            if len(answers) == 1 and len(sources) == 1 and len(checks) == 1 and 1 <= len(cards) <= 64:
                answer = answers[0]
                source = sources[0]
                check_node = checks[0]
                if _contains(bounds, bank.get("frame")) and _contains(bank["frame"], answer.get("frame")):
                    tiles: list[Tile] = []
                    ambiguous = False
                    for c in cards:
                        f = c["frame"]
                        is_sel = _contains(answer["frame"], f, 1.0)
                        if not _contains(bank["frame"], f) or (not is_sel and f["y"] < answer["frame"]["y"] + answer["frame"]["height"]):
                            ambiguous = True
                            break
                        tiles.append(Tile(str(c["label"]).strip(), _center(f), is_sel, _is_enabled(c), f))
                    if not ambiguous:
                        for i in range(len(tiles)):
                            for j in range(i + 1, len(tiles)):
                                a, b = tiles[i].frame, tiles[j].frame
                                ox = max(0.0, min(a["x"] + a["width"], b["x"] + b["width"]) - max(a["x"], b["x"]))
                                oy = max(0.0, min(a["y"] + a["height"], b["y"] + b["height"]) - max(a["y"], b["y"]))
                                if ox * oy > min(a["width"] * a["height"], b["width"] * b["height"]) * 0.1:
                                    ambiguous = True
                                    break
                            if ambiguous:
                                break
                    if not ambiguous:
                        def sort_tiles(items: list[Tile]) -> list[Tile]:
                            return sorted(items, key=lambda t: (round(t.frame["y"] / 4.0), t.frame["x"]))
                        selected = sort_tiles([t for t in tiles if t.selected])
                        available = sort_tiles([t for t in tiles if not t.selected])
                        check_btn = ActionTarget(
                            "check",
                            str(check_node.get("label") or "Check"),
                            _center(check_node["frame"]),
                            "challenge_check_button",
                        ) if _is_enabled(check_node) else None
                        return ParsedScreen(
                            kind="word_tile_translation",
                            reading_order=reading_order,
                            visible_text=visible_text,
                            source_text=str(source["label"]).strip(),
                            selected_tiles=selected,
                            available_tiles=available,
                            check_button=check_btn,
                            in_lesson=True,
                        )

    # 5. Generic actionable targets (single-choice, home/lesson start, rewards, etc.).
    raw_targets: list[dict[str, Any]] = []
    for n in nodes:
        if not visible(n) or not _is_enabled(n):
            continue
        t = _traits(n)
        custom = _base_class(n) == "UIView" and (t & (64 | 128 | 65536)) == 0
        if not (_is_button(n) or custom):
            continue
        label = str(n.get("label") or "").strip()
        if not label or READ_ALOUD_RE.search(label):
            continue
        raw_targets.append(n)

    targets: list[ActionTarget] = []
    seen: set[tuple[int, int, str]] = set()
    for n in raw_targets:
        f = n["frame"]
        label = str(n["label"]).strip()
        if any(
            other is not n
            and str(other["label"]).strip() == label
            and _contains(f, other["frame"])
            and other["frame"]["width"] * other["frame"]["height"] < f["width"] * f["height"] * 0.9
            for other in raw_targets
        ):
            continue
        c = _center(f)
        key = (round(c.x), round(c.y), label)
        if key in seen:
            continue
        seen.add(key)
        row_idx = next(
            (i for i, r in enumerate(rows) if any(it["text"] == label and abs(it["frame"]["y"] - f["y"]) <= 16.0 for it in r["items"])),
            -1,
        )
        targets.append(ActionTarget(f"target_{len(targets)}", label, c, str(n.get("identifier") or ""), row_idx, _is_selected(n)))

    has_challenge_marker = any(
        visible(n) and isinstance(n.get("identifier"), str)
        and (n["identifier"] == "challenge_check_button" or n["identifier"].startswith("challenge_"))
        for n in nodes
    )
    has_learn_home_ident = any(
        visible(n) and n.get("identifier") in ("learn_home_screen", "path_active_lesson", "path_lesson_start_button")
        for n in nodes
    )
    is_home_screen = (home_marker_hits >= 2 or has_learn_home_ident) and not has_challenge_marker

    # 4b. Dedicated single-choice challenge (e.g. challenge_assist / "选择正确的翻译").
    # Note: Duolingo's SwiftUI `challenge_assist` container node often has `visible == False`
    # while its child prompt text and option buttons are `visible == True`.
    has_single_choice_ident = any(
        not n.get("externalProcessReference")
        and isinstance(n.get("identifier"), str)
        and any(n["identifier"].startswith(prefix) for prefix in SINGLE_CHOICE_IDENT_PREFIXES)
        for n in nodes
    )
    choice_header = next(
        (text for text in visible_text if SINGLE_CHOICE_HEADER_RE.search(text)),
        "",
    )
    if not is_home_screen and (has_single_choice_ident or (choice_header and has_challenge_marker)):
        check_nodes = [
            n for n in nodes
            if visible(n) and n.get("identifier") == "challenge_check_button"
            and not (isinstance(n.get("label"), str) and CONTINUE_RE.match(n["label"].strip()))
        ]
        has_check_control = bool(check_nodes)
        enabled_check = next((n for n in check_nodes if _is_enabled(n)), None)
        choice_check_btn = (
            ActionTarget(
                "check",
                str(enabled_check.get("label") or "检查").strip(),
                _center(enabled_check["frame"]),
                "challenge_check_button",
            )
            if enabled_check is not None
            else None
        )
        option_targets: list[ActionTarget] = []
        for t in targets:
            if t.identifier in ("challenge_check_button", "grading_banner_continue") or t.identifier.startswith("tab_"):
                continue
            if t.label.lower() in CHROME_LABELS or t.label in CHROME_LABELS:
                continue
            if READ_ALOUD_RE.search(t.label) or PROMO_GUARD_RE.search(t.label):
                continue
            option_targets.append(
                ActionTarget(
                    f"opt_{len(option_targets)}",
                    t.label,
                    t.center,
                    t.identifier,
                    t.row,
                    t.selected,
                )
            )
        if 2 <= len(option_targets) <= 6:
            option_labels = {o.label for o in option_targets}
            prompt_parts: list[str] = []
            for r in rows:
                row_texts = []
                for it in r["items"]:
                    txt = it["text"]
                    if txt == choice_header or txt in option_labels:
                        continue
                    if txt in CHROME_LABELS or txt.lower() in CHROME_LABELS:
                        continue
                    if READ_ALOUD_RE.search(txt):
                        continue
                    if txt == "Duolingo":
                        continue
                    row_texts.append(txt)
                if row_texts:
                    joined_row = " ".join(row_texts)
                    if joined_row not in prompt_parts:
                        prompt_parts.append(joined_row)
            source_prompt = "\n".join(prompt_parts).strip()
            if source_prompt:
                return ParsedScreen(
                    kind="single_choice",
                    reading_order=reading_order,
                    visible_text=visible_text,
                    targets=targets,
                    instruction_text=choice_header or "选择正确的翻译",
                    source_text=source_prompt,
                    choice_options=option_targets,
                    check_button=choice_check_btn,
                    has_check_control=has_check_control,
                    in_lesson=True,
                )

    # 5a. Home screen lesson-start controls (only acted on by CLI when `not entered_lesson`).
    if is_home_screen:
        start_candidates = [
            n for n in nodes
            if visible(n) and _is_enabled(n) and _is_button(n) and isinstance(n.get("label"), str)
            and not LEGENDARY_GUARD_RE.search(n["label"]) and not PROMO_GUARD_RE.search(n["label"])
            and (
                n.get("identifier") == "path_lesson_start_button"
                or LESSON_START_BUTTON_RE.match(n["label"].strip())
            )
        ]
        # Prefer explicit `path_lesson_start_button` over any generic label match.
        explicit_starts = [n for n in start_candidates if n.get("identifier") == "path_lesson_start_button"]
        start_node = _unique_button(explicit_starts if explicit_starts else start_candidates)
        lesson_start_btn = (
            ActionTarget(
                "lesson_start",
                start_node["label"].strip(),
                _center(start_node["frame"]),
                str(start_node.get("identifier") or ""),
            )
            if start_node is not None
            else None
        )
        active_candidates = [
            n for n in nodes
            if visible(n) and _is_enabled(n) and _is_button(n) and isinstance(n.get("label"), str)
            and (
                n.get("identifier") == "path_active_lesson"
                or ACTIVE_LESSON_NODE_RE.match(n["label"].strip())
            )
        ]
        explicit_active = [n for n in active_candidates if n.get("identifier") == "path_active_lesson"]
        active_node = _unique_button(explicit_active if explicit_active else active_candidates)
        active_lesson_btn = (
            ActionTarget(
                "active_lesson",
                active_node["label"].strip(),
                _center(active_node["frame"]),
                str(active_node.get("identifier") or ""),
            )
            if active_node is not None
            else None
        )
        return ParsedScreen(
            kind="home_screen",
            reading_order=reading_order,
            visible_text=visible_text,
            targets=targets,
            lesson_start_button=lesson_start_btn,
            active_lesson_button=active_lesson_btn,
            is_home_screen=True,
            in_lesson=False,
        )

    # 5b. Mid-lesson milestone / combo / new-record celebration (e.g. "新纪录 x51" + "继续"), NOT lesson end.
    if (
        not is_home_screen
        and not has_challenge_marker
        and MID_LESSON_MILESTONE_RE.search(joined_visible)
        and not PROMO_GUARD_RE.search(joined_visible)
    ):
        cont_candidates = [
            n for n in nodes
            if visible(n) and _is_enabled(n) and isinstance(n.get("label"), str)
            and CONTINUE_RE.match(n["label"].strip())
        ]
        cont_node = _unique_button(cont_candidates)
        if cont_node is not None:
            return ParsedScreen(
                kind="milestone_continue",
                reading_order=reading_order,
                visible_text=visible_text,
                continue_button=ActionTarget(
                    "milestone_continue",
                    cont_node["label"].strip(),
                    _center(cont_node["frame"]),
                    str(cont_node.get("identifier") or ""),
                ),
                in_lesson=True,
            )

    return ParsedScreen(
        kind="generic",
        reading_order=reading_order,
        visible_text=visible_text,
        targets=targets,
        is_home_screen=is_home_screen,
        in_lesson=has_challenge_marker,
    )
