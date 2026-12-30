use crate::{Core, ime_host::ImeHost};
use serde::Serialize;
use std::{collections::HashSet, path::PathBuf, sync::Mutex};

#[derive(Default)]
pub struct ManagedImeHelper(Mutex<Option<std::process::Child>>);

#[derive(Serialize, Clone)]
pub struct LinuxImeStatus {
    pub kde_session: bool,
    pub kde_configured: bool,
    pub running: bool,
    pub managed_pid: Option<u32>,
    pub command: String,
    pub kde_native_processes: usize,
    pub fallback_processes: usize,
    pub message: String,
}

#[derive(Clone)]
struct KeytaoImeProcess {
    pid: u32,
    kde_native: bool,
}

pub fn stop_managed_ime_helper(host: &impl ImeHost) {
    let state = host.managed_helper();
    let Ok(mut child_slot) = state.0.lock() else {
        tracing::warn!("failed to lock managed IME helper state during shutdown");
        return;
    };
    if let Some(mut child) = child_slot.take() {
        let pid = child.id();
        stop_ime_child(&mut child);
        tracing::info!("managed keytao-ime pid={pid} stopped");
    }
}

fn stop_ime_child(child: &mut std::process::Child) {
    if matches!(child.try_wait(), Ok(Some(_))) {
        return;
    }
    let pid = child.id();
    if std::process::Command::new("kill")
        .args(["-TERM", &pid.to_string()])
        .output()
        .is_ok_and(|output| output.status.success())
    {
        for _ in 0..20 {
            match child.try_wait() {
                Ok(Some(_)) => return,
                Err(_) => break,
                Ok(None) => std::thread::sleep(std::time::Duration::from_millis(50)),
            }
        }
    }
    if let Err(error) = child.kill() {
        tracing::warn!("failed to kill keytao-ime pid={pid}: {error}");
    }
    let _ = child.wait();
}

fn refresh_managed_ime_helper(host: &impl ImeHost) -> Option<u32> {
    let state = host.managed_helper();
    let Ok(mut child_slot) = state.0.lock() else {
        tracing::warn!("failed to lock managed IME helper state");
        return None;
    };

    let Some(child) = child_slot.as_mut() else {
        return None;
    };

    match child.try_wait() {
        Ok(Some(status)) => {
            tracing::info!("managed keytao-ime exited with {status}");
            *child_slot = None;
            None
        }
        Ok(None) => Some(child.id()),
        Err(e) => {
            tracing::warn!("failed to inspect managed keytao-ime: {e}");
            Some(child.id())
        }
    }
}

fn linux_target_triple() -> &'static str {
    #[cfg(target_arch = "x86_64")]
    {
        "x86_64-unknown-linux-gnu"
    }
    #[cfg(target_arch = "aarch64")]
    {
        "aarch64-unknown-linux-gnu"
    }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        "unknown-linux-gnu"
    }
}

fn is_kde_session() -> bool {
    let desktop = std::env::var("XDG_CURRENT_DESKTOP")
        .unwrap_or_default()
        .to_lowercase();
    desktop.split(':').any(|s| s == "kde")
}

fn is_wayland_session() -> bool {
    if std::env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty()) {
        return true;
    }
    std::env::var("XDG_SESSION_TYPE")
        .map(|v| v.eq_ignore_ascii_case("wayland"))
        .unwrap_or(false)
}

pub fn is_kde_wayland_session() -> bool {
    is_kde_session() && is_wayland_session()
}

const KDE_WAYLAND_LAUNCHER_DESKTOP: &str = "keytao-wayland-launcher.desktop";

fn parse_kwin_input_method_value(content: &str) -> Option<String> {
    let mut in_wayland_group = false;
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            in_wayland_group = trimmed == "[Wayland]";
            continue;
        }
        if !in_wayland_group {
            continue;
        }
        let Some((key, value)) = trimmed.split_once('=') else {
            continue;
        };
        let key = key.trim();
        if key == "InputMethod" || (key.starts_with("InputMethod[") && key.ends_with(']')) {
            let value = value.trim();
            if !value.is_empty() {
                return Some(value.to_string());
            }
        }
    }
    None
}

fn is_keytao_kde_input_method(value: &str) -> bool {
    let trimmed = value.trim();
    trimmed == KDE_WAYLAND_LAUNCHER_DESKTOP
        || trimmed.ends_with(&format!("/{KDE_WAYLAND_LAUNCHER_DESKTOP}"))
}

fn find_desktop_in_dirs(data_dirs: &[PathBuf]) -> Option<PathBuf> {
    data_dirs
        .iter()
        .map(|dir| dir.join("applications").join(KDE_WAYLAND_LAUNCHER_DESKTOP))
        .find(|candidate| candidate.is_file())
}

fn find_kde_wayland_launcher_desktop() -> Option<PathBuf> {
    let mut dirs_to_search = Vec::new();
    if let Some(data_home) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        dirs_to_search.push(PathBuf::from(data_home));
    } else if let Some(home) = std::env::var_os("HOME") {
        dirs_to_search.push(PathBuf::from(home).join(".local").join("share"));
    }
    if let Some(data_dirs) = std::env::var_os("XDG_DATA_DIRS").filter(|v| !v.is_empty()) {
        dirs_to_search.extend(std::env::split_paths(&data_dirs));
    }
    dirs_to_search.push(PathBuf::from("/usr/local/share"));
    dirs_to_search.push(PathBuf::from("/usr/share"));
    find_desktop_in_dirs(&dirs_to_search)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KdeVirtualKeyboardOutcome {
    NotKdeWayland,
    AlreadyRunning(u32),
    OtherConfigured(String),
    LauncherMissing,
    Activated(u32),
    ConfiguredPending(String),
    ToolUnavailable,
}

impl KdeVirtualKeyboardOutcome {
    pub fn describe(&self) -> Option<String> {
        match self {
            Self::NotKdeWayland => None,
            Self::AlreadyRunning(pid) => {
                Some(format!("KDE Wayland 原生输入法已在运行（pid={pid}），未重复启动"))
            }
            Self::OtherConfigured(other) => Some(format!(
                "KDE 虚拟键盘当前已配置为其他输入法（{other}），未自动覆盖；如需切换请在系统设置 → 键盘 → 虚拟键盘中选择键道输入法"
            )),
            Self::LauncherMissing => Some(
                "未找到 keytao-wayland-launcher.desktop，无法自动配置 KDE 虚拟键盘"
                    .to_string(),
            ),
            Self::Activated(pid) => {
                Some(format!("已自动启用并拉起 KDE Wayland 虚拟键盘（pid={pid}）"))
            }
            Self::ConfiguredPending(_) => Some(
                "已自动写入 KDE 虚拟键盘配置，若输入法未立即生效请在系统设置 → 键盘 → 虚拟键盘确认"
                    .to_string(),
            ),
            Self::ToolUnavailable => Some(
                "未找到 kwriteconfig6/kwriteconfig5，请在系统设置 → 键盘 → 虚拟键盘中手动选择键道输入法"
                    .to_string(),
            ),
        }
    }
}

fn find_kwriteconfig_command() -> Option<&'static str> {
    ["kwriteconfig6", "kwriteconfig5"].into_iter().find(|cmd| {
        std::process::Command::new(cmd)
            .arg("--help")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok()
    })
}

fn write_kwin_input_method(tool: &str, value: &str) -> bool {
    std::process::Command::new(tool)
        .args([
            "--notify",
            "--file",
            "kwinrc",
            "--group",
            "Wayland",
            "--key",
            "InputMethod",
            value,
        ])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

/// Ensures KDE Wayland's KWin Virtual Keyboard is configured and running for
/// KeyTao without ever spawning a duplicate instance or overwriting another
/// user-chosen input method (such as Fcitx5 or Maliit).
pub fn ensure_kde_wayland_virtual_keyboard() -> KdeVirtualKeyboardOutcome {
    if !is_kde_wayland_session() {
        return KdeVirtualKeyboardOutcome::NotKdeWayland;
    }

    let processes = keytao_ime_process_entries();
    if let Some(pid) = ready_keytao_ime_pid(&processes, true) {
        return KdeVirtualKeyboardOutcome::AlreadyRunning(pid);
    }
    // If KWin already spawned a native keytao-ime process that is still warming
    // up, wait briefly for readiness instead of disturbing it.
    if processes.iter().any(|p| p.kde_native) {
        let wait_until = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while std::time::Instant::now() < wait_until {
            let current = keytao_ime_process_entries();
            if let Some(pid) = ready_keytao_ime_pid(&current, true) {
                return KdeVirtualKeyboardOutcome::AlreadyRunning(pid);
            }
            if !current.iter().any(|p| p.kde_native) {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }

    let Some(launcher_path) = find_kde_wayland_launcher_desktop() else {
        return KdeVirtualKeyboardOutcome::LauncherMissing;
    };
    let current = kde_input_method_config();
    if let Some(other) = current
        .as_deref()
        .filter(|value| !is_keytao_kde_input_method(value))
    {
        return KdeVirtualKeyboardOutcome::OtherConfigured(other.to_owned());
    }

    let Some(tool) = find_kwriteconfig_command() else {
        return KdeVirtualKeyboardOutcome::ToolUnavailable;
    };

    let launcher_str = launcher_path.to_string_lossy().into_owned();
    // KWin's InputMethod::setInputMethodCommand() ignores writes whose command
    // matches m_inputMethodCommand; if kwinrc already points to KeyTao while
    // no KWin process is alive, toggle through empty once to wake KWin.
    if current.is_some() {
        let _ = write_kwin_input_method(tool, "");
        std::thread::sleep(std::time::Duration::from_millis(150));
    }
    if !write_kwin_input_method(tool, &launcher_str) {
        return KdeVirtualKeyboardOutcome::ToolUnavailable;
    }

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
    while std::time::Instant::now() < deadline {
        let current_procs = keytao_ime_process_entries();
        if let Some(pid) = ready_keytao_ime_pid(&current_procs, true) {
            return KdeVirtualKeyboardOutcome::Activated(pid);
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    KdeVirtualKeyboardOutcome::ConfiguredPending(launcher_str)
}

fn cleanup_kde_legacy_ime_files() {
    if !is_kde_session() {
        return;
    }

    let Some(home) = std::env::var_os("HOME") else {
        return;
    };
    let desktop_file = std::path::Path::new(&home)
        .join(".config")
        .join("autostart")
        .join("keytao-ime.desktop");
    if desktop_file.exists() {
        match std::fs::remove_file(&desktop_file) {
            Ok(()) => tracing::info!(
                "Removed legacy KDE autostart {} to avoid conflicting IME daemons",
                desktop_file.display()
            ),
            Err(e) => tracing::warn!(
                "Cannot remove legacy KDE autostart {}: {e}",
                desktop_file.display()
            ),
        }
    }
}

fn kde_input_method_config() -> Option<String> {
    for command in ["kreadconfig6", "kreadconfig5"] {
        let output = std::process::Command::new(command)
            .args([
                "--file",
                "kwinrc",
                "--group",
                "Wayland",
                "--key",
                "InputMethod",
            ])
            .output();
        if let Ok(output) = output {
            if output.status.success() {
                let value = String::from_utf8_lossy(&output.stdout).trim().to_string();
                if !value.is_empty() {
                    return Some(value);
                }
            }
        }
    }

    let config_dir = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))?;
    let kwinrc = config_dir.join("kwinrc");
    let content = std::fs::read_to_string(kwinrc).ok()?;
    parse_kwin_input_method_value(&content)
}

fn is_kde_input_method_configured() -> bool {
    kde_input_method_config()
        .as_deref()
        .is_some_and(is_keytao_kde_input_method)
}

fn linux_ime_status_with_message(
    core: &Core,
    host: &impl ImeHost,
    message: String,
) -> LinuxImeStatus {
    let (_, command) = resolve_keytao_ime_command(core);
    let managed_pid = refresh_managed_ime_helper(host);
    let process_entries = keytao_ime_process_entries();
    let kde_wayland = is_kde_wayland_session();
    let running = if kde_wayland {
        ready_keytao_ime_pid(&process_entries, true).is_some()
    } else {
        ready_keytao_ime_pid(&process_entries, false).is_some()
    };
    let kde_native_processes = process_entries.iter().filter(|p| p.kde_native).count();
    let fallback_processes = process_entries.iter().filter(|p| !p.kde_native).count();
    LinuxImeStatus {
        kde_session: kde_wayland,
        kde_configured: kde_wayland && is_kde_input_method_configured(),
        running,
        managed_pid,
        command,
        kde_native_processes,
        fallback_processes,
        message,
    }
}

fn linux_runtime_dirs(core: &Core) -> Vec<PathBuf> {
    let mut candidates = Vec::new();

    {
        let resource_dir = core.env().resource_dir.clone();
        candidates.extend([
            resource_dir.join("runtime"),
            resource_dir.join("resources").join("runtime"),
        ]);
    }

    if let Ok(current_exe) = std::env::current_exe() {
        if let Some(bin_dir) = current_exe.parent() {
            candidates.extend([
                bin_dir.join("runtime"),
                bin_dir.join("resources").join("runtime"),
                bin_dir.join("..").join("runtime"),
                bin_dir
                    .join("..")
                    .join("lib")
                    .join("keytao-app")
                    .join("runtime"),
                bin_dir
                    .join("..")
                    .join("lib")
                    .join("keytao-app")
                    .join("resources")
                    .join("runtime"),
            ]);
        }
    }

    let mut seen = HashSet::new();
    candidates
        .into_iter()
        .filter(|path| seen.insert(path.clone()))
        .collect()
}

pub fn linux_app_shared_data_dir(core: &Core) -> Option<String> {
    linux_runtime_dirs(core)
        .into_iter()
        .map(|dir| dir.join("rime-data"))
        .find(|dir| dir.join("default.yaml").is_file())
        .map(|dir| dir.to_string_lossy().into_owned())
}

fn linux_runtime_lib_dirs(core: &Core) -> Vec<PathBuf> {
    linux_runtime_dirs(core)
        .into_iter()
        .map(|dir| dir.join("lib"))
        .filter(|dir| dir.is_dir())
        .collect()
}

fn configure_linux_runtime_env(core: &Core, command: &mut std::process::Command) {
    if let Some(shared) = linux_app_shared_data_dir(core) {
        command.env("KEYTAO_RIME_SHARED_DATA_DIR", &shared);
        command.env("RIME_SHARED_DATA_DIR", shared);
    }

    let mut lib_dirs = linux_runtime_lib_dirs(core);
    if let Some(existing) = std::env::var_os("LD_LIBRARY_PATH") {
        lib_dirs.extend(std::env::split_paths(&existing));
    }
    if !lib_dirs.is_empty() {
        if let Ok(joined) = std::env::join_paths(lib_dirs) {
            command.env("LD_LIBRARY_PATH", joined);
        }
    }
}

fn keytao_ime_command(core: &Core, program: impl AsRef<std::ffi::OsStr>) -> std::process::Command {
    let mut command = std::process::Command::new(program);
    configure_linux_runtime_env(core, &mut command);
    command
}

pub(crate) fn resolve_keytao_ime_command(core: &Core) -> (std::process::Command, String) {
    if let Ok(path) = std::env::var("KEYTAO_IME_BIN") {
        return (keytao_ime_command(core, &path), path);
    }

    if let Ok(current_exe) = std::env::current_exe() {
        let sibling = current_exe.with_file_name("keytao-ime");
        if sibling.is_file() {
            let display = sibling.display().to_string();
            return (keytao_ime_command(core, &sibling), display);
        }
    }

    {
        let resource_dir = core.env().resource_dir.clone();
        let target = linux_target_triple();
        for candidate in [
            resource_dir.join("keytao-ime"),
            resource_dir.join(format!("keytao-ime-{target}")),
            resource_dir
                .join("binaries")
                .join(format!("keytao-ime-{target}")),
        ] {
            if candidate.is_file() {
                let display = candidate.display().to_string();
                return (keytao_ime_command(core, candidate), display);
            }
        }
    }

    (
        keytao_ime_command(core, "keytao-ime"),
        "keytao-ime".to_string(),
    )
}

fn keytao_ime_ready_path(kde_native: bool) -> Option<PathBuf> {
    dirs::runtime_dir().map(|dir| {
        dir.join(if kde_native {
            "keytao-ime-kwin.ready"
        } else {
            "keytao-ime.ready"
        })
    })
}

fn matching_ready_pid(
    content: &str,
    processes: &[KeytaoImeProcess],
    kde_native: bool,
) -> Option<u32> {
    let (pid, _) = ready_backend_record(content)?;
    processes
        .iter()
        .find(|process| process.pid == pid && process.kde_native == kde_native)
        .map(|process| process.pid)
}

fn ready_backend_record(content: &str) -> Option<(u32, &str)> {
    let mut fields = content.split_whitespace();
    let pid = fields.next()?.parse::<u32>().ok().filter(|pid| *pid > 0)?;
    let backends = fields.next()?;
    if fields.next().is_some()
        || !backends
            .split(',')
            .all(|backend| matches!(backend, "wayland" | "xim" | "ibus" | "ibus-engine"))
    {
        return None;
    }
    Some((pid, backends))
}

pub(crate) fn active_ime_backends() -> Vec<String> {
    [false, true]
        .into_iter()
        .filter_map(|kde_native| {
            let content = std::fs::read_to_string(keytao_ime_ready_path(kde_native)?).ok()?;
            let (pid, backends) = ready_backend_record(&content)?;
            is_keytao_ime_executable(pid).then(|| backends.to_owned())
        })
        .collect()
}

fn ready_keytao_ime_pid(processes: &[KeytaoImeProcess], kde_native: bool) -> Option<u32> {
    let content = std::fs::read_to_string(keytao_ime_ready_path(kde_native)?).ok()?;
    let pid = matching_ready_pid(&content, processes, kde_native)?;
    is_keytao_ime_executable(pid).then_some(pid)
}

fn keytao_ime_launch_failure(reason: String) -> String {
    use std::io::{Read, Seek, SeekFrom};

    let state_dir = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| dirs::home_dir().map(|home| home.join(".local").join("state")));
    let last_line = state_dir.and_then(|dir| {
        let mut file = std::fs::File::open(dir.join("keytao/log/keytao-ime.log")).ok()?;
        let len = file.metadata().ok()?.len();
        file.seek(SeekFrom::Start(len.saturating_sub(8192))).ok()?;
        let mut tail = Vec::new();
        file.take(8192).read_to_end(&mut tail).ok()?;
        String::from_utf8_lossy(&tail)
            .lines()
            .rfind(|line| !line.trim().is_empty())
            .map(|line| line.trim().to_owned())
    });
    match last_line {
        Some(line) => format!("{reason}；最后日志：{line}"),
        None => reason,
    }
}

fn keytao_ime_process_entries() -> Vec<KeytaoImeProcess> {
    let output = std::process::Command::new("pgrep")
        .args(["-af", "keytao-ime"])
        .output()
        .ok();

    let current_pid = std::process::id();
    output
        .filter(|output| output.status.success())
        .map(|output| {
            String::from_utf8_lossy(&output.stdout)
                .lines()
                .filter_map(|line| {
                    let (pid_text, _) = line.split_once(' ')?;
                    let pid = pid_text.parse::<u32>().ok()?;
                    if pid == current_pid || !is_keytao_ime_executable(pid) {
                        return None;
                    }
                    if std::fs::read(format!("/proc/{pid}/cmdline"))
                        .is_ok_and(|args| is_upgrade_deploy_command_line(&args))
                    {
                        return None;
                    }
                    Some(KeytaoImeProcess {
                        pid,
                        kde_native: process_has_wayland_socket(pid),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn is_upgrade_deploy_command_line(args: &[u8]) -> bool {
    args.split(|byte| *byte == 0).any(|arg| {
        arg == keytao_core::LINUX_UPGRADE_DEPLOY_SUBCOMMAND.as_bytes()
            || arg == keytao_core::deploy_child::DEPLOY_SUBCOMMAND.as_bytes()
    })
}

fn is_keytao_ime_executable(pid: u32) -> bool {
    std::fs::read_link(format!("/proc/{pid}/exe"))
        .ok()
        .and_then(|path| path.file_name().map(|name| name.to_os_string()))
        .and_then(|name| name.into_string().ok())
        .is_some_and(|name| name.starts_with("keytao-ime"))
}

fn is_outdated_proc_exe(
    proc_exe: &std::path::Path,
    proc_id: Option<(u64, u64)>,
    current_id: Option<(u64, u64)>,
) -> bool {
    use std::os::unix::ffi::OsStrExt;
    if proc_exe.as_os_str().as_bytes().ends_with(b" (deleted)") {
        return true;
    }
    matches!((proc_id, current_id), (Some(a), Some(b)) if a != b)
}

/// Returns true when a running `keytao-ime` daemon still executes an older
/// (deleted or replaced) binary after a `.deb`/`.rpm` upgrade and has not yet
/// completed its `hot_update` self-exec.
pub(crate) fn outdated_ime_running() -> bool {
    use std::os::unix::fs::MetadataExt;
    let current_id = std::env::current_exe()
        .ok()
        .map(|exe| exe.with_file_name("keytao-ime"))
        .and_then(|bin| std::fs::metadata(bin).ok())
        .map(|meta| (meta.dev(), meta.ino()));
    for entry in keytao_ime_process_entries() {
        let exe_path = format!("/proc/{}/exe", entry.pid);
        let Ok(target) = std::fs::read_link(&exe_path) else {
            continue;
        };
        let proc_id = std::fs::metadata(&exe_path)
            .ok()
            .map(|meta| (meta.dev(), meta.ino()));
        if is_outdated_proc_exe(&target, proc_id, current_id) {
            return true;
        }
    }
    false
}

fn process_has_wayland_socket(pid: u32) -> bool {
    let Ok(environ) = std::fs::read(format!("/proc/{pid}/environ")) else {
        return false;
    };
    environ
        .split(|byte| *byte == 0)
        .any(|item| item.starts_with(b"WAYLAND_SOCKET="))
}

fn stop_external_keytao_ime_processes() {
    let processes: Vec<KeytaoImeProcess> = keytao_ime_process_entries()
        .into_iter()
        .filter(|process| !process.kde_native)
        .collect();
    if processes.is_empty() {
        return;
    }

    for process in &processes {
        match std::process::Command::new("kill")
            .args(["-TERM", &process.pid.to_string()])
            .output()
        {
            Ok(output) if output.status.success() => {
                tracing::info!("requested keytao-ime pid={} to stop", process.pid);
            }
            Ok(output) => {
                let stderr = String::from_utf8_lossy(&output.stderr);
                tracing::warn!(
                    "kill -TERM keytao-ime pid={} returned {}: {}",
                    process.pid,
                    output.status,
                    stderr.trim()
                );
            }
            Err(e) => tracing::warn!("failed to run kill for keytao-ime pid={}: {e}", process.pid),
        }
    }

    let requested_pids: Vec<u32> = processes.iter().map(|process| process.pid).collect();
    for _ in 0..20 {
        if requested_pids.iter().all(|pid| !process_exists(*pid)) {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }

    for pid in requested_pids
        .into_iter()
        .filter(|pid| process_exists(*pid))
    {
        let _ = std::process::Command::new("kill")
            .args(["-KILL", &pid.to_string()])
            .output();
        tracing::warn!("force-killed lingering keytao-ime pid={pid}");
    }
}

fn process_exists(pid: u32) -> bool {
    std::path::Path::new(&format!("/proc/{pid}")).exists()
}

fn same_executable(running: &std::path::Path, expected: &std::path::Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (std::fs::metadata(running), std::fs::metadata(expected)) {
        (Ok(running), Ok(expected)) => {
            running.dev() == expected.dev() && running.ino() == expected.ino()
        }
        _ => false,
    }
}

fn running_ime_matches_command(pid: u32, command: &std::process::Command) -> bool {
    use std::os::unix::fs::PermissionsExt;
    let program = std::path::Path::new(command.get_program());
    let expected = if program.components().count() > 1 {
        program.to_path_buf()
    } else {
        let Some(path) = std::env::var_os("PATH").and_then(|paths| {
            std::env::split_paths(&paths).map(|dir| dir.join(program)).find(|path| {
                std::fs::metadata(path).is_ok_and(|meta| {
                    meta.is_file() && meta.permissions().mode() & 0o111 != 0
                })
            })
        }) else {
            return false;
        };
        path
    };
    // /proc keeps the old inode after an executable is replaced at the same path.
    same_executable(std::path::Path::new(&format!("/proc/{pid}/exe")), &expected)
}

pub fn launch_keytao_ime(
    core: &Core,
    host: &impl ImeHost,
    restart: bool,
) -> Result<LinuxImeStatus, String> {
    cleanup_kde_legacy_ime_files();
    let kde_outcome = if !restart {
        ensure_kde_wayland_virtual_keyboard()
    } else {
        KdeVirtualKeyboardOutcome::NotKdeWayland
    };
    let kde_note = kde_outcome.describe();
    let (mut ime_cmd, ime_display) = resolve_keytao_ime_command(core);

    let ready_path =
        keytao_ime_ready_path(false).ok_or("启动 keytao-ime 失败：无法确定运行时目录")?;
    let processes = keytao_ime_process_entries();
    let ready_pid = ready_keytao_ime_pid(&processes, false);
    if !restart && ready_pid.is_some_and(|pid| running_ime_matches_command(pid, &ime_cmd)) {
        let pid = ready_pid.unwrap();
        let message = match kde_note {
            Some(note) => format!("{note}；后台服务已在运行（pid={pid}），未重复启动"),
            None => format!("keytao-ime 已在运行（pid={pid}），未重复启动：{ime_display}"),
        };
        return Ok(linux_ime_status_with_message(core, host, message));
    }
    if restart || processes.iter().any(|process| !process.kde_native) {
        stop_managed_ime_helper(host);
        stop_external_keytao_ime_processes();
    }
    if let Err(error) = std::fs::remove_file(&ready_path) {
        if error.kind() != std::io::ErrorKind::NotFound {
            return Err(format!("无法清除 keytao-ime 就绪状态：{error}"));
        }
    }

    let mut child = ime_cmd
        .spawn()
        .map_err(|e| format!("启动 keytao-ime 失败（{ime_display}）：{e}"))?;
    let pid = child.id();
    tracing::info!("keytao-ime spawned from {ime_display} pid={pid}");

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
    let failure = loop {
        match child.try_wait() {
            Ok(Some(status)) => break format!("启动 keytao-ime 失败（pid={pid}）：{status}"),
            Err(error) => break format!("无法检查 keytao-ime（pid={pid}）：{error}"),
            Ok(None) => {}
        }
        let process = KeytaoImeProcess {
            pid,
            kde_native: process_has_wayland_socket(pid),
        };
        if ready_keytao_ime_pid(&[process], false) == Some(pid) {
            match host.managed_helper().0.lock() {
                Ok(mut slot) => *slot = Some(child),
                Err(_) => break format!("无法管理 keytao-ime（pid={pid}）"),
            }
            let message = match kde_note {
                Some(note) => format!("{note}；已启动后台服务（pid={pid}）"),
                None => format!("已启动 keytao-ime pid={pid}"),
            };
            return Ok(linux_ime_status_with_message(core, host, message));
        }
        if std::time::Instant::now() >= deadline {
            break format!("启动 keytao-ime 超时（pid={pid}）");
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    stop_ime_child(&mut child);
    Err(keytao_ime_launch_failure(failure))
}
pub fn linux_ime_status(core: &Core, host: &impl ImeHost) -> LinuxImeStatus {
    linux_ime_status_with_message(core, host, "已刷新 keytao-ime 状态".into())
}

#[cfg(test)]
mod tests {
    use super::{KeytaoImeProcess, is_upgrade_deploy_command_line, matching_ready_pid};

    #[test]
    fn executable_identity_detects_replacement_at_the_same_path() {
        let dir = tempfile::tempdir().unwrap();
        let expected = dir.path().join("keytao-ime");
        let running = dir.path().join("running");
        std::fs::write(&expected, "old").unwrap();
        std::fs::hard_link(&expected, &running).unwrap();
        assert!(super::same_executable(&running, &expected));
        let replacement = dir.path().join("new");
        std::fs::write(&replacement, "new").unwrap();
        std::fs::rename(replacement, &expected).unwrap();
        assert!(!super::same_executable(&running, &expected));
        assert!(!super::same_executable(&running, &dir.path().join("missing")));
    }

    #[test]
    fn ready_record_requires_matching_process_and_backend_role() {
        let processes = [KeytaoImeProcess {
            pid: 42,
            kde_native: false,
        }];
        assert_eq!(
            matching_ready_pid("42 wayland\n", &processes, false),
            Some(42)
        );
        assert_eq!(
            matching_ready_pid("42 xim,ibus\n", &processes, false),
            Some(42)
        );
        assert_eq!(matching_ready_pid("42 wayland\n", &processes, true), None);
        assert_eq!(matching_ready_pid("43 wayland\n", &processes, false), None);
        assert_eq!(matching_ready_pid("42 wayland\n", &[], false), None);
    }

    #[test]
    fn ready_record_rejects_incomplete_or_invalid_data() {
        let processes = [KeytaoImeProcess {
            pid: 42,
            kde_native: false,
        }];
        for content in [
            "",
            "42",
            "0 wayland",
            "-1 wayland",
            "42 unknown",
            "42 xim,",
            "42 xim extra",
        ] {
            assert_eq!(
                matching_ready_pid(content, &processes, false),
                None,
                "{content}"
            );
        }
    }

    #[test]
    fn upgrade_deploy_process_filter_matches_exact_argument() {
        for subcommand in [
            keytao_core::LINUX_UPGRADE_DEPLOY_SUBCOMMAND,
            keytao_core::deploy_child::DEPLOY_SUBCOMMAND,
        ] {
            let child_args = format!("/nix/store/example/bin/keytao-ime\0{subcommand}\0");
            assert!(is_upgrade_deploy_command_line(child_args.as_bytes()));
            let other_args = format!("/usr/bin/keytao-ime\0{subcommand}-other\0");
            assert!(!is_upgrade_deploy_command_line(other_args.as_bytes()));
        }
        assert!(!is_upgrade_deploy_command_line(b"/usr/bin/keytao-ime\0"));
    }

    #[test]
    fn kwinrc_parser_supports_plasma5_and_plasma6_input_method_entries() {
        let plasma6 = "[General]\nFoo=1\n\n[Wayland]\nInputMethod[$e]=/usr/share/applications/keytao-wayland-launcher.desktop\n";
        let value = super::parse_kwin_input_method_value(plasma6);
        assert_eq!(
            value.as_deref(),
            Some("/usr/share/applications/keytao-wayland-launcher.desktop")
        );
        assert!(super::is_keytao_kde_input_method(value.as_deref().unwrap()));

        let plasma5 = "[Wayland]\nInputMethod=keytao-wayland-launcher.desktop\n";
        let value5 = super::parse_kwin_input_method_value(plasma5);
        assert!(super::is_keytao_kde_input_method(
            value5.as_deref().unwrap()
        ));

        let nixos = "[Wayland]\nInputMethod[$e]=/run/current-system/sw/share/applications/keytao-wayland-launcher.desktop\n";
        let value_nix = super::parse_kwin_input_method_value(nixos);
        assert!(super::is_keytao_kde_input_method(
            value_nix.as_deref().unwrap()
        ));

        let other = "[Wayland]\nInputMethod[$e]=/usr/share/applications/org.fcitx.Fcitx5.desktop\n";
        let value_other = super::parse_kwin_input_method_value(other);
        assert!(!super::is_keytao_kde_input_method(
            value_other.as_deref().unwrap()
        ));

        let empty = "[Wayland]\nInputMethod=\n";
        assert_eq!(super::parse_kwin_input_method_value(empty), None);
    }

    #[test]
    fn kde_launcher_discovery_prefers_first_existing_xdg_data_dir() {
        let dir1 = tempfile::tempdir().unwrap();
        let dir2 = tempfile::tempdir().unwrap();
        let expected = dir2
            .path()
            .join("applications")
            .join(super::KDE_WAYLAND_LAUNCHER_DESKTOP);
        std::fs::create_dir_all(expected.parent().unwrap()).unwrap();
        std::fs::write(&expected, "[Desktop Entry]\n").unwrap();
        assert_eq!(
            super::find_desktop_in_dirs(&[dir1.path().to_path_buf(), dir2.path().to_path_buf()]),
            Some(expected)
        );
    }

    #[test]
    fn outdated_proc_exe_detects_deleted_or_replaced_binary() {
        use std::path::Path;
        assert!(super::is_outdated_proc_exe(
            Path::new("/usr/lib/KeyTao/keytao-ime (deleted)"),
            Some((1, 100)),
            Some((1, 100)),
        ));
        assert!(super::is_outdated_proc_exe(
            Path::new("/usr/lib/KeyTao/keytao-ime"),
            Some((1, 100)),
            Some((1, 200)),
        ));
        assert!(!super::is_outdated_proc_exe(
            Path::new("/usr/lib/KeyTao/keytao-ime"),
            Some((1, 100)),
            Some((1, 100)),
        ));
        assert!(!super::is_outdated_proc_exe(
            Path::new("/usr/lib/KeyTao/keytao-ime"),
            Some((1, 100)),
            None,
        ));
    }
}
