use std::{
    fs::File,
    path::Path,
    process::Command,
};

const INSTALLED_EXECUTABLE: &str = "/Applications/KeyTao.app/Contents/MacOS/KeyTao";
const OSASCRIPT: &str = "/usr/bin/osascript";
const HDIUTIL: &str = "/usr/bin/hdiutil";
const INSTALLER: &str = "/usr/sbin/installer";
const SHASUM: &str = "/usr/bin/shasum";

const APPLESCRIPT: &str = r#"on run argv
  set installScript to item 1 of argv
  set dmgPath to item 2 of argv
  set expectedDigest to item 3 of argv
  set cmd to "/bin/sh -c " & quoted form of installScript & " _ " & quoted form of dmgPath & " " & quoted form of expectedDigest
  do shell script cmd with prompt "KeyTao 需要管理员权限以安装更新。" with administrator privileges
end run"#;

const INSTALL_SCRIPT: &str = r#"set -eu
dmg="$1"
expected_digest="$2"
work_dir="$(/usr/bin/mktemp -d /tmp/keytao-update.XXXXXX)"
mount_dir="$work_dir/mount"
cleanup() {
  if [ -d "$mount_dir" ]; then
    /usr/bin/hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || \
      /usr/bin/hdiutil detach "$mount_dir" -force -quiet >/dev/null 2>&1 || true
    /bin/rmdir "$mount_dir" >/dev/null 2>&1 || true
  fi
  /bin/rm -f "$work_dir/update.dmg" >/dev/null 2>&1 || true
  /bin/rmdir "$work_dir" >/dev/null 2>&1 || true
}
trap cleanup EXIT
/bin/cp -p -- "$dmg" "$work_dir/update.dmg"
actual_digest="$(/usr/bin/shasum -a 256 -- "$work_dir/update.dmg" | /usr/bin/awk '{print $1}')"
if [ "$actual_digest" != "$expected_digest" ]; then
  echo "升级包校验失败，请重新下载" >&2
  exit 1
fi
/bin/mkdir "$mount_dir"
/usr/bin/hdiutil attach "$work_dir/update.dmg" -nobrowse -readonly -noautoopen -noverify -mountpoint "$mount_dir" >/dev/null
pkg="$mount_dir/KeyTao.pkg"
if [ ! -f "$pkg" ]; then
  pkg=""
  for candidate in "$mount_dir"/*.pkg; do
    if [ -f "$candidate" ]; then
      if [ -n "$pkg" ]; then
        echo "升级包中包含多个安装程序，请打开升级包手动安装" >&2
        exit 1
      fi
      pkg="$candidate"
    fi
  done
fi
if [ -z "$pkg" ] || [ ! -f "$pkg" ]; then
  echo "升级包中未找到 KeyTao.pkg，请打开升级包手动安装" >&2
  exit 1
fi
COMMAND_LINE_INSTALL=1 /usr/sbin/installer -pkg "$pkg" -target /"#;

fn is_installed_app_executable(current: &Path, installed: &Path) -> bool {
    let (Ok(current), Ok(installed)) = (current.canonicalize(), installed.canonicalize()) else {
        return false;
    };
    current == installed
}

pub(super) fn can_install() -> bool {
    let Ok(current) = std::env::current_exe() else {
        return false;
    };
    is_installed_app_executable(&current, Path::new(INSTALLED_EXECUTABLE))
        && Path::new(OSASCRIPT).is_file()
        && Path::new(HDIUTIL).is_file()
        && Path::new(INSTALLER).is_file()
        && Path::new(SHASUM).is_file()
}

fn format_osascript_error(stderr: &str) -> String {
    let trimmed = stderr.trim();
    if trimmed.contains("(-128)") || trimmed.contains("User canceled") {
        return keytao_core::runtime_log::MACOS_INSTALL_AUTH_CANCELLED.into();
    }
    let cleaned = trimmed
        .split_once("execution error:")
        .map(|(_, rest)| rest.trim())
        .unwrap_or(trimmed);
    if cleaned.is_empty() {
        "安装升级包失败，请打开升级包手动安装".into()
    } else {
        format!("安装升级包失败：\n{cleaned}")
    }
}

pub(super) fn install_update(path: &Path, digest: [u8; 32], _file: File) -> Result<(), String> {
    if path.extension().and_then(|ext| ext.to_str()) != Some("dmg") {
        return Err("当前安装包不是 macOS 镜像，请打开升级包手动安装".into());
    }
    if !can_install() {
        return Err("当前运行位置不支持一键安装，请打开升级包手动安装".into());
    }
    let dmg = path
        .to_str()
        .ok_or("升级包路径无效，请打开升级包手动安装")?;
    let digest_hex: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
    let output = Command::new(OSASCRIPT)
        .args(["-e", APPLESCRIPT, "--", INSTALL_SCRIPT, dmg, &digest_hex])
        .output()
        .map_err(|error| format!("无法启动 macOS 安装授权：{error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    Err(format_osascript_error(&stderr))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_script_has_valid_posix_sh_syntax() {
        let output = Command::new("/bin/sh")
            .args(["-n", "-c", INSTALL_SCRIPT])
            .output()
            .expect("run /bin/sh -n");
        assert!(
            output.status.success(),
            "INSTALL_SCRIPT syntax error: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn applescript_compiles_with_osacompile() {
        let dir = tempfile::tempdir().expect("tempdir");
        let scpt = dir.path().join("install.scpt");
        let output = Command::new("/usr/bin/osacompile")
            .args(["-e", APPLESCRIPT, "-o"])
            .arg(&scpt)
            .output()
            .expect("run osacompile");
        assert!(
            output.status.success(),
            "APPLESCRIPT compile error: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn format_osascript_error_detects_user_cancellation_in_any_locale() {
        assert_eq!(
            format_osascript_error("234:289: execution error: User canceled. (-128)"),
            "已取消 macOS 安装授权"
        );
        assert_eq!(
            format_osascript_error("234:289: execution error: 用户已取消。 (-128)"),
            "已取消 macOS 安装授权"
        );
        assert_eq!(
            format_osascript_error("10:20: execution error: installer: Error the package path specified was invalid. (1)"),
            "安装升级包失败：\ninstaller: Error the package path specified was invalid. (1)"
        );
        assert_eq!(
            format_osascript_error("   "),
            "安装升级包失败，请打开升级包手动安装"
        );
    }

    #[test]
    fn installed_executable_check_requires_exact_canonical_match() {
        let dir = tempfile::tempdir().expect("tempdir");
        let installed = dir.path().join("KeyTao");
        let other = dir.path().join("Other");
        std::fs::write(&installed, b"bin").expect("write installed");
        std::fs::write(&other, b"bin").expect("write other");

        assert!(is_installed_app_executable(&installed, &installed));
        assert!(!is_installed_app_executable(&other, &installed));
        assert!(!is_installed_app_executable(
            &dir.path().join("missing"),
            &installed
        ));
    }

    #[test]
    fn install_script_rejects_mismatched_digest_before_mounting() {
        let dir = tempfile::tempdir().expect("tempdir");
        let fake_dmg = dir.path().join("fake.dmg");
        std::fs::write(&fake_dmg, b"not a real dmg").expect("write fake dmg");

        let output = Command::new("/bin/sh")
            .args(["-c", INSTALL_SCRIPT, "_"])
            .arg(&fake_dmg)
            .arg("0".repeat(64))
            .output()
            .expect("run install script");
        assert!(!output.status.success());
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("升级包校验失败"),
            "unexpected stderr: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
