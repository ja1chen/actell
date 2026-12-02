# iPhone Use · Phone Agent · Actell

English | [简体中文](README.zh-CN.md)

**An early technical prototype built through vibe coding.** Actell explores an iPhone agent that captures the screen and sends touch input through CoreDevice. VPN loopback is the default route; ESP32 USB NCM (Network Control Model) is optional. Long-running background operation and production readiness are not guaranteed.

https://github.com/user-attachments/assets/2aefc1a7-bdf1-42e7-83b9-51bd879256c8

## Capabilities

- Runs can use file tools (`read`, `edit`, `write`) and bundled `ios_system` commands through a tool named `bash`, not GNU Bash. `python3` and `python` use embedded CPython with preinstalled Pillow and NumPy. `curl` supports network transfers. Tool effects are automatically authorized by the host; commands and file mutations do not prompt for confirmation. Each conversation has its own starting workspace; file tools and commands can also access other paths allowed by the App's sandbox. See [scope and integration](docs/agent/COMMAND-TOOLS.md).
- Conversations with configurable providers and models, streaming replies, readable reasoning supplied by providers, attachments and [local text skills](docs/agent/SKILLS.md). Skills can be imported or created through conversation with the built-in Skill Creator; the App discovers them from `Documents/skills/`. AgentKit preserves complete session history and manages a separate model context with budgeted compaction.
- Native plugins can provide agents, skills, hooks and tools. Enable Memory or Personal Assistant in Settings → Extensions → Plugins. Open the pinned Personal Assistant conversation at the top of the conversation list to assign work and collect replies. [Native plugins](docs/agent/HOOKS.md)
- Screenshot, tap, drag and wait tools. Tool calls run in order; uncertain inputs are never automatically replayed. Ordinary chat does not require a device connection.
- Local model tasks can read screenshots, accessibility content, or both. Automatic mode lets the model choose on each observation; the default is screenshots. Selected content is sent to the model provider, and accessibility content may include off-screen text. Every mode supports taps and drags; accessibility-only input uses logical points within the reported display bounds. The experimental accessibility reader is limited to a verified system build and does not use XCTest Runner; [scope and limitations](coredevice/docs/ACCESSIBILITY.md).
- VPN and NCM share an App-owned system pairing identity and CoreDevice backend. Controlled device tests have demonstrated screenshots and actual taps; complete tasks, drag and long-running background operation need separate acceptance.
- Optional audio, picture-in-picture and location background sources. New installations enable audio and residency; location and standby Live Activities start off. Saved choices remain effective, and system execution limits still apply.
- An optional [Muse companion interface](docs/muse-remote/README.md), with per-device permissions and a separate execution runtime. A general MCP service remains future work.

## Setup

Use **Xcode 27 and iOS 27 or later**. Physical installation requires your own valid signing configuration. Configure a compatible provider and credentials for model tasks; screenshots and explicitly sent attachments are sent to that provider.

1. Enable Developer Mode and local network access. Complete the App's pairing flow in the system UI.
2. Prepare a matching Personalized Developer Disk Image, usually through Xcode. The backend checks availability; it does not download, personalize or mount images.
3. In Settings → Phone Control, select the connection route and open Connection & Validation:
   - [VPN loopback](coredevice/docs/LOCALDEVVPN.md), the default: enable an external VPN with local packet reinjection. Default interface/peer addresses are `10.7.1.1` / `10.7.0.1`; match your VPN configuration. The App does not manage the VPN. Use Wi-Fi when connecting; cellular operation and network switching have separate limitations.
   - [ESP32 NCM](devices/esp32/README.md): connect an ESP32-S3 with the current firmware through its native USB data port. Check the [hardware conditions](devices/esp32/docs/HARDWARE.md).
4. Add a provider, select a model and create a conversation. Control tools check connection and authorization when invoked; the route cannot change during execution.

VPN apps with built-in loopback can share the same connection with regular proxy traffic. Compatibility has been tested with LocalDevVPN, Shadowrocket and Clash; interface addresses and required settings vary. See the [route guide](coredevice/docs/LOCALDEVVPN.md).

## Build and test

Install Xcode’s Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) and Rust with the `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets. The backend uses a locked dependency graph; set `COREDEVICE_CARGO_OFFLINE=1` when the cache is complete. Xcode builds the corresponding Rust library automatically. See [App build instructions](ios-app/README.md) for signing overrides and dependency setup.

```sh
python3 ios-app/scripts/prepare_python_runtime.py
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project ios-app/PhoneAgent.xcodeproj -scheme PhoneAgent \
  -destination 'generic/platform=iOS' -derivedDataPath .build/DeviceBuild \
  -clonedSourcePackagesDirPath .build/SourcePackages CODE_SIGNING_ALLOWED=NO build

# Optional ESP32 route; ESP-IDF 5.5.5 must be installed. Does not flash.
bash devices/esp32/tools/build.sh ncm

# Independent model and runtime package tests
swift test --package-path ios-app/ProviderKit
swift test --package-path ios-app/AgentKit

# Loopback protocol tests and isolated simulator tests
CC=clang bash devices/esp32/tools/test_usb.sh
SIMULATOR_ADHOC_SIGN=1 bash ios-app/scripts/test_core.sh <isolated-simulator-UDID>
```

Pass test classes or `Class/testMethod` after the simulator ID to run only related core tests. Muse and remote communication tests are excluded from the default `PhoneAgent` scheme and core test command. Run them only when explicitly requested with `bash ios-app/scripts/test_remote.sh <isolated-simulator-UDID>`, using the separate `PhoneAgentRemote` scheme. `RUN_UI_TESTS=1` adds UI tests only for the selected domain.

Provider continuation is capability-specific: supported Responses services can use an explicit stored response chain; ChatGPT subscription HTTP inference sends the effective context window with each request, including a summary and retained items after compaction. It does not resend the entire JSONL history. Native compact is enabled only for supported OpenAI Responses configurations; other providers use tool-free summary compaction. See [AgentKit](ios-app/AgentKit/README.md) and [ProviderKit](ios-app/ProviderKit/README.md) for responsibilities and limits.

Firmware outputs are in `.build/esp32-<mode>/`. App tests use synthetic providers and temporary storage; they do not replace device acceptance. Add `RUN_UI_TESTS=1` to include UI tests. Core protocol, authorization, isolation, unknown-result, migration and stop/release coverage stays in the default target.

## Repository

| Path | Purpose |
| --- | --- |
| `ios-app/` | App, tests, resources and project generation |
| `ios-app/AgentKit/` | App-owned runtime, durable session transactions and context management |
| `ios-app/ProviderKit/` | Model protocol contracts, streaming adapters and explicit provider capabilities |
| `ios-app/CommandKit/` | App-embedded command runtime bridge and bounded output capture |
| `coredevice/` | App-side Swift/Rust backend |
| `devices/esp32/` | Firmware, configurations, shared platform modules and tests |
| `tools/` | Backend and cross-module build/test tools |
| `docs/` | Current behavior, constraints and diagnostics |

## Dependencies and sources

| Project | Current usage |
| --- | --- |
| [MacPaw/OpenAI](https://github.com/MacPaw/OpenAI) | Remote Swift Package dependency used by ProviderKit for model protocol encoding and decoding |
| [MarkdownUI](https://github.com/gonzalezreal/swift-markdown-ui) | Swift Package dependency for Markdown message rendering |
| [ios_system](https://github.com/holzschu/ios_system/tree/v3.0.6) | Pinned binary Swift Package dependencies for the embedded command runtime: core, files, text, shell and curl XCFrameworks with curl's TLS/SSH dependencies, integrated through the App-owned `CommandKit` package; see [licenses and provenance](THIRD_PARTY.md#ios_system-command-runtime) |
| [Python-Apple-support](https://github.com/beeware/Python-Apple-support), [Pillow](https://github.com/python-pillow/Pillow), [NumPy](https://github.com/numpy/numpy) | Embedded CPython and preinstalled image/array packages for `python3` commands; prepare locked device/simulator artifacts before resolving the Xcode project. See [runtime and limits](docs/agent/PYTHON-RUNTIME.md) and [sources](THIRD_PARTY.md#embedded-python) |
| [idevice](https://github.com/jkcoxson/idevice) / [Device Hub](https://github.com/JaviSoto/device-hub-ios) | Reuses the patched idevice source and PNG validator pinned by Device Hub, with local adaptations; does not integrate the entire Device Hub app |
| [ESP-IDF](https://github.com/espressif/esp-idf/tree/v5.5.5), [esp_tinyusb](https://github.com/espressif/esp-usb), [TinyUSB](https://github.com/hathach/tinyusb) | ESP32 firmware toolchain and USB components; pinned to ESP-IDF 5.5.5, esp_tinyusb 2.2.0, and TinyUSB 0.21.0~2 |
| [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) | Protocol schema reference and selective translation; not a Python service running on the phone or ESP32 |
| [ipb](https://github.com/ipbtools/ipb) | Reference for the raw accessibility protocol, keyed archives and native snapshot interpretation; see [license and revision](THIRD_PARTY.md) |
| [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) | Verified external VPN loopback implementation; its Network Extension implementation is not copied into this repository |

Pinned Swift packages are recorded in [Package.resolved](ios-app/PhoneAgent.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved); Rust dependencies are in [Cargo.toml](coredevice/rust/Cargo.toml) and [Cargo.lock](coredevice/rust/Cargo.lock). Firmware components are pinned by the [manifest](devices/esp32/firmware/main/idf_component.yml) and [lockfile](devices/esp32/firmware/dependencies.lock). See [licenses and provenance](THIRD_PARTY.md), [iOS notices](ios-app/Licenses/) and [reuse boundaries](coredevice/docs/REUSE.md) for attribution and local adaptations.

[Known limits and remaining work](docs/PROJECT-TODOS.md) · [CoreDevice compatibility](coredevice/docs/COMPATIBILITY.md) · [Background execution](docs/background-execution/IMPLEMENTATION.md) · [Stop and release](docs/CONTROL-SESSION-TEARDOWN.md)

## Muse companion

Enable Muse Gadget Service, choose Add Muse, then Connect Actell on Muse and approve the incoming request. Pairing creates independent credentials; screenshot, app-list and control permissions can be changed per device. The service remembers its switch setting; unfinished pairing closes on backgrounding, while an existing listener still depends on system execution availability.

Pair on trusted Wi-Fi: first-use trust does not prevent an active LAN attacker; later connections pin the certificate and authenticate each client. Physical pairing has been observed, while complete model tasks and long-running behavior need separate acceptance. The Gadget code lives in [muse-gadget-actell-mods](https://github.com/ja1chen/muse-gadget-actell-mods).

[Pairing](docs/muse-remote/COMPANION-PAIRING.md) · [Remote tools](docs/muse-remote/REMOTE-TOOLS.md) · [Diagnostics](docs/muse-remote/DIAGNOSTICS.md) · [Validation boundaries](docs/muse-remote/VALIDATION.md)
