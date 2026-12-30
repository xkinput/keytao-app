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
Start-Transcript -Path (Join-Path $OutputDir "trial.log") -Force | Out-Null
$script:ServerProc = $null
$script:ProcessTrace = $null
$script:HostExe = Join-Path $env:TEMP "keytao-voice-trial-host.exe"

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
    if ($env:GITHUB_TOKEN) { $headers["Authorization"] = "Bearer $($env:GITHUB_TOKEN)" }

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
    foreach ($stale in @("keytao-ime.json", ".keytao-engine-enabled")) {
        $p = Join-Path $userRoot $stale
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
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
    $stdoutFile = Join-Path $OutputDir "deploy-stdout.txt"
    $stderrFile = Join-Path $OutputDir "deploy-stderr.txt"
    $proc = Start-Process -FilePath $serverExe -ArgumentList "--deploy" -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    Write-Host "Deploy exit code: $($proc.ExitCode)"
    if ($proc.ExitCode -ne 0) {
        if (Test-Path $stderrFile) { Write-Host (Get-Content -LiteralPath $stderrFile -Raw) }
        throw "Scheme deployment failed with exit code $($proc.ExitCode)"
    }
}

function Start-ImeServerAndWait([string]$RuntimeDir) {
    $serverExe = Join-Path $RuntimeDir "current\keytao-windows-ime-server.exe"
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $expectedPipe = "\\.\pipe\KeyTao.Ime.$sid.$sessionId.v1"
    $script:ServerExe = $serverExe
    $script:ExpectedPipe = $expectedPipe
    Write-Host "Starting IME server: $serverExe (pipe $expectedPipe)"
    $script:ServerProc = Start-Process -FilePath $serverExe -PassThru

    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($script:ServerProc.HasExited) {
            throw "keytao-windows-ime-server.exe exited early with code $($script:ServerProc.ExitCode)"
        }
        if ([System.IO.Directory]::GetFiles("\\.\pipe\") -contains $expectedPipe) {
            Write-Host "IME server ready (pid=$($script:ServerProc.Id))"
            return
        }
        Start-Sleep -Milliseconds 150
    }
    throw "Timed out waiting 20 s for IME server pipe $expectedPipe"
}

function Invoke-TrialPhase([string]$Mode) {
    Write-Host "--- Launching fresh trial host process: $Mode ---"
    & $script:HostExe $Mode $OutputDir $script:ServerExe $script:ExpectedPipe
    if ($LASTEXITCODE -ne 0) {
        throw "Trial host process failed in mode '$Mode' with exit code $LASTEXITCODE"
    }
}

function Copy-KeyTaoLogs {
    $logsOut = Join-Path $OutputDir "logs"
    New-Item -ItemType Directory -Force -Path $logsOut | Out-Null
    $userRoot = Join-Path $env:APPDATA "keytao"
    $logDir = Join-Path $userRoot "log"
    if (Test-Path -LiteralPath $logDir) {
        Copy-Item -Path (Join-Path $logDir "*") -Destination $logsOut -Recurse -Force -ErrorAction SilentlyContinue
    }
    foreach ($extra in @("engine-status.json", "runtime-log.json", "keytao-ime.json", "keytao-ime.reload", ".keytao-engine-enabled")) {
        $src = Join-Path $userRoot $extra
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $logsOut $extra) -Force
        }
    }
    Write-Section "KeyTao Logs"
    foreach ($f in (Get-ChildItem -LiteralPath $logsOut -File -Recurse -ErrorAction SilentlyContinue)) {
        Write-Host "--- $($f.Name) ($($f.Length) bytes) ---"
        Get-Content -LiteralPath $f.FullName -Tail 200 | ForEach-Object { Write-Host $_ }
    }
}

try {
    Write-Section "Environment & Install"
    Write-Host "OS: $([Environment]::OSVersion.VersionString) | 64-bit: $([Environment]::Is64BitProcess)"
    $exePath = Resolve-Installer
    $hash = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash
    Write-Host "Installer: $exePath (SHA256=$hash)"
    $installProc = Start-Process -FilePath $exePath -ArgumentList "/S" -Wait -PassThru
    if ($installProc.ExitCode -ne 0) { throw "Installer exited with code $($installProc.ExitCode)" }

    $regProps = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\KeyTao"
    $runtimeDir = [string]$regProps.WindowsImeRuntimeDir
    if (-not $runtimeDir -or -not (Test-Path -LiteralPath $runtimeDir -PathType Container)) {
        throw "Installed runtime directory missing: '$runtimeDir'"
    }

    Deploy-TrialScheme -RuntimeDir $runtimeDir
    Start-ImeServerAndWait -RuntimeDir $runtimeDir

    Write-Section "Compile and Run C# Classic EDIT + WPF Trial Hosts"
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
    private const uint WS_OVERLAPPEDWINDOW = 0x00CF0000;
    private const uint WS_VISIBLE = 0x10000000;
    private const uint ES_LEFT = 0x0000;
    private const uint ES_PASSWORD = 0x0020;
    private const uint ES_AUTOHSCROLL = 0x0080;
    private const uint WS_EX_CLIENTEDGE = 0x00000200;
    private const int SW_SHOW = 5;
    private const uint PM_REMOVE = 0x0001;
    private const uint FSCTL_SET_SPARSE = 0x000900C4;

    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct MSG { public IntPtr hwnd; public uint message; public UIntPtr wParam; public IntPtr lParam; public uint time; public POINT pt; }
    [StructLayout(LayoutKind.Sequential)] private struct INPUT { public uint type; public INPUTUNION U; }
    [StructLayout(LayoutKind.Explicit)] private struct INPUTUNION { [FieldOffset(0)] public KEYBDINPUT ki; [FieldOffset(0)] public MOUSEINPUT mi; }
    [StructLayout(LayoutKind.Sequential)] private struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public UIntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] private struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public UIntPtr dwExtraInfo; }

    [ComImport, Guid("AA80E801-2021-11D2-93E0-0060B067B86E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITfThreadMgr { [PreserveSig] int Activate(out uint clientId); [PreserveSig] int Deactivate(); }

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
    private static long ReloadCounter = 0;
    private static string ServerExePath = "";
    private static string ExpectedPipeName = "";
    private static string ResultsTsvPath = "";

    private struct ObserveResult {
        public int VoiceBarTicks;
        public long FirstVoiceBarMs, LastVoiceBarMs;
        public List<string> Events;
    }
    private struct CleanSnap {
        public string TextBefore;
        public Dictionary<string, long> LogOffsets;
    }
    private sealed class LogDelta {
        public int VoiceStarted, VoiceRefused, ServerProcessKey;
        public int VoicePhaseNoModel, VoicePhaseNoMic, VoicePhaseListening;
        public int VoiceToggleNoModel, VoiceToggleWithModel;
        public List<string> Lines = new List<string>();

        public int CountAppLaunch(string uri, out int byHost, out int byOther) {
            int myPid = Process.GetCurrentProcess().Id;
            string pidComma = "\"pid\":" + myPid + ",";
            string pidBrace = "\"pid\":" + myPid + "}";
            string needle = "\"action\":\"" + uri + "\"";
            int total = 0;
            byHost = 0;
            byOther = 0;
            foreach (string line in Lines) {
                if (line.Contains("\"ev\":\"app_action_launch\"") && line.Contains(needle)) {
                    total++;
                    if (line.Contains(pidComma) || line.Contains(pidBrace)) byHost++;
                    else byOther++;
                }
            }
            return total;
        }
    }

    private sealed class HostAdapter {
        public string Prefix;
        public ITfThreadMgr ThreadMgr;
        public ITfInputProcessorProfileMgr ProfileMgr;
        public Action<int> Pump;
        public Action<int> FocusBox;
        public Func<int, string> ReadText;
        public Func<List<string>, ushort, string, bool> RawKeyReached;
    }

    [DllImport("msctf.dll")] private static extern int TF_GetThreadMgr([MarshalAs(UnmanagedType.Interface)] out ITfThreadMgr pptim);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr GetModuleHandleW(string moduleName);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle hDevice, uint dwIoControlCode,
        IntPtr lpInBuffer, uint nInBufferSize, IntPtr lpOutBuffer, uint nOutBufferSize, out uint lpBytesReturned, IntPtr lpOverlapped);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowExW(uint dwExStyle, string lpClassName, string lpWindowName, uint dwStyle,
        int x, int y, int nWidth, int nHeight, IntPtr hWndParent, IntPtr hMenu, IntPtr hInstance, IntPtr lpParam);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)] private static extern IntPtr SetWindowLongPtrW(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr CallWindowProcW(IntPtr lpPrevWndFunc, IntPtr hWnd, uint msg, UIntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool UpdateWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr SetFocus(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr GetKeyboardLayout(uint idThread);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool PeekMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr DispatchMessageW(ref MSG lpMsg);
    [DllImport("user32.dll", SetLastError = true)] private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll")] private static extern uint MapVirtualKeyW(uint uCode, uint uMapType);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern bool BitBlt(IntPtr hdcDest, int xDest, int yDest, int width, int height, IntPtr hdcSrc, int xSrc, int ySrc, int rop);

    private static void ForceForeground(IntPtr hwnd) {
        IntPtr fg = GetForegroundWindow();
        uint fgPid;
        uint fgTid = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out fgPid) : 0;
        uint myTid = GetCurrentThreadId();
        bool attached = false;
        if (fgTid != 0 && fgTid != myTid) {
            attached = AttachThreadInput(myTid, fgTid, true);
        }
        try {
            ShowWindow(hwnd, SW_SHOW);
            BringWindowToTop(hwnd);
            SetForegroundWindow(hwnd);
        } finally {
            if (attached) AttachThreadInput(myTid, fgTid, false);
        }
    }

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
        return OrigWndProcs.TryGetValue(hWnd, out prev) ? CallWindowProcW(prev, hWnd, msg, wParam, lParam) : IntPtr.Zero;
    }

    private static void SubclassEdit(IntPtr hwnd) {
        IntPtr prev = SetWindowLongPtrW(hwnd, GWLP_WNDPROC, Marshal.GetFunctionPointerForDelegate(SubclassDelegate));
        if (prev != IntPtr.Zero) OrigWndProcs[hwnd] = prev;
    }

    private static List<string> DrainEvents() {
        List<string> copy = new List<string>(CapturedEvents);
        CapturedEvents.Clear();
        return copy;
    }

    private static bool EventsContainRawEditVk(List<string> evs, ushort vk) {
        string n1 = string.Format("WM_KEYDOWN(vk=0x{0:X2},", vk);
        string n2 = string.Format("WM_SYSKEYDOWN(vk=0x{0:X2},", vk);
        foreach (string e in evs) { if (e.Contains(n1) || e.Contains(n2)) return true; }
        return false;
    }

    private static bool EventsContainRawWpfKey(List<string> evs, string keyName) {
        string n1 = "PreviewKeyDown(Key=" + keyName + ",";
        string n2 = "Sys=" + keyName + ",";
        foreach (string e in evs) { if (e.Contains(n1) || e.Contains(n2)) return true; }
        return false;
    }

    private static void PumpWin32(int ms) {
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

    private static void PumpWpf(int ms) {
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
        uint flags = (extended ? KEYEVENTF_EXTENDEDKEY : 0u) | (keyUp ? KEYEVENTF_KEYUP : 0u);
        INPUT inp = new INPUT();
        inp.type = INPUT_KEYBOARD;
        inp.U.ki = new KEYBDINPUT { wVk = vk, wScan = scan, dwFlags = flags };
        return inp;
    }

    private static void SendSingle(INPUT inp) {
        if (SendInput(1, new[] { inp }, Marshal.SizeOf(typeof(INPUT))) != 1) {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "SendInput failed");
        }
    }

    private static void SendKeyTap(ushort vk) {
        ushort scan = (ushort)MapVirtualKeyW(vk, MAPVK_VK_TO_VSC);
        SendSingle(MakeKeyInput(vk, scan, false, false));
        SendSingle(MakeKeyInput(vk, scan, true, false));
    }

    private static void SendChord(ushort[] mods, bool[] extMods, ushort keyVk, int holdKeyMs, Action<int> pump) {
        ushort[] modScans = new ushort[mods.Length];
        for (int i = 0; i < mods.Length; i++) {
            modScans[i] = mods[i] == VK_LCONTROL ? (ushort)0x1D
                : ((mods[i] == VK_LMENU || mods[i] == VK_RMENU) ? (ushort)0x38
                : (mods[i] == VK_LSHIFT ? (ushort)0x2A : (ushort)MapVirtualKeyW(mods[i], MAPVK_VK_TO_VSC)));
            SendSingle(MakeKeyInput(mods[i], modScans[i], false, extMods[i]));
            pump(20);
        }
        ushort keyScan = (ushort)MapVirtualKeyW(keyVk, MAPVK_VK_TO_VSC);
        SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
        if (holdKeyMs <= 100) {
            pump(holdKeyMs);
        } else {
            Stopwatch sw = Stopwatch.StartNew();
            pump(420);
            while (sw.ElapsedMilliseconds < holdKeyMs) {
                SendSingle(MakeKeyInput(keyVk, keyScan, false, false));
                pump(35);
            }
        }
        SendSingle(MakeKeyInput(keyVk, keyScan, true, false));
        pump(20);
        for (int i = mods.Length - 1; i >= 0; i--) {
            SendSingle(MakeKeyInput(mods[i], modScans[i], true, extMods[i]));
            pump(20);
        }
    }

    private static void SendCtrlAltKey(ushort keyVk, bool rightAlt, Action<int> pump) {
        SendChord(new ushort[] { VK_LCONTROL, rightAlt ? VK_RMENU : VK_LMENU }, new[] { false, rightAlt }, keyVk, 35, pump);
    }

    private static void SendCtrlAltMultiTap(ushort keyVk, int taps, int tapGapMs, Action<int> pump) {
        ushort ctrlScan = 0x1D;
        ushort altScan = 0x38;
        ushort keyScan = (ushort)MapVirtualKeyW(keyVk, MAPVK_VK_TO_VSC);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, false, false)); pump(25);
        SendSingle(MakeKeyInput(VK_LMENU, altScan, false, false)); pump(25);
        for (int i = 0; i < taps; i++) {
            SendSingle(MakeKeyInput(keyVk, keyScan, false, false)); pump(35);
            SendSingle(MakeKeyInput(keyVk, keyScan, true, false));
            pump(i + 1 < taps ? tapGapMs : 30);
        }
        SendSingle(MakeKeyInput(VK_LMENU, altScan, true, false)); pump(25);
        SendSingle(MakeKeyInput(VK_LCONTROL, ctrlScan, true, false));
    }

    private static void CaptureScreen(string path) {
        int w = Math.Max(GetSystemMetrics(0), 1), h = Math.Max(GetSystemMetrics(1), 1);
        IntPtr dc = GetDC(IntPtr.Zero);
        if (dc == IntPtr.Zero) return;
        try {
            using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb)) {
                using (Graphics g = Graphics.FromImage(bmp)) {
                    IntPtr dest = g.GetHdc();
                    try { BitBlt(dest, 0, 0, w, h, dc, 0, 0, SRCCOPY | CAPTUREBLT); }
                    finally { g.ReleaseHdc(dest); }
                }
                bmp.Save(path, ImageFormat.Png);
            }
        } finally { ReleaseDC(IntPtr.Zero, dc); }
    }

    private static List<string> FindVisibleKeyTaoWindows() {
        List<string> results = new List<string>();
        EnumWindows((hwnd, lp) => {
            if (!IsWindowVisible(hwnd)) return true;
            StringBuilder cls = new StringBuilder(128);
            GetClassNameW(hwnd, cls, cls.Capacity);
            string name = cls.ToString();
            if (name.StartsWith("KeyTao", StringComparison.OrdinalIgnoreCase)) {
                RECT rc; GetWindowRect(hwnd, out rc);
                uint pid; GetWindowThreadProcessId(hwnd, out pid);
                results.Add(string.Format("{0}(hwnd=0x{1:X},pid={2},rect={3},{4},{5}x{6})",
                    name, hwnd.ToInt64(), pid, rc.Left, rc.Top, rc.Right - rc.Left, rc.Bottom - rc.Top));
            }
            return true;
        }, IntPtr.Zero);
        return results;
    }

    private static bool HasVisibleWindow(string classPrefix) {
        foreach (string w in FindVisibleKeyTaoWindows()) {
            if (w.StartsWith(classPrefix, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    private static string DescribeProcesses(string name) {
        Process[] procs = Process.GetProcessesByName(name);
        if (procs.Length == 0) return "none";
        List<string> ids = new List<string>();
        foreach (Process p in procs) { try { ids.Add(p.Id.ToString()); } finally { p.Dispose(); } }
        return string.Join(",", ids);
    }

    private static int CountProcesses(string name) {
        Process[] procs = Process.GetProcessesByName(name);
        int n = procs.Length;
        foreach (Process p in procs) { p.Dispose(); }
        return n;
    }

    private static void KillProcesses(string name) {
        foreach (Process p in Process.GetProcessesByName(name)) {
            try { p.Kill(); p.WaitForExit(1500); } catch {} finally { p.Dispose(); }
        }
    }

    private static void WaitForDeployPublicIdle(Action<int> pump, int timeoutMs) {
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs && CountProcesses("keytao-windows-ime-server") > 1) {
            pump(100);
        }
    }

    private static bool StartServerAndWaitPipe(Action<int> pump, int timeoutMs) {
        if (CountProcesses("keytao-windows-ime-server") == 0 && !string.IsNullOrEmpty(ServerExePath) && File.Exists(ServerExePath)) {
            Process.Start(new ProcessStartInfo(ServerExePath) { UseShellExecute = false });
        }
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs && !string.IsNullOrEmpty(ExpectedPipeName)) {
            try {
                foreach (string pipe in Directory.GetFiles(@"\\.\pipe\")) {
                    if (pipe.Equals(ExpectedPipeName, StringComparison.OrdinalIgnoreCase)) return true;
                }
            } catch {}
            pump(50);
        }
        return false;
    }

    private static Dictionary<string, long> SnapshotLogOffsets() {
        Dictionary<string, long> map = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        string logDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao", "log");
        if (!Directory.Exists(logDir)) return map;
        foreach (string path in Directory.GetFiles(logDir, "*.log")) {
            try { map[path] = new FileInfo(path).Length; } catch {}
        }
        return map;
    }

    private static LogDelta ReadLogDelta(Dictionary<string, long> before, Action<int> pump) {
        pump(350); // exceed runtime_log FLUSH_INTERVAL (250 ms)
        LogDelta delta = new LogDelta();
        string logDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao", "log");
        if (!Directory.Exists(logDir)) return delta;
        foreach (string path in Directory.GetFiles(logDir, "*.log")) {
            long start = 0;
            before.TryGetValue(path, out start);
            bool isServerLog = path.EndsWith("keytao-windows-ime-server.log", StringComparison.OrdinalIgnoreCase);
            try {
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                    if (fs.Length < start) start = 0;
                    if (fs.Length == start) continue;
                    fs.Seek(start, SeekOrigin.Begin);
                    using (StreamReader sr = new StreamReader(fs, Encoding.UTF8)) {
                        string line;
                        while ((line = sr.ReadLine()) != null) {
                            delta.Lines.Add(line);
                            if (line.Contains("\"ev\":\"voice_started\"")) delta.VoiceStarted++;
                            if (line.Contains("\"ev\":\"voice_start_refused\"")) delta.VoiceRefused++;
                            if (line.Contains("\"ev\":\"voice_phase\"")) {
                                if (line.Contains("\"phase\":\"NoModel\"")) delta.VoicePhaseNoModel++;
                                if (line.Contains("\"phase\":\"NoMicrophone\"")) delta.VoicePhaseNoMic++;
                                if (line.Contains("\"phase\":\"Listening\"")) delta.VoicePhaseListening++;
                            }
                            if (line.Contains("\"ev\":\"voice_toggle\"")) {
                                if (line.Contains("\"has_model\":true")) delta.VoiceToggleWithModel++;
                                if (line.Contains("\"has_model\":false")) delta.VoiceToggleNoModel++;
                            }
                            if (isServerLog && line.Contains("\"ev\":\"process_key\"")) delta.ServerProcessKey++;
                        }
                    }
                }
            } catch {}
        }
        return delta;
    }

    private static bool LineMatchesPid(string line, int pid) {
        return line.Contains("\"pid\":" + pid + ",") || line.Contains("\"pid\":" + pid + "}");
    }

    private static int ExtractActivePreservedCount(string line) {
        int idx = line.IndexOf("active=", StringComparison.Ordinal);
        if (idx < 0) return -1;
        idx += 7;
        int end = idx;
        while (end < line.Length && char.IsDigit(line[end])) end++;
        int val;
        return (end > idx && int.TryParse(line.Substring(idx, end - idx), out val)) ? val : -1;
    }

    private static long WaitForLogEvent(Dictionary<string, long> before, string fileName, string[] needles, int? pidFilter, int timeoutMs, Action<int> pump) {
        string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao", "log", fileName);
        long start = 0;
        before.TryGetValue(path, out start);
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs) {
            try {
                if (File.Exists(path)) {
                    using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                        long pos = fs.Length < start ? 0 : start;
                        if (fs.Length > pos) {
                            fs.Seek(pos, SeekOrigin.Begin);
                            using (StreamReader sr = new StreamReader(fs, Encoding.UTF8)) {
                                string line;
                                while ((line = sr.ReadLine()) != null) {
                                    if (pidFilter.HasValue && !LineMatchesPid(line, pidFilter.Value)) continue;
                                    foreach (string n in needles) {
                                        if (line.Contains(n)) return sw.ElapsedMilliseconds;
                                    }
                                }
                            }
                        }
                    }
                }
            } catch {}
            pump(40);
        }
        return -1;
    }

    private static long WaitForPreservedKeyRegistered(Dictionary<string, long> before, int pid, int timeoutMs, Action<int> pump) {
        string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao", "log", "keytao-windows-ime.log");
        long start = 0;
        before.TryGetValue(path, out start);
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs) {
            try {
                if (File.Exists(path)) {
                    using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                        long pos = fs.Length < start ? 0 : start;
                        if (fs.Length > pos) {
                            fs.Seek(pos, SeekOrigin.Begin);
                            using (StreamReader sr = new StreamReader(fs, Encoding.UTF8)) {
                                string line;
                                while ((line = sr.ReadLine()) != null) {
                                    if (LineMatchesPid(line, pid)
                                        && line.Contains("sync_preserved_keys ")
                                        && ExtractActivePreservedCount(line) > 0) {
                                        return sw.ElapsedMilliseconds;
                                    }
                                }
                            }
                        }
                    }
                }
            } catch {}
            pump(40);
        }
        return -1;
    }

    private static void WaitForReloadThenPreserved(Dictionary<string, long> before, int pid, string[] reloadNeedles, int reloadTimeoutMs, int preserveTimeoutMs, Action<int> pump, out long reloadMs, out long preserveMs) {
        string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao", "log", "keytao-windows-ime.log");
        long start = 0;
        before.TryGetValue(path, out start);
        reloadMs = -1;
        preserveMs = -1;
        Stopwatch sw = Stopwatch.StartNew();
        long maxMs = reloadTimeoutMs + preserveTimeoutMs;
        while (sw.ElapsedMilliseconds < maxMs) {
            try {
                if (File.Exists(path)) {
                    using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                        long pos = fs.Length < start ? 0 : start;
                        if (fs.Length > pos) {
                            fs.Seek(pos, SeekOrigin.Begin);
                            using (StreamReader sr = new StreamReader(fs, Encoding.UTF8)) {
                                bool sawReload = false;
                                string line;
                                while ((line = sr.ReadLine()) != null) {
                                    if (!LineMatchesPid(line, pid)) continue;
                                    if (!sawReload) {
                                        foreach (string n in reloadNeedles) {
                                            if (line.Contains(n)) {
                                                sawReload = true;
                                                if (reloadMs < 0) reloadMs = sw.ElapsedMilliseconds;
                                                break;
                                            }
                                        }
                                    } else if (line.Contains("sync_preserved_keys ") && ExtractActivePreservedCount(line) > 0) {
                                        preserveMs = sw.ElapsedMilliseconds;
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }
            } catch {}
            if (reloadMs < 0 && sw.ElapsedMilliseconds >= reloadTimeoutMs) return;
            if (reloadMs >= 0 && sw.ElapsedMilliseconds - reloadMs >= preserveTimeoutMs) return;
            pump(40);
        }
    }

    private static string GetInputModeChar(ITfThreadMgr tm, Action<int> pump) {
        ITfLangBarItemMgr mgr = tm as ITfLangBarItemMgr;
        if (mgr == null) return "";
        Guid guid = GUID_LBI_INPUTMODE;
        object obj = null;
        for (int i = 0; i < 30; i++) {
            if (mgr.GetItem(ref guid, out obj) == 0 && obj != null) break;
            pump(50);
        }
        if (obj == null) return "";
        try {
            ITfLangBarItemButton btn = obj as ITfLangBarItemButton;
            IntPtr bstr;
            if (btn != null && btn.GetText(out bstr) == 0 && bstr != IntPtr.Zero) {
                try { return Marshal.PtrToStringBSTR(bstr) ?? ""; } finally { Marshal.FreeBSTR(bstr); }
            }
            return "";
        } finally { Marshal.ReleaseComObject(obj); }
    }

    private static string SetInputMode(ITfThreadMgr tm, bool english, Action<int> pump) {
        string target = english ? "\u82F1" : "\u4E2D";
        if (GetInputModeChar(tm, pump) == target) return target;
        ITfLangBarItemMgr mgr = tm as ITfLangBarItemMgr;
        if (mgr != null) {
            Guid guid = GUID_LBI_INPUTMODE;
            object obj;
            if (mgr.GetItem(ref guid, out obj) == 0 && obj != null) {
                try {
                    ITfLangBarItemButton btn = obj as ITfLangBarItemButton;
                    if (btn != null) { POINT pt = new POINT(); RECT rc = new RECT(); btn.OnClick(TF_LBI_CLK_LEFT, pt, ref rc); pump(200); }
                } finally { Marshal.ReleaseComObject(obj); }
            }
        }
        if (GetInputModeChar(tm, pump) != target) { SendKeyTap(VK_LSHIFT); pump(200); }
        return GetInputModeChar(tm, pump);
    }

    private static void CloseOpenBars(Action<int> pump) {
        Stopwatch sw = Stopwatch.StartNew();
        while (HasVisibleWindow("KeyTaoVoiceBar") || HasVisibleWindow("KeyTaoCandidate")) {
            SendKeyTap(VK_ESCAPE);
            pump(200);
            if (sw.ElapsedMilliseconds > 4500) break;
        }
    }

    private static void WriteSettingsAndReload(HostAdapter h, string settingsJsonOrNull, bool? engineEnabled, int returnBoxIdx, StreamWriter summary) {
        CloseOpenBars(h.Pump);
        WaitForDeployPublicIdle(h.Pump, 10000);
        // Move focus away first so the return to `returnBoxIdx` below happens
        // exactly once, matching switching back from the settings window.
        int awayBox = returnBoxIdx == 0 ? 1 : 0;
        h.FocusBox(awayBox);

        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao");
        UTF8Encoding utf8 = new UTF8Encoding(false);
        Dictionary<string, long> beforeWrite = SnapshotLogOffsets();
        string settingsPath = Path.Combine(root, "keytao-ime.json");
        if (settingsJsonOrNull == null) {
            if (File.Exists(settingsPath)) File.Delete(settingsPath);
        } else {
            File.WriteAllText(settingsPath, settingsJsonOrNull, utf8);
        }
        if (engineEnabled.HasValue) {
            File.WriteAllText(Path.Combine(root, ".keytao-engine-enabled"), engineEnabled.Value ? "1\n" : "0\n", utf8);
        }
        long nanos = (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).Ticks * 100L + Interlocked.Increment(ref ReloadCounter);
        File.WriteAllText(Path.Combine(root, "keytao-ime.reload"), string.Format("package:builtin/keytao:{0}\n", nanos), utf8);

        int myPid = Process.GetCurrentProcess().Id;
        if (engineEnabled.HasValue && !engineEnabled.Value) {
            Stopwatch sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < 4000 && DescribeProcesses("keytao-windows-ime-server") != "none") h.Pump(100);
            // Focus returns to the target box exactly once.
            h.FocusBox(returnBoxIdx);
            h.Pump(350);
            string msg = string.Format("RELOAD_WAIT(paused): serverExitMs={0}, servers=[{1}]", sw.ElapsedMilliseconds, DescribeProcesses("keytao-windows-ime-server"));
            Console.WriteLine(msg); summary.WriteLine(msg); summary.Flush();
            return;
        }
        if (engineEnabled.HasValue && engineEnabled.Value) {
            Stopwatch sw = Stopwatch.StartNew();
            StartServerAndWaitPipe(h.Pump, 15000);
            long pipeMs = sw.ElapsedMilliseconds;
            Dictionary<string, long> beforeFocus = SnapshotLogOffsets();
            // Focus returns to the target box exactly once.
            h.FocusBox(returnBoxIdx);
            long imeReadyMs, preserveMs;
            WaitForReloadThenPreserved(beforeFocus, myPid,
                new[] { "\"ev\":\"engine_warmup_end\"", "\"ev\":\"engine_reload_end\"" }, 6000, 3000, h.Pump, out imeReadyMs, out preserveMs);
            string msg = string.Format("RELOAD_WAIT(resumed): serverPipeMs={0}, imeReadyMs={1}, preserveMs={2}", pipeMs, imeReadyMs, preserveMs);
            Console.WriteLine(msg); summary.WriteLine(msg); summary.Flush();
            return;
        }

        long srvMs = WaitForLogEvent(beforeWrite, "keytao-windows-ime-server.log", new[] { "\"ev\":\"engine_rebuild\"" }, null, 12000, h.Pump);
        Dictionary<string, long> beforeFocusSettings = SnapshotLogOffsets();
        // Focus returns to the target box exactly once (no second focus bounce).
        h.FocusBox(returnBoxIdx);
        long imeMs, presMs;
        WaitForReloadThenPreserved(beforeFocusSettings, myPid,
            new[] { "\"ev\":\"engine_reload_end\"" }, 5000, 3000, h.Pump, out imeMs, out presMs);
        string line = string.Format("RELOAD_WAIT(settings): serverRebuildMs={0}, imeReloadMs={1}, preserveMs={2}", srvMs, imeMs, presMs);
        Console.WriteLine(line); summary.WriteLine(line); summary.Flush();
    }

    private static CleanSnap PrepareCleanPass(HostAdapter h, int boxIdx, bool skipFocus) {
        CloseOpenBars(h.Pump);
        if (!skipFocus) {
            h.FocusBox(boxIdx);
        }
        h.Pump(350); // let prior runtime_log entries flush before snapshotting offsets
        DrainEvents();
        return new CleanSnap { TextBefore = h.ReadText(boxIdx), LogOffsets = SnapshotLogOffsets() };
    }

    private static ObserveResult ObservePass(string name, string passDir, int durationMs, int intervalMs, Action<int> pump, StreamWriter summary) {
        Directory.CreateDirectory(passDir);
        Stopwatch sw = Stopwatch.StartNew();
        int step = 0, barTicks = 0;
        long firstBar = -1, lastBar = -1;
        string lastSig = "";

        while (true) {
            long elapsed = sw.ElapsedMilliseconds;
            if (step == 0 || step == 2 || elapsed >= durationMs) {
                CaptureScreen(Path.Combine(passDir, string.Format("t{0:D5}ms.png", step * intervalMs)));
            }
            List<string> windows = FindVisibleKeyTaoWindows();
            string voiceProcs = DescribeProcesses("keytao-voice");
            string sig = (windows.Count == 0 ? "none" : string.Join("; ", windows)) + " | voice=[" + voiceProcs + "]";
            foreach (string w in windows) {
                if (w.StartsWith("KeyTaoVoiceBar", StringComparison.OrdinalIgnoreCase)) {
                    barTicks++;
                    if (firstBar < 0) firstBar = elapsed;
                    lastBar = elapsed;
                }
            }
            if (step == 0 || sig != lastSig) {
                string line = string.Format("[{0} t={1}ms] {2}", name, elapsed, sig);
                Console.WriteLine(line); summary.WriteLine(line);
                lastSig = sig;
            }
            if (elapsed >= durationMs) break;
            step++;
            int waitMs = Math.Max(0, step * intervalMs - (int)sw.ElapsedMilliseconds);
            if (waitMs > 0) pump(waitMs);
        }

        List<string> evs = DrainEvents();
        string evLine = string.Format("EVENTS {0}: [{1}]", name, string.Join(", ", evs));
        Console.WriteLine(evLine); summary.WriteLine(evLine);
        summary.Flush();
        return new ObserveResult { VoiceBarTicks = barTicks, FirstVoiceBarMs = firstBar, LastVoiceBarMs = lastBar, Events = evs };
    }

    private static void RecordPass(string name, string expected, string actual, bool passed, StreamWriter summary) {
        string line = string.Format("EXPECT [{0}] {1} | expected={2} | actual={3}", passed ? "PASS" : "FAIL", name, expected, actual);
        Console.WriteLine(line); summary.WriteLine(line); summary.Flush();
        if (!string.IsNullOrEmpty(ResultsTsvPath)) {
            string tsv = string.Format("{0}\t{1}\t{2}\t{3}", passed ? "PASS" : "FAIL", name, expected, actual);
            File.AppendAllText(ResultsTsvPath, tsv + Environment.NewLine, new UTF8Encoding(false));
        }
    }

    private static void VerifyCandidateControl(HostAdapter h, string label, string shotPath, StreamWriter summary) {
        PrepareCleanPass(h, 0, false);
        SendKeyTap((ushort)'F'); h.Pump(120); SendKeyTap((ushort)'J'); h.Pump(450);
        bool hasCand = HasVisibleWindow("KeyTaoCandidate");
        CaptureScreen(shotPath);
        List<string> evs = DrainEvents();
        string info = string.Format("CONTROL[{0}] candidate={1} events=[{2}]", label, hasCand, string.Join(", ", evs));
        Console.WriteLine(info); summary.WriteLine(info); summary.Flush();
        SendKeyTap(VK_ESCAPE); h.Pump(300);
        if (!hasCand) throw new InvalidOperationException("Control check failed (" + label + "): " + info);
    }

    private static bool VoiceLogEventsMatch(LogDelta delta, bool hasModel) {
        if (hasModel) {
            return (delta.VoiceStarted >= 1 || delta.VoicePhaseNoMic >= 1 || delta.VoicePhaseListening >= 1)
                && delta.VoiceToggleWithModel >= 1
                && delta.VoicePhaseNoModel == 0;
        }
        return delta.VoicePhaseNoModel >= 1
            && delta.VoiceToggleNoModel >= 1
            && delta.VoiceStarted == 0
            && delta.VoicePhaseNoMic == 0;
    }

    private static void RunVoicePass(HostAdapter h, string name, int boxIdx, bool hasModel, bool typeBefore, bool skipFocus, int expectedServerKeys, Action sendChord, string outDir, StreamWriter summary) {
        CleanSnap snap = PrepareCleanPass(h, boxIdx, skipFocus);
        if (typeBefore) {
            SendKeyTap((ushort)'F'); h.Pump(100); SendKeyTap(VK_ESCAPE); h.Pump(400);
            DrainEvents();
            snap = new CleanSnap { TextBefore = h.ReadText(boxIdx), LogOffsets = SnapshotLogOffsets() };
        }
        sendChord();
        ObserveResult res = ObservePass(name, Path.Combine(outDir, name), 3500, 250, h.Pump, summary);
        LogDelta delta = ReadLogDelta(snap.LogOffsets, h.Pump);
        string textAfter = h.ReadText(boxIdx);
        bool textOk = textAfter == snap.TextBefore;
        bool logOk = VoiceLogEventsMatch(delta, hasModel);
        bool ok = res.VoiceBarTicks > 0 && delta.ServerProcessKey == expectedServerKeys && delta.VoiceRefused == 0 && logOk && textOk;
        string actual = string.Format("barTicks={0},srvKeys={1},started={2},noMic={3},noModel={4},togM={5},togNM={6},refused={7},textUnchanged={8}",
            res.VoiceBarTicks, delta.ServerProcessKey, delta.VoiceStarted, delta.VoicePhaseNoMic, delta.VoicePhaseNoModel,
            delta.VoiceToggleWithModel, delta.VoiceToggleNoModel, delta.VoiceRefused, textOk);
        RecordPass(name, (hasModel ? "bar&keys=" + expectedServerKeys + "&logModel&!refused&!leak" : "noModelBar&keys=" + expectedServerKeys + "&logNoModel&!refused&!leak"), actual, ok, summary);
    }

    private static void RunAiPass(HostAdapter h, string name, int boxIdx, char ch, string uri, int expectedCount, bool typeBefore, bool skipFocus, Action sendAction, StreamWriter summary) {
        CleanSnap snap = PrepareCleanPass(h, boxIdx, skipFocus);
        if (typeBefore) {
            SendKeyTap((ushort)'F'); h.Pump(100); SendKeyTap(VK_ESCAPE); h.Pump(400);
            DrainEvents();
            snap = new CleanSnap { TextBefore = h.ReadText(boxIdx), LogOffsets = SnapshotLogOffsets() };
        }
        sendAction();
        h.Pump(700);
        bool appRunning = DescribeProcesses("keytao-app") != "none";
        List<string> evs = DrainEvents();
        LogDelta delta = ReadLogDelta(snap.LogOffsets, h.Pump);
        int byHost, byOther;
        int launches = delta.CountAppLaunch(uri, out byHost, out byOther);
        string textAfter = h.ReadText(boxIdx);
        bool textOk = textAfter == snap.TextBefore;
        bool rawLeaked = h.RawKeyReached(evs, (ushort)ch, ch.ToString());
        bool ok = launches == expectedCount && evs.Count > 0 && !rawLeaked && textOk;
        string actual = string.Format("launches={0}(host={1},app={2}),appRunning={3},evs={4},rawLeaked={5},textUnchanged={6}",
            launches, byHost, byOther, appRunning, evs.Count, rawLeaked, textOk);
        RecordPass(name, "launches=" + expectedCount + "&!leak", actual, ok, summary);
        // Do NOT kill keytao-app here so its background deployment can finish cleanly.
    }

    private static void RunSilentPassthroughPass(HostAdapter h, string name, int boxIdx, ushort vk, string wpfKey, bool skipFocus, Action sendAction, string outDir, StreamWriter summary) {
        CleanSnap snap = PrepareCleanPass(h, boxIdx, skipFocus);
        sendAction();
        ObserveResult res = ObservePass(name, Path.Combine(outDir, name), 1200, 250, h.Pump, summary);
        LogDelta delta = ReadLogDelta(snap.LogOffsets, h.Pump);
        bool rawReached = h.RawKeyReached(res.Events, vk, wpfKey);
        bool ok = res.VoiceBarTicks == 0
            && delta.ServerProcessKey == 0
            && delta.VoiceStarted == 0
            && delta.VoiceRefused == 0
            && delta.VoicePhaseNoModel == 0
            && delta.VoicePhaseNoMic == 0
            && delta.VoiceToggleWithModel == 0
            && delta.VoiceToggleNoModel == 0
            && rawReached;
        string actual = string.Format("barTicks={0},srvKeys={1},started={2},noMic={3},noModel={4},refused={5},rawReached={6}",
            res.VoiceBarTicks, delta.ServerProcessKey, delta.VoiceStarted, delta.VoicePhaseNoMic, delta.VoicePhaseNoModel, delta.VoiceRefused, rawReached);
        RecordPass(name, "silent&srvKeys=0&rawReached", actual, ok, summary);
    }

    private static void RunDoublePress180msBothDeliveredPass(HostAdapter h, string name, int boxIdx, string outDir, StreamWriter summary) {
        CleanSnap snap = PrepareCleanPass(h, boxIdx, false);
        Stopwatch sw = Stopwatch.StartNew();
        SendChord(new ushort[] { VK_LCONTROL, VK_LMENU }, new[] { false, false }, (ushort)'R', 20, h.Pump);
        bool sawBarAfterFirst = HasVisibleWindow("KeyTaoVoiceBar");
        int rem = 180 - (int)sw.ElapsedMilliseconds;
        if (rem > 0) h.Pump(rem);
        if (!sawBarAfterFirst) sawBarAfterFirst = HasVisibleWindow("KeyTaoVoiceBar");
        SendChord(new ushort[] { VK_LCONTROL, VK_LMENU }, new[] { false, false }, (ushort)'R', 20, h.Pump);
        h.Pump(400);
        bool barGoneAfterSecond = !HasVisibleWindow("KeyTaoVoiceBar");
        ObserveResult res = ObservePass(name, Path.Combine(outDir, name), 1200, 250, h.Pump, summary);
        LogDelta delta = ReadLogDelta(snap.LogOffsets, h.Pump);
        string textAfter = h.ReadText(boxIdx);
        bool textOk = textAfter == snap.TextBefore;
        bool logOk = VoiceLogEventsMatch(delta, true);
        bool ok = sawBarAfterFirst && logOk && delta.ServerProcessKey == 2 && delta.VoiceRefused == 0 && textOk;
        string actual = string.Format("bar1={0},barGone2={1},srvKeys={2},started={3},noMic={4},togM={5},refused={6},textUnchanged={7}",
            sawBarAfterFirst, barGoneAfterSecond, delta.ServerProcessKey, delta.VoiceStarted, delta.VoicePhaseNoMic, delta.VoiceToggleWithModel, delta.VoiceRefused, textOk);
        RecordPass(name, "bar1&keys=2&logModel&!refused&!leak", actual, ok, summary);
    }

    private static void RunHeld2sVoicePass(HostAdapter h, string name, int boxIdx, string outDir, StreamWriter summary) {
        CleanSnap snap = PrepareCleanPass(h, boxIdx, false);
        SendChord(new ushort[] { VK_LCONTROL, VK_LMENU }, new[] { false, false }, (ushort)'R', 2000, h.Pump);
        ObserveResult res = ObservePass(name, Path.Combine(outDir, name), 2000, 250, h.Pump, summary);
        LogDelta delta = ReadLogDelta(snap.LogOffsets, h.Pump);
        string textAfter = h.ReadText(boxIdx);
        bool textOk = textAfter == snap.TextBefore;
        bool logOk = VoiceLogEventsMatch(delta, true);
        bool ok = res.VoiceBarTicks > 0 && delta.ServerProcessKey == 1 && delta.VoiceRefused == 0 && delta.VoiceStarted <= 1 && logOk && textOk;
        string actual = string.Format("barTicks={0},srvKeys={1},started={2},noMic={3},togM={4},refused={5},textUnchanged={6}",
            res.VoiceBarTicks, delta.ServerProcessKey, delta.VoiceStarted, delta.VoicePhaseNoMic, delta.VoiceToggleWithModel, delta.VoiceRefused, textOk);
        RecordPass(name, "singleStart&keys=1&logModel&!refused&!leak", actual, ok, summary);
    }

    private static void RunServerRestartPass(HostAdapter h, string name, int boxIdx, string outDir, StreamWriter summary) {
        CleanSnap snap = PrepareCleanPass(h, boxIdx, false);
        WaitForDeployPublicIdle(h.Pump, 10000);
        // Let the pipe reaper's 3 s activity window expire while box stays focused.
        h.Pump(3200);
        KillProcesses("keytao-windows-ime-server");
        Stopwatch killSw = Stopwatch.StartNew();
        while (killSw.ElapsedMilliseconds < 4000 && CountProcesses("keytao-windows-ime-server") > 0) h.Pump(50);
        bool pipeBack = StartServerAndWaitPipe(h.Pump, 15000);
        h.Pump(200);

        // Keep focus unchanged on `boxIdx`. Press 1 may be lost; Press 2 within 2 s must work.
        string textBefore = h.ReadText(boxIdx);
        DrainEvents();
        Dictionary<string, long> before = SnapshotLogOffsets();
        int myPid = Process.GetCurrentProcess().Id;
        Stopwatch sw = Stopwatch.StartNew();

        SendCtrlAltKey((ushort)'R', false, h.Pump);
        h.Pump(200);
        int recoveredOn = 0;
        long recoveryMs = -1;
        long presMs = -1;
        if (HasVisibleWindow("KeyTaoVoiceBar")) {
            recoveredOn = 1;
            recoveryMs = sw.ElapsedMilliseconds;
        } else {
            int waitBudget = Math.Max(100, 1500 - (int)sw.ElapsedMilliseconds);
            presMs = WaitForPreservedKeyRegistered(before, myPid, waitBudget, h.Pump);
            SendCtrlAltKey((ushort)'R', false, h.Pump);
            while (sw.ElapsedMilliseconds < 2000 && !HasVisibleWindow("KeyTaoVoiceBar")) {
                h.Pump(25);
            }
            if (HasVisibleWindow("KeyTaoVoiceBar")) {
                recoveredOn = 2;
                recoveryMs = sw.ElapsedMilliseconds;
            }
        }
        ObserveResult res = ObservePass(name, Path.Combine(outDir, name), 1500, 250, h.Pump, summary);
        LogDelta delta = ReadLogDelta(before, h.Pump);
        string textAfter = h.ReadText(boxIdx);
        bool textOk = textAfter == textBefore;
        bool logOk = VoiceLogEventsMatch(delta, true);
        bool ok = pipeBack && recoveredOn > 0 && recoveryMs <= 2000 && res.VoiceBarTicks > 0 && delta.VoiceRefused == 0 && logOk && textOk;
        string info = string.Format("SERVER_RESTART({0}): pipeBack={1}, recoveredOn={2}, recoveryMs={3}, preserveMs={4}",
            name, pipeBack, recoveredOn, recoveryMs, presMs);
        Console.WriteLine(info); summary.WriteLine(info); summary.Flush();
        string actual = string.Format("recoveredOn={0},recoveryMs={1}ms,preserveMs={2},barTicks={3},srvKeys={4},noMic={5},refused={6},textUnchanged={7}",
            recoveredOn, recoveryMs, presMs, res.VoiceBarTicks, delta.ServerProcessKey, delta.VoicePhaseNoMic, delta.VoiceRefused, textOk);
        RecordPass(name, "recovered<=2000ms&bar&logModel&!refused&!leak", actual, ok, summary);
    }

    // Focus arrives while a deployment runs next to a usable engine; the first
    // key comes after the deployment has ended, without any other key or focus
    // change in between.
    private static void RunAfterDeploymentPass(HostAdapter h, string name, int boxIdx, string outDir, StreamWriter summary) {
        CloseOpenBars(h.Pump);
        WaitForDeployPublicIdle(h.Pump, 10000);
        h.FocusBox(boxIdx == 0 ? 1 : 0);
        h.Pump(300);
        string runtime = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "keytao", "runtime");
        long nanos = (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).Ticks * 100L;
        string token = string.Format("{0}/{1}\n", nanos, Process.GetCurrentProcess().Id);
        List<string> marks = new List<string>();
        foreach (string deployed in Directory.GetFiles(runtime, ".keytao-deployed", SearchOption.AllDirectories)) {
            string mark = Path.Combine(Path.GetDirectoryName(deployed), ".keytao-deploying");
            File.WriteAllText(mark, token, new UTF8Encoding(false));
            marks.Add(mark);
        }
        CleanSnap snap;
        try {
            snap = PrepareCleanPass(h, boxIdx, false);
            h.Pump(500);
        } finally {
            foreach (string mark in marks) File.Delete(mark);
        }
        h.Pump(1000);
        SendCtrlAltKey((ushort)'R', false, h.Pump);
        ObserveResult res = ObservePass(name, Path.Combine(outDir, name), 2000, 250, h.Pump, summary);
        LogDelta delta = ReadLogDelta(snap.LogOffsets, h.Pump);
        bool textOk = h.ReadText(boxIdx) == snap.TextBefore;
        bool ok = marks.Count > 0 && res.VoiceBarTicks > 0 && delta.ServerProcessKey == 1 && delta.VoiceRefused == 0 && textOk;
        string actual = string.Format("marks={0},barTicks={1},srvKeys={2},refused={3},textUnchanged={4}",
            marks.Count, res.VoiceBarTicks, delta.ServerProcessKey, delta.VoiceRefused, textOk);
        RecordPass(name, "marks&bar&keys=1&!refused&!leak", actual, ok, summary);
        CloseOpenBars(h.Pump);
    }

    private static void RunHostPasses(HostAdapter h, bool installModelDuringRun, string outDir, StreamWriter summary) {
        string p = h.Prefix;
        VerifyCandidateControl(h, p + "-before", Path.Combine(outDir, p + "-00-candidate-before.png"), summary);

        // Non-Alt Control+Shift+F9 (first key after single focus return & after typing).
        WriteSettingsAndReload(h, "{\"voiceHotkey\":\"Control+Shift+F9\"}", null, 1, summary);
        bool hasModelNow = !installModelDuringRun;
        Action sendF9 = () => SendChord(new ushort[] { VK_LCONTROL, VK_LSHIFT }, new[] { false, false }, VK_F9, 35, h.Pump);
        RunVoicePass(h, p + "-ctrl-shift-f9-first-key", 1, hasModelNow, false, true, 1, sendF9, outDir, summary);
        RunVoicePass(h, p + "-ctrl-shift-f9-after-typing", 1, hasModelNow, true, false, 1, sendF9, outDir, summary);
        WriteSettingsAndReload(h, null, null, 0, summary);

        // No-model Ctrl+Alt+R (Classic EDIT runs before synthetic model install; single focus return from settings reload).
        if (installModelDuringRun) {
            RunVoicePass(h, p + "-no-model-first-key", 0, false, false, true, 1, () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
            RunVoicePass(h, p + "-no-model-after-typing", 0, false, true, false, 1, () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
            InstallSyntheticSenseVoiceModel();
            h.Pump(300);
        }

        // Synthetic model Ctrl+Alt+R (first key & after typing; for WPF, single focus return from settings reload on box 0).
        RunVoicePass(h, p + "-model-first-key", installModelDuringRun ? 1 : 0, true, false, !installModelDuringRun, 1,
            () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
        RunVoicePass(h, p + "-model-after-typing", 1, true, true, false, 1,
            () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);

        // English mode (first key & after typing 'a').
        SetInputMode(h.ThreadMgr, true, h.Pump);
        RunVoicePass(h, p + "-english-first-key", 0, true, false, false, 1, () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
        PrepareCleanPass(h, 0, false);
        SendKeyTap((ushort)'A'); h.Pump(400);
        RunVoicePass(h, p + "-english-after-typing", 0, true, false, true, 1, () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
        SetInputMode(h.ThreadMgr, false, h.Pump);

        // Right Alt (first key & after typing).
        RunVoicePass(h, p + "-right-alt-first-key", 1, true, false, false, 1, () => SendCtrlAltKey((ushort)'R', true, h.Pump), outDir, summary);
        RunVoicePass(h, p + "-right-alt-after-typing", 1, true, true, false, 1, () => SendCtrlAltKey((ushort)'R', true, h.Pump), outDir, summary);

        // Repeat / double-delivery passes: 180 ms double-press, 3 taps with Ctrl+Alt held, key held 2 s.
        const string aiAssistUri = "keytao://ime/ai-assistant";
        RunDoublePress180msBothDeliveredPass(h, p + "-voice-double-180ms-both-delivered", 0, outDir, summary);
        RunAiPass(h, p + "-ai-double-180ms", 1, 'A', aiAssistUri, 2, false, false, () => {
            Stopwatch sw = Stopwatch.StartNew();
            SendChord(new ushort[] { VK_LCONTROL, VK_LMENU }, new[] { false, false }, (ushort)'A', 20, h.Pump);
            int rem = 180 - (int)sw.ElapsedMilliseconds;
            if (rem > 0) h.Pump(rem);
            SendChord(new ushort[] { VK_LCONTROL, VK_LMENU }, new[] { false, false }, (ushort)'A', 20, h.Pump);
        }, summary);
        RunVoicePass(h, p + "-voice-three-taps-held-mods", 0, true, false, false, 3,
            () => SendCtrlAltMultiTap((ushort)'R', 3, 75, h.Pump), outDir, summary);
        RunAiPass(h, p + "-ai-three-taps-held-mods", 1, 'A', aiAssistUri, 3, false, false,
            () => SendCtrlAltMultiTap((ushort)'A', 3, 75, h.Pump), summary);
        RunHeld2sVoicePass(h, p + "-voice-held-2s", 0, outDir, summary);
        RunAiPass(h, p + "-ai-held-2s", 1, 'A', aiAssistUri, 1, false, false,
            () => SendChord(new ushort[] { VK_LCONTROL, VK_LMENU }, new[] { false, false }, (ushort)'A', 2000, h.Pump), summary);

        // AI shortcuts table: A / T / P (first key & after typing).
        Tuple<char, string>[] aiCases = new[] {
            Tuple.Create('A', "keytao://ime/ai-assistant"),
            Tuple.Create('T', "keytao://ime/ai-assistant?mode=translate&live=1"),
            Tuple.Create('P', "keytao://ime/ai-assistant?mode=polish&live=1")
        };
        foreach (Tuple<char, string> tc in aiCases) {
            int box = tc.Item1 == 'T' ? 0 : 1;
            RunAiPass(h, p + "-ai-" + tc.Item1 + "-first-key", box, tc.Item1, tc.Item2, 1, false, false,
                () => SendCtrlAltKey((ushort)tc.Item1, false, h.Pump), summary);
            RunAiPass(h, p + "-ai-" + tc.Item1 + "-after-typing", box, tc.Item1, tc.Item2, 1, true, false,
                () => SendCtrlAltKey((ushort)tc.Item1, false, h.Pump), summary);
        }

        // Deployment running when the field got the focus, finished before the first key.
        RunAfterDeploymentPass(h, p + "-after-deployment", 1, outDir, summary);

        // Server killed while field keeps focus, started again: 1st press may be lost, 2nd within 2 s works.
        RunServerRestartPass(h, p + "-server-restart", 0, outDir, summary);

        // Password control (ES_PASSWORD on Classic EDIT, PasswordBox on WPF): silent & raw key reached.
        RunSilentPassthroughPass(h, p + "-password", 2, (ushort)'R', "R", false,
            () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);

        // Ctrl+C, Ctrl+V, Ctrl+S as first keys after a focus change.
        char[] hostChords = new[] { 'C', 'V', 'S' };
        for (int i = 0; i < hostChords.Length; i++) {
            char ch = hostChords[i];
            int targetBox = i % 2;
            h.FocusBox(1 - targetBox);
            RunSilentPassthroughPass(h, p + "-ctrl-" + ch + "-first-key", targetBox, (ushort)ch, ch.ToString(), false,
                () => SendChord(new ushort[] { VK_LCONTROL }, new[] { false }, (ushort)ch, 35, h.Pump), outDir, summary);
        }

        // Shortcut switched off in settings -> single focus return -> key reaches the box.
        WriteSettingsAndReload(h, "{\"voiceHotkey\":\"disabled\"}", null, 1, summary);
        RunSilentPassthroughPass(h, p + "-voice-disabled", 1, (ushort)'R', "R", true,
            () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
        WriteSettingsAndReload(h, null, null, 1, summary);

        // KeyTao paused -> single focus return -> key reaches the box.
        WriteSettingsAndReload(h, null, false, 1, summary);
        RunSilentPassthroughPass(h, p + "-keytao-paused", 1, (ushort)'R', "R", true,
            () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
        WriteSettingsAndReload(h, null, true, 0, summary);

        VerifyCandidateControl(h, p + "-after", Path.Combine(outDir, p + "-99-candidate-after.png"), summary);

        // Switch profile away from KeyTao -> key reaches the box, no bar.
        Guid empty = Guid.Empty;
        h.ProfileMgr.ActivateProfile(TF_PROFILETYPE_KEYBOARDLAYOUT, LANGID_EN_US, ref empty, ref empty,
            (IntPtr)0x04090409, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
        h.Pump(350);
        RunSilentPassthroughPass(h, p + "-after-profile-switch", 0, (ushort)'R', "R", false,
            () => SendCtrlAltKey((ushort)'R', false, h.Pump), outDir, summary);
    }

    private static void RunColdPass(HostAdapter h, string mode, bool hasModel, Dictionary<string, long> beforeActivate, string outDir, StreamWriter summary) {
        int myPid = Process.GetCurrentProcess().Id;
        long preserveMs = WaitForPreservedKeyRegistered(beforeActivate, myPid, 3000, h.Pump);
        string waitLine = string.Format("COLD_PRESERVE_WAIT({0}): pid={1}, preserveMs={2}", mode, myPid, preserveMs);
        Console.WriteLine(waitLine); summary.WriteLine(waitLine); summary.Flush();

        string textBefore = h.ReadText(0);
        DrainEvents();
        Dictionary<string, long> beforeKey = SnapshotLogOffsets();

        if (mode.EndsWith("-r", StringComparison.Ordinal)) {
            SendCtrlAltKey((ushort)'R', false, h.Pump);
            ObserveResult res = ObservePass(mode, Path.Combine(outDir, mode), 3000, 250, h.Pump, summary);
            LogDelta delta = ReadLogDelta(beforeKey, h.Pump);
            string textAfter = h.ReadText(0);
            bool textOk = textAfter == textBefore;
            bool logOk = VoiceLogEventsMatch(delta, hasModel);
            bool ok = preserveMs >= 0 && res.VoiceBarTicks > 0 && delta.ServerProcessKey == 1 && delta.VoiceRefused == 0 && logOk && textOk;
            string actual = string.Format("preserveMs={0},barTicks={1},srvKeys={2},started={3},noMic={4},noModel={5},refused={6},textUnchanged={7}",
                preserveMs, res.VoiceBarTicks, delta.ServerProcessKey, delta.VoiceStarted, delta.VoicePhaseNoMic, delta.VoicePhaseNoModel, delta.VoiceRefused, textOk);
            RecordPass(mode, hasModel ? "coldPreserve&bar&keys=1&logModel&!leak" : "coldPreserve&noModelBar&keys=1&logNoModel&!leak", actual, ok, summary);
            CloseOpenBars(h.Pump);
        } else {
            const string aiAssistUri = "keytao://ime/ai-assistant";
            SendCtrlAltKey((ushort)'A', false, h.Pump);
            h.Pump(700);
            bool appRunning = DescribeProcesses("keytao-app") != "none";
            List<string> evs = DrainEvents();
            LogDelta delta = ReadLogDelta(beforeKey, h.Pump);
            int byHost, byOther;
            int launches = delta.CountAppLaunch(aiAssistUri, out byHost, out byOther);
            string textAfter = h.ReadText(0);
            bool textOk = textAfter == textBefore;
            bool rawLeaked = h.RawKeyReached(evs, (ushort)'A', "A");
            bool ok = preserveMs >= 0 && launches == 1 && evs.Count > 0 && !rawLeaked && textOk;
            string actual = string.Format("preserveMs={0},launches={1}(host={2},app={3}),appRunning={4},evs={5},rawLeaked={6},textUnchanged={7}",
                preserveMs, launches, byHost, byOther, appRunning, evs.Count, rawLeaked, textOk);
            RecordPass(mode, "coldPreserve&launches=1&!leak", actual, ok, summary);
            // Allow keytao-app's --deploy-public to finish instead of killing keytao-app.
            WaitForDeployPublicIdle(h.Pump, 10000);
        }
    }

    private static void WriteGgufStr(BinaryWriter w, string s) { byte[] b = Encoding.UTF8.GetBytes(s); w.Write((ulong)b.Length); w.Write(b); }
    private static ulong TensorNBytes(uint gtype, ulong[] dims) {
        ulong rows = 1; for (int i = 1; i < dims.Length; i++) rows *= dims[i];
        return gtype == 0 ? rows * dims[0] * 4UL : rows * (dims[0] / 32UL) * 34UL;
    }

    private static void InstallSyntheticSenseVoiceModel() {
        string modelRoot = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "ink.rea.keytao-app", "speech-models", "sensevoice-small");
        string verDir = Path.Combine(modelRoot, "2026-trial");
        Directory.CreateDirectory(verDir);
        string ggufPath = Path.Combine(verDir, "sensevoice-small-q8.gguf");
        const uint F32 = 0, Q8_0 = 8, inSz = 560, outSz = 512, heads = 4, nBlk = 50, tpBlk = 20, kSz = 11, vocab = 25055;
        List<Tuple<string, ulong[], uint>> tensors = new List<Tuple<string, ulong[], uint>> {
            Tuple.Create("cmvn.shift", new ulong[] { 1 }, F32),
            Tuple.Create("cmvn.scale", new ulong[] { inSz }, F32),
            Tuple.Create("encoder.after_norm.weight", new ulong[] { outSz }, F32),
            Tuple.Create("encoder.after_norm.bias", new ulong[] { outSz }, F32),
            Tuple.Create("encoder.tp_norm.weight", new ulong[] { outSz }, F32),
            Tuple.Create("encoder.tp_norm.bias", new ulong[] { outSz }, F32),
            Tuple.Create("ctc.ctc_lo.weight", new ulong[] { outSz, vocab }, Q8_0),
            Tuple.Create("ctc.ctc_lo.bias", new ulong[] { vocab }, F32),
            Tuple.Create("embed.weight", new ulong[] { inSz, 16 }, F32)
        };
        Action<string, ulong, uint> addBlock = (pfx, inDim, qkvT) => {
            tensors.Add(Tuple.Create(pfx + ".self_attn.linear_out.weight", new ulong[] { outSz, outSz }, Q8_0));
            tensors.Add(Tuple.Create(pfx + ".self_attn.linear_out.bias", new ulong[] { outSz }, F32));
            tensors.Add(Tuple.Create(pfx + ".self_attn.linear_q_k_v.weight", new ulong[] { inDim, 3 * outSz }, qkvT));
            tensors.Add(Tuple.Create(pfx + ".self_attn.linear_q_k_v.bias", new ulong[] { 3 * outSz }, F32));
            tensors.Add(Tuple.Create(pfx + ".self_attn.fsmn_block.weight", new ulong[] { outSz, kSz }, F32));
            tensors.Add(Tuple.Create(pfx + ".feed_forward.w_1.weight", new ulong[] { outSz, 4 * outSz }, Q8_0));
            tensors.Add(Tuple.Create(pfx + ".feed_forward.w_1.bias", new ulong[] { 4 * outSz }, F32));
            tensors.Add(Tuple.Create(pfx + ".feed_forward.w_2.weight", new ulong[] { 4 * outSz, outSz }, Q8_0));
            tensors.Add(Tuple.Create(pfx + ".feed_forward.w_2.bias", new ulong[] { outSz }, F32));
            tensors.Add(Tuple.Create(pfx + ".norm1.weight", new ulong[] { inDim }, F32));
            tensors.Add(Tuple.Create(pfx + ".norm1.bias", new ulong[] { inDim }, F32));
            tensors.Add(Tuple.Create(pfx + ".norm2.weight", new ulong[] { outSz }, F32));
            tensors.Add(Tuple.Create(pfx + ".norm2.bias", new ulong[] { outSz }, F32));
        };
        addBlock("encoder.encoders0.0", inSz, F32);
        for (uint i = 0; i < nBlk - 1; i++) addBlock("encoder.encoders." + i, outSz, Q8_0);
        for (uint i = 0; i < tpBlk; i++) addBlock("encoder.tp_encoders." + i, outSz, Q8_0);

        byte[] header; ulong totalSize;
        using (MemoryStream ms = new MemoryStream(256 * 1024))
        using (BinaryWriter w = new BinaryWriter(ms, Encoding.UTF8, true)) {
            w.Write(Encoding.ASCII.GetBytes("GGUF")); w.Write((uint)3); w.Write((ulong)tensors.Count); w.Write((ulong)11);
            WriteGgufStr(w, "general.architecture"); w.Write((uint)8); WriteGgufStr(w, "sensevoice-small");
            foreach (Tuple<string, uint> kv in new[] {
                Tuple.Create("sv.input_size", inSz), Tuple.Create("sv.output_size", outSz),
                Tuple.Create("sv.attention_heads", heads), Tuple.Create("sv.num_blocks", nBlk),
                Tuple.Create("sv.tp_blocks", tpBlk), Tuple.Create("sv.kernel_size", kSz),
                Tuple.Create("sv.vocab_size", vocab), Tuple.Create("sv.blank_id", 0u) }) {
                WriteGgufStr(w, kv.Item1); w.Write((uint)4); w.Write(kv.Item2);
            }
            WriteGgufStr(w, "sv.query_tokens"); w.Write((uint)9); w.Write((uint)5); w.Write((ulong)4);
            foreach (int q in new[] { 0, 1, 2, 14 }) w.Write(q);
            WriteGgufStr(w, "sv.vocab"); w.Write((uint)9); w.Write((uint)8); w.Write((ulong)vocab);
            for (uint i = 0; i < vocab; i++) WriteGgufStr(w, "a");
            ulong nextOff = 0, maxEnd = 0;
            foreach (Tuple<string, ulong[], uint> t in tensors) {
                WriteGgufStr(w, t.Item1); w.Write((uint)t.Item2.Length);
                foreach (ulong d in t.Item2) w.Write(d);
                w.Write(t.Item3); w.Write(nextOff);
                ulong end = nextOff + TensorNBytes(t.Item3, t.Item2);
                if (end > maxEnd) maxEnd = end;
                nextOff = (end + 31UL) & ~31UL;
            }
            w.Flush(); header = ms.ToArray();
            totalSize = (((ulong)header.Length + 31UL) & ~31UL) + maxEnd;
        }
        using (FileStream fs = new FileStream(ggufPath, FileMode.Create, FileAccess.ReadWrite, FileShare.None)) {
            uint ignored;
            DeviceIoControl(fs.SafeFileHandle, FSCTL_SET_SPARSE, IntPtr.Zero, 0, IntPtr.Zero, 0, out ignored, IntPtr.Zero);
            fs.Write(header, 0, header.Length);
            fs.SetLength((long)totalSize);
        }
        File.WriteAllText(Path.Combine(modelRoot, "installed.json"),
            string.Format("{{\"version\":\"2026-trial\",\"dir\":\"2026-trial\",\"fileName\":\"sensevoice-small-q8.gguf\",\"size\":{0},\"sha256\":\"{1}\",\"format\":\"sensevoice-small-1\"}}",
                totalSize, new string('a', 64)), new UTF8Encoding(false));
    }

    private static void ActivateKeyTaoTip(out object profilesObj, out ITfInputProcessorProfileMgr profileMgr) {
        profilesObj = Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_TF_InputProcessorProfiles));
        profileMgr = (ITfInputProcessorProfileMgr)profilesObj;
        ITfInputProcessorProfiles profiles = (ITfInputProcessorProfiles)profilesObj;
        Guid clsid = CLSID_KeyTaoTextService, profile = GUID_KeyTaoProfile;
        Marshal.ThrowExceptionForHR(profileMgr.ActivateProfile(
            TF_PROFILETYPE_INPUTPROCESSOR, LANGID_ZH_CN, ref clsid, ref profile,
            IntPtr.Zero, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE));
        Marshal.ThrowExceptionForHR(profiles.ActivateLanguageProfile(ref clsid, LANGID_ZH_CN, ref profile));
    }

    private static void RunClassicEditHost(string mode, string outDir, StreamWriter summary) {
        bool isCold = mode.StartsWith("cold-", StringComparison.Ordinal);
        string header = string.Format("================ HOST 1: Classic Win32 EDIT ({0}, pid={1}) ================", mode, Process.GetCurrentProcess().Id);
        Console.WriteLine(header); summary.WriteLine(header);
        ITfThreadMgr tm = null; object profilesObj = null; uint clientId = 0;
        IntPtr[] edits = new IntPtr[3];
        try {
            Dictionary<string, long> beforeActivate = SnapshotLogOffsets();
            tm = (ITfThreadMgr)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_TF_ThreadMgr));
            Marshal.ThrowExceptionForHR(tm.Activate(out clientId));
            uint baseStyle = WS_OVERLAPPEDWINDOW | WS_VISIBLE | ES_LEFT | ES_AUTOHSCROLL;
            edits[0] = CreateWindowExW(WS_EX_CLIENTEDGE, "EDIT", "", baseStyle, 80, 60, 660, 110, IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
            edits[1] = CreateWindowExW(WS_EX_CLIENTEDGE, "EDIT", "", baseStyle, 110, 200, 660, 110, IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
            edits[2] = CreateWindowExW(WS_EX_CLIENTEDGE, "EDIT", "", baseStyle | ES_PASSWORD, 140, 340, 660, 110, IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
            foreach (IntPtr e in edits) {
                if (e == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW");
                SubclassEdit(e); ShowWindow(e, SW_SHOW); UpdateWindow(e);
            }
            Action<int> focusEdit = idx => { ForceForeground(edits[idx]); SetFocus(edits[idx]); PumpWin32(300); };
            focusEdit(0);
            ITfInputProcessorProfileMgr profileMgr;
            ActivateKeyTaoTip(out profilesObj, out profileMgr);
            PumpWin32(100);
            if (GetModuleHandleW("keytao_windows_ime.dll") == IntPtr.Zero) throw new InvalidOperationException("keytao_windows_ime.dll not loaded");

            HostAdapter host = new HostAdapter {
                Prefix = "edit", ThreadMgr = tm, ProfileMgr = profileMgr, Pump = PumpWin32, FocusBox = focusEdit,
                ReadText = idx => { StringBuilder sb = new StringBuilder(256); GetWindowTextW(edits[idx], sb, sb.Capacity); return sb.ToString(); },
                RawKeyReached = (evs, vk, name) => EventsContainRawEditVk(evs, vk)
            };
            if (isCold) {
                RunColdPass(host, mode, false, beforeActivate, outDir, summary);
            } else {
                WaitForPreservedKeyRegistered(beforeActivate, Process.GetCurrentProcess().Id, 4000, PumpWin32);
                SetInputMode(tm, false, PumpWin32);
                summary.WriteLine("HKL=0x{0:X}", GetKeyboardLayout(0).ToInt64());
                RunHostPasses(host, true, outDir, summary);
            }
        } finally {
            foreach (IntPtr e in edits) if (e != IntPtr.Zero) DestroyWindow(e);
            if (profilesObj != null) Marshal.ReleaseComObject(profilesObj);
            if (tm != null) { if (clientId != 0) tm.Deactivate(); Marshal.ReleaseComObject(tm); }
        }
    }

    private static void RunWpfHost(string mode, string outDir, StreamWriter summary) {
        bool isCold = mode.StartsWith("cold-", StringComparison.Ordinal);
        string header = string.Format("================ HOST 2: WPF TextBox ({0}, pid={1}) ================", mode, Process.GetCurrentProcess().Id);
        Console.WriteLine(header); summary.WriteLine(header);
        object profilesObj = null; ITfThreadMgr tm = null; Window win = null;
        try {
            Dictionary<string, long> beforeActivate = SnapshotLogOffsets();
            TextBox box1 = new TextBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            TextBox box2 = new TextBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            PasswordBox pwBox = new PasswordBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            InputMethod.SetIsInputMethodEnabled(box1, true); InputMethod.SetPreferredImeState(box1, InputMethodState.On);
            InputMethod.SetIsInputMethodEnabled(box2, true); InputMethod.SetPreferredImeState(box2, InputMethodState.On);
            UIElement[] elems = new UIElement[] { box1, box2, pwBox };
            string[] tags = new[] { "box1", "box2", "pwBox" };
            for (int i = 0; i < elems.Length; i++) {
                string tag = tags[i];
                elems[i].PreviewKeyDown += (s, e) => CapturedEvents.Add(string.Format("WPF:{0}:PreviewKeyDown(Key={1},Sys={2},Mods={3},Rep={4},H={5})",
                    tag, e.Key, e.SystemKey, Keyboard.Modifiers, e.IsRepeat, e.Handled));
                elems[i].PreviewTextInput += (s, e) => CapturedEvents.Add(string.Format("WPF:{0}:PreviewTextInput({1})", tag, e.Text));
            }
            StackPanel panel = new StackPanel();
            foreach (UIElement el in elems) panel.Children.Add(el);
            win = new Window { Title = "KeyTao WPF Trial Host (" + mode + ")", Left = 100, Top = 100, Width = 700, Height = 290, Content = panel };
            win.Show(); win.Activate();
            IntPtr hwnd = new WindowInteropHelper(win).EnsureHandle();
            HwndSource src = HwndSource.FromHwnd(hwnd);
            if (src != null) {
                src.AddHook((IntPtr h, int msg, IntPtr wp, IntPtr lp, ref bool handled) => {
                    string label = MsgName((uint)msg);
                    if (label != null) CapturedEvents.Add(string.Format("HWND:{0}(vk=0x{1:X2},lp=0x{2:X8})", label, wp.ToInt64() & 0xFFFF, (uint)lp.ToInt64()));
                    return IntPtr.Zero;
                });
            }
            Action<int> focusWpf = idx => { ForceForeground(hwnd); Keyboard.Focus(elems[idx]); PumpWpf(300); };
            focusWpf(0);
            ITfInputProcessorProfileMgr profileMgr;
            ActivateKeyTaoTip(out profilesObj, out profileMgr);
            PumpWpf(100);
            try { TF_GetThreadMgr(out tm); } catch {}

            HostAdapter host = new HostAdapter {
                Prefix = "wpf", ThreadMgr = tm, ProfileMgr = profileMgr, Pump = PumpWpf, FocusBox = focusWpf,
                ReadText = idx => idx == 0 ? box1.Text : (idx == 1 ? box2.Text : pwBox.Password),
                RawKeyReached = (evs, vk, name) => EventsContainRawWpfKey(evs, name) || EventsContainRawEditVk(evs, vk)
            };
            if (isCold) {
                RunColdPass(host, mode, true, beforeActivate, outDir, summary);
            } else {
                WaitForPreservedKeyRegistered(beforeActivate, Process.GetCurrentProcess().Id, 4000, PumpWpf);
                if (tm != null) SetInputMode(tm, false, PumpWpf);
                RunHostPasses(host, false, outDir, summary);
            }
        } finally {
            if (tm != null) Marshal.ReleaseComObject(tm);
            if (profilesObj != null) Marshal.ReleaseComObject(profilesObj);
            if (win != null) { try { win.Close(); } catch {} }
            try { Dispatcher.CurrentDispatcher.InvokeShutdown(); } catch {}
        }
    }

    private static void RunSta(string label, Action action) {
        Exception failure = null;
        Thread sta = new Thread(() => { try { action(); } catch (Exception ex) { failure = ex; } });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start(); sta.Join();
        if (failure != null) throw new InvalidOperationException(label + " failed: " + failure, failure);
    }

    public static int Main(string[] args) {
        if (args == null || args.Length < 4) {
            Console.Error.WriteLine("Usage: KeyTaoTrialHost <mode> <outputDir> <serverExe> <expectedPipe>");
            return 2;
        }
        string mode = args[0];
        string outputDir = args[1];
        ServerExePath = args[2] ?? "";
        ExpectedPipeName = args[3] ?? "";
        ResultsTsvPath = Path.Combine(outputDir, "results.tsv");

        try {
            using (StreamWriter summary = new StreamWriter(Path.Combine(outputDir, "observations.txt"), true, new UTF8Encoding(false))) {
                if (mode.Contains("-edit")) {
                    RunSta("Classic EDIT (" + mode + ")", () => RunClassicEditHost(mode, outputDir, summary));
                } else if (mode.Contains("-wpf")) {
                    RunSta("WPF (" + mode + ")", () => RunWpfHost(mode, outputDir, summary));
                } else {
                    throw new ArgumentException("Unknown mode: " + mode);
                }
            }
            return 0;
        } catch (Exception ex) {
            Console.Error.WriteLine(ex.ToString());
            return 1;
        }
    }
}
'@
    if (Test-Path -LiteralPath $script:HostExe) {
        Remove-Item -LiteralPath $script:HostExe -Force
    }
    Add-Type -TypeDefinition $csharp `
        -ReferencedAssemblies @("System.Drawing", "PresentationFramework", "PresentationCore", "WindowsBase", "System.Xaml") `
        -OutputAssembly $script:HostExe `
        -OutputType ConsoleApplication

    # Who starts each KeyTao process, with which arguments, and how long it lives.
    $script:ProcessTrace = Start-Job -ArgumentList (Join-Path $OutputDir "processes.txt") -ScriptBlock {
        param($file)
        $alive = @{}
        while ($true) {
            $now = (Get-Date).ToUniversalTime().ToString("HH:mm:ss.fff")
            $seen = @{}
            foreach ($p in (Get-CimInstance Win32_Process -Filter "Name LIKE 'keytao%'")) {
                $seen[$p.ProcessId] = $true
                if (-not $alive.ContainsKey($p.ProcessId)) {
                    $alive[$p.ProcessId] = $true
                    Add-Content -LiteralPath $file "$now start pid=$($p.ProcessId) parent=$($p.ParentProcessId) created=$($p.CreationDate.ToUniversalTime().ToString("HH:mm:ss.fff")) $($p.CommandLine)"
                }
            }
            foreach ($id in @($alive.Keys)) {
                if (-not $seen.ContainsKey($id)) { $alive.Remove($id); Add-Content -LiteralPath $file "$now end pid=$id" }
            }
            Start-Sleep -Milliseconds 150
        }
    }

    foreach ($mode in @("cold-edit-r", "cold-edit-a", "suite-edit", "cold-wpf-r", "cold-wpf-a", "suite-wpf")) {
        Invoke-TrialPhase -Mode $mode
    }

    $resultsFile = Join-Path $OutputDir "results.tsv"
    $obsFile = Join-Path $OutputDir "observations.txt"
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $summaryLines = New-Object System.Collections.Generic.List[string]
    $summaryLines.Add("")
    $summaryLines.Add("================ PASS SUMMARY TABLE ================")
    $total = 0
    $failed = 0
    if (Test-Path -LiteralPath $resultsFile) {
        foreach ($row in (Get-Content -LiteralPath $resultsFile)) {
            if ([string]::IsNullOrWhiteSpace($row)) { continue }
            $parts = $row -split "`t", 4
            if ($parts.Length -lt 4) { continue }
            $total++
            if ($parts[0] -ne "PASS") { $failed++ }
            $summaryLines.Add(("{0,-4} | {1,-38} | exp={2,-38} | {3}" -f $parts[0], $parts[1], $parts[2], $parts[3]))
        }
    }
    $summaryLines.Add(("TOTAL: {0} passes, {1} passed, {2} failed" -f $total, ($total - $failed), $failed))
    foreach ($line in $summaryLines) { Write-Host $line }
    [System.IO.File]::AppendAllLines($obsFile, $summaryLines, $utf8NoBom)
    if ($total -eq 0 -or $failed -gt 0) {
        throw "Trial failed: $failed of $total pass(es) failed."
    }
    Start-Sleep -Milliseconds 500
} finally {
    if ($script:ProcessTrace) { Stop-Job $script:ProcessTrace; Remove-Job $script:ProcessTrace -Force }
    Copy-KeyTaoLogs
    if (Test-Path -LiteralPath $script:HostExe) {
        Remove-Item -LiteralPath $script:HostExe -Force -ErrorAction SilentlyContinue
    }
    foreach ($name in @("keytao-app", "keytao-voice", "keytao-windows-ime-server")) {
        foreach ($p in (Get-Process -Name $name -ErrorAction SilentlyContinue)) { try { $p.Kill() } catch {} }
    }
    if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
        try { $script:ServerProc.Kill() } catch {}
    }
    try { Stop-Transcript | Out-Null } catch {}
}
