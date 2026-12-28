//! Process/token identity checks for the per-user, per-session pipe.

use std::path::PathBuf;
use windows::{
    core::{PCWSTR, PWSTR},
    Win32::{
        Foundation::{CloseHandle, LocalFree, HANDLE, HLOCAL},
        Security::{
            Authorization::ConvertSidToStringSidW, GetSidSubAuthority, GetSidSubAuthorityCount,
            GetTokenInformation, RevertToSelf, TokenIntegrityLevel, TokenIsAppContainer,
            TokenSessionId, TokenUser, TOKEN_MANDATORY_LABEL, TOKEN_QUERY, TOKEN_USER,
        },
        System::{
            Pipes::ImpersonateNamedPipeClient,
            Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ, RRF_SUBKEY_WOW6464KEY},
            RemoteDesktop::ProcessIdToSessionId,
            Threading::{
                GetCurrentProcess, GetCurrentThread, OpenProcess, OpenProcessToken,
                OpenThreadToken, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
                PROCESS_QUERY_LIMITED_INFORMATION,
            },
        },
    },
};

pub struct OwnedHandle(pub HANDLE);

// SAFETY: The owned kernel handle can be transferred between threads.
unsafe impl Send for OwnedHandle {}
unsafe impl Sync for OwnedHandle {}

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

pub struct Identity {
    pub sid: String,
    pub session_id: u32,
    pub is_appcontainer: bool,
    /// Mandatory integrity RID from `TokenIntegrityLevel` (e.g. `0x2000` for Medium),
    /// or `None` if the token's integrity level could not be read.
    pub integrity_level: Option<u32>,
}

pub fn current_identity() -> Result<Identity, String> {
    identity(unsafe { GetCurrentProcess() }, std::process::id())
}

pub fn process_identity(pid: u32) -> Result<Identity, String> {
    let process = OwnedHandle(
        unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) }
            .map_err(|e| format!("open pipe peer: {e}"))?,
    );
    identity(process.0, pid)
}

/// Call only after reading a client frame, which establishes the pipe's security context.
pub fn pipe_client_identity(pipe: HANDLE, pid: u32) -> Result<Identity, String> {
    struct RevertGuard;
    impl Drop for RevertGuard {
        fn drop(&mut self) {
            // Continuing under a client's token would cross the server's trust boundary.
            if unsafe { RevertToSelf() }.is_err() {
                std::process::abort();
            }
        }
    }

    unsafe { ImpersonateNamedPipeClient(pipe) }
        .map_err(|error| format!("identify pipe client: {error}"))?;
    let _revert = RevertGuard;
    let mut token = HANDLE::default();
    // Query as the server even when the pipe supplied an identification-level token.
    // Reading TokenSessionId from this token avoids OpenProcess(pid), which
    // kernel anti-cheat callbacks (ObRegisterCallbacks) and protected processes deny.
    unsafe { OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, true, &mut token) }
        .map_err(|error| format!("open pipe client token: {error}"))?;
    let token = OwnedHandle(token);
    token_identity(token.0, pid)
}

pub fn process_image(process: HANDLE) -> windows::core::Result<PathBuf> {
    let mut image = vec![0u16; 32768];
    let mut length = image.len() as u32;
    unsafe {
        QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            PWSTR(image.as_mut_ptr()),
            &mut length,
        )
    }?;
    Ok(PathBuf::from(String::from_utf16_lossy(
        &image[..length as usize],
    )))
}

pub fn keytao_runtime_root() -> Result<PathBuf, String> {
    let runtime = native_program_files_dir()?
        .join("KeyTao")
        .join("keytao-windows-ime-runtime");
    crate::engine_config::resolve_install_root([runtime])
        .ok_or_else(|| "cannot resolve KeyTao runtime root".into())
}

pub fn keytao_app_root() -> Result<PathBuf, String> {
    let installed = [
        (windows::core::w!("Software\\rea\\KeyTao"), PCWSTR::null()),
        (
            windows::core::w!("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\KeyTao"),
            windows::core::w!("InstallLocation"),
        ),
    ]
    .into_iter()
    .filter_map(|(key, name)| machine_registry_string(key, name).map(PathBuf::from));
    crate::engine_config::resolve_install_root(installed)
        .or_else(|| {
            let program_files = native_program_files_dir().ok()?;
            crate::engine_config::resolve_install_root([program_files.join("KeyTao")])
        })
        .ok_or_else(|| "cannot resolve KeyTao app root".into())
}

fn native_program_files_dir() -> Result<PathBuf, String> {
    machine_registry_string(
        windows::core::w!("SOFTWARE\\Microsoft\\Windows\\CurrentVersion"),
        windows::core::w!("ProgramFilesDir"),
    )
    .and_then(|path| crate::engine_config::resolve_install_root([PathBuf::from(path)]))
    .ok_or_else(|| "cannot resolve native Program Files directory for KeyTao roots".into())
}

fn machine_registry_string(key: PCWSTR, name: PCWSTR) -> Option<String> {
    let mut value = vec![0u16; 32768];
    let mut size = (value.len() * std::mem::size_of::<u16>()) as u32;
    // keytao.nsi's Context macro uses SetRegView 64, independent of the TSF host's bitness.
    let result = unsafe {
        RegGetValueW(
            HKEY_LOCAL_MACHINE,
            key,
            name,
            RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
            None,
            Some(value.as_mut_ptr().cast()),
            Some(&mut size),
        )
    };
    if result.is_err() || size < 4 || size as usize > value.len() * 2 || size % 2 != 0 {
        return None;
    }
    let value = &value[..size as usize / 2];
    String::from_utf16(value.strip_suffix(&[0])?).ok()
}

fn identity(process: HANDLE, pid: u32) -> Result<Identity, String> {
    let mut token = HANDLE::default();
    unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) }.map_err(|e| e.to_string())?;
    let token = OwnedHandle(token);
    token_identity(token.0, pid)
}

fn process_session_id(pid: u32) -> Result<u32, String> {
    let mut session_id = 0;
    unsafe { ProcessIdToSessionId(pid, &mut session_id) }.map_err(|error| error.to_string())?;
    Ok(session_id)
}

unsafe fn token_session_id(token: HANDLE) -> Result<u32, String> {
    let mut session_id = 0u32;
    let mut size = 0u32;
    GetTokenInformation(
        token,
        TokenSessionId,
        Some((&mut session_id as *mut u32).cast()),
        std::mem::size_of::<u32>() as u32,
        &mut size,
    )
    .map_err(|e| format!("read token session id: {e}"))?;
    Ok(session_id)
}

unsafe fn token_integrity_level(token: HANDLE) -> Option<u32> {
    let mut size = 0u32;
    let _ = GetTokenInformation(token, TokenIntegrityLevel, None, 0, &mut size);
    if size < std::mem::size_of::<TOKEN_MANDATORY_LABEL>() as u32 {
        return None;
    }
    let mut buffer = vec![0usize; (size as usize).div_ceil(std::mem::size_of::<usize>())];
    GetTokenInformation(
        token,
        TokenIntegrityLevel,
        Some(buffer.as_mut_ptr().cast()),
        size,
        &mut size,
    )
    .ok()?;
    let label = &*buffer.as_ptr().cast::<TOKEN_MANDATORY_LABEL>();
    let sid = label.Label.Sid;
    if sid.0.is_null() {
        return None;
    }
    let count_ptr = GetSidSubAuthorityCount(sid);
    if count_ptr.is_null() || *count_ptr == 0 {
        return None;
    }
    let rid_ptr = GetSidSubAuthority(sid, u32::from(*count_ptr - 1));
    if rid_ptr.is_null() {
        return None;
    }
    Some(*rid_ptr)
}

fn token_identity(token: HANDLE, pid: u32) -> Result<Identity, String> {
    unsafe {
        let session_id = match token_session_id(token) {
            Ok(session_id) => session_id,
            Err(_) => process_session_id(pid)?,
        };
        let mut size = 0;
        let _ = GetTokenInformation(token, TokenUser, None, 0, &mut size);
        if size == 0 {
            return Err("empty process token identity".into());
        }
        // TOKEN_USER requires pointer alignment, unlike Vec<u8>.
        let mut buffer = vec![0usize; (size as usize).div_ceil(std::mem::size_of::<usize>())];
        GetTokenInformation(
            token,
            TokenUser,
            Some(buffer.as_mut_ptr().cast()),
            size,
            &mut size,
        )
        .map_err(|e| e.to_string())?;
        let user = &*buffer.as_ptr().cast::<TOKEN_USER>();
        let mut sid_text = PWSTR::null();
        ConvertSidToStringSidW(user.User.Sid, &mut sid_text).map_err(|e| e.to_string())?;
        let sid = sid_text.to_string();
        LocalFree(HLOCAL(sid_text.0.cast()));
        let mut appcontainer = 0u32;
        GetTokenInformation(
            token,
            TokenIsAppContainer,
            Some((&mut appcontainer as *mut u32).cast()),
            4,
            &mut size,
        )
        .map_err(|e| e.to_string())?;
        let integrity_level = token_integrity_level(token);
        Ok(Identity {
            sid: sid.map_err(|e| e.to_string())?,
            session_id,
            is_appcontainer: appcontainer != 0,
            integrity_level,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_integrity_level_reads_own_process_token_and_fails_closed_on_invalid_handle() {
        // Invalid handle must return None (catches hard-coded Medium fallbacks).
        assert_eq!(unsafe { token_integrity_level(HANDLE::default()) }, None);

        let mut token = HANDLE::default();
        unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }
            .expect("open current process token");
        let token = OwnedHandle(token);
        let level = unsafe { token_integrity_level(token.0) }
            .expect("current process token must report a mandatory integrity RID");
        assert!(
            level >= 0x2000 && ((level & 0x0FFF) == 0 || level == 0x2100),
            "unexpected current process integrity RID: {level:#x}"
        );
        let ident = current_identity().expect("current_identity");
        assert_eq!(ident.integrity_level, Some(level));
    }
}
