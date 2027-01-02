# Manual RichEdit input-scope probe

**Run the native-control probe only in a VM or disposable account.** It is not
an automated isolated regression test. RichEdit/TSF can load and activate an
installed TIP despite the initial `NOACTIVATETIP` flag. Module assertions detect
that loading afterward; they cannot prevent a TIP's initialization or undo its
effects. An explicit `--manual` argument is required before COM or native
controls are initialized (missing arguments exit with code `64`). `--enum PID`
is a separate read-only operation.

`input-scope-probe.cpp` records raw HRESULTs from a native RichEdit TSF
context: `GetAppProperty`, `GetSelection`, `GetValue`, `QueryInterface`, and
`GetInputScopes`. It also records the active view HWND/class, password style,
password character, and context status flags. It never reads document text.

Build from an x64 Visual Studio Developer PowerShell at the repository root;
run the resulting helper only inside that disposable environment:

```powershell
New-Item -ItemType Directory -Force target/input-scope-probe | Out-Null
cl /nologo /EHsc /W4 /std:c++17 crates/keytao-windows-ime/arm64x/input-scope-probe.cpp /Fe:target/input-scope-probe/probe.exe /Fo:target/input-scope-probe/probe.obj /link user32.lib advapi32.lib ole32.lib oleaut32.lib uuid.lib
./target/input-scope-probe/probe.exe --manual | Tee-Object target/input-scope-probe/system.txt
```

The default DLL is the system `msftedit.dll`. Pass an absolute path to a
trusted, matching-architecture Microsoft RichEdit DLL to compare another
version. A readable Notepad package's `Notepad/riched20.dll` can be copied into
`target` and loaded there when direct loading from WindowsApps is denied. Do
not change package ACLs, take ownership, redistribute the DLL, or add it to Git.
Verify that the copied DLL's SHA-256 matches its source.

```powershell
./target/input-scope-probe/probe.exe --manual 'D:/path/to/isolated/riched20.dll' | Tee-Object target/input-scope-probe/notepad.txt
./target/input-scope-probe/probe.exe --enum 12345
```

`--enum` reads only HWND, PID, TID, and window class metadata for the specified
process. It does not read text, send messages, inject code, or activate a
window. The ordinary probe creates hidden windows in its own process and
requests synchronous **read** edit sessions. It activates only its local thread
manager with `TF_TMAE_NOACTIVATETIP | TF_TMAE_NOACTIVATEKEYBOARDLAYOUT`. Those
flags suppress activation **during that call only**; TSF may activate installed
TIPs asynchronously afterward, as documented by
[Microsoft](https://learn.microsoft.com/en-us/windows/win32/api/msctf/nf-msctf-itfthreadmgrex-activateex).
The helper therefore does **not** pump, translate, or dispatch messages:
RichEdit publishes its context synchronously. Do not add a message pump, even
while waiting or cleaning up.

After each phase it checks its loaded modules against Rime, KeyTao, and the
in-process DLLs of TIPs registered under HKLM/HKCU `SOFTWARE/Microsoft/CTF/TIP`,
and verifies that the thread's focus and keyboard layout are unchanged. Any
failed check or unexpected mapping terminates the helper with exit code `8`. A
clean run prints `isolation ... registered_tip_loaded=false` through the final
`cleanup` phase. Module snapshots only report mapped state at check time and do
not guarantee that no TIP was loaded or executed; keep the checks and
hidden-window behavior intact, and run only in a disposable environment.

The five scenarios cover `normal_nonempty`, `scope_default`, `scope_password`,
`style_password` (`ES_PASSWORD` + `EM_SETPASSWORDCHAR`), and `normal_empty`.
Each probes the collapsed selection, a one-character extension, and the
document start. `SetInputScope(IS_PASSWORD)` is **not** a substitute for the
native-password scenario: TSF-aware text stores supply their own scope
attributes, and RichEdit can ignore that separate window association (see
[ITfInputScope](https://learn.microsoft.com/en-us/windows/win32/api/inputscope/nn-inputscope-itfinputscope)).

Observed behavior on Windows Notepad / RichEdit:

| Control | `GetAppProperty` / selection | `GetValue` | Input scopes |
| --- | --- | --- | --- |
| Normal `RichEditD2DPT` or system `RICHEDIT50W` | `S_OK`, non-null | `E_FAIL` (`0x80004005`) | unavailable |
| Native password control | `S_OK`, non-null | `S_OK`, `VT_UNKNOWN` | `IS_PASSWORD` (`31`) |

Extending the range does not change the ordinary-control failure. Its output
VARIANT remains `VT_EMPTY`, and a failed HRESULT must not be treated as a
successful empty property. These observations explain the narrow native
RichEdit compatibility path in `input_context.rs`; they do not justify
accepting arbitrary property failures from other hosts.

Exit code `0` means the harness reached at least one edit session (`7` means
zero edit sessions ran). API errors under investigation remain in the report;
Rust regression tests exercise KeyTao's interpretation separately.
