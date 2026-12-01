# 原生插件与 Hooks

原生 Swift 插件随 App 编译，可以按需订阅会话和回合中的事件。例如，记忆插件可以在用户提交输入时补充相关记忆，在上下文压缩完成后读取摘要。

## 注册插件

实现 `AgentPlugin`，把实例加入 App 的 `PhoneAgentRuntime.builtInPlugins`。独立使用 AgentKit 时，把同一个 `AgentPluginHost(plugins: …)` 传给服务相关会话的 `AgentRuntime`。运行器可以随模型配置重建，插件状态和会话生命周期由共享宿主持有。每个插件自行管理其服务、数据和依赖。

```swift
import Foundation
import AgentKit

struct RecallPlugin: AgentPlugin {
    let recall: @Sendable (UUID, String) async -> String?

    func registerHooks(in hooks: inout AgentHooks) {
        hooks.userPromptSubmit.register { context, prompt in
            await recall(context.sessionID, prompt)
        }
    }
}
```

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

返回文本的处理器可以用 `nil` 表示无需补充。模型上下文保留非空反馈及来源，聊天记录继续展示原始用户消息、助手输出和工具结果。多个处理器的反馈按注册顺序合并。压缩指令只作用于当次压缩，原生服务可以返回仅供其重放的不透明内容，此时 `PostCompact.summary` 为 `nil`。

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
