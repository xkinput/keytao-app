# Windows IME engine server

Windows 默认使用独立的进程外引擎服务 `keytao-windows-ime-server.exe`（Pipe 模式），每个用户会话只运行一个实例。

相关 crate：`crates/keytao-ime-ipc`（协议与 framing）、`crates/keytao-windows-ime-server`（服务端）、`crates/keytao-windows-ime`（TSF DLL 客户端）、`crates/keytao-app-core/src/ime_status/windows_server.rs`（App 生命周期与部署 RPC）。

## 架构

```text
宿主进程 (TSF STA)                          keytao-windows-ime-server.exe (medium IL, 每用户每会话一个)
┌───────────────────────────────┐          ┌──────────────────────────────────────────────────┐
│ keytao_windows_ime.dll        │  named   │ 唯一 ImeRuntime（桌面与 AppContainer 共用 userdb） │
│  TSF / UI / theme / key_map   │  pipe    │ 每连接一个 ImeRuntimeSession                      │
│  ImeEngineBackend:            │◄────────►│ 云预测 provider / 语音听写管理 (keytao-voice.exe)  │
│   Pipe (默认) | InProc (回退) │ len+json │ deploy / reload / engine status / runtime_log    │
└───────────────────────────────┘          └──────────────────────────────────────────────────┘
```

- 每个用户会话只有一个进程打开 LevelDB `userdb`，避免多宿主进程并发争抢 `LOCK` 触发修复或损坏词库。
- 字典与引擎状态只在服务端加载一份，TSF DLL 仅保留 TSF 协议、主题解析与候选/语音窗口绘制。
- 服务端异常只影响服务进程本身，宿主进程保持存活并放行按键；升级安装时服务端可独立热替换，已加载的旧 DLL 通过 `N-1` 协议继续工作。
- 主题与 UI 设置（`ThemeResolver`）留在 DLL 内，不经 IPC。

## 启动、模式与生命周期

- **默认模式**：`EngineMode`（`crates/keytao-ime-ipc/src/engine_config.rs`）从 `HKCU\Software\KeyTao\Ime` 读取 `REG_DWORD` `EngineMode`。仅显式 DWORD `0` 启用进程内 `InProc`；缺失、`1` 或无效值均使用 `Pipe`。
- **自启与看门狗**：Windows App 启动时向 `HKCU\...\Run` 写入 `KeyTaoImeServer`，指向 `HKLM` `WindowsImeRuntimeDir` 下当前架构的 `keytao-windows-ime-server.exe`，按需隐藏控制台拉起，并由看门狗线程每 30 秒检测一次 pipe。
- **提权降权启动**：提权运行的 App 通过交互式 Shell（`GetShellWindow` → 同用户同会话进程 → `OpenProcessToken` / `DuplicateTokenEx(TokenPrimary)` → `CreateProcessWithTokenW`）拉起服务端，不继承管理员 token；获取失败时不回退到管理员 token。
- **DLL 不拉起服务端**：AppContainer 宿主子进程会继承沙箱 token，因此 TSF DLL 从不 spawn 服务端。
- **单实例热替换**：服务端以 `FILE_FLAG_FIRST_PIPE_INSTANCE` 创建 pipe。新版本启动遇已有实例时，验证同会话与安装树身份后以 `PROTOCOL_VERSION - 1` 握手并发送 `Shutdown`，在 3 秒内重试接管 pipe。

## Pipe 命名、ACL 与认证

- **Pipe 名**：`\\.\pipe\KeyTao.Ime.<UserSID>.<SessionId>.v1`。
- **SDDL**：`O:<UserSID>D:(A;;GRGW;;;<UserSID>)(A;;GRGW;;;S-1-15-2-1)S:(ML;;NW;;;LW)`。仅允许当前用户与 AppContainer（`S-1-15-2-1`），不含 `Everyone`、`Authenticated Users` 或 LPAC（`S-1-15-2-2`）。
- **服务端验客户端**（`handshake.rs`、`authorization.rs`）：完整读取首帧 `Hello` 后，通过 `ImpersonateNamedPipeClient` / `OpenThreadToken(TOKEN_QUERY, OpenAsSelf=TRUE)` 校验同用户 SID、同会话 `TokenSessionId` 与 `TokenIsAppContainer` 并立即恢复身份（恢复失败则终止进程），避免对受反作弊保护或高特权宿主调用 `OpenProcess`。所有客户端打开 pipe 均带 `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION`。认证、会话或协议版本拒绝返回同 `seq` 的 `HelloErr(reason)`。`Deploy`、`DeployPackages` 和 `Shutdown` 额外要求客户端进程映像位于已安装的 KeyTao 应用目录或 runtime 目录树内，部署请求另要求 `ClientRole::App` 且非 AppContainer。
- **客户端验服务端**（`engine_pipe.rs`）：通过 `GetNamedPipeServerProcessId` + `QueryFullProcessImageNameW` 要求服务端位于 KeyTao 安装目录树下；若 AppContainer 或受限宿主遇到 `ERROR_ACCESS_DENIED`，退回校验 pipe owner SID 等于当前用户 SID。

## 协议与超时

- **Framing**：`u32 LE` 长度前缀 + `serde_json` 载荷，单帧上限 `1 MiB`（`MAX_FRAME_SIZE`），与进程位数无关（x86/x64/ARM64X 通用）。
- **序号与版本**：每个请求携带单调 `seq: u64`，响应原样回传；序号不匹配时客户端丢弃并断开重连。当前 `PROTOCOL_VERSION = 6`，服务端接受 `N` 与 `N-1`（`6` 与 `5`），并保留 `Request::Unknown` / `Response::Unknown` 占位避免前向兼容断链。
- **错误语义**：`EngineError::Busy` / `NotReady` / `Unsupported` 与 IPC 超时/断开统一映射为 `None`，调用方放行按键、隐藏面板并在下次焦点或按键时后台重连。

主要请求与响应（`crates/keytao-ime-ipc/src/lib.rs`）：

| Request | Response | 用途 |
| --- | --- | --- |
| `Hello { protocol, client_build, role, is_appcontainer }` | `HelloOk` / `HelloErr` | 握手与版本协商 |
| `CreateSession` | `Handle { schema_id }` / `Err` | 建立每连接 `ImeRuntimeSession` |
| `ProcessKeys { keys }` / `ProcessEnter` | `Key(Option<KeyProcessResult>)` | 单键、修饰键成对事件与 Enter |
| `SelectCandidate { index }` / `ChangePage { backward }` / `Reset` / `GetState` | `State(Option<ImeState>)` | 候选操作、复位与状态查询 |
| `CandidateWordAction { index }` | `CandidateWordAction(Option<LuaActionRequest>)` | 候选词条快捷操作 |
| `SetInputPolicy { policy }` / `SetContextAsciiMode { enabled }` | `State(Option<ImeState>)` | 敏感上下文与临时英文上下文 |
| `SetEnglishMode { enabled }` | `English(Result<ImeState, String>)` | 语言栏中英切换 |
| `KeyLeftToApplication { keysym, mask }` / `MarkPredictionInUse` | `Ok` | 预测行交互同步（`KeyLeftToApplication` 要求协议 `>= 6`） |
| `ForgetHabitSuggestion { text }` | `State(Option<ImeState>)` | 遗忘当前习惯建议 |
| `VoiceToggle` / `VoiceCancel` / `VoicePoll { ack }` | `Voice(VoiceView)` | 托管 `keytao-voice.exe` 语音听写 |
| `Generation` | `Generation(u64)` | 客户端 250 ms 缓存的 reload 检测 |
| `Deploy` / `DeployPackages { plan }` | 若干 `DeployProgress` + `Deployed` | App 触发的服务端部署 |
| `Shutdown` | `Ok` | 安装升级时的热替换退出 |

超时常量：

- `engine_pipe.rs`：`KEY_TIMEOUT = 2 s`（按键、候选与状态请求）；`REQUEST_TIMEOUT = 80 ms`（`Generation`、`Voice*`）；`BUILD_TIMEOUT = 30 s`；`GENERATION_POLL_INTERVAL = 250 ms`。
- `windows_server.rs`：`START_TIMEOUT = 5 s`；`DEPLOY_TIMEOUT = 670 s`（覆盖 600 s 部署子进程超时与两次 30 s 引擎初始化等待）。
- `OnTestKeyDown` / `OnTestKeyUp` 只读本地缓存状态，不走 IPC。

## 部署、重载与故障回退

- **部署**：Pipe 模式下部署统一由 App 通过 `Deploy` / `DeployPackages` RPC 交由服务端执行（保留 `WindowsImeProfileDeploymentGuard`）。App 在发出部署请求前最多尝试一次旧服务端恢复（验证同会话与安装路径，先试 `Shutdown`，仅旧协议失败或 Hello 前静默 EOF 才终止并拉起当前安装版）；一旦发出部署请求则不再自动重试。仅显式 `EngineMode=0` 且确认当前用户当前会话不存在服务端 pipe 时，App 才走进程内部署。
- **重载**：服务端监听 `%APPDATA%\keytao\keytao-ime.reload`，重载唯一的 `ImeRuntime` 并递增 generation；旧 session 返回 `NotReady`，客户端经 250 ms 缓存的 `Generation` 检测后重建 session。
- **无学习回退**（`engine_backend.rs`）：Pipe 连接或握手失败时，若宿主允许进程内回退，DLL 使用每用户临时目录 `%TEMP%\keytao-no-learning`（AppContainer 使用各自私有 Temp），从已部署数据或 AppContainer 公共快照复制方案并排除 `userdb`，在配置中禁用用户词典，不打开或修复桌面 `userdb`，同时写 `keytao-ime-engine.json` 并在后台按退避重试切回 Pipe。
- **私密上下文**：`IS_PRIVATE` 上下文要求 Pipe 模式，并通过独立的进程内无学习运行时处理，避免污染桌面用户词库。
- **AppContainer**：正常经 pipe 接入服务端唯一的 `ImeRuntime` 并共享桌面 `userdb`（每连接独立 session，不共享 preedit/候选）。DLL 中的 `appcontainer.rs` 与 `%LOCALAPPDATA%\KeyTao\appcontainer-schemas` 仅作进程内回退与私密路径使用。

## 日志

- 服务端调用 `runtime_log::init(user_dir, "windows-ime-server")`，写入 `%APPDATA%\keytao\log\keytao-windows-ime-server.log`。
- DLL 写入 `%APPDATA%\keytao\log\keytao-windows-ime.log`（AppContainer 写入各自重定向的 `%LOCALAPPDATA%\KeyTao\log\`），日志不经 IPC。
- 握手拒绝记为 `ipc/hello_rejected`（含 `msg`、`client_pid`），监听失败记 `accept_failed` / `create_next_pipe_failed` / `client_thread_failed` 并保持监听。
