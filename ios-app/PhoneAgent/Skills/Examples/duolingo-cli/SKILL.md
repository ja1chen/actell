---
name: duolingo-cli
description: 通过本地 CLI 脚本操作多邻国（Duolingo），单次 LLM 决策完成词块翻译与配对题连点，异常时交回主会话处理。
version: 1.0.0
---

# 多邻国 CLI 自动化

本 Skill 使用附带的 Python CLI 脚本自主驱动多邻国答题循环，不依赖 Decisions API：
- 翻译词块题：本地解析无障碍树，声明词库内必有解（兼容粤语/地域习惯词等课程用语），一次 `actell llm` 决策完整词块顺序并连续点击提交；遇到模型拒答、非法词块或漏点时自动有限重试（默认最多 2 次 LLM 重试、1 次补点校准）。
- 单选翻译题（`challenge_assist` 等）：专用结构化解析去除「退出」等干扰控件，只向专用单选提示词传递题干、干净选项列表及绑定题干的历史纠错（`option_id` + `text` 双重校验），支持即点即判过渡防重和先选后点「检查」自动提交。
- 词对匹配题：声明左右词块必为完整 1-to-1 配对，一次 `actell llm` 决策全部配对并连续成对点击，异常输出时有限重试。
- 主页开课（活动单元节点 → `开始 +... 经验` → 免费 `带着 ... 能量开始`）、课后返回主页停止、听力/口语跳过（含「现在不做听力题 / 现在不能听 / 现在不能说 / 跳过」及随后的「将跳过本单元的所有听力/口语练习 → 继续」确认条）、答题完成后复用 `challenge_check_button`（「继续」）的评分确认、课中连击/新纪录过场页自动继续、短暂 `selection_unavailable` 的脚本内有限次 `launch_app` 自愈重绑、重复编辑循环检测和课程结算页（`session_complete_screen` / 「领取经验」）停止边界均由脚本确定性处理，无需调用 LLM。

## 使用方式

1. 若当前不在多邻国，先用 `launch_app`（`com.duolingo.DuolingoMobile`）打开多邻国。无论停留在课程主页还是已在答题页，都可直接启动内置脚本（在主页且尚未进课时，脚本会自动点击开始当前课并在该课结束后停止，不会开启第二课）。若 `launch_app` 返回了 `pid`，可顺带通过 `--pid <pid>` 传给脚本以直接复用目标进程，减少重复中心点查询；不传时脚本也会在首次命中多邻国后自动复用该 PID，并在读取异常时回退中心点重新核验前台 App。
2. 通过 `bash` 工具运行本 Skill 目录下的内置脚本（从 `load_skill` 返回的 `directory` 拼接路径），建议默认传入 **10 分钟超时**（`maxTimeoutMs: 600000`、`timeoutMs: 600000`；因为 `bash` 默认超时上限为 5 分钟，超过 `300000` 时须同时传 `maxTimeoutMs`），较长复习课或连课目标可按需调高至 15 分钟（`900000` ms）：

```sh
python3 "<skill_directory>/scripts/duolingo_cli.py" --goal "<完整用户目标与约束>" --max-steps 160 [--pid <pid>]
```

默认已针对极速连点调优（`--tap-interval-ms 35`、`--settle-ms 120`）；如需更极限演示速度，可进一步传入 `--tap-interval-ms 0 --settle-ms 80`。

3. 解析脚本输出到 `stdout` 的最终 JSON 结果：
   - `status == "completed"`：当前课程已可见完成或已退出返回多邻国主页，停止操作，不要自动开启新课。
   - `status == "assist"`：
     - 若 `reason` 为 `Accessibility unavailable: selection_unavailable` 等无障碍目标丢失错误，先重新调用一次 `launch_app`（`com.duolingo.DuolingoMobile`）恢复前台进程绑定，再重新运行内置 `duolingo_cli.py`；仅在重启后仍不可用时才由主会话直接接管。
     - 若为可修改错题、未知推广页或模型无法可靠判断的题目，主会话留在多邻国接管完成当前题并验证结果后，可再次运行脚本继续剩余课程。
   - `status == "outcome_unknown"`：某次点击结果未知，脚本已立即中止后续点击。主会话必须先读取新鲜页面核实实际状态，禁止盲目重放。
   - `status == "budget_reached"`：达到单轮步数上限，如当前课程未完成可再次运行脚本继续。

## 约束

- **必须优先使用本 Skill 内置的 `scripts/duolingo_cli.py`**（内部严格走纯无障碍结构化数据，不抓截图）。**禁止**在多邻国任务中临时编写 Python / Pillow 像素分析脚本（例如调用 `actell observe '{}'` 落盘截图再用 PIL 扫描边框/颜色估算按钮坐标）来替代内置 CLI。
- 严禁在脚本达到课程完成页或退出返回主页后自动开启下一课。
- 遇到“能量不够 / 带着 XX 能量开始”弹窗时，只允许点击免费的“带着 XX 能量开始”，禁止点击 Super 试用、宝石购买或广告。
- 禁止点击“大声朗读文本”类朗读控件。
- 听力题自动选择“跳过”或“现在不能听”。
- 仅在答案完整且经本地词库校验后才点击“检查”。
