param(
    [string]$RuntimeDir = "C:\Program Files\KeyTao\keytao-windows-ime-runtime",
    [string]$OutputDir = (Join-Path $env:TEMP "keytao-windows-perf"),
    [int]$Runs = 3,
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $PSCommandPath) ".."))
if (Test-Path -LiteralPath $OutputDir) {
    Remove-Item -LiteralPath $OutputDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

$script:ServerProc = $null
$script:ServerStdOut = Join-Path $OutputDir "server-stdout.txt"
$script:ServerStdErr = Join-Path $OutputDir "server-stderr.txt"
$script:RegisteredDll = $null
$script:HostExe = Join-Path $OutputDir "keytao-perf-host.exe"
$currentDir = Join-Path $RuntimeDir "current"

function Show-FileIfNonEmpty([string]$Label, [string]$Path) {
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $content = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
        if ($content) {
            Write-Host "--- $Label ---"
            Write-Host $content.TrimEnd()
        }
    }
}

function Show-FailureDiagnostics {
    Show-FileIfNonEmpty "server stdout" $script:ServerStdOut
    Show-FileIfNonEmpty "server stderr" $script:ServerStdErr
    $logDir = Join-Path $env:APPDATA "keytao\log"
    if (Test-Path -LiteralPath $logDir -PathType Container) {
        foreach ($f in (Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue)) {
            Write-Host "--- log: $($f.Name) ---"
            Get-Content -LiteralPath $f.FullName -Tail 80 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
        }
    }
}

function Get-Stats([double[]]$Values) {
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 0) {
        return [pscustomobject]@{ Median = [double]::NaN; Worst = [double]::NaN; All = "" }
    }
    $mid = [int][Math]::Floor($sorted.Count / 2)
    $median = if ($sorted.Count % 2 -eq 1) {
        [double]$sorted[$mid]
    } else {
        ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
    }
    $worst = [double]$sorted[$sorted.Count - 1]
    $all = ($Values | ForEach-Object { "{0:F2}" -f $_ }) -join ", "
    return [pscustomobject]@{ Median = $median; Worst = $worst; All = $all }
}

function Stage-Runtime {
    $vendorDir = Join-Path $repoRoot "vendor\librime\windows-x64"
    $envFile = Join-Path $vendorDir "env.ps1"
    if (Test-Path -LiteralPath $envFile -PathType Leaf) {
        . $envFile
    }
    if (-not $SkipBuild) {
        Push-Location $repoRoot
        try {
            $prevPref = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            & cargo build --release --locked -p keytao-windows-ime -p keytao-windows-ime-server
            $code = $LASTEXITCODE
            $ErrorActionPreference = $prevPref
            if ($code -ne 0) { throw "cargo build failed with exit code $code" }
        } finally {
            Pop-Location
        }
    }

    $cargoTargetRoot = if ($env:CARGO_TARGET_DIR) {
        if ([System.IO.Path]::IsPathRooted($env:CARGO_TARGET_DIR)) { $env:CARGO_TARGET_DIR }
        else { [System.IO.Path]::GetFullPath((Join-Path $repoRoot $env:CARGO_TARGET_DIR)) }
    } else {
        Join-Path $repoRoot "target"
    }
    $dllSrc = Join-Path $cargoTargetRoot "release\keytao_windows_ime.dll"
    $srvSrc = Join-Path $cargoTargetRoot "release\keytao-windows-ime-server.exe"
    if (-not (Test-Path -LiteralPath $dllSrc -PathType Leaf)) { throw "Missing built DLL: $dllSrc" }
    if (-not (Test-Path -LiteralPath $srvSrc -PathType Leaf)) { throw "Missing built server: $srvSrc" }

    foreach ($name in @("keytao-windows-ime-server", "keytao-voice")) {
        foreach ($p in (Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            try { $p.Kill(); $p.WaitForExit(2000) | Out-Null } catch {}
        }
    }
    if (Test-Path -LiteralPath $currentDir) {
        Remove-Item -LiteralPath $currentDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $currentDir | Out-Null
    Copy-Item -Force -LiteralPath $dllSrc -Destination $currentDir
    Copy-Item -Force -LiteralPath $srvSrc -Destination $currentDir
    Copy-Item -Force -LiteralPath (Join-Path $repoRoot "crates\keytao-theme\default-theme.yaml") -Destination $currentDir
    if (Test-Path -LiteralPath (Join-Path $vendorDir "bin")) {
        Copy-Item -Force -Path (Join-Path $vendorDir "bin\*.dll") -Destination $currentDir
    }
    if (Test-Path -LiteralPath (Join-Path $vendorDir "rime-data")) {
        Copy-Item -Recurse -Force -LiteralPath (Join-Path $vendorDir "rime-data") -Destination $currentDir
    }
    $sharedRime = Join-Path $currentDir "rime-data"
    if (Test-Path -LiteralPath (Join-Path $sharedRime "default.yaml") -PathType Leaf) {
        $env:KEYTAO_RIME_SHARED_DATA_DIR = $sharedRime
    }
    if (Test-Path -LiteralPath (Join-Path $vendorDir "rime-plugins")) {
        Copy-Item -Recurse -Force -LiteralPath (Join-Path $vendorDir "rime-plugins") -Destination $currentDir
    }

    New-Item -Path "HKLM:\SOFTWARE\KeyTao" -Force | Out-Null
    Set-ItemProperty -LiteralPath "HKLM:\SOFTWARE\KeyTao" -Name "WindowsImeRuntimeDir" -Value $RuntimeDir

    $dllPath = Join-Path $currentDir "keytao_windows_ime.dll"
    $reg = Start-Process -FilePath "regsvr32.exe" -ArgumentList ('/s "' + $dllPath + '"') -Wait -PassThru
    if ($reg.ExitCode -ne 0) { throw "regsvr32 failed with exit code $($reg.ExitCode) for $dllPath" }
    $script:RegisteredDll = $dllPath

    return [pscustomobject]@{
        DllPath = $dllPath
        ServerPath = (Join-Path $currentDir "keytao-windows-ime-server.exe")
        DllSizeMB = (Get-Item -LiteralPath $dllPath).Length / 1MB
        ServerSizeMB = (Get-Item -LiteralPath (Join-Path $currentDir "keytao-windows-ime-server.exe")).Length / 1MB
    }
}

# Reuses the minimal trial scheme layout from scripts/trial-windows-voice.ps1.
function Deploy-PerfScheme([string]$ServerExe) {
    $userRoot = Join-Path $env:APPDATA "keytao"
    $runtimeRoot = Join-Path $userRoot "runtime"
    $pkgDir = Join-Path $runtimeRoot "builtin\keytao"
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $runtimeRoot ".keytao-migration.json"), '{"version":1,"runtime_package":"builtin/keytao"}', $utf8NoBom)
    foreach ($stale in @("keytao-ime.json", ".keytao-engine-enabled", "runtime-log.json")) {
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
  name: KeyTaoPerf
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
    $dictLines = New-Object System.Collections.Generic.List[string]
    $dictLines.Add("---")
    $dictLines.Add("name: keytao.extended")
    $dictLines.Add("version: '1'")
    $dictLines.Add("sort: original")
    $dictLines.Add("use_preset_vocabulary: false")
    $dictLines.Add("...")
    foreach ($entry in @(
        "甲`tfj", "乙`tfj", "丙`tfj", "丁`tfj", "戊`tfj", "己`tfj",
        "测试`tce", "性能`txn", "输入`tsr", "方法`tff", "候选`thx", "面板`tmb",
        "中国`tzg", "北京`tbj", "上海`tsh", "广州`tgz", "深圳`tsz", "工作`tgz",
        "开发`tkf", "系统`txt", "内存`tnc", "速度`tsd", "优化`tyh", "窗口`tck"
    )) {
        $dictLines.Add($entry)
    }
    [System.IO.File]::WriteAllText((Join-Path $pkgDir "default.custom.yaml"), $defaultCustom, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $pkgDir "keytao.schema.yaml"), $schemaYaml, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $pkgDir "keytao.extended.dict.yaml"), ($dictLines -join "`n") + "`n", $utf8NoBom)

    $stdoutFile = Join-Path $OutputDir "deploy-stdout.txt"
    $stderrFile = Join-Path $OutputDir "deploy-stderr.txt"
    $proc = Start-Process -FilePath $ServerExe -ArgumentList "--deploy" -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    if ($proc.ExitCode -ne 0) {
        Show-FileIfNonEmpty "deploy stdout" $stdoutFile
        Show-FileIfNonEmpty "deploy stderr" $stderrFile
        throw "Scheme deployment failed with exit code $($proc.ExitCode)"
    }
}

function Stop-ImeServer {
    foreach ($p in (Get-Process -Name "keytao-windows-ime-server" -ErrorAction SilentlyContinue)) {
        try { $p.Kill(); $p.WaitForExit(2000) | Out-Null } catch {}
    }
    $script:ServerProc = $null
}

function Start-ImeServerTimed([string]$ServerExe) {
    Stop-ImeServer
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $expectedPipe = "\\.\pipe\KeyTao.Ime.$sid.$sessionId.v1"

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $ServerExe -PassThru `
        -RedirectStandardOutput $script:ServerStdOut -RedirectStandardError $script:ServerStdErr
    $script:ServerProc = $proc
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($proc.HasExited) {
            throw "keytao-windows-ime-server.exe exited early with code $($proc.ExitCode)"
        }
        if ([System.IO.Directory]::GetFiles("\\.\pipe\") -contains $expectedPipe) {
            $sw.Stop()
            Start-Sleep -Milliseconds 150
            $proc.Refresh()
            return [pscustomobject]@{
                Pid = $proc.Id
                StartMs = $sw.Elapsed.TotalMilliseconds
                PrivateMB = $proc.PrivateMemorySize64 / 1MB
                WorkingSetMB = $proc.WorkingSet64 / 1MB
                Threads = $proc.Threads.Count
                Pipe = $expectedPipe
            }
        }
        Start-Sleep -Milliseconds 10
    }
    throw "Timed out waiting 20 s for IME server pipe $expectedPipe"
}

function Build-HostExe {
    # Reuses the TSF EDIT and WPF host harness from scripts/trial-windows-voice.ps1.
    $csharp = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;

public static class KeyTaoPerfHost {
    private static readonly Guid CLSID_TF_ThreadMgr = new Guid("529A9E6B-6587-4F23-AB9E-9C7D683E3C50");
    private static readonly Guid CLSID_TF_InputProcessorProfiles = new Guid("33C53A50-F456-4884-B049-85FD643ECFED");
    private static readonly Guid CLSID_KeyTaoTextService = new Guid("4A5C6D7E-8F90-1A2B-3C4D-5E6F7A8B9C0D");
    private static readonly Guid GUID_KeyTaoProfile = new Guid("1B2C3D4E-5F60-7A8B-9C0D-1E2F3A4B5C6D");
    private static readonly Guid GUID_LBI_INPUTMODE = new Guid("2C77A81E-41CC-4178-A3A7-5F8A987568E6");

    private const ushort LANGID_ZH_CN = 0x0804;
    private const uint TF_PROFILETYPE_INPUTPROCESSOR = 1;
    private const uint TF_IPPMF_FORSESSION = 0x20000000;
    private const uint TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE = 0x00000004;
    private const int TF_LBI_CLK_LEFT = 2;

    private const uint INPUT_KEYBOARD = 1;
    private const uint KEYEVENTF_KEYUP = 0x0002;
    private const uint MAPVK_VK_TO_VSC = 0;

    private const ushort VK_SPACE = 0x20;
    private const ushort VK_ESCAPE = 0x1B;
    private const ushort VK_LSHIFT = 0xA0;
    private const ushort VK_DOWN = 0x28;

    private const uint WS_OVERLAPPEDWINDOW = 0x00CF0000;
    private const uint WS_VISIBLE = 0x10000000;
    private const uint ES_LEFT = 0x0000;
    private const uint ES_AUTOHSCROLL = 0x0080;
    private const uint WS_EX_CLIENTEDGE = 0x00000200;
    private const int SW_SHOW = 5;
    private const uint PM_REMOVE = 0x0001;

    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct MSG { public IntPtr hwnd; public uint message; public UIntPtr wParam; public IntPtr lParam; public uint time; public POINT pt; }
    [StructLayout(LayoutKind.Sequential)] private struct INPUT { public uint type; public INPUTUNION U; }
    [StructLayout(LayoutKind.Explicit)] private struct INPUTUNION { [FieldOffset(0)] public KEYBDINPUT ki; [FieldOffset(0)] public MOUSEINPUT mi; }
    [StructLayout(LayoutKind.Sequential)] private struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public UIntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] private struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public UIntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_MEMORY_COUNTERS_EX {
        public uint cb;
        public uint PageFaultCount;
        public UIntPtr PeakWorkingSetSize;
        public UIntPtr WorkingSetSize;
        public UIntPtr QuotaPeakPagedPoolUsage;
        public UIntPtr QuotaPagedPoolUsage;
        public UIntPtr QuotaPeakNonPagedPoolUsage;
        public UIntPtr QuotaNonPagedPoolUsage;
        public UIntPtr PagefileUsage;
        public UIntPtr PeakPagefileUsage;
        public UIntPtr PrivateUsage;
    }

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

    [DllImport("msctf.dll")] private static extern int TF_GetThreadMgr([MarshalAs(UnmanagedType.Interface)] out ITfThreadMgr pptim);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr GetModuleHandleW(string moduleName);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool K32GetProcessMemoryInfo(IntPtr process, out PROCESS_MEMORY_COUNTERS_EX ppsmemCounters, uint cb);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowExW(uint dwExStyle, string lpClassName, string lpWindowName, uint dwStyle,
        int x, int y, int nWidth, int nHeight, IntPtr hWndParent, IntPtr hMenu, IntPtr hInstance, IntPtr lpParam);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool UpdateWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr SetFocus(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool PeekMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr DispatchMessageW(ref MSG lpMsg);
    [DllImport("user32.dll", SetLastError = true)] private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll")] private static extern uint MapVirtualKeyW(uint uCode, uint uMapType);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    private static double PrivateBytesMB() {
        PROCESS_MEMORY_COUNTERS_EX c = new PROCESS_MEMORY_COUNTERS_EX();
        c.cb = (uint)Marshal.SizeOf(typeof(PROCESS_MEMORY_COUNTERS_EX));
        if (!K32GetProcessMemoryInfo(GetCurrentProcess(), out c, c.cb)) {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "K32GetProcessMemoryInfo");
        }
        return (double)c.PrivateUsage.ToUInt64() / (1024.0 * 1024.0);
    }

    private static int ThreadCount() {
        using (Process p = Process.GetCurrentProcess()) {
            p.Refresh();
            return p.Threads.Count;
        }
    }

    private static void ForceForeground(IntPtr hwnd) {
        IntPtr fg = GetForegroundWindow();
        uint fgPid;
        uint fgTid = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out fgPid) : 0;
        uint myTid = GetCurrentThreadId();
        bool attached = false;
        if (fgTid != 0 && fgTid != myTid) attached = AttachThreadInput(myTid, fgTid, true);
        try {
            ShowWindow(hwnd, SW_SHOW);
            BringWindowToTop(hwnd);
            SetForegroundWindow(hwnd);
        } finally {
            if (attached) AttachThreadInput(myTid, fgTid, false);
        }
    }

    private static void PumpWin32Once() {
        MSG msg;
        while (PeekMessageW(out msg, IntPtr.Zero, 0, 0, PM_REMOVE)) {
            TranslateMessage(ref msg);
            DispatchMessageW(ref msg);
        }
    }

    private static void PumpWin32(int ms) {
        Stopwatch sw = Stopwatch.StartNew();
        do {
            PumpWin32Once();
            Thread.Sleep(2);
        } while (sw.ElapsedMilliseconds < ms);
    }

    private static void PumpWpfOnce() {
        // Dispatch Win32 input/TSF messages directly without waiting for a
        // 60 Hz DispatcherPriority.Background render tick.
        PumpWin32Once();
    }

    private static void PumpWpf(int ms) {
        // Avoid allocating thousands of DispatcherFrame objects during idle waits.
        Stopwatch sw = Stopwatch.StartNew();
        do {
            PumpWin32Once();
            Thread.Sleep(5);
        } while (sw.ElapsedMilliseconds < ms);
    }

    private static void SendKeyTap(ushort vk) {
        ushort scan = (ushort)MapVirtualKeyW(vk, MAPVK_VK_TO_VSC);
        INPUT[] inputs = new INPUT[2];
        inputs[0].type = INPUT_KEYBOARD;
        inputs[0].U.ki = new KEYBDINPUT { wVk = vk, wScan = scan, dwFlags = 0 };
        inputs[1].type = INPUT_KEYBOARD;
        inputs[1].U.ki = new KEYBDINPUT { wVk = vk, wScan = scan, dwFlags = KEYEVENTF_KEYUP };
        if (SendInput(2, inputs, Marshal.SizeOf(typeof(INPUT))) != 2) {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "SendInput failed");
        }
    }

    private static bool HasVisibleCandidateForCurrentPid() {
        uint myPid = (uint)Process.GetCurrentProcess().Id;
        bool found = false;
        EnumWindows((hwnd, lp) => {
            if (!IsWindowVisible(hwnd)) return true;
            uint pid;
            GetWindowThreadProcessId(hwnd, out pid);
            if (pid != myPid) return true;
            StringBuilder cls = new StringBuilder(64);
            GetClassNameW(hwnd, cls, cls.Capacity);
            if (cls.ToString().StartsWith("KeyTaoCandidate", StringComparison.OrdinalIgnoreCase)) {
                found = true;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    private static double WaitForCandidateState(bool wantVisible, int timeoutMs, Action pumpOnce) {
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs) {
            pumpOnce();
            if (HasVisibleCandidateForCurrentPid() == wantVisible) {
                return sw.Elapsed.TotalMilliseconds;
            }
            if (sw.ElapsedMilliseconds < 25) Thread.Yield();
            else Thread.Sleep(1);
        }
        return -1.0;
    }

    private static string GetInputModeChar(ITfThreadMgr tm, Action<int> pump) {
        ITfLangBarItemMgr mgr = tm as ITfLangBarItemMgr;
        if (mgr == null) return "";
        Guid guid = GUID_LBI_INPUTMODE;
        object obj = null;
        for (int i = 0; i < 20; i++) {
            if (mgr.GetItem(ref guid, out obj) == 0 && obj != null) break;
            pump(25);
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

    private static void EnsureChineseMode(ITfThreadMgr tm, Action<int> pump) {
        if (tm == null) return;
        if (GetInputModeChar(tm, pump) == "\u4E2D") return;
        ITfLangBarItemMgr mgr = tm as ITfLangBarItemMgr;
        if (mgr != null) {
            Guid guid = GUID_LBI_INPUTMODE;
            object obj;
            if (mgr.GetItem(ref guid, out obj) == 0 && obj != null) {
                try {
                    ITfLangBarItemButton btn = obj as ITfLangBarItemButton;
                    if (btn != null) { POINT pt = new POINT(); RECT rc = new RECT(); btn.OnClick(TF_LBI_CLK_LEFT, pt, ref rc); pump(150); }
                } finally { Marshal.ReleaseComObject(obj); }
            }
        }
        if (GetInputModeChar(tm, pump) != "\u4E2D") { SendKeyTap(VK_LSHIFT); pump(150); }
    }

    private static void ActivateKeyTaoTip(out object profilesObj) {
        profilesObj = Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_TF_InputProcessorProfiles));
        ITfInputProcessorProfileMgr profileMgr = (ITfInputProcessorProfileMgr)profilesObj;
        ITfInputProcessorProfiles profiles = (ITfInputProcessorProfiles)profilesObj;
        Guid clsid = CLSID_KeyTaoTextService, profile = GUID_KeyTaoProfile;
        Marshal.ThrowExceptionForHR(profileMgr.ActivateProfile(
            TF_PROFILETYPE_INPUTPROCESSOR, LANGID_ZH_CN, ref clsid, ref profile,
            IntPtr.Zero, TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE));
        Marshal.ThrowExceptionForHR(profiles.ActivateLanguageProfile(ref clsid, LANGID_ZH_CN, ref profile));
    }

    private static void EmitMetric(string key, double value) {
        Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "METRIC {0}={1:F3}", key, value));
    }

    private static void RunSequence(ITfThreadMgr tm, Action<int> pump, Action pumpOnce, bool run500Keys) {
        double memBefore = PrivateBytesMB();
        int threadsBefore = ThreadCount();

        object profilesObj = null;
        try {
            Stopwatch swAct = Stopwatch.StartNew();
            ActivateKeyTaoTip(out profilesObj);
            double activateMs = swAct.Elapsed.TotalMilliseconds;
            pump(250);
            if (GetModuleHandleW("keytao_windows_ime.dll") == IntPtr.Zero) {
                throw new InvalidOperationException("keytao_windows_ime.dll not loaded");
            }
            double memAfterLoad = PrivateBytesMB();
            int threadsAfterLoad = ThreadCount();

            EnsureChineseMode(tm, pump);
            pump(100);

            Stopwatch swCold = Stopwatch.StartNew();
            SendKeyTap((ushort)'F');
            double waitCold = WaitForCandidateState(true, 5000, pumpOnce);
            double coldPanelMs = waitCold >= 0 ? swCold.Elapsed.TotalMilliseconds : -1.0;
            if (coldPanelMs < 0) throw new InvalidOperationException("Candidate panel did not appear on cold first key");

            double memAfterFirstPanel = PrivateBytesMB();
            double gcAfterFirstPanel = (double)GC.GetTotalMemory(false) / (1024.0 * 1024.0);
            int threadsAfterFirstPanel = ThreadCount();

            SendKeyTap((ushort)'J');
            pump(30);
            SendKeyTap(VK_SPACE);
            WaitForCandidateState(false, 2000, pumpOnce);

            List<double> warmNextMs = new List<double>();
            ushort[] wordsA = new ushort[] { (ushort)'F', (ushort)'C', (ushort)'X', (ushort)'S', (ushort)'Z' };
            ushort[] wordsB = new ushort[] { (ushort)'J', (ushort)'E', (ushort)'N', (ushort)'R', (ushort)'G' };
            for (int i = 0; i < 20; i++) {
                Stopwatch swNext = Stopwatch.StartNew();
                SendKeyTap(wordsA[i % wordsA.Length]);
                double w = WaitForCandidateState(true, 2000, pumpOnce);
                if (w < 0) throw new InvalidOperationException("Candidate panel did not appear on warm key " + i);
                warmNextMs.Add(swNext.Elapsed.TotalMilliseconds);
                SendKeyTap(wordsB[i % wordsB.Length]);
                pump(10);
                SendKeyTap(VK_DOWN);
                pump(10);
                SendKeyTap(VK_SPACE);
                WaitForCandidateState(false, 2000, pumpOnce);
            }

            if (run500Keys) {
                for (int i = 0; i < 125; i++) {
                    SendKeyTap(wordsA[i % wordsA.Length]);
                    pumpOnce();
                    SendKeyTap(wordsB[i % wordsB.Length]);
                    pumpOnce();
                    SendKeyTap(VK_DOWN);
                    pumpOnce();
                    SendKeyTap(VK_SPACE);
                    pump(4);
                }
                SendKeyTap(VK_ESCAPE);
                WaitForCandidateState(false, 2000, pumpOnce);
            }

            SendKeyTap(VK_ESCAPE);
            WaitForCandidateState(false, 2000, pumpOnce);
            pump(5200);
            double memHidden5s = PrivateBytesMB();
            double gcHidden5s = (double)GC.GetTotalMemory(false) / (1024.0 * 1024.0);
            int threadsHidden5s = ThreadCount();
            GC.Collect();
            GC.WaitForPendingFinalizers();
            GC.Collect();
            double memHidden5sAfterGc = PrivateBytesMB();

            warmNextMs.Sort();
            double warmMed = warmNextMs[warmNextMs.Count / 2];
            double warmMax = warmNextMs[warmNextMs.Count - 1];

            EmitMetric("mem_before_mb", memBefore);
            EmitMetric("mem_after_load_mb", memAfterLoad);
            EmitMetric("mem_delta_load_mb", memAfterLoad - memBefore);
            EmitMetric("mem_after_panel_mb", memAfterFirstPanel);
            EmitMetric("mem_delta_panel_mb", memAfterFirstPanel - memBefore);
            EmitMetric("mem_hidden_5s_mb", memHidden5s);
            EmitMetric("mem_delta_hidden_5s_mb", memHidden5s - memBefore);
            EmitMetric("mem_delta_hidden_5s_after_gc_mb", memHidden5sAfterGc - memBefore);
            EmitMetric("gc_managed_delta_hidden_mb", gcHidden5s - gcAfterFirstPanel);
            EmitMetric("threads_delta_load", threadsAfterLoad - threadsBefore);
            EmitMetric("threads_delta_panel", threadsAfterFirstPanel - threadsBefore);
            EmitMetric("threads_delta_hidden_5s", threadsHidden5s - threadsBefore);
            EmitMetric("activate_ms", activateMs);
            EmitMetric("cold_first_panel_ms", coldPanelMs);
            EmitMetric("warm_next_panel_med_ms", warmMed);
            EmitMetric("warm_next_panel_max_ms", warmMax);
        } finally {
            if (profilesObj != null) Marshal.ReleaseComObject(profilesObj);
        }
    }

    private static void RunEdit(bool run500Keys) {
        ITfThreadMgr tm = null; uint clientId = 0; IntPtr edit = IntPtr.Zero;
        try {
            tm = (ITfThreadMgr)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_TF_ThreadMgr));
            Marshal.ThrowExceptionForHR(tm.Activate(out clientId));
            uint style = WS_OVERLAPPEDWINDOW | WS_VISIBLE | ES_LEFT | ES_AUTOHSCROLL;
            edit = CreateWindowExW(WS_EX_CLIENTEDGE, "EDIT", "", style, 80, 80, 660, 110, IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
            if (edit == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW");
            ShowWindow(edit, SW_SHOW);
            UpdateWindow(edit);
            ForceForeground(edit);
            SetFocus(edit);
            PumpWin32(200);
            RunSequence(tm, PumpWin32, PumpWin32Once, run500Keys);
        } finally {
            if (edit != IntPtr.Zero) DestroyWindow(edit);
            if (tm != null) { if (clientId != 0) tm.Deactivate(); Marshal.ReleaseComObject(tm); }
        }
    }

    private static void RunWpf(bool run500Keys) {
        ITfThreadMgr tm = null; Window win = null;
        try {
            TextBox box = new TextBox { Height = 44, Margin = new Thickness(12), FontSize = 16 };
            InputMethod.SetIsInputMethodEnabled(box, true);
            InputMethod.SetPreferredImeState(box, InputMethodState.On);
            win = new Window { Title = "KeyTao WPF Perf Host", Left = 100, Top = 100, Width = 700, Height = 200, Content = box };
            win.Show();
            win.Activate();
            IntPtr hwnd = new WindowInteropHelper(win).EnsureHandle();
            ForceForeground(hwnd);
            Keyboard.Focus(box);
            PumpWpf(200);
            try { TF_GetThreadMgr(out tm); } catch {}
            RunSequence(tm, PumpWpf, PumpWpfOnce, run500Keys);
        } finally {
            if (tm != null) Marshal.ReleaseComObject(tm);
            if (win != null) { try { win.Close(); } catch {} }
            try { Dispatcher.CurrentDispatcher.InvokeShutdown(); } catch {}
        }
    }

    public static int Main(string[] args) {
        string mode = args.Length > 0 ? args[0] : "edit";
        bool run500 = args.Length > 1 && args[1] == "500";
        Exception failure = null;
        Thread sta = new Thread(() => {
            try {
                if (mode == "edit") RunEdit(run500);
                else if (mode == "wpf") RunWpf(run500);
                else throw new ArgumentException("Unknown mode: " + mode);
            } catch (Exception ex) { failure = ex; }
        });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        sta.Join();
        if (failure != null) {
            Console.Error.WriteLine(failure.ToString());
            return 1;
        }
        return 0;
    }
}
'@
    if (Test-Path -LiteralPath $script:HostExe) { Remove-Item -LiteralPath $script:HostExe -Force }
    Add-Type -TypeDefinition $csharp `
        -ReferencedAssemblies @("PresentationFramework", "PresentationCore", "WindowsBase", "System.Xaml") `
        -OutputAssembly $script:HostExe `
        -OutputType ConsoleApplication
}

function Invoke-HostRun([string]$Mode, [bool]$Run500, [int]$RunIndex) {
    $argStr = if ($Run500) { "$Mode 500" } else { "$Mode" }
    $outFile = Join-Path $OutputDir "host-$Mode-$RunIndex-stdout.txt"
    $errFile = Join-Path $OutputDir "host-$Mode-$RunIndex-stderr.txt"
    $proc = Start-Process -FilePath $script:HostExe -ArgumentList $argStr -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if ($proc.ExitCode -ne 0) {
        Show-FileIfNonEmpty "host ($Mode #$RunIndex) stdout" $outFile
        Show-FileIfNonEmpty "host ($Mode #$RunIndex) stderr" $errFile
        throw "Perf host ($Mode #$RunIndex) failed with exit code $($proc.ExitCode)"
    }
    $metrics = @{}
    if (Test-Path -LiteralPath $outFile -PathType Leaf) {
        foreach ($line in (Get-Content -LiteralPath $outFile)) {
            if ("$line" -match '^METRIC ([a-zA-Z0-9_]+)=(.+)$') {
                $metrics[$Matches[1]] = [double]::Parse($Matches[2], [System.Globalization.CultureInfo]::InvariantCulture)
            }
        }
    }
    return $metrics
}

function Set-VerboseRuntimeLog([bool]$Enable) {
    $userRoot = Join-Path $env:APPDATA "keytao"
    $cfgPath = Join-Path $userRoot "runtime-log.json"
    if ($Enable) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($cfgPath, '{"enabled":true,"level":"verbose"}', $utf8NoBom)
    } elseif (Test-Path -LiteralPath $cfgPath) {
        Remove-Item -LiteralPath $cfgPath -Force -ErrorAction SilentlyContinue
    }
}

function Clear-RuntimeLogs {
    $logDir = Join-Path $env:APPDATA "keytao\log"
    if (Test-Path -LiteralPath $logDir -PathType Container) {
        Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }
}

function Read-RuntimeLogEvents([string]$FileName) {
    $events = New-Object System.Collections.Generic.List[object]
    $path = Join-Path (Join-Path $env:APPDATA "keytao\log") $FileName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $events }
    foreach ($line in (Get-Content -LiteralPath $path -ErrorAction SilentlyContinue)) {
        if (-not $line -or -not $line.TrimStart().StartsWith("{")) { continue }
        try {
            $obj = $line | ConvertFrom-Json
            if ($obj) { $events.Add($obj) }
        } catch {}
    }
    return $events
}

function Measure-RealCdnPackageServerMemory([string]$ServerExe) {
    $results = @{}
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $manifestUrl = "https://dl.keytao.rea.ink/schemes/manifest.json"
        $resp = Invoke-WebRequest -Uri $manifestUrl -UseBasicParsing -TimeoutSec 15
        $manifest = $resp.Content | ConvertFrom-Json
        $targets = @()
        if ($manifest.schemes) {
            foreach ($prop in $manifest.schemes.PSObject.Properties) {
                if ($prop.Name -match 'keytao|jiandao|jd6' -and $prop.Value.url) {
                    $targets += [pscustomobject]@{ Key = "server_private_jd6_mb"; Name = $prop.Name; Url = [string]$prop.Value.url }
                    break
                }
            }
        }
        if ($manifest.addons -and $manifest.addons.wanxiang -and $manifest.addons.wanxiang.variants) {
            $vProp = $manifest.addons.wanxiang.variants.PSObject.Properties | Where-Object { $_.Name -eq "base" } | Select-Object -First 1
            if (-not $vProp) { $vProp = $manifest.addons.wanxiang.variants.PSObject.Properties | Select-Object -First 1 }
            if ($vProp -and $vProp.Value.url) {
                $targets += [pscustomobject]@{ Key = "server_private_wanxiang_mb"; Name = "wanxiang"; Url = [string]$vProp.Value.url }
            }
        }
        $userRoot = Join-Path $env:APPDATA "keytao"
        $runtimeRoot = Join-Path $userRoot "runtime"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        foreach ($t in $targets) {
            try {
                $zipPath = Join-Path $OutputDir ("pkg-" + $t.Name + ".zip")
                $pkgRel = "perf/" + $t.Name
                $pkgDir = Join-Path $runtimeRoot ("perf\" + $t.Name)
                if (Test-Path -LiteralPath $pkgDir) { Remove-Item -LiteralPath $pkgDir -Recurse -Force }
                New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
                Invoke-WebRequest -Uri $t.Url -OutFile $zipPath -UseBasicParsing -TimeoutSec 25
                Expand-Archive -LiteralPath $zipPath -DestinationPath $pkgDir -Force
                # Flatten single top-level directory if zip wraps files in a folder.
                $children = @(Get-ChildItem -LiteralPath $pkgDir)
                if ($children.Count -eq 1 -and $children[0].PSIsContainer) {
                    Get-ChildItem -LiteralPath $children[0].FullName | Move-Item -Destination $pkgDir -Force
                    Remove-Item -LiteralPath $children[0].FullName -Recurse -Force
                }
                [System.IO.File]::WriteAllText((Join-Path $runtimeRoot ".keytao-migration.json"), ('{"version":1,"runtime_package":"' + $pkgRel + '"}'), $utf8NoBom)
                $dep = Start-Process -FilePath $ServerExe -ArgumentList "--deploy" -NoNewWindow -Wait -PassThru
                if ($dep.ExitCode -eq 0) {
                    Clear-RuntimeLogs
                    $s = Start-ImeServerTimed -ServerExe $ServerExe
                    # Wait up to 15 s for background warmup to finish loading the real package.
                    $wDeadline = [DateTime]::UtcNow.AddSeconds(15)
                    while ([DateTime]::UtcNow -lt $wDeadline) {
                        $ev = Read-RuntimeLogEvents "keytao-windows-ime-server.log" | Where-Object { $_.ev -eq "server_build_end" }
                        if ($ev) { break }
                        Start-Sleep -Milliseconds 100
                    }
                    Start-Sleep -Milliseconds 300
                    if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
                        $script:ServerProc.Refresh()
                        $results[$t.Key] = $script:ServerProc.PrivateMemorySize64 / 1MB
                    }
                    Stop-ImeServer
                }
            } catch {
                Write-Host ("CDN package measurement skipped for {0}: {1}" -f $t.Name, $_.Exception.Message)
            }
        }
    } catch {
        Write-Host ("CDN manifest unavailable (skipped real-package server memory): {0}" -f $_.Exception.Message)
    }
    return $results
}

$failed = $false
try {
    $commit = (& git -C $repoRoot rev-parse --short HEAD 2>$null)
    $cpuLoad = try { (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average } catch { "n/a" }
    $staged = Stage-Runtime
    Deploy-PerfScheme -ServerExe $staged.ServerPath
    Build-HostExe
    Set-VerboseRuntimeLog -Enable $true

    $hostKeys = @("mem_delta_load_mb", "mem_delta_panel_mb", "mem_delta_hidden_5s_mb",
                  "mem_delta_hidden_5s_after_gc_mb", "gc_managed_delta_hidden_mb",
                  "mem_after_load_mb", "mem_after_panel_mb", "mem_hidden_5s_mb",
                  "threads_delta_load", "threads_delta_panel", "threads_delta_hidden_5s",
                  "activate_ms", "cold_first_panel_ms", "warm_next_panel_med_ms", "warm_next_panel_max_ms")

    # 1. Fresh server + fresh EDIT host for EVERY repetition (3 values for true post-login cold case).
    $srvStartMs = @()
    $srvPrivStart = @()
    $srvWsStart = @()
    $srvThreads = @()
    $srvPriv500 = @()
    $freshEditData = @{}
    foreach ($k in $hostKeys) { $freshEditData[$k] = @() }
    $logServerBuild = @()
    $logWarmupTotal = @()
    $logWarmupEngine = @()
    $logWarmupFont = @()
    $logFirstShow = @()
    $logFirstTheme = @()
    $logFirstWin = @()
    $logFirstRend = @()
    $logFirstRender = @()
    $logFirstUpload = @()
    $logEditKeyToPanel = @()

    for ($i = 0; $i -lt $Runs; $i++) {
        Clear-RuntimeLogs
        $s = Start-ImeServerTimed -ServerExe $staged.ServerPath
        $srvStartMs += $s.StartMs
        $srvPrivStart += $s.PrivateMB
        $srvWsStart += $s.WorkingSetMB
        $srvThreads += [double]$s.Threads

        $m = Invoke-HostRun -Mode "edit" -Run500 ($i -eq 0) -RunIndex ($i + 1)
        foreach ($k in $hostKeys) { $freshEditData[$k] += $m[$k] }
        if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
            $script:ServerProc.Refresh()
            $srvPriv500 += ($script:ServerProc.PrivateMemorySize64 / 1MB)
        }
        Start-Sleep -Milliseconds 350
        foreach ($ev in (Read-RuntimeLogEvents "keytao-windows-ime-server.log")) {
            if ($ev.ev -eq "server_build_end" -and $null -ne $ev.dur_ms) { $logServerBuild += [double]$ev.dur_ms }
        }
        $firstShowSeen = $false
        foreach ($ev in (Read-RuntimeLogEvents "keytao-windows-ime.log")) {
            if ($ev.ev -eq "engine_warmup_end" -and $null -ne $ev.dur_ms) {
                $logWarmupTotal += [double]$ev.dur_ms
                if ($null -ne $ev.engine_ms) { $logWarmupEngine += [double]$ev.engine_ms }
                if ($null -ne $ev.font_ms) { $logWarmupFont += [double]$ev.font_ms }
            } elseif ($ev.ev -eq "candidate_show" -and -not $firstShowSeen -and $null -ne $ev.dur_ms) {
                $firstShowSeen = $true
                $logFirstShow += [double]$ev.dur_ms
                if ($null -ne $ev.theme_ms) { $logFirstTheme += [double]$ev.theme_ms }
                if ($null -ne $ev.window_ms) { $logFirstWin += [double]$ev.window_ms }
                if ($null -ne $ev.renderer_ms) { $logFirstRend += [double]$ev.renderer_ms }
                if ($null -ne $ev.render_ms) { $logFirstRender += [double]$ev.render_ms }
                if ($null -ne $ev.upload_ms) { $logFirstUpload += [double]$ev.upload_ms }
            } elseif ($ev.ev -eq "key_to_panel" -and $null -ne $ev.dur_ms) {
                $logEditKeyToPanel += [double]$ev.dur_ms
            }
        }
    }

    # 2. Warm server + fresh EDIT host (3 repetitions, reusing the live server from run 3).
    $warmEditData = @{}
    foreach ($k in $hostKeys) { $warmEditData[$k] = @() }
    for ($i = 0; $i -lt $Runs; $i++) {
        $m = Invoke-HostRun -Mode "edit" -Run500 $false -RunIndex ($Runs + $i + 1)
        foreach ($k in $hostKeys) { $warmEditData[$k] += $m[$k] }
    }

    # 3. Warm server + fresh WPF TextBox host (3 repetitions, isolated DLL logs).
    Clear-RuntimeLogs
    $wpfData = @{}
    foreach ($k in $hostKeys) { $wpfData[$k] = @() }
    for ($i = 0; $i -lt $Runs; $i++) {
        $m = Invoke-HostRun -Mode "wpf" -Run500 $false -RunIndex ($i + 1)
        foreach ($k in $hostKeys) { $wpfData[$k] += $m[$k] }
    }
    Start-Sleep -Milliseconds 350
    $logWpfKeyToPanel = @()
    foreach ($ev in (Read-RuntimeLogEvents "keytao-windows-ime.log")) {
        if ($ev.ev -eq "key_to_panel" -and $null -ne $ev.dur_ms) {
            $logWpfKeyToPanel += [double]$ev.dur_ms
        }
    }
    Stop-ImeServer

    # 4. Real CDN packages server memory (best-effort, non-fatal if CDN unreachable).
    Clear-RuntimeLogs
    $cdnMem = Measure-RealCdnPackageServerMemory -ServerExe $staged.ServerPath

    Write-Host ""
    Write-Host "================ WINDOWS DESKTOP IME PERF TABLE ================"
    Write-Host ("Commit: {0} | Runs: {1} | CPU Load: {2}% | OS: {3}" -f $commit, $Runs, $cpuLoad, [Environment]::OSVersion.VersionString)
    Write-Host ""
    Write-Host "| Metric | Median | Worst | All Runs |"
    Write-Host "|---|---:|---:|---|"
    Write-Host ("| dll_size_mb | {0:F2} | {0:F2} | keytao_windows_ime.dll |" -f $staged.DllSizeMB)
    Write-Host ("| server_size_mb | {0:F2} | {0:F2} | keytao-windows-ime-server.exe |" -f $staged.ServerSizeMB)

    $rows = @(
        @{ Name = "server_start_ms"; Vals = $srvStartMs },
        @{ Name = "server_private_start_mb"; Vals = $srvPrivStart },
        @{ Name = "server_ws_start_mb"; Vals = $srvWsStart },
        @{ Name = "server_private_after_500keys_mb"; Vals = $srvPriv500 },
        @{ Name = "server_threads"; Vals = $srvThreads },
        @{ Name = "fresh_srv_edit_activate_ms"; Vals = $freshEditData["activate_ms"] },
        @{ Name = "fresh_srv_edit_cold_first_panel_ms"; Vals = $freshEditData["cold_first_panel_ms"] },
        @{ Name = "warm_srv_edit_activate_ms"; Vals = $warmEditData["activate_ms"] },
        @{ Name = "warm_srv_edit_cold_first_panel_ms"; Vals = $warmEditData["cold_first_panel_ms"] },
        @{ Name = "edit_warm_next_panel_med_ms"; Vals = $freshEditData["warm_next_panel_med_ms"] },
        @{ Name = "edit_warm_next_panel_max_ms"; Vals = $freshEditData["warm_next_panel_max_ms"] },
        @{ Name = "edit_private_delta_load_mb"; Vals = $freshEditData["mem_delta_load_mb"] },
        @{ Name = "edit_private_delta_panel_mb"; Vals = $freshEditData["mem_delta_panel_mb"] },
        @{ Name = "edit_private_delta_hidden_5s_mb"; Vals = $freshEditData["mem_delta_hidden_5s_mb"] },
        @{ Name = "edit_threads_delta_load"; Vals = $freshEditData["threads_delta_load"] },
        @{ Name = "edit_threads_delta_panel"; Vals = $freshEditData["threads_delta_panel"] },
        @{ Name = "wpf_activate_ms"; Vals = $wpfData["activate_ms"] },
        @{ Name = "wpf_cold_first_panel_ms"; Vals = $wpfData["cold_first_panel_ms"] },
        @{ Name = "wpf_warm_next_panel_med_ms"; Vals = $wpfData["warm_next_panel_med_ms"] },
        @{ Name = "wpf_private_delta_load_mb"; Vals = $wpfData["mem_delta_load_mb"] },
        @{ Name = "wpf_private_delta_panel_mb"; Vals = $wpfData["mem_delta_panel_mb"] },
        @{ Name = "wpf_private_delta_hidden_5s_mb"; Vals = $wpfData["mem_delta_hidden_5s_mb"] },
        @{ Name = "wpf_private_delta_hidden_5s_after_gc_mb"; Vals = $wpfData["mem_delta_hidden_5s_after_gc_mb"] },
        @{ Name = "wpf_gc_managed_delta_hidden_mb"; Vals = $wpfData["gc_managed_delta_hidden_mb"] },
        @{ Name = "wpf_threads_delta_load"; Vals = $wpfData["threads_delta_load"] },
        @{ Name = "log_server_build_ms"; Vals = $logServerBuild },
        @{ Name = "log_warmup_total_ms"; Vals = $logWarmupTotal },
        @{ Name = "log_warmup_engine_ms"; Vals = $logWarmupEngine },
        @{ Name = "log_warmup_font_ms"; Vals = $logWarmupFont },
        @{ Name = "log_edit_first_show_ms"; Vals = $logFirstShow },
        @{ Name = "log_edit_first_theme_ms"; Vals = $logFirstTheme },
        @{ Name = "log_edit_first_win_ms"; Vals = $logFirstWin },
        @{ Name = "log_edit_first_rend_ms"; Vals = $logFirstRend },
        @{ Name = "log_edit_first_render_ms"; Vals = $logFirstRender },
        @{ Name = "log_edit_first_upload_ms"; Vals = $logFirstUpload },
        @{ Name = "log_edit_key_to_panel_med_ms"; Vals = $logEditKeyToPanel },
        @{ Name = "log_wpf_key_to_panel_med_ms"; Vals = $logWpfKeyToPanel }
    )
    foreach ($cdnKey in @("server_private_jd6_mb", "server_private_wanxiang_mb")) {
        if ($cdnMem.ContainsKey($cdnKey)) {
            $rows += @{ Name = $cdnKey; Vals = @([double]$cdnMem[$cdnKey]) }
        }
    }
    foreach ($r in $rows) {
        if (-not $r.Vals -or $r.Vals.Count -eq 0) { continue }
        $st = Get-Stats -Values $r.Vals
        $allOut = if ($r.Vals.Count -gt 6) { "n=$($r.Vals.Count)" } else { $st.All }
        Write-Host ("| {0} | {1:F2} | {2:F2} | {3} |" -f $r.Name, $st.Median, $st.Worst, $allOut)
    }
    Write-Host "================================================================"
} catch {
    $failed = $true
    Show-FailureDiagnostics
    throw
} finally {
    Set-VerboseRuntimeLog -Enable $false
    Stop-ImeServer
    if ($script:RegisteredDll -and (Test-Path -LiteralPath $script:RegisteredDll -PathType Leaf)) {
        try { Start-Process -FilePath "regsvr32.exe" -ArgumentList ('/s /u "' + $script:RegisteredDll + '"') -Wait | Out-Null } catch {}
    }
}
