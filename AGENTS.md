# 项目命名

- 项目英文名为 **Actell**，中文名为 **执言**。仅在新增内容需要使用产品名时使用对应名称。
- 不主动进行名称迁移，也不因命名约定改写已有文案或内部标识；已有名称仅在用户明确要求时调整。
- 中英文 README 同步维护

# 文档写作

- README 仅在变更涉及读者首次理解或使用项目必须先知道的信息时更新，例如核心用途、必要前置条件、主要入口与关键能力边界。禁止把内部配置默认值、阈值、超时、实现细节或单次调整说明不断加入 README；仅调整代码配置不构成更新 README 的理由。确需解释的细节放入对应技术文档，简单配置以代码为准，不重复维护。此约束适用于根目录及各子模块的中英文 README。
- 文档描述通用的功能、设计、约束与使用方式，不写成工作日志。非必要禁止加入日期、时间、具体设备或型号、本机路径、日志片段、单次测试记录和操作过程；确有必要时仅保留与主题直接相关的内容。
- README 应以概要为主，同时保留理解和使用工程所需的信息结构，包括核心能力、前置条件、构建与验证入口、工程布局、依赖与来源。精简应着重去除重复和过程信息，不以篇幅最短为目标，也不将必要的章节、列表或表格压成笼统段落。
- 依赖与来源优先沿用已有列表或表格结构，说明用途、使用方式和来源链接。共同构成一项能力的相关组件、具有直接源码复用关系的项目可合并说明；职责不同且无直接关联的模块分别列出，不为缩短篇幅强行合并，也不机械地将所有项目拆成独立条目。
- 实现细节放入对应技术文档并按需链接；README 保留必要的用途与边界说明，不堆叠内部字段、迁移分支或验证过程。
- 文档调整限于当前任务涉及的内容，不顺带批量改写无关段落。

# UI 设计约束

新增或修改界面前先读 `DESIGN.md`，遵循其中的产品定位、信息层级与文案约束。

# 国际化

- 所有国际化 key 使用英文，优先使用完整英文句子；不能把中文作为 key。协议字段、枚举持久化值、资源路径和辅助功能标识不作为翻译 key，也不随语言改变。
- 所有应用提供的 UI 文案都要支持英文与简体中文，包括按钮、标题、占位符、辅助功能说明、动态状态、错误、权限提示、Siri 和实时活动。用户输入、模型原文及用户导入内容保持原文。
- SwiftUI 固定文案使用本地化资源；普通 `String`、模型层提供的展示文案和插值消息使用 `String(localized:)`。整句本地化，不拼接句子片段；带数量的文案按需配置复数规则。
- 主 App 与实时活动共用 `ios-app/Shared/Localizable.xcstrings`；系统权限文案维护各 target 的 `InfoPlist.xcstrings`，快捷指令短语维护 `AppShortcuts.xcstrings`。中英文须成对提供且占位符含义、数量和类型一致。
- 新增或修改文案后运行 `python3 ios-app/scripts/check_localizations.py`，并核对编译提取的字符串；优先通过代码、资源和测试检查中英文覆盖、插值与复数，不依赖逐页截图验证。诊断日志与测试夹具保留原始标识，不能为通过检查将其加入用户翻译。

# 阅读与验证入口

当前 App 默认路线是 iOS 27 + VPN 回环开发者服务截图/触控（免 ESP32）；可在设置选择 ESP32 NCM 模式，复用系统配对身份与 CoreDevice 后端。ScreenCaptureKit + USB Device NCM/HID 实现保留，暂未提供切换开关。先读 `README.md` 和本次改动涉及的源码；项目待办与能力边界在 `docs/PROJECT-TODOS.md`。

默认检索范围：`ios-app/PhoneAgent`、`ios-app/PhoneAgentTests`、`ios-app/PhoneAgentUITests`、`coredevice/swift`、`coredevice/rust/src`、`devices/esp32/shared`、`devices/esp32/tests`。不要默认递归读取 `.build/`、`ios-app/Vendor/`、`coredevice/rust/vendor/` 或下载的 `managed_components/`；当问题涉及相应实现、上游兼容或历史证据时再按需查看。许可证与来源清单保留。

验证范围：

- 默认执行与改动影响范围相匹配的最小充分回归。先检查实际调用链和共享状态，选择能覆盖本次正常流程、目标故障与合理边界的测试类或用例；不能仅因测试在同一 target 中、脚本方便或“更保险”就运行整套测试。
- App 优先通过 `xcodebuild -only-testing:PhoneAgentTests/<测试类>` 或 `-only-testing:PhoneAgentTests/<测试类>/<测试方法>` 选择相关回归；界面交互问题按需选择对应的 `PhoneAgentUITests` 用例。局部界面改动不默认扩展到模型认证、Python、USB、Muse 等无关域。
- Muse 与远程通信测试统一存放在 `ios-app/RemoteTests`，UI 用例位于其 `UI` 子目录，使用独立的 `PhoneAgentRemote` scheme。仅在用户明确要求执行该域测试时运行；普通任务、核心全量回归和 `RUN_UI_TESTS=1` 都不能自动附带执行。新增用例放入对应域目录，`TestSupport` 只放共享夹具，不放测试类；工程生成器会检查明显错放的分支测试。需要核对拆分或工程配置时，优先检查测试清单和编译，不执行分支业务用例。
- 发现共享契约或状态影响其他模块、相关测试失败暴露更广影响，或仍有具体风险未被覆盖时，再逐步扩大到相关域，并说明扩大范围的依据。全量回归用于影响范围无法合理限定的改动，或用户、合入与发布要求明确指定的场景，不作为每次小改动的默认步骤。
- 相关检查通过后，没有新增改动、失败或未解决的问题，不继续扩大或重复验证。仅文档、注释等不影响运行行为的修改，检查内容和差异即可，不运行 App 测试或构建。
- 报告实际执行范围、结果和未覆盖的关键边界；不能用测试数量替代验证结论，也不能把失败用例单独复跑通过表述为整套测试一次通过。

测试资产分类与准入：

- 区分核心必需、专项长期和修改临时测试。不能因为用例已在 `PhoneAgentTests`、曾用于修复问题或涉及某种异常，就认定为核心；已有未分类用例按域逐项审查，不默认全部保留为核心基线。
- 核心必需测试保护当前生产主链的明确契约，例如基本发送与完整保存、会话和授权隔离、停止生效、未知结果不重放、权威数据不被覆盖。每项须说明实际生产入口、失败后果和现有覆盖缺口；测试未被生产调用的旧接口不能代表当前链路的覆盖。核心必需也不意味着每次修改全部执行，仍按影响范围选择。
- 专项长期测试保护仍受支持的可选业务、兼容迁移、特定协议、展示细节或性能边界，按对应域管理和按需执行，不混入通用核心基线。非核心不等于临时或可直接删除；尚受支持的数据迁移和安全边界不能仅为减少数量而丢弃。
- 修改临时测试用于一次性复现、排查、实验或本机验证，默认放在 Git 忽略的 `.build/validation/`，不加入正式测试 target、scheme 或默认脚本。收尾时移除为验证加入的临时生产代码、开关和执行入口，本地证据继续按忽略规则保存；不能把临时验证直接累积成长期开销。
- 新增长期用例前，先检查能否扩展现有断言、表驱动输入或复用已有集成场景。只有存在独立、稳定且可重复验证的生产契约缺口时才新增，并明确归属核心还是专项。临时用例转长期同样经过此判断，不因“这次失败过”自动转正。
- 同一契约的重复场景优先合并；单元与集成两层同时保留时说明各自不可替代的边界。不为每次修改机械增加一个回归方法，也不以方法数下降冒充覆盖和耗时优化。固定旧文案、内部调用次数、文件布局和墙钟耗时，只有本身属于受支持契约时才作为长期断言。
- 每域审查列出用例标识、分类、保留或合并依据及淘汰条件。修改收尾说明长期用例的净增减和新增契约，不复制完整运行日志或建立逐次工作记录。合并、移域和删除覆盖分开处理，未经本次任务授权不顺带批量删除。

会话与存储域的逐项分类和整合建议见 [测试边界](docs/testing/SESSION-STORAGE.md)。清单中的分类不代表测试 target 已经完成分域。全仓剩余测试职责与执行入口见 [测试保留边界](docs/testing/NONESSENTIAL-CANDIDATES.md)，专项长期测试不等于可直接删除。

验证入口与必须保留的覆盖：

- 修改沙盒路径校验、附件归属或命令工作目录逻辑前，先读 `docs/agent/COMMAND-TOOLS.md` 的路径别名约束。不能用 `/var` 与 `/private/var` 等路径字符串是否相等判断目录身份；已有目录按文件系统身份验证，归属与符号链接限制另行保留。回归须覆盖真实路径别名，不能只依赖模拟器容器路径。

- USB 输入协议/停止释放：`CC=clang bash devices/esp32/tools/test_usb.sh`（仅回环网络）。
- App 核心测试入口：`bash ios-app/scripts/test_core.sh <隔离模拟器 UDID> [测试类[/测试方法] ...]`；不指定类或方法时运行核心 target 全量，不包含 Muse 与远程通信。加 `RUN_UI_TESTS=1` 只附加核心域 UI 用例。
- Muse 与远程通信显式入口：`bash ios-app/scripts/test_remote.sh <隔离模拟器 UDID> [测试类[/测试方法] ...]`；加 `RUN_UI_TESTS=1` 只附加该域 UI 用例。不能通过默认 scheme 或扩大核心 target 的选择范围代替显式选择此入口或 `PhoneAgentRemote` scheme。
- App 代码、资源或应用 target 构建配置变更的最终无签名 iPhoneOS build：参见 `ios-app/README.md`；仅测试源码、测试 target/scheme 或测试脚本变更，按需验证测试清单、编译和相关用例，不因此构建 iPhoneOS App。
- 命令运行时 FD 泄漏压力测试仅在明确选择相应方法并设置 `RUN_COMMAND_STRESS_TESTS=1` 时执行，不随普通命令回归附带运行。CoreDevice Rust 上游兼容套件仅通过 `tools/test_coredevice_rust.sh --upstream` 显式选择；链路脚本只选择实际 fixture ABI 与 relay 用例。
- 核心协议、单次授权、会话隔离、未知结果、不重放、checkpoint 迁移和停止释放测试始终保留在默认 target；涉及相应逻辑时必须覆盖相关正常与异常路径。保留覆盖不等于每次全部运行，也不能为缩短验证删除这些覆盖。

固件构建和验证入口见 `devices/esp32/README.md`，跨语言链路回归为 `bash tools/test_coredevice_chain.sh`。

# 本机日志排查

- 用户要求排查运行故障时，优先通过系统日志服务、CLI 和已有日志文件自行提取证据。Computer Use/AX 仅在原生路径不可用时兜底。不默认要求用户复制日志、截图或点击重连。Muse 日志入口与只读提取步骤见 `docs/muse-remote/DIAGNOSTICS.md`。
- 普通构建用 `xcodebuild`，读取已有 `.xcresult` 测试日志用 `xcrun xcresulttool`，提取真机会话文件用 `xcrun devicectl`。这些操作均无需连接 Xcode MCP。
- 确需读取 Xcode 窗口的实时控制台时，首次查询先复用当前会话的 Xcode MCP 连接，尚无连接时再启动 `mcpbridge`。后续查找窗口、读取日志、轮询和重试都沿用同一条连接，只有连接断开才重建。整轮排查结束后再关闭本轮建立的连接，避免每次查询都触发授权提示并累积 Agent Activity 记录。[Apple 外部 Agent 接入说明](https://developer.apple.com/documentation/xcode/giving-external-agents-access-to-xcode)
- 通过 `xcrun devicectl` 拉取真机 App 容器（`--domain-type appDataContainer`）数据时，严禁整包拷贝整个容器，也不默认递归扫描 `Documents/sessions` 下的附件目录。优先单文件拉取 `Documents/state.json` 定位最新会话目录（或使用 `devicectl device info files --subdirectory Documents/sessions --no-recurse --sort-by "Modification date"` 仅列顶层目录），再用 `devicectl device copy from` 定向拷贝单个 `Documents/sessions/<会话目录>/history.jsonl` 以及按需拷贝 `Documents/background-execution-events.log` 等诊断文件到 `.build/validation/`；仅在确需核对画面时按 digest 定向拉取单张 `attachments/<digest>`。读取偏好或状态文件时严禁输出密钥、凭据等敏感字段，用后清理临时副本。
- 读取 Xcode 已有输出与触发设备动作分开：不得因此点击 Run/Stop/Pause、重新连接、调用工具、重新配对或清除日志；真机操作仍受用户当前授权约束。
- 优先过滤固定诊断阶段/错误码和哈希关联 ID，不读取或输出凭据、签名、请求正文或无关 console 内容。真实日志证据放在忽略的 `.build/validation/`，共享文档只写原因与结论。
- 日志缺失时先核对现有 Console 是否隐藏、过滤或缺少相应进程/版本的历史。只有自行可访问的路径确实不可用时才说明具体缺口，不将用户操作作为默认排查步骤。
