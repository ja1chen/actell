# 原生插件与 Hooks

原生 Swift 插件随 App 编译。插件可以提供 Skill、订阅生命周期 Hook、注册模型可调用的 Tool，按功能选择所需入口。

## 注册插件

每个内置插件放在 `ios-app/PhoneAgent/Plugins/Builtin/<插件 ID>/`，实现 `AgentPlugin` 并提供自己的 ID、名称和简介。在 `Storage/PluginStore.swift` 的 `builtIn` 列表中注册实例。用户从「设置 → 扩展 → 插件」分别启用。内置插件初始关闭，开关保存在设备上。每轮开始时固定本轮的技能、工具和处理器，切换开关从新回合生效。持续开启的插件在同一会话中沿用已打开的生命周期。

| 注册入口 | 宿主行为 |
| --- | --- |
| `skillDirectories` | 读取各资源目录的 `SKILL.md`，把名称和说明加入技能目录。模型可以用 `load_skill` 加载正文，用 `read` 读取引用。 |
| `registerHooks(in:)` | 在对应事件调用已注册的处理器。 |
| `tools` | 将每个 `AgentTool` 的名称、用途说明和参数 Schema 发送给支持工具的模型。模型选择调用时，交给同一实例执行。 |

工具的 `descriptor.effect` 声明只读、本地修改或设备修改。App 对有副作用的插件工具使用当前回合的宿主授权和执行记录。工具同名时宿主工具优先，再按插件安装顺序选择。Skill 同名时依次选择内置技能、已启用的本地技能和已启用的插件技能。明确按名称加载时仍可回退到停用的本地技能副本。

```swift
import AgentKit
import Foundation

struct ReferencePlugin: AgentPlugin {
    let skillDirectories: [URL]
    let tools: [any AgentTool]

    func registerHooks(in hooks: inout AgentHooks) {
        hooks.userPromptSubmit.register { context, _ in
            if context.availableTools.contains("lookup_reference") {
                await context.addTurnInstructions("Use lookup_reference for questions about the reference library.")
            }
            return nil
        }
    }
}
```

宿主可以把包含 `SKILL.md` 的目录和实现 `lookup_reference` 的工具传给上例。随插件交付的技能放在插件自己的资源目录里，让插件开关控制其发现与加载。独立使用 AgentKit 时，将 `AgentPluginHost(plugins: …)` 传给服务同一组会话的运行器。AgentKit 分发工具和事件，Skill 的解析、展示与加载由宿主负责。

处理器按插件列表和注册顺序执行。同一事件会等待所有匹配的处理器返回，各会话可以并发运行。需要筛选事件时，向 `register(matching:)` 提供 Swift 谓词，例如按工具名匹配 `{ _, call in call.name == "write" }`。有共享可变状态的插件可以使用 actor。每个处理器收到当前会话 ID，回合内还会收到回合 ID。

## App 已接入的事件

| 事件 | 触发时机与输入 | 处理器返回值 |
| --- | --- | --- |
| `SessionStart` | 主会话创建或首次参与执行。有模型历史时为 `resume`，新会话为 `startup`。同一宿主内续聊沿用已打开的会话 | 可选的会话上下文 |
| `SessionEnd` | 宿主显式关闭已打开的会话，或 App 成功删除该会话。输入为 `closed` 或 `deleted` | 无 |
| `UserPromptSubmit` | 主回合提交给模型之前。输入为用户提交的文本，附件展开属于模型输入 | 可选的补充上下文 |
| `PreToolUse` | 单个工具调用取得执行权之前。输入含工具名、调用 ID 和参数 | `.proceed` 或 `.deny(reason:)`。任一否决即跳过该调用，原因作为工具结果返回给模型 |
| `PermissionRequest` | 宿主策略要求用户确认时。输入含工具名、调用 ID、参数和操作说明 | `.useHost`、`.allow` 或 `.deny`。有否决则拒绝，否则有允许则放行，其余沿用宿主确认流程 |
| `PostToolUse` | 工具成功返回且结果已写入会话后。输入为原调用及结果，包含已确认的迟到结果 | 可选的补充上下文，在本批工具调用均已关闭后交给模型 |
| `PreCompact` | 开始一次压缩尝试。宿主手动压缩为 `manual`，回合内自动压缩为 `auto` | 可选的压缩指令，传给原生压缩或摘要模型 |
| `PostCompact` | 新上下文窗口已成功提交。输入含触发原因、压缩方式、前后版本和 token 估计，通用摘要还提供摘要文本 | 无 |
| `Stop` | 主 Agent 准备结束本次响应，输入含最后答复和续跑状态。用户取消、模型错误各自走已有终止流程 | 可返回后续指令，让模型在同一回合继续 |

返回文本的处理器可以用 `nil` 表示无需补充。模型上下文保留非空反馈及来源，聊天记录继续展示原始用户消息、助手输出和工具结果。多个处理器的反馈按注册顺序合并。提交处理器可调用 `context.addTurnInstructions(_:)` 为本轮的所有模型请求追加指引。这类指引随回合结束失效。压缩指令只作用于当次压缩，原生服务可以返回仅供其重放的不透明内容，此时 `PostCompact.summary` 为 `nil`。

## 为子代理预留的事件

App 当前只启动主回合。`SubagentStart` 和 `SubagentStop` 已接入 AgentKit 的 `startSubagentTurn(in:origin:input:turnID:)`，仓库中只有包测试调用这个入口。宿主使用它委派任务时，需要准备独立的子会话存储，并提供父会话 ID、父回合 ID 和代理类型。

| 事件 | 委派入口的触发时机 | 处理器返回值 |
| --- | --- | --- |
| `SubagentStart` | 子代理开始处理委派文本时 | 可选的子代理上下文 |
| `SubagentStop` | 子代理准备结束响应时，输入含最后答复和续跑状态 | 可返回给子代理的后续指令 |

## 生命周期边界

- 读取历史、切换聊天页和进入后台都可以独立于执行发生。首次发送或显式启动执行才激活会话。删除会话的通知发生在删除成功之后。进程被系统强制结束时，iOS 无法保证投递结束事件。
- 工具的执行权、实际授权和执行结果分别由运行器及宿主提交。宿主已作出的允许或拒绝直接生效。插件处理确认请求时仍使用原有的一次性授权记录和取消校验。恢复历史中的未决工具调用只关闭记录。
- 结束处理器可以检查 `stopHookActive`，在要求的工作完成后返回 `nil`。受信任工具明确结束回合时，处理器仍收到 `finishedByTool`，该回合按工具的终态完成。

## 记忆插件

记忆在此设备的会话之间共享。启用后，`Stop.afterCommit` 在主回合成功保存时将整理工作排入队列。它使用本轮选定的模型另发一次无工具请求，输入是用户提交的文本、最终答复和已有主题摘要。模型提炼长期偏好、事实和修正，普通对话可以返回空更新。附件原始内容和工具轨迹不直接加入整理请求。离线演示不发起整理请求。

每个主题占用 `Documents/memories/entries/` 下的一个 Markdown 文件，保存标题、摘要和明细。同一主题的修正更新原文件。`Documents/memories/MEMORY.md` 列出主题摘要并链接到明细。插件按完成回合的入队顺序整理，原子替换每个文件，索引可从明细重建。

有可用记忆时，`UserPromptSubmit` 只在支持 `read` 的回合提供索引路径和读取规则。模型遇到依赖历史偏好或决定的问题，可以先读索引，再读相关明细。写入由插件负责，记忆模块无需注册专用 Skill 或 Tool。关闭插件后，新回合停止生成记忆和提供读取指引。已保存的文件和此前在聊天中读出的内容会保留。整理在 App 进程内异步执行，模型请求失败或进程退出时，本次整理可能未完成，已结束的聊天仍可正常使用。
