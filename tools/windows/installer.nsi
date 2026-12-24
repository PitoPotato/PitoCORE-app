; The Windows installer. tools/release.ps1 runs it with:
;   makensis /DVERSION=x.y.z /DAPP=<app bundle> /DOUT=<PitoCORE-Setup.exe> installer.nsi
; Everything goes to the user's own folders and registry, so Windows never asks for an administrator.
Unicode true
!include MUI2.nsh
!include LogicLib.nsh
!include FileFunc.nsh
!include WordFunc.nsh
!include WinVer.nsh
!include x64.nsh

!ifndef NAME ; a trial copy brings its own name
  !define NAME PitoCORE
!endif
!define UNINSTALL "Software\Microsoft\Windows\CurrentVersion\Uninstall\${NAME}"
!define RUN "Software\Microsoft\Windows\CurrentVersion\Run"

Name "${NAME}"
OutFile "${OUT}"
InstallDir "$LOCALAPPDATA\Programs\${NAME}"
InstallDirRegKey HKCU "${UNINSTALL}" InstallLocation
RequestExecutionLevel user
ManifestDPIAware true
SetFont "Segoe UI" 9
SetCompressor /SOLID lzma
BrandingText "${NAME} ${VERSION}"
VIProductVersion "${VERSION}.0"
VIAddVersionKey ProductName "${NAME}"
VIAddVersionKey ProductVersion "${VERSION}"
VIAddVersionKey FileVersion "${VERSION}"
VIAddVersionKey FileDescription "${NAME} Setup"
VIAddVersionKey CompanyName "${NAME}"
VIAddVersionKey LegalCopyright "Copyright (C) 2026 ${NAME}"

Var HadApp

!define MUI_ICON "..\..\app\windows\runner\resources\app_icon.ico"
!define MUI_UNICON "${MUI_ICON}"
!define MUI_WELCOMEFINISHPAGE_BITMAP side.bmp
!define MUI_UNWELCOMEFINISHPAGE_BITMAP side.bmp
!define MUI_WELCOMEPAGE_TITLE "$(T_WELCOME)"
!define MUI_WELCOMEPAGE_TEXT "$(D_WELCOME)"
!define MUI_ABORTWARNING
!define MUI_COMPONENTSPAGE_SMALLDESC
!define MUI_LANGDLL_ALLLANGUAGES
!define MUI_LANGDLL_REGISTRY_ROOT HKCU
!define MUI_LANGDLL_REGISTRY_KEY "Software\${NAME}"
!define MUI_LANGDLL_REGISTRY_VALUENAME "InstallerLanguage"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_COMPONENTS
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE KeepOwnFolder
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\pitocore.exe"
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

; The first one is used when Windows has another language.
!insertmacro MUI_LANGUAGE English
!insertmacro MUI_LANGUAGE Vietnamese
!insertmacro MUI_RESERVEFILE_LANGDLL

!macro TEXT id vi en
  LangString ${id} ${LANG_VIETNAMESE} "${vi}"
  LangString ${id} ${LANG_ENGLISH} "${en}"
!macroend
!insertmacro TEXT T_WELCOME "Cài PitoCORE ${VERSION}" "Install PitoCORE ${VERSION}"
!insertmacro TEXT D_WELCOME "Điều khiển máy chủ và PC của bạn từ một chỗ: terminal, AI, file, Docker và sao lưu.$\r$\n$\r$\nNếu bạn đang dùng bản giải nén, bộ cài sẽ thay thế nó và giữ nguyên các máy đã ghép.$\r$\n$\r$\nKhông cần quyền quản trị." "Control your servers and PCs from one place: terminal, AI, files, Docker and backups.$\r$\n$\r$\nIf you use the unpacked copy, Setup takes over from it and keeps your paired machines.$\r$\n$\r$\nNo administrator is needed."
!insertmacro TEXT T_APP "Ứng dụng PitoCORE" "PitoCORE app"
!insertmacro TEXT T_DESKTOP "Biểu tượng trên màn hình" "Desktop shortcut"
!insertmacro TEXT T_CORE "Điều khiển chính PC này (cài lõi)" "Control this PC too (install the core)"
!insertmacro TEXT D_APP "Ứng dụng để điều khiển các máy đã ghép. Bắt buộc." "The app that controls your paired machines. Required."
!insertmacro TEXT D_DESKTOP "Thêm biểu tượng PitoCORE ra màn hình." "Adds a PitoCORE icon to the desktop."
!insertmacro TEXT D_CORE "Cho phép điện thoại và máy khác điều khiển PC này. Thêm một tác vụ chạy khi bạn đăng nhập Windows và một địa chỉ Tailscale Serve riêng trong tailnet. Cần Python và Tailscale; bộ cài sẽ hỏi trước khi tải." "Lets your phone and other devices control this PC. Adds a task that runs when you sign in and a Tailscale Serve address inside your tailnet. Needs Python and Tailscale; you are asked before anything is downloaded."
!insertmacro TEXT E_WINDOWS "PitoCORE cần Windows 10 bản 1809 trở lên, 64-bit." "PitoCORE needs 64-bit Windows 10 version 1809 or later."
!insertmacro TEXT E_RUNNING "PitoCORE vẫn đang mở.$\r$\n$\r$\nHãy lưu việc đang làm, bấm chuột phải vào biểu tượng PitoCORE cạnh đồng hồ, chọn Thoát, rồi bấm Retry (Thử lại)." "PitoCORE is still open.$\r$\n$\r$\nSave your work, right-click the PitoCORE icon next to the clock, choose Exit, then press Retry."
!insertmacro TEXT E_NEWER "Máy đang có PitoCORE bản $0, mới hơn bản này (${VERSION}). Vẫn cài bản cũ hơn?" "PitoCORE $0 is installed, which is newer than this version (${VERSION}). Install the older one anyway?"
!insertmacro TEXT E_FILES "Không ghi được vào thư mục cài. Hãy đóng PitoCORE rồi chạy lại bộ cài." "Could not write to the installation folder. Close PitoCORE and run Setup again."
!insertmacro TEXT Q_CORE "Gỡ luôn lõi PitoCORE trên PC này?$\r$\n$\r$\nTác vụ khi đăng nhập và địa chỉ Tailscale Serve của lõi sẽ được gỡ. Dữ liệu của lõi và các bản sao lưu nhận từ máy khác được giữ lại." "Also remove the PitoCORE core from this PC?$\r$\n$\r$\nIts sign-in task and Tailscale Serve address are removed. The core's data and backups received from other machines are kept."
!insertmacro TEXT Q_DATA "Xóa cả cài đặt và danh sách máy đã ghép?$\r$\n$\r$\nBấm No (Không) để giữ lại cho lần cài sau." "Also delete the settings and the list of paired machines?$\r$\n$\r$\nChoose No to keep them for the next installation."

; ---- Shared by Setup and the uninstaller ----

!macro CLOSE_APP un
; Asks a running app to close itself. It may first ask about an unsaved file.
Function ${un}CloseApp
  ${Do}
    System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "${NAME}") p.r1'
    ${If} $1 P= 0
      ${ExitDo}
    ${EndIf}
    System::Call 'kernel32::CloseHandle(p r1)'
    System::Call 'user32::RegisterWindowMessageW(w "${NAME}.Quit") i.r2'
    FindWindow $3 "" "${NAME}"
    System::Call 'user32::PostMessageW(p r3, i r2, p 0, p 0)'
    ${For} $4 1 40
      Sleep 250
      System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "${NAME}") p.r1'
      ${If} $1 P= 0
        ${ExitFor}
      ${EndIf}
      System::Call 'kernel32::CloseHandle(p r1)'
    ${Next}
    ${If} $1 P<> 0
      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(E_RUNNING)" /SD IDCANCEL IDRETRY +2
      Abort
    ${EndIf}
  ${Loop}
  ; The process lets go of its files a moment after its mutex.
  Sleep 500
FunctionEnd
!macroend
!insertmacro CLOSE_APP ""
!insertmacro CLOSE_APP "un."

!macro REMOVE_APP_FILES
  RMDir /r "$INSTDIR\data"
  ; Where 0.4.0 kept the files of the core.
  RMDir /r "$INSTDIR\core-setup"
  Delete "$INSTDIR\*.dll"
  Delete "$INSTDIR\native_assets.json"
  Delete "$INSTDIR\pitocore.exe"
!macroend

; ---- Setup ----

Function .onInit
  ${IfNot} ${RunningX64}
  ${OrIfNot} ${AtLeastBuild} 17763
    MessageBox MB_OK|MB_ICONSTOP "$(E_WINDOWS)" /SD IDOK
    Abort
  ${EndIf}
  !insertmacro MUI_LANGDLL_DISPLAY
  ReadRegStr $0 HKCU "${UNINSTALL}" DisplayVersion
  ${If} $0 != ""
    ${VersionCompare} "$0" "${VERSION}" $1
    ${If} $1 = 1
      MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 "$(E_NEWER)" /SD IDNO IDYES +2
      Abort
    ${EndIf}
  ${EndIf}
FunctionEnd

; Files are later removed by name, so PitoCORE never shares a folder with anything else.
Function KeepOwnFolder
  ${GetFileName} "$INSTDIR" $0
  ${If} $0 != "${NAME}"
    StrCpy $INSTDIR "$INSTDIR\${NAME}"
  ${EndIf}
FunctionEnd

Section "$(T_APP)" SEC_APP
  SectionIn RO
  Call KeepOwnFolder
  Call CloseApp
  StrCpy $HadApp 0
  ${If} ${FileExists} "$INSTDIR\pitocore.exe"
    StrCpy $HadApp 1
    ClearErrors
    Rename "$INSTDIR\pitocore.exe" "$INSTDIR\pitocore.old"
    ${If} ${Errors}
      MessageBox MB_OK|MB_ICONSTOP "$(E_FILES)" /SD IDOK
      Abort
    ${EndIf}
    Delete "$INSTDIR\pitocore.old"
  ${EndIf}
  !insertmacro REMOVE_APP_FILES
  SetOutPath "$INSTDIR"
  ClearErrors
  File /r "${APP}\*.*"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  ${If} ${Errors}
    MessageBox MB_OK|MB_ICONSTOP "$(E_FILES)" /SD IDOK
    Abort
  ${EndIf}
  CreateShortcut "$SMPROGRAMS\${NAME}.lnk" "$INSTDIR\pitocore.exe"

  ; A copy unpacked by hand may start with Windows. From now on that entry starts this one.
  ReadRegStr $0 HKCU "${RUN}" "${NAME}"
  ${If} $0 != ""
    WriteRegStr HKCU "${RUN}" "${NAME}" '"$INSTDIR\pitocore.exe" --startup'
  ${EndIf}

  WriteRegStr HKCU "${UNINSTALL}" DisplayName "${NAME}"
  WriteRegStr HKCU "${UNINSTALL}" DisplayVersion "${VERSION}"
  WriteRegStr HKCU "${UNINSTALL}" DisplayIcon "$INSTDIR\pitocore.exe"
  WriteRegStr HKCU "${UNINSTALL}" Publisher "${NAME}"
  WriteRegStr HKCU "${UNINSTALL}" URLInfoAbout "https://github.com/PitoPotato/PitoCORE-app"
  WriteRegStr HKCU "${UNINSTALL}" InstallLocation "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL}" UninstallString '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "${UNINSTALL}" QuietUninstallString '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINSTALL}" NoModify 1
  WriteRegDWORD HKCU "${UNINSTALL}" NoRepair 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKCU "${UNINSTALL}" EstimatedSize "$0"
SectionEnd

Section "$(T_DESKTOP)" SEC_DESKTOP
  CreateShortcut "$DESKTOP\${NAME}.lnk" "$INSTDIR\pitocore.exe"
SectionEnd

Section /o "$(T_CORE)" SEC_CORE
  ; A window of its own: it asks before each change and shows the pairing code at the end.
  ExecShell "" "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" '-NoProfile -ExecutionPolicy Bypass -File "$INSTDIR\data\core-setup\install-core.ps1" -Language $LANGUAGE'
SectionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_APP} "$(D_APP)"
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_DESKTOP} "$(D_DESKTOP)"
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_CORE} "$(D_CORE)"
!insertmacro MUI_FUNCTION_DESCRIPTION_END

; ---- Uninstaller ----

Function un.onInit
  !insertmacro MUI_UNGETLANGUAGE
FunctionEnd

Section Uninstall
  Call un.CloseApp
  ; A silent removal keeps the core and all data.
  ${If} ${FileExists} "$LOCALAPPDATA\${NAME}\windows-setup\setup.json"
    MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 "$(Q_CORE)" /SD IDNO IDNO keep_core
    SetOutPath "$TEMP"
    ExecWait '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "$INSTDIR\data\core-setup\deploy\windows\setup.ps1" -Remove -ApproveSignIn -ApproveServe'
    keep_core:
  ${EndIf}
  MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 "$(Q_DATA)" /SD IDNO IDNO keep_data
    nsExec::Exec '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$INSTDIR\data\core-setup\forget-app.ps1"'
    Pop $0
    DeleteRegKey HKCU "Software\${NAME}"
  keep_data:
  SetOutPath "$TEMP"
  !insertmacro REMOVE_APP_FILES
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  Delete "$SMPROGRAMS\${NAME}.lnk"
  Delete "$DESKTOP\${NAME}.lnk"
  ; Only an entry that starts this copy.
  ReadRegStr $0 HKCU "${RUN}" "${NAME}"
  ${If} $0 == '"$INSTDIR\pitocore.exe" --startup'
    DeleteRegValue HKCU "${RUN}" "${NAME}"
  ${EndIf}
  DeleteRegKey HKCU "${UNINSTALL}"
SectionEnd
