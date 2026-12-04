; Bromure (web) for Windows: its installer, built with NSIS 3.08+ by
; scripts/package-browser.sh, from dist/bromure-browser-x64/ as it lays it out:
;   makensis -DVERSION=1.2.3 installer/BromureBrowser.nsi
;
; Per user, without administrator rights, as Bromure Client for Windows
; (web-client/installer/BromureClient.nsi): in %LOCALAPPDATA%\Programs\Bromure,
; so the app's updater (Updater.swift) replaces it in place, silently (/S
; /UPDATE: it waits for the app to quit, installs, opens it again), with no
; elevation prompt. Hyper-V, which Bromure's sessions run in, isn't set up
; here: the app checks it at launch (HyperVCheck.swift) and turns it on, or
; allows the account, in one click, as an administrator only then. The
; browser image isn't in the installer: the app downloads it on its first
; run. Profiles and the image, in %LOCALAPPDATA%\bromure, stay through an
; update; the uninstaller asks whether they go too (a silent one keeps them).

Unicode true
ManifestDPIAware true
RequestExecutionLevel user
SetCompressor /SOLID lzma

!ifndef VERSION
  !define VERSION "0.0.0"
!endif

!define APPNAME "Bromure Web"
!define EXE "bromure-browser.exe"
; Windows separators, and "*" (makensis on Windows finds nothing for "/*.*").
!define DISTDIR "..\dist\bromure-browser-x64"
!define UNINSTKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\BromureBrowser"

Name "${APPNAME}"
OutFile "../dist/BromureBrowser-${VERSION}-x64-setup.exe"
; A fixed folder, no directory page: the uninstaller removes it whole.
; (The folder keeps the name it had first: updates install over it.)
InstallDir "$LOCALAPPDATA\Programs\Bromure"
BrandingText "${APPNAME} ${VERSION}"

VIProductVersion "${VERSION}.0"
VIFileVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "${APPNAME}"
VIAddVersionKey "CompanyName" "Bromure"
VIAddVersionKey "FileDescription" "${APPNAME} Setup"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "Bromure"

;  Signing (scripts/package-browser.sh): the uninstaller before it's embedded,
; the setup once written, by SIGN_SCRIPT (run by SIGN_SHELL, bash).
!ifdef SIGN_SCRIPT
  !uninstfinalize '"${SIGN_SHELL}" "${SIGN_SCRIPT}" "%1"' = 0
  !finalize '"${SIGN_SHELL}" "${SIGN_SCRIPT}" "%1"' = 0
!endif

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "x64.nsh"
!include "WinVer.nsh"
!include "FileFunc.nsh"

!define MUI_ICON "../assets/bromure.ico"
!define MUI_UNICON "../assets/bromure.ico"
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_TEXT "Bromure Web is installed. Open it from the Start menu.$\r$\n$\r$\nIts first start downloads the browser image (once), and checks that Hyper-V is ready."
!define MUI_FINISHPAGE_RUN "$INSTDIR\${EXE}"
!define MUI_FINISHPAGE_RUN_TEXT "Open Bromure Web"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Var Updating

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "Bromure Web needs 64-bit Windows (x64)."
    Abort
  ${EndIf}
  ${IfNot} ${AtLeastWin10}
    MessageBox MB_ICONSTOP "Bromure Web needs Windows 10 or later."
    Abort
  ${EndIf}
  SetRegView 64
  ; /UPDATE (the app's updater, with /S): wait for the app, open it after.
  StrCpy $Updating "0"
  ${GetParameters} $0
  ${GetOptions} $0 "/UPDATE" $1
  ${IfNot} ${Errors}
    StrCpy $Updating "1"
  ${EndIf}
FunctionEnd

Section "-${APPNAME}" SecMain
  ${If} $Updating == "1"
    StrCpy $2 0
    wait_app:
    FindWindow $0 "BromureBrowserTray"
    ${If} $0 != 0
    ${AndIf} $2 < 120
      Sleep 500
      IntOp $2 $2 + 1
      Goto wait_app
    ${EndIf}
  ${EndIf}
  ; A running copy keeps its files open: it has to quit first (its hidden window).
  check_running:
  FindWindow $0 "BromureBrowserTray"
  ${If} $0 != 0
    ; Silent (an update): no one to answer, so give up rather than retry forever.
    MessageBox MB_RETRYCANCEL|MB_ICONINFORMATION "Bromure Web is running. Close its windows, then Retry." /SD IDCANCEL IDRETRY check_running
    Abort
  ${EndIf}

  SetOutPath "$INSTDIR"
  File /r "${DISTDIR}\*"
  WriteUninstaller "$INSTDIR\uninstall.exe"

  SetShellVarContext current
  Delete "$SMPROGRAMS\Bromure.lnk"  ; its name before "Bromure Web"
  CreateShortcut "$SMPROGRAMS\${APPNAME}.lnk" "$INSTDIR\${EXE}" "" "$INSTDIR\${EXE}" 0

  WriteRegStr HKCU "${UNINSTKEY}" "DisplayName" "${APPNAME}"
  WriteRegStr HKCU "${UNINSTKEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINSTKEY}" "Publisher" "Bromure"
  WriteRegStr HKCU "${UNINSTKEY}" "URLInfoAbout" "https://bromure.io"
  WriteRegStr HKCU "${UNINSTKEY}" "DisplayIcon" "$INSTDIR\${EXE}"
  WriteRegStr HKCU "${UNINSTKEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTKEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKCU "${UNINSTKEY}" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINSTKEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTKEY}" "NoRepair" 1

  ; An update: Bromure again (this installer runs as the user).
  ${If} $Updating == "1"
    Exec '"$INSTDIR\${EXE}"'
  ${EndIf}
SectionEnd

Function un.onInit
  SetRegView 64
FunctionEnd

Section "Uninstall"
  FindWindow $0 "BromureBrowserTray"
  ${If} $0 != 0
    MessageBox MB_ICONSTOP "Bromure Web is running. Close its windows first." /SD IDOK
    Abort
  ${EndIf}
  SetShellVarContext current
  Delete "$SMPROGRAMS\${APPNAME}.lnk"
  Delete "$SMPROGRAMS\Bromure.lnk"
  ; Recursive, so only when this really is the app's folder (as Bromure
  ; Client's uninstaller).
  ${If} ${FileExists} "$INSTDIR\${EXE}"
    RMDir /r "$INSTDIR"
    ; This uninstaller runs from a copy in %TEMP%, but its own file here is
    ; still open for a moment: the folder goes a few seconds later (hidden).
    ${If} ${FileExists} "$INSTDIR\*.*"
      ; From %TEMP%: a process's current folder can't be removed.
      SetOutPath "$TEMP"
      ExecShell "" "$SYSDIR\cmd.exe" '/c ping -n 4 127.0.0.1 >nul & rd /s /q "$INSTDIR"' SW_HIDE
    ${EndIf}
  ${EndIf}
  DeleteRegKey HKCU "${UNINSTKEY}"
  ; Profiles, kept browsing data and the browser image, in this user's
  ; %LOCALAPPDATA%\bromure: kept unless the user says otherwise (silent: kept).
  ; Only Bromure Web's own: the folder may hold others' (Agentic Coding's AC).
  MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 "Also delete Bromure Web's browser image, profiles and settings?$\r$\n$\r$\nProfiles keep your saved logins and browsing data. Files in Downloads\Bromure stay." /SD IDNO IDNO keep_data
    StrCpy $0 "$LOCALAPPDATA\bromure"
    RMDir /r "$0\browser-image"
    RMDir /r "$0\browser-image.download"
    RMDir /r "$0\browser-image.personalize"
    RMDir /r "$0\profiles"
    RMDir /r "$0\s"
    RMDir /r "$0\logs"
    RMDir /r "$0\webview"
    RMDir /r "$0\models"
    Delete "$0\settings.json"
    Delete "$0\browser-amd64-img-catalog.json"
    RMDir "$0"  ; only when nothing else is left in it
  keep_data:
SectionEnd
