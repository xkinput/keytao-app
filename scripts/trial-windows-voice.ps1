param(
    [string]$ReleaseTag = "v4.0.0-alpha.4",
    [string]$InstallerPath = "",
    [string]$InstallerUrl = "",
    [string]$Repository = "keytao-org/keytao-app",
    [string]$OutputDir = (Join-Path $env:TEMP "windows-voice-trial"),
    [switch]$ExpectBroken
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

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText((Join-Path $userRoot "runtime-log.json"), '{"enabled":true,"level":"verbose"}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $runtimeRoot ".keytao-migration.json"), '{"version":1,"runtime_package":"builtin/keytao"}', $utf8NoBom)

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
    foreach ($extra in @("engine-status.json", "runtime-log.json", "keytao-ime.json", "keytao-ime.reload")) {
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

    Write-Section "Compile and Run C# Classic EDIT + WPF TSF-Aware Hosts"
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
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;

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
    private static readonly List<string> CapturedEvents = new List<string>();
    private static readonly List<PassResult> PassResults = new List<PassResult>();
    private static long ReloadCounter = 0;

    private struct PassResult {
        public string Name;
        public string Expected;
        public string Actual;
        public bool Passed;
    }

    private struct ObserveResult {
        public int VoiceBarTicks;
        public long FirstVoiceBarMs;
        public long LastVoiceBarMs;
        public int HelperTicks;
        public List<string> Events;
    }

    private static void RecordPass(string name, string expected, string actual, bool passed, StreamWriter summary) {
        PassResults.Add(new PassResult {
            Name = name,
            Expected = expected,
            Actual = actual,
            Passed = passed
        });
        string line = string.Format("EXPECT [{0}] {1} | expected={2} | actual={3}",
            passed ? "PASS" : "FAIL", name, expected, actual);
        Console.WriteLine(line);
        summary.WriteLine(line);
        summary.Flush();
    }

    private static bool EventsContainRawEditVk(List<string> evs, ushort vk) {
        string needle = string.Format("WM_KEYDOWN(vk=0x{0:X2},", vk);
        string sysNeedle = string.Format("WM_SYSKEYDOWN(vk=0x{0:X2},", vk);
        foreach (string e in evs) {
            if (e.Contains(needle) || e.Contains(sysNeedle)) return true;
        }
        return false;
    }

    private static bool EventsContainRawWpfKey(List<string> evs, string keyName) {
        string needle = "PreviewKeyDown(Key=" + keyName + ",";
        foreach (string e in evs) {
            if (e.Contains(needle)) return true;
        }
        return false;
    }

    [DllImport("msctf.dll")]
    private static extern int TF_GetThreadMgr([MarshalAs(UnmanagedType.Interface)] out ITfThreadMgr pptim);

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

    private static string MsgName(uint msg) {
        if (msg == WM_KEYDOWN) return "WM_KEYDOWN";
        if (msg == WM_KEYUP) return "WM_KEYUP";
        if (msg == WM_SYSKEYDOWN) return "WM_SYSKEYDOWN";
        if (msg == WM_SYSKEYUP) return "WM_SYSKEYUP";
        if (msg == WM_CHAR) return "WM_CHAR";
        if (msg == WM_SYSCHAR) return "WM_SYSCHAR";
        return null;
    }

    private static IntPtr EditSubclassProc(IntPtr hWnd, uint msg, UIntPtr wParam, IntPtr lParam) {
        string label = MsgName(msg);
        if (label != null) {
            CapturedEvents.Add(string.Format("{0}(vk=0x{1:X2},lp=0x{2:X8})",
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

    private static List<string> DrainEvents() {
        List<string> copy = new List<string>(CapturedEvents);
        CapturedEvents.Clear();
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

    private static void PumpWpfFor(int ms) {
        Stopwatch sw = Stopwatch.StartNew();
        do {
            DispatcherFrame frame = new DispatcherFrame();
            Dispatcher.CurrentDispatcher.BeginInvoke(
                DispatcherPriority.Background,
                new DispatcherOperationCallback(f => { ((DispatcherFrame)f).Continue = false; return null; }),
                frame);
            Dispatcher.PushFrame(frame);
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

    private static void SendCtrlAltKey(ushort keyVk, bool rightAlt, Action<int> pump) {
        ushort altVk = rightAlt ? VK_RMENU : VK_LMENU;
        ushort altScan = 0x38;
        ushort ctrlScan = 0x1D;
        ushort keyScan = (ushort)MapVirtualKeyW(keyVk, MAPVK_VK_TO_VSC);

        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false));
        pump(30);
        SendSingle(MakeKeyInput(altVk, altScan, false, rightAlt));
        pump(30);
        SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
        pump(40);
        SendSingle(MakeKeyInput(keyVk, keyScan, true, false));
        pump(30);
        SendSingle(MakeKeyInput(altVk, altScan, true, rightAlt));
        pump(30);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, true, false));
    }

    private static void SendCtrlAltKeyHeld(ushort keyVk, int holdMs, Action<int> pump) {
        ushort altScan = 0x38;
        ushort ctrlScan = 0x1D;
        ushort keyScan = (ushort)MapVirtualKeyW(keyVk, MAPVK_VK_TO_VSC);

        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false));
        pump(30);
        SendSingle(MakeKeyInput(VK_LMENU, altScan, false, false));
        pump(30);
        SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
        Stopwatch sw = Stopwatch.StartNew();
        pump(450);
        while (sw.ElapsedMilliseconds < holdMs) {
            SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
            pump(40);
        }
        SendSingle(MakeKeyInput(keyVk, keyScan, true, false));
        pump(30);
        SendSingle(MakeKeyInput(VK_LMENU, altScan, true, false));
        pump(30);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, true, false));
    }

    private static void SendCtrlShiftF9(Action<int> pump) {
        ushort ctrlScan = 0x1D;
        ushort shiftScan = 0x2A;
        ushort f9Scan = (ushort)MapVirtualKeyW(VK_F9, MAPVK_VK_TO_VSC);

        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false));
        pump(30);
        SendSingle(MakeKeyInput(VK_LSHIFT, shiftScan, false, false));
        pump(30);
        SendSingle(MakeKeyInput(VK_F9, f9Scan, false, false));
        pump(40);
        SendSingle(MakeKeyInput(VK_F9, f9Scan, true, false));
        pump(30);
        SendSingle(MakeKeyInput(VK_LSHIFT, shiftScan, true, false));
        pump(30);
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

    private static string GetInputModeChar(ITfThreadMgr threadMgr, Action<int> pump) {
        ITfLangBarItemMgr itemMgr = threadMgr as ITfLangBarItemMgr;
        if (itemMgr == null) return "";
        Guid guid = GUID_LBI_INPUTMODE;
        object itemObj = null;
        for (int attempt = 0; attempt < 40; attempt++) {
            int hr = itemMgr.GetItem(ref guid, out itemObj);
            if (hr == 0 && itemObj != null) break;
            pump(50);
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

    private static string SetInputMode(ITfThreadMgr threadMgr, bool english, Action<int> pump) {
        string target = english ? "\u82F1" : "\u4E2D";
        string current = GetInputModeChar(threadMgr, pump);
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
                        pump(200);
                    }
                } finally {
                    Marshal.ReleaseComObject(itemObj);
                }
            }
        }
        current = GetInputModeChar(threadMgr, pump);
        if (current != target) {
            SendKeyTap(VK_LSHIFT);
            pump(200);
            current = GetInputModeChar(threadMgr, pump);
        }
        return current;
    }

    private static void WriteImeSettingsAndReloadStamp(string jsonOrNull) {
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string root = Path.Combine(appData, "keytao");
        string settingsPath = Path.Combine(root, "keytao-ime.json");
        UTF8Encoding utf8 = new UTF8Encoding(false);
        if (jsonOrNull == null) {
            if (File.Exists(settingsPath)) File.Delete(settingsPath);
        } else {
            File.WriteAllText(settingsPath, jsonOrNull, utf8);
        }
        // Match ReloadStamp::write_package in crates/keytao-core/src/reload_stamp.rs.
        long nanos = (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).Ticks * 100L
            + Interlocked.Increment(ref ReloadCounter);
        string reloadPath = Path.Combine(root, "keytao-ime.reload");
        File.WriteAllText(reloadPath, string.Format("package:builtin/keytao:{0}\n", nanos), utf8);
    }

    private static void KillSpawnedApp() {
        foreach (Process appProc in Process.GetProcessesByName("keytao-app")) {
            try { appProc.Kill(); } catch {} finally { appProc.Dispose(); }
        }
    }

    private static void VerifyCandidateControl(string label, string shotPath, Action<int> pump, StreamWriter summary) {
        DrainEvents();
        SendKeyTap((ushort)'F');
        pump(120);
        SendKeyTap((ushort)'J');
        pump(450);
        List<string> candWindows = FindVisibleKeyTaoWindows();
        CaptureScreen(shotPath);
        List<string> evs = DrainEvents();
        bool hasCand = false;
        foreach (string w in candWindows) {
            if (w.StartsWith("KeyTaoCandidate", StringComparison.OrdinalIgnoreCase)) {
                hasCand = true;
                break;
            }
        }
        string info = string.Format("CONTROL[{0}] candidate={1} windows=[{2}] events=[{3}] server=[{4}]",
            label, hasCand, string.Join("; ", candWindows), string.Join(", ", evs),
            DescribeProcesses("keytao-windows-ime-server"));
        Console.WriteLine(info);
        summary.WriteLine(info);
        summary.Flush();
        SendKeyTap(VK_ESCAPE);
        pump(350);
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

    private static ObserveResult ObservePass(
        string name,
        string passDir,
        int durationMs,
        int intervalMs,
        Action<int> pump,
        StreamWriter summary
    ) {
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
            if (waitMs > 0) pump(waitMs);
        }

        List<string> evs = DrainEvents();
        string evLine = string.Format("EVENTS {0}: [{1}]", name, string.Join(", ", evs));
        Console.WriteLine(evLine);
        summary.WriteLine(evLine);

        string recap = string.Format(
            "SUMMARY {0}: voiceBarTicks={1} (first={2}ms, last={3}ms), helperTicks={4} (first={5}ms)",
            name, voiceBarCount, firstVoiceBarMs, lastVoiceBarMs, helperSeenCount, firstHelperMs);
        Console.WriteLine(recap);
        summary.WriteLine(recap);
        summary.Flush();
        return new ObserveResult {
            VoiceBarTicks = voiceBarCount,
            FirstVoiceBarMs = firstVoiceBarMs,
            LastVoiceBarMs = lastVoiceBarMs,
            HelperTicks = helperSeenCount,
            Events = evs
        };
    }

    private static void RecordVoiceBarPass(string name, bool expectedVisible, ObserveResult res, StreamWriter summary) {
        bool actualVisible = res.VoiceBarTicks > 0;
        string actual = string.Format("voiceBar={0} (ticks={1}, first={2}ms, last={3}ms)",
            actualVisible ? "yes" : "no", res.VoiceBarTicks, res.FirstVoiceBarMs, res.LastVoiceBarMs);
        RecordPass(name, expectedVisible ? "voiceBar=yes" : "voiceBar=no", actual, actualVisible == expectedVisible, summary);
    }

    public static void Run(string outputDir, bool expectBroken) {
        PassResults.Clear();
        using (StreamWriter summary = new StreamWriter(Path.Combine(outputDir, "observations.txt"), false, new UTF8Encoding(false))) {
            RunSta("Classic EDIT host", () => RunClassicEditHost(outputDir, summary));
            RunSta("WPF TSF-aware host", () => RunWpfHost(outputDir, summary));

            summary.WriteLine("");
            summary.WriteLine("================ PASS SUMMARY TABLE ================");
            Console.WriteLine("");
            Console.WriteLine("================ PASS SUMMARY TABLE ================");
            int failed = 0;
            foreach (PassResult r in PassResults) {
                if (!r.Passed) failed++;
                string row = string.Format("{0,-4} | {1,-44} | exp={2,-18} | {3}",
                    r.Passed ? "PASS" : "FAIL", r.Name, r.Expected, r.Actual);
                Console.WriteLine(row);
                summary.WriteLine(row);
            }
            string totals = string.Format("TOTAL: {0} passes, {1} passed, {2} failed (expectBroken={3})",
                PassResults.Count, PassResults.Count - failed, failed, expectBroken);
            Console.WriteLine(totals);
            summary.WriteLine(totals);
            summary.Flush();

            if (failed > 0 && !expectBroken) {
                throw new InvalidOperationException(string.Format(
                    "Trial failed: {0} of {1} expected pass(es) did not match (pass -ExpectBroken for baseline alpha.4 runs).",
                    failed, PassResults.Count));
            }
        }
    }

    private static void RunSta(string label, Action action) {
        Exception failure = null;
        Thread sta = new Thread(() => {
            try {
                action();
            } catch (Exception ex) {
                failure = ex;
            }
        });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        sta.Join();
        if (failure != null) {
            throw new InvalidOperationException(label + " failed: " + failure, failure);
        }
    }

    private static void FocusEdit(IntPtr hwnd, Action<int> pump) {
        SetForegroundWindow(hwnd);
        BringWindowToTop(hwnd);
        SetFocus(hwnd);
        pump(350);
    }

    private static void RunClassicEditHost(string outputDir, StreamWriter summary) {
        Console.WriteLine("================ HOST 1: Classic Win32 EDIT ================");
        summary.WriteLine("================ HOST 1: Classic Win32 EDIT ================");
        ITfThreadMgr threadMgr = null;
        object profilesObj = null;
        uint clientId = 0;
        IntPtr edit1 = IntPtr.Zero;
        IntPtr edit2 = IntPtr.Zero;

        try {
            Type threadMgrType = Type.GetTypeFromCLSID(CLSID_TF_ThreadMgr);
            threadMgr = (ITfThreadMgr)Activator.CreateInstance(threadMgrType);
            Marshal.ThrowExceptionForHR(threadMgr.Activate(out clientId));

            edit1 = CreateWindowExW(
                WS_EX_CLIENTEDGE, "EDIT", "",
                WS_OVERLAPPEDWINDOW | WS_VISIBLE | ES_LEFT | ES_AUTOHSCROLL,
                80, 80, 680, 140,
                IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
            edit2 = CreateWindowExW(
                WS_EX_CLIENTEDGE, "EDIT", "",
                WS_OVERLAPPEDWINDOW | WS_VISIBLE | ES_LEFT | ES_AUTOHSCROLL,
                140, 260, 680, 140,
                IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
            if (edit1 == IntPtr.Zero || edit2 == IntPtr.Zero) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW(edit)");
            }
            SubclassEdit(edit1);
            SubclassEdit(edit2);
            ShowWindow(edit1, SW_SHOW);
            ShowWindow(edit2, SW_SHOW);
            UpdateWindow(edit1);
            UpdateWindow(edit2);
            FocusEdit(edit1, PumpFor);

            Type profilesType = Type.GetTypeFromCLSID(CLSID_TF_InputProcessorProfiles);
            profilesObj = Activator.CreateInstance(profilesType);
            ITfInputProcessorProfileMgr profileMgr = (ITfInputProcessorProfileMgr)profilesObj;
            ITfInputProcessorProfiles profiles = (ITfInputProcessorProfiles)profilesObj;

            Guid clsid = CLSID_KeyTaoTextService;
            Guid profile = GUID_KeyTaoProfile;
            Marshal.ThrowExceptionForHR(profileMgr.ActivateProfile(
                TF_PROFILETYPE_INPUTPROCESSOR, LANGID_ZH_CN, ref clsid, ref profile,
                IntPtr.Zero, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE));
            Marshal.ThrowExceptionForHR(profiles.ActivateLanguageProfile(ref clsid, LANGID_ZH_CN, ref profile));
            PumpFor(300);

            IntPtr dll = GetModuleHandleW("keytao_windows_ime.dll");
            Console.WriteLine("keytao_windows_ime.dll loaded handle: 0x{0:X}", dll.ToInt64());
            summary.WriteLine("keytao_windows_ime.dll loaded handle: 0x{0:X}", dll.ToInt64());
            if (dll == IntPtr.Zero) {
                throw new InvalidOperationException("keytao_windows_ime.dll was not loaded");
            }

            string mode = SetInputMode(threadMgr, false, PumpFor);
            IntPtr hkl = GetKeyboardLayout(0);
            Console.WriteLine("Initial mode='{0}', HKL=0x{1:X}", mode, hkl.ToInt64());
            summary.WriteLine("Initial mode='{0}', HKL=0x{1:X}", mode, hkl.ToInt64());
            PumpFor(2500);

            // Mandatory control check BEFORE shortcuts.
            VerifyCandidateControl("edit-before", Path.Combine(outputDir, "00-edit-candidate-before.png"), PumpFor, summary);

            // Pass 0: Non-Alt shortcut Control+Shift+F9 (write setting + reload stamp) as FIRST KEY after focus change!
            Console.WriteLine("=== Pass 0a: Non-Alt Control+Shift+F9 (no model, FIRST key after focus) ===");
            summary.WriteLine("=== Pass 0a: Non-Alt Control+Shift+F9 (no model, FIRST key after focus) ===");
            WriteImeSettingsAndReloadStamp("{\"voiceHotkey\":\"Control+Shift+F9\"}");
            PumpFor(1100);
            FocusEdit(edit2, PumpFor);
            PumpFor(1500);
            DrainEvents();
            SendCtrlShiftF9(PumpFor);
            RecordVoiceBarPass("edit-pass0a-ctrl-shift-f9-first-key", true,
                ObservePass("edit-pass0a-ctrl-shift-f9-first-key", Path.Combine(outputDir, "edit-pass0a-ctrl-shift-f9-first-key"), 5500, 250, PumpFor, summary),
                summary);

            Console.WriteLine("=== Pass 0b: Non-Alt Control+Shift+F9 (no model, AFTER typing) ===");
            summary.WriteLine("=== Pass 0b: Non-Alt Control+Shift+F9 (no model, AFTER typing) ===");
            SendKeyTap((ushort)'F'); PumpFor(100); SendKeyTap(VK_ESCAPE); PumpFor(250);
            DrainEvents();
            SendCtrlShiftF9(PumpFor);
            RecordVoiceBarPass("edit-pass0b-ctrl-shift-f9-after-typing", true,
                ObservePass("edit-pass0b-ctrl-shift-f9-after-typing", Path.Combine(outputDir, "edit-pass0b-ctrl-shift-f9-after-typing"), 5500, 250, PumpFor, summary),
                summary);

            // Restore default Control+Alt+r + reload stamp.
            WriteImeSettingsAndReloadStamp(null);
            PumpFor(1100);

            // Pass 1a / 1b: No model, Left Ctrl+Alt+R (first key after focus, then after typing).
            Console.WriteLine("=== Pass 1a: No model, Left Ctrl+Alt+R (FIRST key after focus) ===");
            summary.WriteLine("=== Pass 1a: No model, Left Ctrl+Alt+R (FIRST key after focus) ===");
            FocusEdit(edit1, PumpFor);
            PumpFor(1500);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            RecordVoiceBarPass("edit-pass1a-no-model-first-key", true,
                ObservePass("edit-pass1a-no-model-first-key", Path.Combine(outputDir, "edit-pass1a-no-model-first-key"), 5500, 250, PumpFor, summary),
                summary);

            Console.WriteLine("=== Pass 1b: No model, Left Ctrl+Alt+R (AFTER typing) ===");
            summary.WriteLine("=== Pass 1b: No model, Left Ctrl+Alt+R (AFTER typing) ===");
            SendKeyTap((ushort)'F'); PumpFor(100); SendKeyTap(VK_ESCAPE); PumpFor(250);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            RecordVoiceBarPass("edit-pass1b-no-model-after-typing", true,
                ObservePass("edit-pass1b-no-model-after-typing", Path.Combine(outputDir, "edit-pass1b-no-model-after-typing"), 5500, 250, PumpFor, summary),
                summary);

            // Pass 2a / 2b: Synthetic model, Left Ctrl+Alt+R (first key after focus, then after typing).
            InstallSyntheticSenseVoiceModel();
            PumpFor(300);
            Console.WriteLine("=== Pass 2a: Synthetic model, Left Ctrl+Alt+R (FIRST key after focus) ===");
            summary.WriteLine("=== Pass 2a: Synthetic model, Left Ctrl+Alt+R (FIRST key after focus) ===");
            FocusEdit(edit2, PumpFor);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            RecordVoiceBarPass("edit-pass2a-model-first-key", true,
                ObservePass("edit-pass2a-model-first-key", Path.Combine(outputDir, "edit-pass2a-model-first-key"), 5500, 250, PumpFor, summary),
                summary);

            Console.WriteLine("=== Pass 2b: Synthetic model, Left Ctrl+Alt+R (AFTER typing) ===");
            summary.WriteLine("=== Pass 2b: Synthetic model, Left Ctrl+Alt+R (AFTER typing) ===");
            SendKeyTap((ushort)'F'); PumpFor(100); SendKeyTap(VK_ESCAPE); PumpFor(250);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            RecordVoiceBarPass("edit-pass2b-model-after-typing", true,
                ObservePass("edit-pass2b-model-after-typing", Path.Combine(outputDir, "edit-pass2b-model-after-typing"), 5500, 250, PumpFor, summary),
                summary);

            // Pass 4a / 4b: English mode (first key after focus, then after typing 'a').
            Console.WriteLine("=== Pass 4a: English mode, Left Ctrl+Alt+R (FIRST key after focus) ===");
            summary.WriteLine("=== Pass 4a: English mode, Left Ctrl+Alt+R (FIRST key after focus) ===");
            string enMode = SetInputMode(threadMgr, true, PumpFor);
            FocusEdit(edit1, PumpFor);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            RecordVoiceBarPass("edit-pass4a-english-first-key", true,
                ObservePass("edit-pass4a-english-first-key", Path.Combine(outputDir, "edit-pass4a-english-first-key"), 5000, 250, PumpFor, summary),
                summary);

            Console.WriteLine("=== Pass 4b: English mode, Left Ctrl+Alt+R (AFTER typing 'a') ===");
            summary.WriteLine("=== Pass 4b: English mode, Left Ctrl+Alt+R (AFTER typing 'a') ===");
            SendKeyTap((ushort)'A'); PumpFor(200);
            StringBuilder editText = new StringBuilder(64);
            GetWindowTextW(edit1, editText, editText.Capacity);
            Console.WriteLine("English mode='{0}', edit1 text='{1}'", enMode, editText.ToString());
            summary.WriteLine("English mode='{0}', edit1 text='{1}'", enMode, editText.ToString());
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            RecordVoiceBarPass("edit-pass4b-english-after-typing", true,
                ObservePass("edit-pass4b-english-after-typing", Path.Combine(outputDir, "edit-pass4b-english-after-typing"), 5000, 250, PumpFor, summary),
                summary);

            // Pass 5a / 5b: Right Alt (first key after focus, then after typing).
            string zhMode = SetInputMode(threadMgr, false, PumpFor);
            Console.WriteLine("=== Pass 5a: Right Alt, Left Ctrl + Right Alt + R (FIRST key after focus, mode='{0}', HKL=0x{1:X}) ===", zhMode, GetKeyboardLayout(0).ToInt64());
            summary.WriteLine("=== Pass 5a: Right Alt, Left Ctrl + Right Alt + R (FIRST key after focus) ===");
            FocusEdit(edit2, PumpFor);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', true, PumpFor);
            RecordVoiceBarPass("edit-pass5a-right-alt-first-key", true,
                ObservePass("edit-pass5a-right-alt-first-key", Path.Combine(outputDir, "edit-pass5a-right-alt-first-key"), 5000, 250, PumpFor, summary),
                summary);

            Console.WriteLine("=== Pass 5b: Right Alt, Left Ctrl + Right Alt + R (AFTER typing) ===");
            summary.WriteLine("=== Pass 5b: Right Alt, Left Ctrl + Right Alt + R (AFTER typing) ===");
            SendKeyTap((ushort)'F'); PumpFor(100); SendKeyTap(VK_ESCAPE); PumpFor(250);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', true, PumpFor);
            RecordVoiceBarPass("edit-pass5b-right-alt-after-typing", true,
                ObservePass("edit-pass5b-right-alt-after-typing", Path.Combine(outputDir, "edit-pass5b-right-alt-after-typing"), 5000, 250, PumpFor, summary),
                summary);

            // Pass 6: Held Left Ctrl+Alt+R for 1.5 s (must toggle once, not cancel itself).
            Console.WriteLine("=== Pass 6: Held Left Ctrl+Alt+R for 1.5 s ===");
            summary.WriteLine("=== Pass 6: Held Left Ctrl+Alt+R for 1.5 s ===");
            DrainEvents();
            SendCtrlAltKeyHeld((ushort)'R', 1500, PumpFor);
            RecordVoiceBarPass("edit-pass6-held-repeat", true,
                ObservePass("edit-pass6-held-repeat", Path.Combine(outputDir, "edit-pass6-held-repeat"), 5000, 250, PumpFor, summary),
                summary);

            // Pass 7: AI shortcuts Ctrl+Alt+A / T / P — kill app & return focus cleanly between each, testing first key after focus came back.
            Console.WriteLine("=== Pass 7: AI shortcuts Ctrl+Alt+A / T / P (first key after focus returns) ===");
            summary.WriteLine("=== Pass 7: AI shortcuts Ctrl+Alt+A / T / P (first key after focus returns) ===");
            foreach (char ch in new[] { 'A', 'T', 'P' }) {
                KillSpawnedApp();
                PumpFor(250);
                IntPtr targetEdit = (ch == 'T') ? edit1 : edit2;
                FocusEdit(targetEdit, PumpFor);
                DrainEvents();
                SendCtrlAltKey((ushort)ch, false, PumpFor);
                PumpFor(600);
                List<string> evsFirst = DrainEvents();
                bool eatenFirst = !EventsContainRawEditVk(evsFirst, (ushort)ch);
                string lineFirst = string.Format("AI Ctrl+Alt+{0} (first-key-after-focus): events=[{1}]", ch, string.Join(", ", evsFirst));
                Console.WriteLine(lineFirst);
                summary.WriteLine(lineFirst);
                RecordPass("edit-pass7-ai-" + ch + "-first-key", "eaten=yes",
                    "eaten=" + (eatenFirst ? "yes" : "no"), eatenFirst, summary);

                KillSpawnedApp();
                PumpFor(250);
                FocusEdit(targetEdit, PumpFor);
                SendKeyTap((ushort)'F'); PumpFor(100); SendKeyTap(VK_ESCAPE); PumpFor(250);
                DrainEvents();
                SendCtrlAltKey((ushort)ch, false, PumpFor);
                PumpFor(600);
                List<string> evsTyped = DrainEvents();
                bool eatenTyped = !EventsContainRawEditVk(evsTyped, (ushort)ch);
                string lineTyped = string.Format("AI Ctrl+Alt+{0} (after-typing): events=[{1}]", ch, string.Join(", ", evsTyped));
                Console.WriteLine(lineTyped);
                summary.WriteLine(lineTyped);
                RecordPass("edit-pass7-ai-" + ch + "-after-typing", "eaten=yes",
                    "eaten=" + (eatenTyped ? "yes" : "no"), eatenTyped, summary);
            }
            KillSpawnedApp();
            PumpFor(250);

            // Mandatory control check AFTER all EDIT shortcut passes.
            FocusEdit(edit1, PumpFor);
            VerifyCandidateControl("edit-after", Path.Combine(outputDir, "99-edit-candidate-after.png"), PumpFor, summary);

            // Pass 8: Switch profile away from KeyTao -> Ctrl+Alt+R must reach edit control.
            Console.WriteLine("=== Pass 8: Switch profile away from KeyTao ===");
            summary.WriteLine("=== Pass 8: Switch profile away from KeyTao ===");
            Guid emptyGuid = Guid.Empty;
            int hrSwitch = profileMgr.ActivateProfile(
                TF_PROFILETYPE_KEYBOARDLAYOUT, LANGID_EN_US, ref emptyGuid, ref emptyGuid,
                (IntPtr)0x04090409, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
            PumpFor(350);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpFor);
            PumpFor(300);
            List<string> afterSwitch = DrainEvents();
            bool rawAfterSwitch = EventsContainRawEditVk(afterSwitch, (ushort)'R');
            string switchLine = string.Format("EDIT_AFTER_PROFILE_SWITCH hr=0x{0:X8} events=[{1}]", hrSwitch, string.Join(", ", afterSwitch));
            Console.WriteLine(switchLine);
            summary.WriteLine(switchLine);
            RecordPass("edit-pass8-after-profile-switch", "eaten=no",
                "eaten=" + (rawAfterSwitch ? "no" : "yes"), rawAfterSwitch, summary);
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

    private static void RunWpfHost(string outputDir, StreamWriter summary) {
        Console.WriteLine("================ HOST 2: WPF TextBox (TSF-Aware) ================");
        summary.WriteLine("================ HOST 2: WPF TextBox (TSF-Aware) ================");
        object profilesObj = null;
        ITfThreadMgr wpfThreadMgr = null;
        Window win = null;
        HwndSource hwndSource = null;

        try {
            TextBox box1 = new TextBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            TextBox box2 = new TextBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            PasswordBox pwBox = new PasswordBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            InputMethod.SetIsInputMethodEnabled(box1, true);
            InputMethod.SetIsInputMethodEnabled(box2, true);
            InputMethod.SetPreferredImeState(box1, InputMethodState.On);
            InputMethod.SetPreferredImeState(box2, InputMethodState.On);

            Action<string, UIElement> wireElem = (tag, elem) => {
                elem.PreviewKeyDown += (s, e) => {
                    CapturedEvents.Add(string.Format("WPF:{0}:PreviewKeyDown(Key={1},Sys={2},Mods={3},Rep={4},H={5})",
                        tag, e.Key, e.SystemKey, Keyboard.Modifiers, e.IsRepeat, e.Handled));
                };
                elem.KeyDown += (s, e) => {
                    CapturedEvents.Add(string.Format("WPF:{0}:KeyDown(Key={1},Sys={2},Mods={3},H={4})",
                        tag, e.Key, e.SystemKey, Keyboard.Modifiers, e.Handled));
                };
                elem.PreviewKeyUp += (s, e) => {
                    CapturedEvents.Add(string.Format("WPF:{0}:PreviewKeyUp(Key={1},Sys={2})",
                        tag, e.Key, e.SystemKey));
                };
                elem.PreviewTextInput += (s, e) => {
                    CapturedEvents.Add(string.Format("WPF:{0}:PreviewTextInput({1})", tag, e.Text));
                };
            };
            wireElem("box1", box1);
            wireElem("box2", box2);
            wireElem("pwBox", pwBox);

            StackPanel panel = new StackPanel();
            panel.Children.Add(box1);
            panel.Children.Add(box2);
            panel.Children.Add(pwBox);

            win = new Window {
                Title = "KeyTao WPF TSF-Aware Trial Host",
                Left = 100,
                Top = 100,
                Width = 700,
                Height = 290,
                Content = panel
            };
            win.Show();
            win.Activate();

            WindowInteropHelper helper = new WindowInteropHelper(win);
            IntPtr hwnd = helper.EnsureHandle();
            hwndSource = HwndSource.FromHwnd(hwnd);
            if (hwndSource != null) {
                hwndSource.AddHook((IntPtr h, int msg, IntPtr wParam, IntPtr lParam, ref bool handled) => {
                    string label = MsgName((uint)msg);
                    if (label != null) {
                        CapturedEvents.Add(string.Format("HWND:{0}(vk=0x{1:X2},lp=0x{2:X8})",
                            label, wParam.ToInt64() & 0xFFFF, (uint)lParam.ToInt64()));
                    }
                    return IntPtr.Zero;
                });
            }

            Action<IInputElement> focusWpf = (target) => {
                SetForegroundWindow(hwnd);
                BringWindowToTop(hwnd);
                Keyboard.Focus(target);
                PumpWpfFor(350);
            };
            focusWpf(box1);

            // Activate KeyTao TIP for this WPF thread's session.
            Type profilesType = Type.GetTypeFromCLSID(CLSID_TF_InputProcessorProfiles);
            profilesObj = Activator.CreateInstance(profilesType);
            ITfInputProcessorProfileMgr profileMgr = (ITfInputProcessorProfileMgr)profilesObj;
            ITfInputProcessorProfiles profiles = (ITfInputProcessorProfiles)profilesObj;

            Guid clsid = CLSID_KeyTaoTextService;
            Guid profile = GUID_KeyTaoProfile;
            Marshal.ThrowExceptionForHR(profileMgr.ActivateProfile(
                TF_PROFILETYPE_INPUTPROCESSOR, LANGID_ZH_CN, ref clsid, ref profile,
                IntPtr.Zero, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE));
            Marshal.ThrowExceptionForHR(profiles.ActivateLanguageProfile(ref clsid, LANGID_ZH_CN, ref profile));
            PumpWpfFor(1200);
            try { TF_GetThreadMgr(out wpfThreadMgr); } catch {}
            if (wpfThreadMgr != null) { SetInputMode(wpfThreadMgr, false, PumpWpfFor); }

            // WPF Control check: typing 'fj' MUST show KeyTaoCandidate!
            VerifyCandidateControl("wpf-before", Path.Combine(outputDir, "wpf-00-candidate-before.png"), PumpWpfFor, summary);

            // WPF Pass 0a / 0b: Non-Alt Control+Shift+F9 (first key after focus, then after typing).
            Console.WriteLine("=== WPF Pass 0a: Non-Alt Control+Shift+F9 (FIRST key after focus) ===");
            summary.WriteLine("=== WPF Pass 0a: Non-Alt Control+Shift+F9 (FIRST key after focus) ===");
            WriteImeSettingsAndReloadStamp("{\"voiceHotkey\":\"Control+Shift+F9\"}");
            PumpWpfFor(1100);
            focusWpf(box2);
            PumpWpfFor(1500);
            DrainEvents();
            SendCtrlShiftF9(PumpWpfFor);
            RecordVoiceBarPass("wpf-pass0a-ctrl-shift-f9-first-key", true,
                ObservePass("wpf-pass0a-ctrl-shift-f9-first-key", Path.Combine(outputDir, "wpf-pass0a-ctrl-shift-f9-first-key"), 5500, 250, PumpWpfFor, summary),
                summary);

            Console.WriteLine("=== WPF Pass 0b: Non-Alt Control+Shift+F9 (AFTER typing) ===");
            summary.WriteLine("=== WPF Pass 0b: Non-Alt Control+Shift+F9 (AFTER typing) ===");
            SendKeyTap((ushort)'F'); PumpWpfFor(120); SendKeyTap(VK_ESCAPE); PumpWpfFor(300);
            DrainEvents();
            SendCtrlShiftF9(PumpWpfFor);
            RecordVoiceBarPass("wpf-pass0b-ctrl-shift-f9-after-typing", true,
                ObservePass("wpf-pass0b-ctrl-shift-f9-after-typing", Path.Combine(outputDir, "wpf-pass0b-ctrl-shift-f9-after-typing"), 5500, 250, PumpWpfFor, summary),
                summary);

            // Restore default Control+Alt+r + reload stamp.
            WriteImeSettingsAndReloadStamp(null);
            PumpWpfFor(1100);
            focusWpf(box1);
            PumpWpfFor(1500);

            // WPF Pass 1: Left Ctrl+Alt+R AFTER typing in box1.
            Console.WriteLine("=== WPF Pass 1: Left Ctrl+Alt+R AFTER typing ===");
            summary.WriteLine("=== WPF Pass 1: Left Ctrl+Alt+R AFTER typing ===");
            SendKeyTap((ushort)'F'); PumpWpfFor(120); SendKeyTap(VK_ESCAPE); PumpWpfFor(300);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass1-after-typing", true,
                ObservePass("wpf-pass1-after-typing", Path.Combine(outputDir, "wpf-pass1-after-typing"), 5500, 250, PumpWpfFor, summary),
                summary);

            // WPF Pass 2: Left Ctrl+Alt+R as FIRST KEY after focus change to box2 (nothing typed before).
            Console.WriteLine("=== WPF Pass 2: Left Ctrl+Alt+R FIRST key after focus change to box2 ===");
            summary.WriteLine("=== WPF Pass 2: Left Ctrl+Alt+R FIRST key after focus change to box2 ===");
            focusWpf(box2);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass2-first-key-after-focus", true,
                ObservePass("wpf-pass2-first-key-after-focus", Path.Combine(outputDir, "wpf-pass2-first-key-after-focus"), 5500, 250, PumpWpfFor, summary),
                summary);

            // WPF Pass 3: Left Ctrl+Alt+R in box2 AFTER typing 'f'+Esc.
            Console.WriteLine("=== WPF Pass 3: Left Ctrl+Alt+R in box2 AFTER typing ===");
            summary.WriteLine("=== WPF Pass 3: Left Ctrl+Alt+R in box2 AFTER typing ===");
            SendKeyTap((ushort)'F'); PumpWpfFor(120); SendKeyTap(VK_ESCAPE); PumpWpfFor(300);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass3-box2-after-typing", true,
                ObservePass("wpf-pass3-box2-after-typing", Path.Combine(outputDir, "wpf-pass3-box2-after-typing"), 5500, 250, PumpWpfFor, summary),
                summary);

            // WPF Pass 4a / 4b: English mode (first key after focus, then after typing 'a').
            Console.WriteLine("=== WPF Pass 4a: English mode, Left Ctrl+Alt+R (FIRST key after focus) ===");
            summary.WriteLine("=== WPF Pass 4a: English mode, Left Ctrl+Alt+R (FIRST key after focus) ===");
            string wpfEnMode = SetInputMode(wpfThreadMgr, true, PumpWpfFor);
            focusWpf(box1);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass4a-english-first-key", true,
                ObservePass("wpf-pass4a-english-first-key", Path.Combine(outputDir, "wpf-pass4a-english-first-key"), 5000, 250, PumpWpfFor, summary),
                summary);

            Console.WriteLine("=== WPF Pass 4b: English mode, Left Ctrl+Alt+R (AFTER typing 'a') ===");
            summary.WriteLine("=== WPF Pass 4b: English mode, Left Ctrl+Alt+R (AFTER typing 'a') ===");
            SendKeyTap((ushort)'A'); PumpWpfFor(200);
            Console.WriteLine("WPF English mode='{0}', box1 text='{1}'", wpfEnMode, box1.Text);
            summary.WriteLine("WPF English mode='{0}', box1 text='{1}'", wpfEnMode, box1.Text);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass4b-english-after-typing", true,
                ObservePass("wpf-pass4b-english-after-typing", Path.Combine(outputDir, "wpf-pass4b-english-after-typing"), 5000, 250, PumpWpfFor, summary),
                summary);

            // Switch back to Chinese mode.
            SetInputMode(wpfThreadMgr, false, PumpWpfFor);

            // WPF Pass 5: Left Ctrl+Right Alt+R in box2.
            Console.WriteLine("=== WPF Pass 5: Left Ctrl+Right Alt+R in box2 ===");
            summary.WriteLine("=== WPF Pass 5: Left Ctrl+Right Alt+R in box2 ===");
            focusWpf(box2);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', true, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass5-right-alt", true,
                ObservePass("wpf-pass5-right-alt", Path.Combine(outputDir, "wpf-pass5-right-alt"), 5000, 250, PumpWpfFor, summary),
                summary);

            // WPF Pass 6: Held Left Ctrl+Alt+R for 1.5 s (must toggle once, not cancel itself).
            Console.WriteLine("=== WPF Pass 6: Held Left Ctrl+Alt+R for 1.5 s ===");
            summary.WriteLine("=== WPF Pass 6: Held Left Ctrl+Alt+R for 1.5 s ===");
            DrainEvents();
            SendCtrlAltKeyHeld((ushort)'R', 1500, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass6-held-repeat", true,
                ObservePass("wpf-pass6-held-repeat", Path.Combine(outputDir, "wpf-pass6-held-repeat"), 5000, 250, PumpWpfFor, summary),
                summary);

            // WPF Pass 7: AI shortcuts Ctrl+Alt+A / T / P (first key after focus returns, and after typing).
            Console.WriteLine("=== WPF Pass 7: AI shortcuts Ctrl+Alt+A / T / P ===");
            summary.WriteLine("=== WPF Pass 7: AI shortcuts Ctrl+Alt+A / T / P ===");
            foreach (char ch in new[] { 'A', 'T', 'P' }) {
                KillSpawnedApp();
                PumpWpfFor(250);
                TextBox targetBox = (ch == 'T') ? box1 : box2;
                focusWpf(targetBox);
                DrainEvents();
                SendCtrlAltKey((ushort)ch, false, PumpWpfFor);
                PumpWpfFor(600);
                List<string> evsFirst = DrainEvents();
                bool eatenFirst = !EventsContainRawWpfKey(evsFirst, ch.ToString()) && !EventsContainRawEditVk(evsFirst, (ushort)ch);
                string lineFirst = string.Format("WPF AI Ctrl+Alt+{0} (first-key-after-focus): events=[{1}]", ch, string.Join(", ", evsFirst));
                Console.WriteLine(lineFirst);
                summary.WriteLine(lineFirst);
                RecordPass("wpf-pass7-ai-" + ch + "-first-key", "eaten=yes",
                    "eaten=" + (eatenFirst ? "yes" : "no"), eatenFirst, summary);

                KillSpawnedApp();
                PumpWpfFor(250);
                focusWpf(targetBox);
                SendKeyTap((ushort)'F'); PumpWpfFor(120); SendKeyTap(VK_ESCAPE); PumpWpfFor(250);
                DrainEvents();
                SendCtrlAltKey((ushort)ch, false, PumpWpfFor);
                PumpWpfFor(600);
                List<string> evsTyped = DrainEvents();
                bool eatenTyped = !EventsContainRawWpfKey(evsTyped, ch.ToString()) && !EventsContainRawEditVk(evsTyped, (ushort)ch);
                string lineTyped = string.Format("WPF AI Ctrl+Alt+{0} (after-typing): events=[{1}]", ch, string.Join(", ", evsTyped));
                Console.WriteLine(lineTyped);
                summary.WriteLine(lineTyped);
                RecordPass("wpf-pass7-ai-" + ch + "-after-typing", "eaten=yes",
                    "eaten=" + (eatenTyped ? "yes" : "no"), eatenTyped, summary);
            }
            KillSpawnedApp();
            PumpWpfFor(250);

            // WPF Pass 8: PasswordBox MUST NOT react (no voice bar, key goes to host).
            Console.WriteLine("=== WPF Pass 8: PasswordBox, Left Ctrl+Alt+R (MUST NOT react) ===");
            summary.WriteLine("=== WPF Pass 8: PasswordBox, Left Ctrl+Alt+R (MUST NOT react) ===");
            focusWpf(pwBox);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            RecordVoiceBarPass("wpf-pass8-password-box", false,
                ObservePass("wpf-pass8-password-box", Path.Combine(outputDir, "wpf-pass8-password-box"), 2500, 250, PumpWpfFor, summary),
                summary);

            // WPF Control check AFTER shortcuts.
            focusWpf(box1);
            VerifyCandidateControl("wpf-after", Path.Combine(outputDir, "wpf-99-candidate-after.png"), PumpWpfFor, summary);

            // WPF Pass 9: Switch profile away from KeyTao -> Ctrl+Alt+R must NOT show voice bar and MUST reach WPF.
            Console.WriteLine("=== WPF Pass 9: Switch profile away from KeyTao in WPF ===");
            summary.WriteLine("=== WPF Pass 9: Switch profile away from KeyTao in WPF ===");
            Guid emptyGuid = Guid.Empty;
            int hrSwitch = profileMgr.ActivateProfile(
                TF_PROFILETYPE_KEYBOARDLAYOUT, LANGID_EN_US, ref emptyGuid, ref emptyGuid,
                (IntPtr)0x04090409, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
            PumpWpfFor(350);
            DrainEvents();
            SendCtrlAltKey((ushort)'R', false, PumpWpfFor);
            ObserveResult swRes = ObservePass("wpf-pass9-after-profile-switch", Path.Combine(outputDir, "wpf-pass9-after-profile-switch"), 1500, 250, PumpWpfFor, summary);
            bool rawReachedWpf = EventsContainRawWpfKey(swRes.Events, "R") || EventsContainRawEditVk(swRes.Events, (ushort)'R');
            string swLine = string.Format("WPF_AFTER_PROFILE_SWITCH hr=0x{0:X8} voiceBarTicks={1} rawReached={2}",
                hrSwitch, swRes.VoiceBarTicks, rawReachedWpf);
            Console.WriteLine(swLine);
            summary.WriteLine(swLine);
            RecordPass("wpf-pass9-after-profile-switch", "voiceBar=no&eaten=no",
                string.Format("voiceBar={0}&eaten={1}", swRes.VoiceBarTicks > 0 ? "yes" : "no", rawReachedWpf ? "no" : "yes"),
                swRes.VoiceBarTicks == 0 && rawReachedWpf, summary);
        } finally {
            if (wpfThreadMgr != null) Marshal.ReleaseComObject(wpfThreadMgr);
            if (profilesObj != null) Marshal.ReleaseComObject(profilesObj);
            if (win != null) {
                try { win.Close(); } catch {}
            }
            try { Dispatcher.CurrentDispatcher.InvokeShutdown(); } catch {}
        }
    }
}
'@
    Add-Type -TypeDefinition $csharp -ReferencedAssemblies @(
        "System.Drawing",
        "PresentationFramework",
        "PresentationCore",
        "WindowsBase",
        "System.Xaml"
    )
    [KeyTaoVoiceTrialHost]::Run($OutputDir, [bool]$ExpectBroken)

    # Give runtime logger time to flush buffered records.
    Start-Sleep -Milliseconds 600
} finally {
    Copy-KeyTaoLogs
    foreach ($p in (Get-Process -Name "keytao-app" -ErrorAction SilentlyContinue)) {
        try { $p.Kill() } catch {}
    }
    if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
        try { $script:ServerProc.Kill() } catch {}
    }
    try { Stop-Transcript | Out-Null } catch {}
}
