# Command tools

## Scope

Actell exposes `bash`, `read`, `edit`, and `write` to model runs without replacing AgentKit, ProviderKit, device control, or the run lifecycle. Each conversation owns a persistent scratch directory at `Documents/workspaces/YYYY-MM-DD_<conversation UUID>/`, alongside the separate `Documents/sessions/` history tree. The directory name reuses the conversation's existing session directory name, so continuing a conversation or changing time zones does not rename its workspace. This is the default working directory, not an access boundary. File tools and commands accept absolute paths and parent traversal, and follow filesystem links under the App's platform permissions. They do not automatically import attachments or acquire document-picker grants. Deleting a conversation does not currently garbage-collect its workspace; retention cleanup needs a separate product decision.

On first access, a workspace from `Library/Application Support/AgentWorkspaces/<conversation UUID>/` is moved to the corresponding dated directory. If both locations already exist, access fails and both are preserved without merging or overwriting. In-memory conversations use isolated temporary storage.

`bash` is a compatibility **tool name**, not GNU Bash. Ordinary iOS apps cannot spawn a system Bash process. This implementation uses precompiled ios_system commands in the App process. Command text is passed directly to the runtime without a host command-name or option allowlist. Missing programs return the runtime's `command not found` diagnostic and exit code 127; invalid options and unsupported syntax are likewise reported by the runtime.

`command` and `printf` are not bundled. Use `echo` for simple text, or embedded Python for formatting and multi-step logic. Submit independent native commands in separate tool calls rather than joining them with semicolons.

The bundled core, files, text, shell and curl modules supply the command runtime. App-owned `python3` and `python` command entries use one embedded CPython with preinstalled Pillow and NumPy; they accept scripts, `-c`, `-m`, arguments and standard streams through the same `bash` tool. No separate Python Agent tool is registered. Tool descriptions do not enumerate available commands or options; the model uses returned output, exit codes and errors to choose its next action. Pipes, redirects, quoting, expansion and shell compatibility follow ios_system's behavior; arbitrary GNU Bash syntax is not promised. Further interpreters or network/archive modules require separate dependencies. See [Python behavior and limits](PYTHON-RUNTIME.md).

Each invocation starts in the selected workspace directory. Working-directory changes, aliases and environment changes are not a persistent terminal session; use `workdir` on later invocations. The bridge restores the App's process working directory and resets its library-local environment after execution. The host does not set a mini-root or impose a workspace path boundary. Native commands and `read`/`edit`/`write` use the App's filesystem permissions. Relative paths start in the conversation working directory; absolute paths, `~`, parent traversal and symbolic links are supported. Model instructions require staying within the user's authorized task and avoiding credentials and unrelated files.

Explicitly sent attachments include an `attachment_files` manifest in model context. Its `file_path` values are relative to the conversation's initial working directory, with names, MIME types, byte counts and image dimensions. They resolve to the stored originals, including AgentKit-owned images, without copying files or exposing an absolute sandbox prefix. File and command tools can read those paths; Python can open an image directly. Preserve originals and write derived files into the workspace. When overriding `workdir`, resolve the attachment path from the initial workspace first. If the workspace is unavailable, existing text/image input still works and file tools retain their existing degradation behavior.

Across conversations, `~/` addresses the current app data container and `bundle:/` addresses the installed app bundle. The file tools and the `bash` tool's `workdir` resolve both references. To run a bundled script, use its skill directory as `workdir` and pass the relative script path to the command.

User image inputs sent to the model use JPEG. Only images exceeding the inference pixel threshold are downscaled; smaller images retain their dimensions, and already-small JPEGs reuse their original bytes. Format conversion and scaling do not change the stored original or its relative file reference.

`curl` uses the same command lane, streams, authorization and cancellation rules
as file commands. It can transfer data over the protocols reported by
`curl --version`; the host does not impose a destination allowlist. HTTPS uses
OpenSSL with a bundled Mozilla CA file supplied through the invocation-local
`CURL_CA_BUNDLE` default. Certificate and hostname verification remain enabled.
The CA file is independent of the iOS trust store and updates with the App;
explicit curl trust options or command-local environment overrides still apply.
The default does not change the App process environment or Python's trust store.
Dependency and CA provenance are in [THIRD_PARTY](../../THIRD_PARTY.md#ios_system-command-runtime).

## Working-directory identity and path aliases

Darwin can expose the same directory through `/var/...` and `/private/var/...`,
or `/tmp` and its resolved target. `FileManager.currentDirectoryPath`, URL
resolution and `NSString.resolvingSymlinksInPath` need not produce identical
strings, even after a successful directory change. Do not use string equality
between these representations to decide whether a command may run. After
`ios_setDirectoryURL`, the bridge checks that `stat(".")` and `stat` of the
requested directory identify the same device and inode, and that the target is
a directory. A failed check must prevent dispatch and preserve process-directory
restoration; it must not silently fall back to `/` or another conversation.

The same class of alias mismatch also affects attachment ownership validation;
see [conversation storage](../CONVERSATION-STORAGE.md). For containment checks,
resolve an existing trusted parent before inspecting children, and retain the
component, ownership and symbolic-link checks. Comparing an unresolved or
nonexistent child against a differently resolved parent is not a safe substitute.
Directory identity checks do not establish ownership or containment.

Regression coverage must exercise an actual alias outside the simulator's usual
`/Users/...` container paths, verify relative writes reach the requested directory,
reject missing and non-directory targets before execution, and check restoration
of the App's original directory. Keep coverage of omitted `workdir` using the
conversation workspace. Simulator success alone does not establish physical-device
path behavior; device acceptance must check the default conversation workspace
without overriding `workdir` to `/`.

## Reference contract and intentional differences

Reference: [DeepSeek Harness 0.2.2-rc.1 tool trace](https://phistory.cc/?view=trace&agent=dsh&version=0.2.2-rc.1), default variant. Only the public tool schema/semantics were used as a design reference; no system prompt was copied.

| Tool | Required | Optional |
| --- | --- | --- |
| bash | description, command | workdir, timeoutMs |
| read | file_path | description, offset, limit |
| edit | file_path, old_string, new_string | description, replace_all |
| write | file_path, content | description |

`read` uses one-based line offsets and numbered UTF-8 text, with bounded output. `edit` performs exact literal matching: a nonempty old string and exactly one match are required unless `replace_all` is true. Missing or ambiguous matches leave the file unchanged. `write` creates or atomically replaces a text file; per-file limits bound text processing and output. Results are JSON text, including relevant truncation/output metadata. Read pages never split a logical line; an individual line exceeding the output budget fails explicitly rather than silently skipping its tail. Unknown fields are ignored. Recognized fields retain their type, range, and path validation. File operations accept an optional public `description` for the tool card title.

Original DSH `sandbox_permissions`, `danger-full-access`, and `justification` escalation are not implemented. Original timeout-to-background-job behavior is also not implemented. There is no background job identifier, job_output/job_kill surface, or promise of continued execution after iOS suspends the app.

## Architecture and authorization

- `ExecutionTool` adapts AgentKit descriptors and invokes host lifecycle checks.
- `FileWorkspace` resolves paths from the selected working directory and owns bounded UTF-8 text operations and atomic replacement. Parent paths, absolute paths and links are allowed. Nonregular files are rejected by the text tools; there is no aggregate working-directory quota.
- `CommandKit` checks only the command transport envelope (nonempty text, no NUL bytes, bounded UTF-8 length) and supplies a serialized ios_system bridge with bounded output capture. The bridge must be the sole owner of ios_system in this App; its lock cannot protect unrelated direct callers. A process-wide workspace lane also serializes reads and writes with native commands, including time spent awaiting an authorization decision. This can delay tools in another conversation. Workspaces must have no external concurrent writers.
- `AgentViewModel` registers the four tools independently of the run mode. The default authorization policy is likewise independent of run mode and device backend.
- `bash`, `edit`, `write` and device mutations use the same `ToolAuthorizationPolicy` decision entry point. Its production default is `fullAccess`, which allows all valid calls without a confirmation prompt. The name `automatic` is reserved for a future LLM-assisted approval policy and is not currently implemented. The asynchronous evaluator can be replaced with a model-assisted decision or explicit confirmation policy; no settings selector is currently exposed. Every allowed effect still gets a durable one-use authorization record. Arbitrary commands are treated as potentially mutating rather than falsely labeled read-only.
- The run lifecycle persists prepare/approval/dispatch/acknowledgment for commands and file mutations. AgentKit claims every tool call durably and recovery does not replay interrupted effects. A cancellation after a successful atomic file commit does not erase that completed result. An interrupted native command may have partial effects and is recorded as unknown rather than retried.
- Invocation cancellation/fence checks occur before effects, including after queued shell work is admitted. In-process C cancellation is cooperative: a timeout requests interruption and waits for the command to exit before releasing shared state. This is not a hard wall-clock timeout. A noncooperative native command can delay cancellation; validate this on-device before production use.
- Python runs on a dedicated OS thread and never receives `pthread_cancel`. While a Python callback is active, the watchdog requests cooperative cancellation instead of killing ios_system's command thread. Pure Python execution checks cancellation through tracing; long native extension operations and blocking IO can delay it. The execution lane and command streams remain owned until Python returns. The interpreter and module cache persist between calls; fresh globals and restored streams/argv/path are not process isolation. Generic Python has the App's permissions, just as other commands; it is not a malicious-code sandbox.

Workspace text returned by tools is sent to the configured model provider as conversation context. Do not store credentials in workspaces or place them in shell arguments. Upstream native diagnostic logging may include command strings. Per-file text limits belong to `FileWorkspace` operations; native commands are not covered by those limits. Output capture remains bounded and drained while native commands run.

## Dependency and build

Use the pinned ios_system core, files, text, shell and curl modules plus curl's libssh2/OpenSSL dependencies rather than upstream's all-inclusive package product. The local package records upstream release URLs and checksums. `THIRD_PARTY` retains the pinned upstream command dictionaries and license. Before package resolution, run `python3 ios-app/scripts/prepare_python_runtime.py` to validate and install the locked Python binary target locally. After resolving artifacts, regenerate the App registry with `python3 ios-app/scripts/generate_command_dictionary.py`. It registers upstream aliases and exported command entry points present in both device and simulator binaries, correcting framework ownership from actual symbols, plus the App-owned Python command adapter. This is the runtime's symbol registry, not a host execution allowlist or a model-facing command inventory. Adding modules requires updating the generator's module inputs and preserving their notices.

Regenerate the checked-in project with:

```sh
python3 ios-app/scripts/generate_xcode_project.py
```

Then follow the existing App build/test instructions. The ios_system binary slicing, dynamic command lookup, simulator architecture and runtime symbol loading must be validated in Xcode. A valid package manifest or generated project does not establish that native linking succeeds.

## Acceptance matrix

1. Resolve the pinned artifacts and verify checksums; build unsigned iPhoneOS and supported simulator targets.
2. Run file tests: Unicode, empty/trailing-newline text, pagination, exact/ambiguous edits, overwrite atomicity, per-file limits, absolute/parent paths, link access and nonregular-file rejection.
3. Run envelope and native tests: working directories, file commands, full native options, pipelines, redirects, output truncation and command-not-found exit 127. Check exit 1 for no grep match separately from execution errors.
4. Default policy: commands, writes, edits and device effects proceed without UI confirmation. Inject a denial: no dispatch. Under an explicit confirmation policy, approval allows exactly one invocation and expiry prevents effects.
5. Stop while awaiting an asynchronous policy decision or explicit confirmation, queued, reading, and executing native code; check output is drained and no native runtime overlap occurs.
6. Background, lock, foreground and resume; verify lifecycle behavior without promising unsupported continuous background execution.
7. Relaunch after an interrupted write and after a completed write: do not replay; verify file contents and durable tool outcome.
8. Two conversations: no starting-directory, alias or environment leakage. Verify absolute and parent paths can intentionally access another directory through file tools and command `workdir`/`cd`.

This is a noninteractive command runtime, not a complete terminal product. Terminal UI, external folder grants, background-job management, full GNU Bash and unbundled interpreters/network modules are outside its scope.
