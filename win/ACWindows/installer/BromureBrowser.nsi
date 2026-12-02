; Bromure (web) for Windows: its installer, built with NSIS 3.08+ by
; scripts/package-browser.sh, from dist/bromure-browser-x64/ as it lays it out:
;   makensis -DVERSION=1.2.3 installer/BromureBrowser.nsi
;
; Per machine, as an administrator: Bromure runs its sessions in Hyper-V VMs,
; so it needs the Hyper-V feature (turned on here if it isn't; a restart
; follows) and its user in Hyper-V Administrators (added here; it applies
; from the next sign-in). The browser image isn't in the installer: the app
; builds it on its first run. Profiles and the image, in the user's
; %LOCALAPPDATA%\bromure, stay through an update and an uninstall.

Unicode true
ManifestDPIAware true
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!ifndef VERSION
  !define VERSION "0.0.0"
!endif

!define APPNAME "Bromure"
!define EXE "bromure-browser.exe"
; Windows separators, and "*" (makensis on Windows finds nothing for "/*.*").
!define DISTDIR "..\dist\bromure-browser-x64"
!define UNINSTKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\BromureBrowser"
; Hyper-V Administrators (a well-known SID: its name is localized).
!define HVADMINS "S-1-5-32-578"

Name "${APPNAME}"
OutFile "../dist/BromureBrowser-${VERSION}-x64-setup.exe"
; A fixed folder, no directory page: the uninstaller removes it whole.
InstallDir "$PROGRAMFILES64\${APPNAME}"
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
!define MUI_FINISHPAGE_TEXT "Bromure is installed. Open it from the Start menu.$\r$\n$\r$\nIts first window builds the browser image (about 6 minutes, once)."

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Var HyperVChanged
Var Updating

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "Bromure needs 64-bit Windows (x64)."
    Abort
  ${EndIf}
  ${IfNot} ${AtLeastWin10}
    MessageBox MB_ICONSTOP "Bromure needs Windows 10 or later."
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
  ; A running copy keeps its files open: it has to quit first (its tray window).
  check_running:
  FindWindow $0 "BromureBrowserTray"
  ${If} $0 != 0
    MessageBox MB_RETRYCANCEL|MB_ICONINFORMATION "Bromure is running. Quit it (its icon in the notification area: Quit Bromure), then Retry." IDRETRY check_running
    Abort
  ${EndIf}

  SetOutPath "$INSTDIR"
  File /r "${DISTDIR}\*"
  WriteUninstaller "$INSTDIR\uninstall.exe"

  SetShellVarContext all
  CreateShortcut "$SMPROGRAMS\${APPNAME}.lnk" "$INSTDIR\${EXE}" "" "$INSTDIR\${EXE}" 0

  WriteRegStr HKLM "${UNINSTKEY}" "DisplayName" "${APPNAME}"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINSTKEY}" "Publisher" "Bromure"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayIcon" "$INSTDIR\${EXE}"
  WriteRegStr HKLM "${UNINSTKEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINSTKEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegDWORD HKLM "${UNINSTKEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINSTKEY}" "NoRepair" 1

  ; Hyper-V: its compute service (vmcompute) is what Bromure's VMs run on.
  StrCpy $HyperVChanged "0"
  nsExec::ExecToStack 'sc.exe query vmcompute'
  Pop $0
  ${If} $0 != 0
    MessageBox MB_YESNO|MB_ICONQUESTION "Bromure runs its sessions in Hyper-V virtual machines, which aren't turned on.$\r$\n$\r$\nTurn Hyper-V on now? (Windows Pro, Enterprise or Education; a restart follows.)" IDNO hv_done
    DetailPrint "Turning Hyper-V on..."
    nsExec::ExecToLog 'dism.exe /online /enable-feature /featurename:Microsoft-Hyper-V-All /all /norestart'
    Pop $0
    ${If} $0 == 0
    ${OrIf} $0 == 3010
      StrCpy $HyperVChanged "1"
      SetRebootFlag true
    ${Else}
      MessageBox MB_ICONEXCLAMATION "Hyper-V couldn't be turned on (DISM: $0). Bromure needs it: turn it on in Windows Features, then open Bromure."
    ${EndIf}
  hv_done:
  ${EndIf}

  ; The user who installs uses it: Hyper-V Administrators lets them run VMs
  ; without elevation (from their next sign-in).
  DetailPrint "Adding $%USERDOMAIN%\$%USERNAME% to Hyper-V Administrators..."
  nsExec::ExecToLog `powershell.exe -NoProfile -NonInteractive -Command "try { Add-LocalGroupMember -SID '${HVADMINS}' -Member '$%USERDOMAIN%\$%USERNAME%' -ErrorAction Stop; exit 0 } catch [Microsoft.PowerShell.Commands.MemberExistsException] { exit 0 } catch { Write-Output $$_.Exception.Message; exit 1 }"`
  Pop $0
  ${If} $0 != 0
    MessageBox MB_ICONEXCLAMATION "$%USERNAME% couldn't be added to Hyper-V Administrators. Bromure then needs to run as an administrator."
  ${ElseIf} $HyperVChanged == "0"
    DetailPrint "Hyper-V Administrators applies from the next sign-in."
  ${EndIf}

  ; An update: Bromure again, as the signed-in user (through Explorer, not
  ; this elevated installer).
  ${If} $Updating == "1"
    Exec '"$WINDIR\explorer.exe" "$INSTDIR\${EXE}"'
  ${EndIf}
SectionEnd

Function un.onInit
  SetRegView 64
FunctionEnd

Section "Uninstall"
  FindWindow $0 "BromureBrowserTray"
  ${If} $0 != 0
    MessageBox MB_ICONSTOP "Bromure is running. Quit it first (its icon in the notification area: Quit Bromure)."
    Abort
  ${EndIf}
  SetShellVarContext all
  Delete "$SMPROGRAMS\${APPNAME}.lnk"
  RMDir /r "$INSTDIR"
  DeleteRegKey HKLM "${UNINSTKEY}"
  ; Profiles, kept browsing data and the browser image stay in each user's
  ; %LOCALAPPDATA%\bromure (as macOS keeps ~/Library/Application Support/Bromure).
SectionEnd
