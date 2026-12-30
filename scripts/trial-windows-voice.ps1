param(
    [string]$ReleaseTag = "v4.0.0-alpha.4",
    [string]$InstallerPath = "",
    [string]$InstallerUrl = "",
    [string]$Repository = "keytao-org/keytao-app",
    [string]$OutputDir = (Join-Path $env:TEMP "windows-voice-trial")
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if (Test-Path -LiteralPath $OutputDir) {
    Remove-Item -LiteralPath $OutputDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$transcriptPath = Join-Path $OutputDir "trial.log"
Start-Transcript -Path $transcriptPath -Force | Out-Null
$script:ServerProc = $null

function Write-Section([string]$Title) {
    Write-Host ""
    Write-Host "================ $Title ================"
}

function Resolve-Installer {
    if ($InstallerPath) {
        if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
            throw "InstallerPath does not exist: $InstallerPath"
        }
        return (Resolve-Path -LiteralPath $InstallerPath).ProviderPath
    }

    $downloadDir = Join-Path $env:TEMP "keytao-voice-trial-download"
    New-Item -ItemType Directory -Force -Path $downloadDir | Out-Null
    $headers = @{ "User-Agent" = "keytao-windows-voice-trial" }
    if ($env:GITHUB_TOKEN) {
        $headers["Authorization"] = "Bearer $($env:GITHUB_TOKEN)"
    }

    $url = $InstallerUrl
    $fileName = "keytao-setup.exe"
    if (-not $url) {
        $apiUrl = "https://api.github.com/repos/$Repository/releases/tags/$ReleaseTag"
        Write-Host "Querying release metadata: $apiUrl"
        $release = Invoke-RestMethod -Uri $apiUrl -Headers $headers -Method Get
        $asset = $release.assets | Where-Object { $_.name -like "*windows-x64-setup.exe" } | Select-Object -First 1
        if (-not $asset) {
            $asset = $release.assets | Where-Object { $_.name -like "*windows*setup*.exe" } | Select-Object -First 1
        }
        if (-not $asset) {
            $names = ($release.assets | ForEach-Object { $_.name }) -join ", "
            throw "No Windows x64 installer asset found in release $ReleaseTag. Assets: $names"
        }
        $url = $asset.browser_download_url
        $fileName = $asset.name
    } else {
        $leaf = [System.IO.Path]::GetFileName(([System.Uri]$url).AbsolutePath)
        if ($leaf) { $fileName = $leaf }
    }

    $dest = Join-Path $downloadDir $fileName
    Write-Host "Downloading installer from $url -> $dest"
    Invoke-WebRequest -Uri $url -OutFile $dest -Headers @{ "User-Agent" = "keytao-windows-voice-trial" } -UseBasicParsing
    return $dest
}

function Deploy-TrialScheme([string]$RuntimeDir) {
    $userRoot = Join-Path $env:APPDATA "keytao"
    $runtimeRoot = Join-Path $userRoot "runtime"
    $pkgDir = Join-Path $runtimeRoot "builtin\keytao"
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null

    # Enable verbose runtime logging so TSF and IME server diagnostics are captured.
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText((Join-Path $userRoot "runtime-log.json"), '{"enabled":true,"level":"verbose"}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $runtimeRoot ".keytao-migration.json"), '{"version":1,"runtime_package":"builtin/keytao"}', $utf8NoBom)

    # Clear any stale settings file so defaults apply before the control pass.
    $settingsFile = Join-Path $userRoot "keytao-ime.json"
    if (Test-Path -LiteralPath $settingsFile) {
        Remove-Item -LiteralPath $settingsFile -Force
    }

    $defaultCustom = @"
patch:
  schema_list:
    - schema: keytao
"@
    $schemaYaml = @"
schema:
  schema_id: keytao
  name: KeyTaoTrial
  version: '1'
switches:
  - name: ascii_mode
    reset: 0
    states: [Chinese, English]
engine:
  processors:
    - ascii_composer
    - recognizer
    - key_binder
    - speller
    - punctuator
    - selector
    - navigator
    - express_editor
  segmentors:
    - ascii_segmentor
    - matcher
    - abc_segmentor
    - punct_segmentor
    - fallback_segmentor
  translators:
    - table_translator
ascii_composer:
  good_old_caps_lock: false
  switch_key:
    Shift_L: commit_code
speller:
  alphabet: 'abcdefghijklmnopqrstuvwxyz'
  initials: 'abcdefghijklmnopqrstuvwxyz'
translator:
  dictionary: keytao.extended
  enable_user_dict: false
"@
    $dictYaml = @"
---
name: keytao.extended
version: '1'
sort: original
use_preset_vocabulary: false
...
甲`tfj
乙`tfj
丙`tfjv
测试`tce
"@
    [System.IO.File]::WriteAllText((Join-Path $pkgDir "default.custom.yaml"), $defaultCustom, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $pkgDir "keytao.schema.yaml"), $schemaYaml, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $pkgDir "keytao.extended.dict.yaml"), $dictYaml, $utf8NoBom)

    $serverExe = Join-Path $RuntimeDir "current\keytao-windows-ime-server.exe"
    if (-not (Test-Path -LiteralPath $serverExe -PathType Leaf)) {
        throw "IME server executable missing from installed runtime: $serverExe"
    }
    Write-Host "Running scheme deployment: $serverExe --deploy"
    $stdoutFile = Join-Path $OutputDir "deploy-stdout.txt"
    $stderrFile = Join-Path $OutputDir "deploy-stderr.txt"
    $proc = Start-Process -FilePath $serverExe -ArgumentList "--deploy" -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    $stdout = if (Test-Path $stdoutFile) { Get-Content -LiteralPath $stdoutFile -Raw } else { "" }
    $stderr = if (Test-Path $stderrFile) { Get-Content -LiteralPath $stderrFile -Raw } else { "" }
    Write-Host "Deploy exit code: $($proc.ExitCode)"
    if ($stdout) { Write-Host "Deploy stdout: $($stdout.Trim())" }
    if ($stderr) { Write-Host "Deploy stderr: $($stderr.Trim())" }
    if ($proc.ExitCode -ne 0) {
        throw "Scheme deployment failed with exit code $($proc.ExitCode)"
    }
    Write-Host "Deployed build contents:"
    Get-ChildItem -LiteralPath $pkgDir -Recurse -ErrorAction SilentlyContinue |
        Select-Object FullName, Length | Format-Table -AutoSize | Out-String | Write-Host
}

function Start-ImeServerAndWait([string]$RuntimeDir) {
    $serverExe = Join-Path $RuntimeDir "current\keytao-windows-ime-server.exe"
    if (-not (Test-Path -LiteralPath $serverExe -PathType Leaf)) {
        throw "IME server executable missing: $serverExe"
    }
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $expectedPipe = "\\.\pipe\KeyTao.Ime.$sid.$sessionId.v1"
    Write-Host "Starting IME server: $serverExe (expecting pipe $expectedPipe)"
    $script:ServerProc = Start-Process -FilePath $serverExe -PassThru

    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    $pipeReady = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($script:ServerProc.HasExited) {
            throw "keytao-windows-ime-server.exe exited early with code $($script:ServerProc.ExitCode)"
        }
        $pipes = [System.IO.Directory]::GetFiles("\\.\pipe\")
        if ($pipes -contains $expectedPipe) {
            $pipeReady = $true
            break
        }
        Start-Sleep -Milliseconds 150
    }
    if (-not $pipeReady) {
        throw "Timed out waiting 20 s for IME server pipe $expectedPipe (server pid=$($script:ServerProc.Id))"
    }
    Write-Host "IME server running (pid=$($script:ServerProc.Id)) and pipe ready: $expectedPipe"
}

function Copy-KeyTaoLogs {
    $logsOut = Join-Path $OutputDir "logs"
    New-Item -ItemType Directory -Force -Path $logsOut | Out-Null
    $userRoot = Join-Path $env:APPDATA "keytao"
    $logDir = Join-Path $userRoot "log"
    if (Test-Path -LiteralPath $logDir) {
        Copy-Item -Path (Join-Path $logDir "*") -Destination $logsOut -Recurse -Force -ErrorAction SilentlyContinue
    }
    foreach ($extra in @("engine-status.json", "runtime-log.json", "keytao-ime.json")) {
        $src = Join-Path $userRoot $extra
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $logsOut $extra) -Force
        }
    }
    Write-Section "KeyTao Logs"
    $files = Get-ChildItem -LiteralPath $logsOut -File -Recurse -ErrorAction SilentlyContinue
    if (-not $files) {
        Write-Host "(no log files found under $logDir)"
        return
    }
    foreach ($f in $files) {
        Write-Host "--- $($f.Name) ($($f.Length) bytes) ---"
        Get-Content -LiteralPath $f.FullName -Tail 250 | ForEach-Object { Write-Host $_ }
    }
}

try {
    Write-Section "Environment"
    Write-Host "OS: $([Environment]::OSVersion.VersionString)"
    Write-Host "64-bit OS: $([Environment]::Is64BitOperatingSystem), 64-bit Process: $([Environment]::Is64BitProcess)"
    Write-Host "User: $env:USERDOMAIN\$env:USERNAME"
    & whoami.exe /groups | Select-String -Pattern "Mandatory|AppContainer|High|Medium" | ForEach-Object { Write-Host $_.Line }

    Write-Section "Acquire and Silent-Install Package"
    $exePath = Resolve-Installer
    $hash = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash
    $size = (Get-Item -LiteralPath $exePath).Length
    Write-Host "Installer: $exePath ($size bytes, SHA256=$hash)"
    $installProc = Start-Process -FilePath $exePath -ArgumentList "/S" -Wait -PassThru
    Write-Host "Silent install exit code: $($installProc.ExitCode)"
    if ($installProc.ExitCode -ne 0) {
        throw "Installer exited with code $($installProc.ExitCode)"
    }

    Write-Section "Registry HKLM\Software\KeyTao & Runtime Folder"
    $regKey = "HKLM:\SOFTWARE\KeyTao"
    if (-not (Test-Path -LiteralPath $regKey)) {
        throw "Missing registry key $regKey after install"
    }
    $regProps = Get-ItemProperty -LiteralPath $regKey
    $regProps | Format-List | Out-String | Write-Host
    $uninstallKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\KeyTao"
    if (Test-Path -LiteralPath $uninstallKey) {
        Write-Host "Uninstall key:"
        Get-ItemProperty -LiteralPath $uninstallKey |
            Select-Object DisplayName, DisplayVersion, InstallLocation, ClientRuntime |
            Format-List | Out-String | Write-Host
    }

    $runtimeDir = [string]$regProps.WindowsImeRuntimeDir
    if (-not $runtimeDir -or -not (Test-Path -LiteralPath $runtimeDir -PathType Container)) {
        throw "Installed runtime directory missing: '$runtimeDir'"
    }
    Write-Host "Runtime directory tree ($runtimeDir):"
    Get-ChildItem -LiteralPath $runtimeDir -Recurse |
        Select-Object FullName, Length, LastWriteTime | Format-Table -AutoSize | Out-String | Write-Host

    Write-Section "Deploy Scheme and Start IME Server"
    Deploy-TrialScheme -RuntimeDir $runtimeDir
    Start-ImeServerAndWait -RuntimeDir $runtimeDir

    Write-Section "Compile and Run C# TSF Host Trial"
    $csharp = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class KeyTaoVoiceTrialHost {
    private static readonly Guid CLSID_TF_ThreadMgr = new Guid("529A9E6B-6587-4F23-AB9E-9C7D683E3C50");
    private static readonly Guid CLSID_TF_InputProcessorProfiles = new Guid("33C53A50-F456-4884-B049-85FD643ECFED");
    private static readonly Guid CLSID_KeyTaoTextService = new Guid("4A5C6D7E-8F90-1A2B-3C4D-5E6F7A8B9C0D");
    private static readonly Guid GUID_KeyTaoProfile = new Guid("1B2C3D4E-5F60-7A8B-9C0D-1E2F3A4B5C6D");
    private static readonly Guid GUID_LBI_INPUTMODE = new Guid("2C77A81E-41CC-4178-A3A7-5F8A987568E6");

    private const ushort LANGID_ZH_CN = 0x0804;
    private const ushort LANGID_EN_US = 0x0409;
    private const uint TF_PROFILETYPE_INPUTPROCESSOR = 1;
    private const uint TF_PROFILETYPE_KEYBOARDLAYOUT = 2;
    private const uint TF_IPPMF_FORSESSION = 0x20000000;
    private const uint TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE = 0x00000004;
    private const int TF_LBI_CLK_LEFT = 2;

    private const uint INPUT_KEYBOARD = 1;
    private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
    private const uint KEYEVENTF_KEYUP = 0x0002;
    private const uint MAPVK_VK_TO_VSC = 0;

    private const ushort VK_LSHIFT = 0xA0;
    private const ushort VK_ESCAPE = 0x1B;
    private const ushort VK_LCONTROL = 0xA2;
    private const ushort VK_LMENU = 0xA4;
    private const ushort VK_RMENU = 0xA5;
    private const ushort VK_F9 = 0x78;

    private const uint WM_KEYDOWN = 0x0100;
    private const uint WM_KEYUP = 0x0101;
    private const uint WM_CHAR = 0x0102;
    private const uint WM_SYSKEYDOWN = 0x0104;
    private const uint WM_SYSKEYUP = 0x0105;
    private const uint WM_SYSCHAR = 0x0106;
    private const int GWLP_WNDPROC = -4;

    private const int SRCCOPY = 0x00CC0020;
    private const int CAPTUREBLT = 0x40000000;
    private const int SM_CXSCREEN = 0;
    private const int SM_CYSCREEN = 1;
    private const uint WS_OVERLAPPEDWINDOW = 0x00CF0000;
    private const uint WS_VISIBLE = 0x10000000;
    private const uint ES_LEFT = 0x0000;
    private const uint ES_AUTOHSCROLL = 0x0080;
    private const uint WS_EX_CLIENTEDGE = 0x00000200;
    private const int SW_SHOW = 5;
    private const uint PM_REMOVE = 0x0001;
    private const uint FSCTL_SET_SPARSE = 0x000900C4;

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG {
        public IntPtr hwnd;
        public uint message;
        public UIntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public POINT pt;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT {
        public uint type;
        public INPUTUNION U;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct INPUTUNION {
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public MOUSEINPUT mi;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public UIntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public UIntPtr dwExtraInfo;
    }

    [ComImport, Guid("AA80E801-2021-11D2-93E0-0060B067B86E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfThreadMgr {
        [PreserveSig] int Activate(out uint clientId);
        [PreserveSig] int Deactivate();
    }

    [ComImport, Guid("AA80E7F0-2021-11D2-93E0-0060B067B86E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfKeystrokeMgr {
        [PreserveSig] int AdviseKeyEventSink(uint tid, IntPtr pSink, int fForeground);
        [PreserveSig] int UnadviseKeyEventSink(uint tid);
        [PreserveSig] int GetForeground(out Guid pclsid);
        [PreserveSig] int TestKeyDown(UIntPtr wParam, IntPtr lParam, out int pfEaten);
        [PreserveSig] int TestKeyUp(UIntPtr wParam, IntPtr lParam, out int pfEaten);
        [PreserveSig] int KeyDown(UIntPtr wParam, IntPtr lParam, out int pfEaten);
        [PreserveSig] int KeyUp(UIntPtr wParam, IntPtr lParam, out int pfEaten);
    }

    [ComImport, Guid("71C6E74C-0F28-11D8-A82A-00065B84435C"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfInputProcessorProfileMgr {
        [PreserveSig] int ActivateProfile(uint profileType, ushort langId, ref Guid clsid, ref Guid guidProfile, IntPtr hkl, uint flags);
    }

    [ComImport, Guid("1F02B6C5-7842-4EE6-8A0B-9A24183A95CA"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfInputProcessorProfiles {
        [PreserveSig] int Register(ref Guid rclsid);
        [PreserveSig] int Unregister(ref Guid rclsid);
        [PreserveSig] int AddLanguageProfile(ref Guid rclsid, ushort langid, ref Guid guidProfile, IntPtr desc, uint cch, IntPtr iconFile, uint cchFile, uint iconIndex);
        [PreserveSig] int RemoveLanguageProfile(ref Guid rclsid, ushort langid, ref Guid guidProfile);
        [PreserveSig] int EnumInputProcessorInfo(out IntPtr ppEnum);
        [PreserveSig] int GetDefaultLanguageProfile(ushort langid, ref Guid catid, out Guid pclsid, out Guid pguidProfile);
        [PreserveSig] int SetDefaultLanguageProfile(ushort langid, ref Guid rclsid, ref Guid guidProfiles);
        [PreserveSig] int ActivateLanguageProfile(ref Guid rclsid, ushort langid, ref Guid guidProfiles);
    }

    [ComImport, Guid("BA468C55-9956-4FB1-A59D-52A7DD7CC6AA"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfLangBarItemMgr {
        [PreserveSig] int EnumItems(out IntPtr ppEnum);
        [PreserveSig] int GetItem(ref Guid rguid, [MarshalAs(UnmanagedType.IUnknown)] out object ppItem);
    }

    [ComImport, Guid("28C7F1D0-DE25-11D2-AFDD-00105A2799B5"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfLangBarItemButton {
        [PreserveSig] int GetInfo(IntPtr pInfo);
        [PreserveSig] int GetStatus(out uint pdwStatus);
        [PreserveSig] int Show(int fShow);
        [PreserveSig] int GetTooltipString(out IntPtr pbstrToolTip);
        [PreserveSig] int OnClick(int click, POINT pt, ref RECT prcArea);
        [PreserveSig] int InitMenu(IntPtr pMenu);
        [PreserveSig] int OnMenuSelect(uint wID);
        [PreserveSig] int GetIcon(out IntPtr phIcon);
        [PreserveSig] int GetText(out IntPtr pbstrText);
    }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    private delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, UIntPtr wParam, IntPtr lParam);

    private static readonly Dictionary<IntPtr, IntPtr> OrigWndProcs = new Dictionary<IntPtr, IntPtr>();
    private static readonly WndProcDelegate SubclassDelegate = EditSubclassProc;
    private static readonly List<string> EditKeyEvents = new List<string>();

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetModuleHandleW(string moduleName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(
        Microsoft.Win32.SafeHandles.SafeFileHandle hDevice,
        uint dwIoControlCode,
        IntPtr lpInBuffer,
        uint nInBufferSize,
        IntPtr lpOutBuffer,
        uint nOutBufferSize,
        out uint lpBytesReturned,
        IntPtr lpOverlapped);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowExW(
        uint dwExStyle, string lpClassName, string lpWindowName, uint dwStyle,
        int x, int y, int nWidth, int nHeight,
        IntPtr hWndParent, IntPtr hMenu, IntPtr hInstance, IntPtr lpParam);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static extern IntPtr SetWindowLongPtrW(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CallWindowProcW(IntPtr lpPrevWndFunc, IntPtr hWnd, uint msg, UIntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool DestroyWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    private static extern bool UpdateWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr SetFocus(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern IntPtr GetKeyboardLayout(uint idThread);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool PeekMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

    [DllImport("user32.dll")]
    private static extern bool TranslateMessage(ref MSG lpMsg);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr DispatchMessageW(ref MSG lpMsg);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    private static extern uint MapVirtualKeyW(uint uCode, uint uMapType);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern bool BitBlt(
        IntPtr hdcDest, int xDest, int yDest, int width, int height,
        IntPtr hdcSrc, int xSrc, int ySrc, int rop);

    private static IntPtr EditSubclassProc(IntPtr hWnd, uint msg, UIntPtr wParam, IntPtr lParam) {
        string label = null;
        if (msg == WM_KEYDOWN) label = "WM_KEYDOWN";
        else if (msg == WM_KEYUP) label = "WM_KEYUP";
        else if (msg == WM_SYSKEYDOWN) label = "WM_SYSKEYDOWN";
        else if (msg == WM_SYSKEYUP) label = "WM_SYSKEYUP";
        else if (msg == WM_CHAR) label = "WM_CHAR";
        else if (msg == WM_SYSCHAR) label = "WM_SYSCHAR";
        if (label != null) {
            EditKeyEvents.Add(string.Format("{0}(vk=0x{1:X2},lp=0x{2:X8})",
                label, wParam.ToUInt64() & 0xFFFF, (uint)lParam.ToInt64()));
        }
        IntPtr prev;
        if (OrigWndProcs.TryGetValue(hWnd, out prev)) {
            return CallWindowProcW(prev, hWnd, msg, wParam, lParam);
        }
        return IntPtr.Zero;
    }

    private static void SubclassEdit(IntPtr hwnd) {
        IntPtr fnPtr = Marshal.GetFunctionPointerForDelegate(SubclassDelegate);
        IntPtr prev = SetWindowLongPtrW(hwnd, GWLP_WNDPROC, fnPtr);
        if (prev != IntPtr.Zero) {
            OrigWndProcs[hwnd] = prev;
        }
    }

    private static List<string> DrainEditKeyEvents() {
        List<string> copy = new List<string>(EditKeyEvents);
        EditKeyEvents.Clear();
        return copy;
    }

    private static void PumpFor(int ms) {
        Stopwatch sw = Stopwatch.StartNew();
        do {
            MSG msg;
            while (PeekMessageW(out msg, IntPtr.Zero, 0, 0, PM_REMOVE)) {
                TranslateMessage(ref msg);
                DispatchMessageW(ref msg);
            }
            Thread.Sleep(10);
        } while (sw.ElapsedMilliseconds < ms);
    }

    private static INPUT MakeKeyInput(ushort vk, ushort scan, bool keyUp, bool extended) {
        uint flags = 0;
        if (extended) flags |= KEYEVENTF_EXTENDEDKEY;
        if (keyUp) flags |= KEYEVENTF_KEYUP;
        INPUT inp = new INPUT();
        inp.type = INPUT_KEYBOARD;
        inp.U.ki = new KEYBDINPUT {
            wVk = vk,
            wScan = scan,
            dwFlags = flags,
            time = 0,
            dwExtraInfo = UIntPtr.Zero
        };
        return inp;
    }

    private static void SendSingle(INPUT inp) {
        uint sent = SendInput(1, new[] { inp }, Marshal.SizeOf(typeof(INPUT)));
        if (sent != 1) {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "SendInput single failed");
        }
    }

    private static void SendKeyTap(ushort vk) {
        ushort scan = (ushort)MapVirtualKeyW(vk, MAPVK_VK_TO_VSC);
        INPUT[] inputs = new[] {
            MakeKeyInput(vk, scan, false, false),
            MakeKeyInput(vk, scan, true, false)
        };
        uint sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
        if (sent != inputs.Length) {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "SendInput tap failed");
        }
    }

    private static void SendCtrlAltKey(ushort keyVk, bool rightAlt) {
        ushort altVk = rightAlt ? VK_RMENU : VK_LMENU;
        ushort altScan = 0x38;
        ushort ctrlScan = 0x1D;
        ushort keyScan = (ushort)MapVirtualKeyW(keyVk, MAPVK_VK_TO_VSC);

        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(altVk, altScan, false, rightAlt));
        PumpFor(30);
        SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
        PumpFor(40);
        SendSingle(MakeKeyInput(keyVk, keyScan, true, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(altVk, altScan, true, rightAlt));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, true, false));
    }

    private static void SendCtrlAltKeyHeld(ushort keyVk, int holdMs) {
        ushort altScan = 0x38;
        ushort ctrlScan = 0x1D;
        ushort keyScan = (ushort)MapVirtualKeyW(keyVk, MAPVK_VK_TO_VSC);

        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LMENU, altScan, false, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
        Stopwatch sw = Stopwatch.StartNew();
        PumpFor(450);
        while (sw.ElapsedMilliseconds < holdMs) {
            // Simulate keyboard driver auto-repeat: repeated key-down without key-up.
            SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
            PumpFor(40);
        }
        SendSingle(MakeKeyInput(keyVk, keyScan, true, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LMENU, altScan, true, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, true, false));
    }

    private static void SendCtrlShiftF9() {
        ushort ctrlScan = 0x1D;
        ushort shiftScan = 0x2A;
        ushort f9Scan = (ushort)MapVirtualKeyW(VK_F9, MAPVK_VK_TO_VSC);

        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LSHIFT, shiftScan, false, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_F9, f9Scan, false, false));
        PumpFor(40);
        SendSingle(MakeKeyInput(VK_F9, f9Scan, true, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LSHIFT, shiftScan, true, false));
        PumpFor(30);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, true, false));
    }

    private static void CaptureScreen(string path) {
        int width = Math.Max(GetSystemMetrics(SM_CXSCREEN), 1);
        int height = Math.Max(GetSystemMetrics(SM_CYSCREEN), 1);
        IntPtr screenDc = GetDC(IntPtr.Zero);
        if (screenDc == IntPtr.Zero) {
            throw new InvalidOperationException("GetDC(NULL) failed");
        }
        try {
            using (Bitmap bmp = new Bitmap(width, height, PixelFormat.Format32bppArgb)) {
                using (Graphics g = Graphics.FromImage(bmp)) {
                    IntPtr destDc = g.GetHdc();
                    try {
                        BitBlt(destDc, 0, 0, width, height, screenDc, 0, 0, SRCCOPY | CAPTUREBLT);
                    } finally {
                        g.ReleaseHdc(destDc);
                    }
                }
                bmp.Save(path, ImageFormat.Png);
            }
        } finally {
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    private static List<string> FindVisibleKeyTaoWindows() {
        List<string> results = new List<string>();
        EnumWindows((hwnd, lparam) => {
            if (!IsWindowVisible(hwnd)) return true;
            StringBuilder cls = new StringBuilder(128);
            GetClassNameW(hwnd, cls, cls.Capacity);
            string className = cls.ToString();
            if (className.StartsWith("KeyTao", StringComparison.OrdinalIgnoreCase)) {
                RECT rc;
                GetWindowRect(hwnd, out rc);
                uint pid;
                GetWindowThreadProcessId(hwnd, out pid);
                results.Add(string.Format("{0}(hwnd=0x{1:X},pid={2},rect={3},{4},{5}x{6})",
                    className, hwnd.ToInt64(), pid, rc.Left, rc.Top, rc.Right - rc.Left, rc.Bottom - rc.Top));
            }
            return true;
        }, IntPtr.Zero);
        return results;
    }

    private static string DescribeProcesses(string name) {
        Process[] procs = Process.GetProcessesByName(name);
        if (procs.Length == 0) return "none";
        List<string> parts = new List<string>();
        foreach (Process p in procs) {
            try {
                parts.Add(p.Id.ToString());
            } finally {
                p.Dispose();
            }
        }
        return string.Join(",", parts);
    }

    private static string GetInputModeChar(ITfThreadMgr threadMgr) {
        ITfLangBarItemMgr itemMgr = threadMgr as ITfLangBarItemMgr;
        if (itemMgr == null) return "";
        Guid guid = GUID_LBI_INPUTMODE;
        object itemObj = null;
        for (int attempt = 0; attempt < 40; attempt++) {
            int hr = itemMgr.GetItem(ref guid, out itemObj);
            if (hr == 0 && itemObj != null) break;
            PumpFor(50);
        }
        if (itemObj == null) return "";
        try {
            ITfLangBarItemButton button = itemObj as ITfLangBarItemButton;
            if (button == null) return "";
            IntPtr bstr;
            if (button.GetText(out bstr) == 0 && bstr != IntPtr.Zero) {
                try {
                    return Marshal.PtrToStringBSTR(bstr) ?? "";
                } finally {
                    Marshal.FreeBSTR(bstr);
                }
            }
            return "";
        } finally {
            Marshal.ReleaseComObject(itemObj);
        }
    }

    private static string SetInputMode(ITfThreadMgr threadMgr, bool english) {
        string target = english ? "\u82F1" : "\u4E2D";
        string current = GetInputModeChar(threadMgr);
        if (current == target) return current;
        ITfLangBarItemMgr itemMgr = threadMgr as ITfLangBarItemMgr;
        if (itemMgr != null) {
            Guid guid = GUID_LBI_INPUTMODE;
            object itemObj;
            if (itemMgr.GetItem(ref guid, out itemObj) == 0 && itemObj != null) {
                try {
                    ITfLangBarItemButton button = itemObj as ITfLangBarItemButton;
                    if (button != null) {
                        POINT pt = new POINT();
                        RECT rc = new RECT();
                        button.OnClick(TF_LBI_CLK_LEFT, pt, ref rc);
                        PumpFor(200);
                    }
                } finally {
                    Marshal.ReleaseComObject(itemObj);
                }
            }
        }
        current = GetInputModeChar(threadMgr);
        if (current != target) {
            SendKeyTap(VK_LSHIFT);
            PumpFor(200);
            current = GetInputModeChar(threadMgr);
        }
        return current;
    }

    private static void WriteImeSettings(string jsonOrNull) {
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string path = Path.Combine(appData, "keytao", "keytao-ime.json");
        if (jsonOrNull == null) {
            if (File.Exists(path)) File.Delete(path);
        } else {
            File.WriteAllText(path, jsonOrNull, new UTF8Encoding(false));
        }
    }

    private static void VerifyCandidateControl(string label, string shotPath, StreamWriter summary) {
        DrainEditKeyEvents();
        SendKeyTap((ushort)'F');
        PumpFor(120);
        SendKeyTap((ushort)'J');
        PumpFor(450);
        List<string> candWindows = FindVisibleKeyTaoWindows();
        CaptureScreen(shotPath);
        List<string> editEvents = DrainEditKeyEvents();
        bool hasCand = false;
        foreach (string w in candWindows) {
            if (w.StartsWith("KeyTaoCandidate", StringComparison.OrdinalIgnoreCase)) {
                hasCand = true;
                break;
            }
        }
        string info = string.Format("CONTROL[{0}] candidate={1} windows=[{2}] editMsgs=[{3}] server=[{4}]",
            label, hasCand, string.Join("; ", candWindows), string.Join(", ", editEvents),
            DescribeProcesses("keytao-windows-ime-server"));
        Console.WriteLine(info);
        summary.WriteLine(info);
        summary.Flush();
        SendKeyTap(VK_ESCAPE);
        PumpFor(350);
        if (!hasCand) {
            throw new InvalidOperationException("Control check failed (" + label + "): typing 'fj' did not show KeyTaoCandidate! " + info);
        }
    }

    private static void WriteGgufStr(BinaryWriter w, string s) {
        byte[] bytes = Encoding.UTF8.GetBytes(s);
        w.Write((ulong)bytes.Length);
        w.Write(bytes);
    }

    private static ulong TensorNBytes(uint gtype, ulong[] dims) {
        ulong ne0 = dims[0];
        ulong rows = 1;
        for (int i = 1; i < dims.Length; i++) rows *= dims[i];
        if (gtype == 0) return rows * ne0 * 4UL;
        if (gtype == 8) return rows * (ne0 / 32UL) * 34UL;
        throw new InvalidOperationException("Unsupported gtype " + gtype);
    }

    private static void InstallSyntheticSenseVoiceModel() {
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string modelRoot = Path.Combine(localAppData, "ink.rea.keytao-app", "speech-models", "sensevoice-small");
        string verDir = Path.Combine(modelRoot, "2026-trial");
        Directory.CreateDirectory(verDir);
        string ggufPath = Path.Combine(verDir, "sensevoice-small-q8.gguf");

        const uint F32 = 0;
        const uint Q8_0 = 8;
        const uint inputSize = 560;
        const uint outputSize = 512;
        const uint attentionHeads = 4;
        const uint numBlocks = 50;
        const uint tpBlocks = 20;
        const uint kernelSize = 11;
        const uint vocabSize = 25055;
        const uint blankId = 0;
        const ulong embedRows = 16;

        List<Tuple<string, ulong[], uint>> tensors = new List<Tuple<string, ulong[], uint>> {
            Tuple.Create("cmvn.shift", new ulong[] { 1 }, F32),
            Tuple.Create("cmvn.scale", new ulong[] { inputSize }, F32),
            Tuple.Create("encoder.after_norm.weight", new ulong[] { outputSize }, F32),
            Tuple.Create("encoder.after_norm.bias", new ulong[] { outputSize }, F32),
            Tuple.Create("encoder.tp_norm.weight", new ulong[] { outputSize }, F32),
            Tuple.Create("encoder.tp_norm.bias", new ulong[] { outputSize }, F32),
            Tuple.Create("ctc.ctc_lo.weight", new ulong[] { outputSize, vocabSize }, Q8_0),
            Tuple.Create("ctc.ctc_lo.bias", new ulong[] { vocabSize }, F32),
            Tuple.Create("embed.weight", new ulong[] { inputSize, embedRows }, F32)
        };

        Action<string, ulong, uint> addBlock = (prefix, inDim, qkvType) => {
            ulong d = outputSize;
            ulong k = kernelSize;
            tensors.Add(Tuple.Create(prefix + ".self_attn.linear_out.weight", new ulong[] { d, d }, Q8_0));
            tensors.Add(Tuple.Create(prefix + ".self_attn.linear_out.bias", new ulong[] { d }, F32));
            tensors.Add(Tuple.Create(prefix + ".self_attn.linear_q_k_v.weight", new ulong[] { inDim, 3 * d }, qkvType));
            tensors.Add(Tuple.Create(prefix + ".self_attn.linear_q_k_v.bias", new ulong[] { 3 * d }, F32));
            tensors.Add(Tuple.Create(prefix + ".self_attn.fsmn_block.weight", new ulong[] { d, k }, F32));
            tensors.Add(Tuple.Create(prefix + ".feed_forward.w_1.weight", new ulong[] { d, 4 * d }, Q8_0));
            tensors.Add(Tuple.Create(prefix + ".feed_forward.w_1.bias", new ulong[] { 4 * d }, F32));
            tensors.Add(Tuple.Create(prefix + ".feed_forward.w_2.weight", new ulong[] { 4 * d, d }, Q8_0));
            tensors.Add(Tuple.Create(prefix + ".feed_forward.w_2.bias", new ulong[] { d }, F32));
            tensors.Add(Tuple.Create(prefix + ".norm1.weight", new ulong[] { inDim }, F32));
            tensors.Add(Tuple.Create(prefix + ".norm1.bias", new ulong[] { inDim }, F32));
            tensors.Add(Tuple.Create(prefix + ".norm2.weight", new ulong[] { d }, F32));
            tensors.Add(Tuple.Create(prefix + ".norm2.bias", new ulong[] { d }, F32));
        };

        addBlock("encoder.encoders0.0", inputSize, F32);
        for (uint i = 0; i < numBlocks - 1; i++) addBlock("encoder.encoders." + i, outputSize, Q8_0);
        for (uint i = 0; i < tpBlocks; i++) addBlock("encoder.tp_encoders." + i, outputSize, Q8_0);

        byte[] headerBytes;
        ulong totalSize;
        using (MemoryStream ms = new MemoryStream(256 * 1024))
        using (BinaryWriter w = new BinaryWriter(ms, Encoding.UTF8, true)) {
            w.Write(Encoding.ASCII.GetBytes("GGUF"));
            w.Write((uint)3);
            w.Write((ulong)tensors.Count);
            w.Write((ulong)11);

            WriteGgufStr(w, "general.architecture");
            w.Write((uint)8);
            WriteGgufStr(w, "sensevoice-small");

            Tuple<string, uint>[] u32Kvs = new[] {
                Tuple.Create("sv.input_size", inputSize),
                Tuple.Create("sv.output_size", outputSize),
                Tuple.Create("sv.attention_heads", attentionHeads),
                Tuple.Create("sv.num_blocks", numBlocks),
                Tuple.Create("sv.tp_blocks", tpBlocks),
                Tuple.Create("sv.kernel_size", kernelSize),
                Tuple.Create("sv.vocab_size", vocabSize),
                Tuple.Create("sv.blank_id", blankId)
            };
            foreach (var kv in u32Kvs) {
                WriteGgufStr(w, kv.Item1);
                w.Write((uint)4);
                w.Write(kv.Item2);
            }

            WriteGgufStr(w, "sv.query_tokens");
            w.Write((uint)9);
            w.Write((uint)5);
            w.Write((ulong)4);
            foreach (int q in new[] { 0, 1, 2, 14 }) w.Write(q);

            WriteGgufStr(w, "sv.vocab");
            w.Write((uint)9);
            w.Write((uint)8);
            w.Write((ulong)vocabSize);
            for (uint i = 0; i < vocabSize; i++) WriteGgufStr(w, "a");

            const ulong align = 32;
            ulong nextOff = 0;
            ulong maxEnd = 0;
            foreach (var t in tensors) {
                WriteGgufStr(w, t.Item1);
                w.Write((uint)t.Item2.Length);
                foreach (ulong d in t.Item2) w.Write(d);
                w.Write(t.Item3);
                w.Write(nextOff);
                ulong nb = TensorNBytes(t.Item3, t.Item2);
                ulong end = nextOff + nb;
                if (end > maxEnd) maxEnd = end;
                ulong rem = end % align;
                nextOff = rem == 0 ? end : end + (align - rem);
            }

            w.Flush();
            headerBytes = ms.ToArray();
            ulong headerEnd = (ulong)headerBytes.Length;
            ulong remH = headerEnd % align;
            ulong dataOff = remH == 0 ? headerEnd : headerEnd + (align - remH);
            totalSize = dataOff + maxEnd;
        }

        using (FileStream fs = new FileStream(ggufPath, FileMode.Create, FileAccess.ReadWrite, FileShare.None)) {
            uint ignored;
            DeviceIoControl(fs.SafeFileHandle, FSCTL_SET_SPARSE, IntPtr.Zero, 0, IntPtr.Zero, 0, out ignored, IntPtr.Zero);
            fs.Write(headerBytes, 0, headerBytes.Length);
            fs.SetLength((long)totalSize);
        }

        string manifestPath = Path.Combine(modelRoot, "installed.json");
        string sha = new string('a', 64);
        string manifest = string.Format(
            "{{\"version\":\"2026-trial\",\"dir\":\"2026-trial\",\"fileName\":\"sensevoice-small-q8.gguf\",\"size\":{0},\"sha256\":\"{1}\",\"format\":\"sensevoice-small-1\"}}",
            totalSize, sha);
        File.WriteAllText(manifestPath, manifest, new UTF8Encoding(false));
        Console.WriteLine("Installed synthetic SenseVoice model: {0} (logical size={1} bytes)", ggufPath, totalSize);
    }

    private static int ObservePass(string name, string passDir, int durationMs, int intervalMs, StreamWriter summary) {
        Directory.CreateDirectory(passDir);
        Stopwatch sw = Stopwatch.StartNew();
        int step = 0;
        int voiceBarCount = 0;
        long firstVoiceBarMs = -1;
        long lastVoiceBarMs = -1;
        int helperSeenCount = 0;
        long firstHelperMs = -1;
        string lastWindowSig = "";
        string lastProcSig = "";

        while (true) {
            long elapsed = sw.ElapsedMilliseconds;
            string shotPath = Path.Combine(passDir, string.Format("t{0:D5}ms.png", step * intervalMs));
            CaptureScreen(shotPath);
            List<string> windows = FindVisibleKeyTaoWindows();
            string voiceProcs = DescribeProcesses("keytao-voice");
            string serverProcs = DescribeProcesses("keytao-windows-ime-server");
            string winSig = windows.Count == 0 ? "none" : string.Join("; ", windows);
            string procSig = string.Format("voice=[{0}] server=[{1}]", voiceProcs, serverProcs);

            foreach (string w in windows) {
                if (w.StartsWith("KeyTaoVoiceBar", StringComparison.OrdinalIgnoreCase)) {
                    voiceBarCount++;
                    if (firstVoiceBarMs < 0) firstVoiceBarMs = elapsed;
                    lastVoiceBarMs = elapsed;
                }
            }
            if (voiceProcs != "none") {
                helperSeenCount++;
                if (firstHelperMs < 0) firstHelperMs = elapsed;
            }

            if (step == 0 || winSig != lastWindowSig || procSig != lastProcSig) {
                string line = string.Format("[{0} t={1}ms] windows: {2} | {3}", name, elapsed, winSig, procSig);
                Console.WriteLine(line);
                summary.WriteLine(line);
                lastWindowSig = winSig;
                lastProcSig = procSig;
            }

            if (elapsed >= durationMs) break;
            step++;
            int targetMs = step * intervalMs;
            int waitMs = Math.Max(0, targetMs - (int)sw.ElapsedMilliseconds);
            if (waitMs > 0) PumpFor(waitMs);
        }

        List<string> editEvents = DrainEditKeyEvents();
        string editLine = string.Format("EDIT_MSGS {0}: [{1}]", name, string.Join(", ", editEvents));
        Console.WriteLine(editLine);
        summary.WriteLine(editLine);

        string recap = string.Format(
            "SUMMARY {0}: voiceBarTicks={1} (first={2}ms, last={3}ms), helperTicks={4} (first={5}ms)",
            name, voiceBarCount, firstVoiceBarMs, lastVoiceBarMs, helperSeenCount, firstHelperMs);
        Console.WriteLine(recap);
        summary.WriteLine(recap);
        summary.Flush();
        return voiceBarCount;
    }

    public static void Run(string outputDir) {
        Exception failure = null;
        Thread sta = new Thread(() => {
            try {
                RunOnSta(outputDir);
            } catch (Exception ex) {
                failure = ex;
            }
        });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        sta.Join();
        if (failure != null) {
            throw new InvalidOperationException("STA trial failed: " + failure, failure);
        }
    }

    private static void RunOnSta(string outputDir) {
        ITfThreadMgr threadMgr = null;
        object profilesObj = null;
        uint clientId = 0;
        IntPtr edit1 = IntPtr.Zero;
        IntPtr edit2 = IntPtr.Zero;

        using (StreamWriter summary = new StreamWriter(Path.Combine(outputDir, "observations.txt"), false, new UTF8Encoding(false))) {
            try {
                Type threadMgrType = Type.GetTypeFromCLSID(CLSID_TF_ThreadMgr);
                threadMgr = (ITfThreadMgr)Activator.CreateInstance(threadMgrType);
                int hr = threadMgr.Activate(out clientId);
                Marshal.ThrowExceptionForHR(hr);

                edit1 = CreateWindowExW(
                    WS_EX_CLIENTEDGE, "EDIT", "",
                    WS_OVERLAPPEDWINDOW | WS_VISIBLE | ES_LEFT | ES_AUTOHSCROLL,
                    80, 80, 680, 140,
                    IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
                if (edit1 == IntPtr.Zero) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW(edit1)");
                }
                SubclassEdit(edit1);
                ShowWindow(edit1, SW_SHOW);
                UpdateWindow(edit1);
                SetForegroundWindow(edit1);
                BringWindowToTop(edit1);
                SetFocus(edit1);
                PumpFor(200);

                Type profilesType = Type.GetTypeFromCLSID(CLSID_TF_InputProcessorProfiles);
                profilesObj = Activator.CreateInstance(profilesType);
                ITfInputProcessorProfileMgr profileMgr = (ITfInputProcessorProfileMgr)profilesObj;
                ITfInputProcessorProfiles profiles = (ITfInputProcessorProfiles)profilesObj;

                Guid clsid = CLSID_KeyTaoTextService;
                Guid profile = GUID_KeyTaoProfile;
                hr = profileMgr.ActivateProfile(
                    TF_PROFILETYPE_INPUTPROCESSOR, LANGID_ZH_CN, ref clsid, ref profile,
                    IntPtr.Zero, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
                Marshal.ThrowExceptionForHR(hr);
                hr = profiles.ActivateLanguageProfile(ref clsid, LANGID_ZH_CN, ref profile);
                Marshal.ThrowExceptionForHR(hr);
                PumpFor(300);

                IntPtr dll = GetModuleHandleW("keytao_windows_ime.dll");
                Console.WriteLine("keytao_windows_ime.dll loaded handle: 0x{0:X}", dll.ToInt64());
                summary.WriteLine("keytao_windows_ime.dll loaded handle: 0x{0:X}", dll.ToInt64());
                if (dll == IntPtr.Zero) {
                    throw new InvalidOperationException("keytao_windows_ime.dll was not loaded into the host process");
                }

                string mode = SetInputMode(threadMgr, false);
                IntPtr hkl = GetKeyboardLayout(0);
                Console.WriteLine("Initial mode='{0}', HKL=0x{1:X}, fg=0x{2:X}, edit1=0x{3:X}",
                    mode, hkl.ToInt64(), GetForegroundWindow().ToInt64(), edit1.ToInt64());
                summary.WriteLine("Initial mode='{0}', HKL=0x{1:X}", mode, hkl.ToInt64());

                // Allow background engine warmup to connect to running keytao-windows-ime-server.
                PumpFor(2500);

                // Mandatory control check before shortcuts: typing 'fj' MUST show KeyTaoCandidate.
                VerifyCandidateControl("before-shortcuts", Path.Combine(outputDir, "00-candidate-before.png"), summary);

                // Control pass WITHOUT Alt: set voiceHotkey to Control+Shift+F9, refresh state, press Ctrl+Shift+F9.
                Console.WriteLine("=== Control Pass 0: Non-Alt shortcut Control+Shift+F9 (no model) ===");
                summary.WriteLine("=== Control Pass 0: Non-Alt shortcut Control+Shift+F9 (no model) ===");
                WriteImeSettings("{\"voiceHotkey\":\"Control+Shift+F9\"}");
                PumpFor(400);
                // Refresh cached ImeState in TSF client from server.
                SendKeyTap((ushort)'F');
                PumpFor(120);
                SendKeyTap(VK_ESCAPE);
                PumpFor(300);
                DrainEditKeyEvents();
                SendCtrlShiftF9();
                ObservePass("pass0-ctrl-shift-f9-control", Path.Combine(outputDir, "pass0-ctrl-shift-f9-control"), 7000, 250, summary);

                // Restore default voiceHotkey (Control+Alt+r) and refresh cached ImeState.
                WriteImeSettings(null);
                PumpFor(400);
                SendKeyTap((ushort)'F');
                PumpFor(120);
                SendKeyTap(VK_ESCAPE);
                PumpFor(300);

                // Pass 1: No model installed -> default Left Ctrl+Alt+R.
                Console.WriteLine("=== Pass 1: No model, Chinese mode, Left Ctrl+Alt+R ===");
                summary.WriteLine("=== Pass 1: No model, Chinese mode, Left Ctrl+Alt+R ===");
                DrainEditKeyEvents();
                SendCtrlAltKey((ushort)'R', false);
                ObservePass("pass1-no-model", Path.Combine(outputDir, "pass1-no-model"), 15000, 250, summary);

                // Probe direct ITfKeystrokeMgr::TestKeyDown with KF_ALTDOWN for diagnostic comparison.
                ITfKeystrokeMgr keyMgr = threadMgr as ITfKeystrokeMgr;
                if (keyMgr != null) {
                    int eatenTest = -1;
                    // lParam with scan 0x13 ('R') and bit 29 (KF_ALTDOWN = 0x20000000).
                    int hrTest = keyMgr.TestKeyDown((UIntPtr)'R', (IntPtr)0x20130001, out eatenTest);
                    string probeLine = string.Format("PROBE ITfKeystrokeMgr::TestKeyDown(VK_R, KF_ALTDOWN): hr=0x{0:X8}, eaten={1}", hrTest, eatenTest);
                    Console.WriteLine(probeLine);
                    summary.WriteLine(probeLine);
                }

                // Pass 2: Install synthetic model passing check_model -> expect helper start + "没有找到麦克风".
                Console.WriteLine("=== Pass 2: Synthetic model, Chinese mode, Left Ctrl+Alt+R ===");
                summary.WriteLine("=== Pass 2: Synthetic model, Chinese mode, Left Ctrl+Alt+R ===");
                InstallSyntheticSenseVoiceModel();
                PumpFor(300);
                DrainEditKeyEvents();
                SendCtrlAltKey((ushort)'R', false);
                ObservePass("pass2-with-model", Path.Combine(outputDir, "pass2-with-model"), 15000, 250, summary);

                // Pass 3: First key after focus change to a fresh window/edit box.
                Console.WriteLine("=== Pass 3: First key after focus change, Left Ctrl+Alt+R ===");
                summary.WriteLine("=== Pass 3: First key after focus change, Left Ctrl+Alt+R ===");
                edit2 = CreateWindowExW(
                    WS_EX_CLIENTEDGE, "EDIT", "",
                    WS_OVERLAPPEDWINDOW | WS_VISIBLE | ES_LEFT | ES_AUTOHSCROLL,
                    140, 260, 680, 140,
                    IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
                if (edit2 == IntPtr.Zero) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW(edit2)");
                }
                SubclassEdit(edit2);
                ShowWindow(edit2, SW_SHOW);
                UpdateWindow(edit2);
                SetForegroundWindow(edit2);
                BringWindowToTop(edit2);
                SetFocus(edit2);
                PumpFor(350);
                DrainEditKeyEvents();
                SendCtrlAltKey((ushort)'R', false);
                ObservePass("pass3-first-key-after-focus", Path.Combine(outputDir, "pass3-first-key-after-focus"), 8000, 250, summary);

                // Pass 4: English mode.
                Console.WriteLine("=== Pass 4: English mode, Left Ctrl+Alt+R ===");
                summary.WriteLine("=== Pass 4: English mode, Left Ctrl+Alt+R ===");
                string enMode = SetInputMode(threadMgr, true);
                SendKeyTap((ushort)'A');
                PumpFor(200);
                StringBuilder editText = new StringBuilder(64);
                GetWindowTextW(edit2, editText, editText.Capacity);
                Console.WriteLine("English mode='{0}', edit2 text='{1}'", enMode, editText.ToString());
                summary.WriteLine("English mode='{0}', edit2 text='{1}'", enMode, editText.ToString());
                DrainEditKeyEvents();
                SendCtrlAltKey((ushort)'R', false);
                ObservePass("pass4-english-mode", Path.Combine(outputDir, "pass4-english-mode"), 8000, 250, summary);

                // Pass 5: Right Alt (Left Ctrl + Right Alt + R) in Chinese mode.
                Console.WriteLine("=== Pass 5: Chinese mode, Left Ctrl + Right Alt + R ===");
                summary.WriteLine("=== Pass 5: Chinese mode, Left Ctrl + Right Alt + R ===");
                string zhMode = SetInputMode(threadMgr, false);
                Console.WriteLine("Mode before Right Alt='{0}', HKL=0x{1:X}", zhMode, GetKeyboardLayout(0).ToInt64());
                summary.WriteLine("Mode before Right Alt='{0}', HKL=0x{1:X}", zhMode, GetKeyboardLayout(0).ToInt64());
                DrainEditKeyEvents();
                SendCtrlAltKey((ushort)'R', true);
                ObservePass("pass5-right-alt", Path.Combine(outputDir, "pass5-right-alt"), 8000, 250, summary);

                // Pass 6: Hold Left Ctrl+Alt+R down for 1.5 s (repeat suppression: exactly one toggle).
                Console.WriteLine("=== Pass 6: Held Left Ctrl+Alt+R for 1.5 s ===");
                summary.WriteLine("=== Pass 6: Held Left Ctrl+Alt+R for 1.5 s ===");
                DrainEditKeyEvents();
                SendCtrlAltKeyHeld((ushort)'R', 1500);
                ObservePass("pass6-held-repeat", Path.Combine(outputDir, "pass6-held-repeat"), 6000, 250, summary);

                // Pass 7: AI shortcuts Ctrl+Alt+A, Ctrl+Alt+T, Ctrl+Alt+P (check edit WM_SYSKEYDOWN + log lines).
                Console.WriteLine("=== Pass 7: AI shortcuts Ctrl+Alt+A / T / P ===");
                summary.WriteLine("=== Pass 7: AI shortcuts Ctrl+Alt+A / T / P ===");
                foreach (char ch in new[] { 'A', 'T', 'P' }) {
                    SetForegroundWindow(edit2);
                    SetFocus(edit2);
                    PumpFor(150);
                    DrainEditKeyEvents();
                    SendCtrlAltKey((ushort)ch, false);
                    PumpFor(600);
                    List<string> aiEditMsgs = DrainEditKeyEvents();
                    string aiLine = string.Format("AI Ctrl+Alt+{0}: editMsgs=[{1}]", ch, string.Join(", ", aiEditMsgs));
                    Console.WriteLine(aiLine);
                    summary.WriteLine(aiLine);
                }
                foreach (Process appProc in Process.GetProcessesByName("keytao-app")) {
                    try { appProc.Kill(); } catch {} finally { appProc.Dispose(); }
                }
                PumpFor(250);

                // Mandatory control check AFTER all shortcut passes.
                SetForegroundWindow(edit1);
                SetFocus(edit1);
                PumpFor(250);
                VerifyCandidateControl("after-shortcuts", Path.Combine(outputDir, "99-candidate-after.png"), summary);

                // Pass 8: Switch to another input profile (US keyboard layout 0x0409) and verify Ctrl+Alt+R is no longer eaten.
                Console.WriteLine("=== Pass 8: Switch profile away from KeyTao -> Ctrl+Alt+R must reach edit control ===");
                summary.WriteLine("=== Pass 8: Switch profile away from KeyTao -> Ctrl+Alt+R must reach edit control ===");
                Guid emptyGuid = Guid.Empty;
                int hrSwitch = profileMgr.ActivateProfile(
                    TF_PROFILETYPE_KEYBOARDLAYOUT, LANGID_EN_US, ref emptyGuid, ref emptyGuid,
                    (IntPtr)0x04090409, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
                PumpFor(350);
                DrainEditKeyEvents();
                SendCtrlAltKey((ushort)'R', false);
                PumpFor(300);
                List<string> afterSwitchMsgs = DrainEditKeyEvents();
                string switchLine = string.Format("AFTER_PROFILE_SWITCH hr=0x{0:X8} editMsgs=[{1}]", hrSwitch, string.Join(", ", afterSwitchMsgs));
                Console.WriteLine(switchLine);
                summary.WriteLine(switchLine);
                summary.Flush();
            } finally {
                if (edit2 != IntPtr.Zero) DestroyWindow(edit2);
                if (edit1 != IntPtr.Zero) DestroyWindow(edit1);
                if (profilesObj != null) Marshal.ReleaseComObject(profilesObj);
                if (threadMgr != null) {
                    if (clientId != 0) threadMgr.Deactivate();
                    Marshal.ReleaseComObject(threadMgr);
                }
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $csharp -ReferencedAssemblies @("System.Drawing")
    [KeyTaoVoiceTrialHost]::Run($OutputDir)

    # Give runtime logger time to flush buffered records.
    Start-Sleep -Milliseconds 600
} finally {
    Copy-KeyTaoLogs
    if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
        try { $script:ServerProc.Kill() } catch {}
    }
    try { Stop-Transcript | Out-Null } catch {}
}
