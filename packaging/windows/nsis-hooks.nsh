!include LogicLib.nsh
!include FileFunc.nsh
!include x64.nsh
!include WinVer.nsh

!define KEYTAO_IME_STAGING_NATIVE "$INSTDIR\keytao-windows-ime-runtime\current"
!define KEYTAO_IME_STAGING_ARM64X "$INSTDIR\keytao-windows-ime-runtime\arm64x"
!define KEYTAO_IME_STAGING_X86 "$INSTDIR\keytao-windows-ime-runtime\x86"
!define KEYTAO_IME_REG_KEY "Software\KeyTao"
!define KEYTAO_APP_PROTOCOL_KEY "Software\Classes\keytao"
!define KEYTAO_IME_LEGACY_X86_DIR "$PROGRAMFILES32\KeyTao\keytao-windows-ime-runtime\x86"
!ifndef KEYTAO_VOICE_EXE
  !define KEYTAO_VOICE_EXE "keytao-voice.exe"
!endif

!macro NSIS_HOOK_POSTINSTALL
  ${If} ${RunningX64}
    SetRegView 64
  ${EndIf}
  ; Both native and x86 TIPs use the system URL broker to open the one GUI
  ; instance. Register before IME setup, which may return early on failure.
  WriteRegStr HKLM "${KEYTAO_APP_PROTOCOL_KEY}" "" "URL:KeyTao App"
  WriteRegStr HKLM "${KEYTAO_APP_PROTOCOL_KEY}" "URL Protocol" ""
  WriteRegStr HKLM "${KEYTAO_APP_PROTOCOL_KEY}\DefaultIcon" "" '$\"$INSTDIR\keytao-app.exe$\",0'
  WriteRegStr HKLM "${KEYTAO_APP_PROTOCOL_KEY}\shell\open\command" "" '$\"$INSTDIR\keytao-app.exe$\" $\"%1$\"'
  WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "preparing"
  DetailPrint "Preparing a versioned KeyTao Windows input method runtime..."
  ${If} ${IsNativeARM64}
    StrCpy $4 "${KEYTAO_IME_STAGING_ARM64X}"
    StrCpy $5 "arm64x"
  ${Else}
    StrCpy $4 "${KEYTAO_IME_STAGING_NATIVE}"
    StrCpy $5 "current"
  ${EndIf}
  ${IfNot} ${FileExists} "$4\keytao_windows_ime.dll"
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "missing staging runtime: $4"
    DetailPrint "KeyTao input method staging runtime is missing: $4"
    Return
  ${EndIf}
  ; The server runs only from the versioned Program Files runtime, never staging.
  ${IfNot} ${FileExists} "$4\${KEYTAO_IME_SERVER_EXE}"
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "missing IME server: $4"
    DetailPrint "KeyTao input method server is missing from the installation: $4"
    Return
  ${EndIf}
!ifndef EXACT_RUNTIME
  ${If} ${AtLeastWin8}
    ${IfNot} ${FileExists} "$4\${KEYTAO_VOICE_EXE}"
      WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "missing voice helper: $4"
      DetailPrint "KeyTao voice helper is missing from the installation: $4"
      Return
    ${EndIf}
  ${EndIf}
!endif

  ClearErrors
  GetTempFileName $R7
  ${If} ${Errors}
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "unable to allocate runtime directory"
    DetailPrint "Unable to allocate a versioned KeyTao input method runtime directory."
    Return
  ${EndIf}
  ${GetFileName} "$R7" $R8
  Delete "$R7"
  ; A unique suffix also allows reinstalling this version while its server runs.
  StrCpy $R7 "$PROGRAMFILES64\KeyTao\keytao-windows-ime-runtime\${VERSION}-$R8"
  ClearErrors
  CreateDirectory "$R7"
  ${If} ${Errors}
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "unable to create runtime directory: $R7"
    DetailPrint "Unable to create the KeyTao input method runtime directory: $R7"
    Return
  ${EndIf}
  WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeRuntimeDir" "$R7"
  StrCpy $R8 "$R7\$5"
  StrCpy $3 "$R8\keytao_windows_ime.dll"
  StrCpy $R9 ""

  ClearErrors
  ; Windows 7 receives no voice helper; exclude it when copying the versioned runtime.
  ${If} ${AtLeastWin8}
    ExecWait '"$WINDIR\System32\robocopy.exe" "$4" "$R8" /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS /NP' $2
  ${Else}
    ExecWait '"$WINDIR\System32\robocopy.exe" "$4" "$R8" /E /XF "${KEYTAO_VOICE_EXE}" /COPY:DAT /DCOPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS /NP' $2
    Delete "$R8\${KEYTAO_VOICE_EXE}"
  ${EndIf}
  ${If} ${Errors}
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "native runtime copy failed to start"
    DetailPrint "KeyTao native input method runtime copy failed to start."
    RMDir /r /REBOOTOK "$R7"
    Return
  ${ElseIf} $2 > 7
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "native runtime copy failed: $2"
    DetailPrint "KeyTao native input method runtime copy failed with robocopy exit code $2."
    RMDir /r /REBOOTOK "$R7"
    Return
  ${ElseIfNot} ${FileExists} "$3"
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "native runtime copy is incomplete"
    DetailPrint "KeyTao native input method runtime copy did not produce $3."
    RMDir /r /REBOOTOK "$R7"
    Return
  ${EndIf}

  ; AppContainer hosts (Windows 8+) load this shared runtime read-only. Never
  ; grant access to the user's Rime directory: Search uses its own private
  ; writable cache. Windows 7 lacks the AppContainer SID S-1-15-2-1.
  ${If} ${AtLeastWin8}
    ClearErrors
    ExecWait '"$WINDIR\System32\icacls.exe" "$R7" /grant "*S-1-15-2-1:(OI)(CI)(RX)" /T /Q' $2
    ${If} ${Errors}
      WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "runtime AppContainer ACL failed to start"
      DetailPrint "Unable to prepare read-only access for Windows search."
      RMDir /r /REBOOTOK "$R7"
      Return
    ${ElseIf} $2 != 0
      WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "runtime AppContainer ACL failed: $2"
      DetailPrint "Unable to prepare read-only access for Windows search (exit $2)."
      RMDir /r /REBOOTOK "$R7"
      Return
    ${EndIf}
  ${Else}
    DetailPrint "Skipping AppContainer ACL on Windows 7."
  ${EndIf}

  ${If} ${RunningX64}
    ${If} ${FileExists} "${KEYTAO_IME_STAGING_X86}\keytao_windows_ime.dll"
      DetailPrint "Installing the KeyTao x86 text service in the versioned runtime..."
      StrCpy $6 "$R7\x86"
      ClearErrors
      ExecWait '"$WINDIR\System32\robocopy.exe" "${KEYTAO_IME_STAGING_X86}" "$6" /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS /NP' $2
      ${If} ${Errors}
        DetailPrint "KeyTao x86 input method runtime copy failed to start."
      ${ElseIf} $2 > 7
        DetailPrint "KeyTao x86 input method runtime copy failed with robocopy exit code $2."
      ${ElseIfNot} ${FileExists} "$6\keytao_windows_ime.dll"
        DetailPrint "KeyTao x86 input method runtime copy did not produce its COM server."
      ${Else}
        StrCpy $R9 "$6\keytao_windows_ime.dll"
        ClearErrors
        SetRegView 32
        ExecWait '"$WINDIR\SysWOW64\regsvr32.exe" /s "$R9"' $1
        ${If} ${Errors}
          DetailPrint "KeyTao x86 input method registration failed to start."
        ${ElseIf} $1 != 0
          DetailPrint "KeyTao x86 input method registration failed with exit code $1."
        ${EndIf}
        SetRegView 64
      ${EndIf}
    ${Else}
      DetailPrint "KeyTao x86 input method staging runtime is missing."
    ${EndIf}
  ${EndIf}

  DetailPrint "Registering the KeyTao native text service..."
  ClearErrors
  ${If} ${RunningX64}
    SetRegView 64
    ${DisableX64FSRedirection}
  ${EndIf}
  ExecWait '"$WINDIR\System32\regsvr32.exe" /s "$3"' $0
  ${If} ${RunningX64}
    ${EnableX64FSRedirection}
  ${EndIf}
  ${If} ${Errors}
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "native registration failed to start"
    DetailPrint "KeyTao input method registration will be retried by the app."
  ${ElseIf} $0 != 0
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "native registration failed: $0"
    DetailPrint "KeyTao native input method registration failed with exit code $0; it will be retried by the app."
  ${Else}
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus" "registered"
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeRuntimeDir" "$R7"
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeNativeDll" "$3"
    WriteRegStr HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeX86Dll" "$R9"

    ; Remove superseded versioned IME runtimes after the new runtime registers
    ; so repeated in-place upgrades do not accumulate old *-ns*.tmp directories.
    ; Keep RebootFlag untouched so locked DLLs in still-open apps schedule
    ; deletion on reboot without forcing an immediate restart prompt.
    ${GetFileName} "$R7" $R6
    StrCpy $R5 0
    ${If} ${RebootFlag}
      StrCpy $R5 1
    ${EndIf}
    DetailPrint "Cleaning up superseded KeyTao Windows input method runtimes..."
    ClearErrors
    FindFirst $R0 $R1 "$PROGRAMFILES64\KeyTao\keytao-windows-ime-runtime\*"
    ${DoWhile} $R1 != ""
      ${If} $R1 != "."
      ${AndIf} $R1 != ".."
      ${AndIf} $R1 != "current"
      ${AndIf} $R1 != "x86"
      ${AndIf} $R1 != "arm64x"
      ${AndIf} $R1 != $R6
        StrCpy $R2 "$PROGRAMFILES64\KeyTao\keytao-windows-ime-runtime\$R1"
        ${If} ${FileExists} "$R2\*.*"
          RMDir /r /REBOOTOK "$R2"
        ${EndIf}
      ${EndIf}
      ClearErrors
      FindNext $R0 $R1
    ${Loop}
    ${If} $R0 != ""
      FindClose $R0
    ${EndIf}
    ; Also remove unlocked temporary backup files left in $INSTDIR by earlier
    ; in-place payload replacements when the system was not rebooted.
    ClearErrors
    FindFirst $R0 $R1 "$INSTDIR\*.tmp"
    ${DoWhile} $R1 != ""
      ${IfNot} ${FileExists} "$INSTDIR\$R1\*.*"
        Delete "$INSTDIR\$R1"
      ${EndIf}
      ClearErrors
      FindNext $R0 $R1
    ${Loop}
    ${If} $R0 != ""
      FindClose $R0
    ${EndIf}
    ${If} $R5 == 0
      SetRebootFlag false
    ${Else}
      SetRebootFlag true
    ${EndIf}
    ClearErrors
  ${EndIf}
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  ${If} ${RunningX64}
    SetRegView 64
  ${EndIf}
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "KeyTaoImeServer"
  ExecWait '"$WINDIR\System32\taskkill.exe" /IM keytao-windows-ime-server.exe /F' $2
  ExecWait '"$WINDIR\System32\taskkill.exe" /IM ${KEYTAO_VOICE_EXE} /F' $2
  ; An older installer must not remove another installation's handler.
  ReadRegStr $R0 HKLM "${KEYTAO_APP_PROTOCOL_KEY}\shell\open\command" ""
  ${If} $R0 == '$\"$INSTDIR\keytao-app.exe$\" $\"%1$\"'
    DeleteRegKey HKLM "${KEYTAO_APP_PROTOCOL_KEY}"
  ${EndIf}
  ReadRegStr $R7 HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeRuntimeDir"
  ReadRegStr $3 HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeNativeDll"
  ReadRegStr $R9 HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeX86Dll"

  ${If} $3 == ""
    ${If} ${IsNativeARM64}
      StrCpy $3 "${KEYTAO_IME_STAGING_ARM64X}\keytao_windows_ime.dll"
    ${Else}
      StrCpy $3 "${KEYTAO_IME_STAGING_NATIVE}\keytao_windows_ime.dll"
    ${EndIf}
  ${EndIf}
  ${If} $R9 == ""
    StrCpy $R9 "${KEYTAO_IME_LEGACY_X86_DIR}\keytao_windows_ime.dll"
  ${EndIf}

  ${If} ${RunningX64}
    ${If} ${FileExists} "$R9"
      DetailPrint "Unregistering KeyTao x86 Windows input method..."
      ClearErrors
      SetRegView 32
      ExecWait '"$WINDIR\SysWOW64\regsvr32.exe" /u /s "$R9"' $1
      ${If} $1 != 0
        DetailPrint "Failed to unregister KeyTao x86 input method (regsvr32 exit code $1)."
      ${EndIf}
      SetRegView 64
    ${EndIf}
  ${EndIf}

  ${If} ${FileExists} "$3"
    DetailPrint "Unregistering KeyTao Windows input method..."
    ClearErrors
    ${If} ${RunningX64}
      SetRegView 64
      ${DisableX64FSRedirection}
    ${EndIf}
    ExecWait '"$WINDIR\System32\regsvr32.exe" /u /s "$3"' $0
    ${If} ${RunningX64}
      ${EnableX64FSRedirection}
    ${EndIf}
    ${If} $0 != 0
      DetailPrint "Failed to unregister KeyTao input method (regsvr32 exit code $0)."
    ${EndIf}
  ${EndIf}

  ${If} $R7 != ""
    RMDir /r /REBOOTOK "$R7"
  ${EndIf}
  RMDir /r /REBOOTOK "${KEYTAO_IME_LEGACY_X86_DIR}"
  RMDir /REBOOTOK "$PROGRAMFILES32\KeyTao\keytao-windows-ime-runtime"
  RMDir /REBOOTOK "$PROGRAMFILES32\KeyTao"
  DeleteRegValue HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeRuntimeDir"
  DeleteRegValue HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeNativeDll"
  DeleteRegValue HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeX86Dll"
  DeleteRegValue HKLM "${KEYTAO_IME_REG_KEY}" "WindowsImeInstallStatus"
  DeleteRegKey /ifempty HKLM "${KEYTAO_IME_REG_KEY}"
!macroend
