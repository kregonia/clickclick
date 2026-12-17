; ClickClick (ckck) Windows Installer (NSIS MUI2)
; Features: Custom Install Directory, GUI + ckck.exe + wintun.dll, PATH option, Shortcuts, Clean Uninstaller

Unicode true
!include "MUI2.nsh"
!include "x64.nsh"

!ifndef VERSION
  !define VERSION "0.3.0"
!endif
!ifndef GUI_EXE
  !define GUI_EXE "..\..\gui\target\x86_64-pc-windows-msvc\release\ClickClick.exe"
!endif
!ifndef CKCK_EXE
  !define CKCK_EXE "..\..\dist\v${VERSION}\windows-amd64\bin\ckck.exe"
!endif
!ifndef WINTUN_DLL
  !define WINTUN_DLL "wintun\wintun.dll"
!endif
!ifndef WINTUN_LICENSE
  !define WINTUN_LICENSE "wintun\LICENSE.txt"
!endif
!ifndef ICON_FILE
  !define ICON_FILE "..\..\gui\icons\icon.ico"
!endif
!ifndef OUT_FILE
  !define OUT_FILE "..\..\dist\v${VERSION}\ClickClick-Setup-v${VERSION}-windows-x64.exe"
!endif

!define APP_NAME "ClickClick"
!define APP_PUBLISHER "kregonia"
!define APP_URL "https://clickclick.kregonia.shop"
!define UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClickClick"

Name "${APP_NAME} ${VERSION}"
OutFile "${OUT_FILE}"
InstallDir "$PROGRAMFILES64\ClickClick"
InstallDirRegKey HKLM "${UNINST_KEY}" "InstallLocation"
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_RUN "$INSTDIR\ClickClick.exe"
!define MUI_FINISHPAGE_RUN_TEXT "立即启动 ClickClick"

; Wizard pages (Directory page allows customizing install path!)
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

Section "!ClickClick 桌面客户端与核心 (必选)" SecCore
  SectionIn RO
  SetOutPath "$INSTDIR"

  File "/oname=ClickClick.exe" "${GUI_EXE}"
  File "/oname=ckck.exe" "${CKCK_EXE}"
  File "/oname=wintun.dll" "${WINTUN_DLL}"
  File "/oname=WINTUN-LICENSE.txt" "${WINTUN_LICENSE}"
  File "/oname=ClickClick.ico" "${ICON_FILE}"

  ; Start Menu Shortcuts
  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\ClickClick.lnk" "$INSTDIR\ClickClick.exe" "" "$INSTDIR\ClickClick.ico"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\卸载 ClickClick.lnk" "$INSTDIR\Uninstall.exe"

  ; Uninstaller & Add/Remove Programs Registration
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayName" "${APP_NAME} — P2P 虚拟局域网 (${VERSION})"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINST_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKLM "${UNINST_KEY}" "URLInfoAbout" "${APP_URL}"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayIcon" "$INSTDIR\ClickClick.exe"
  WriteRegStr HKLM "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINST_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegDWORD HKLM "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINST_KEY}" "NoRepair" 1
SectionEnd

Section "创建桌面快捷方式" SecDesktop
  CreateShortcut "$DESKTOP\ClickClick.lnk" "$INSTDIR\ClickClick.exe" "" "$INSTDIR\ClickClick.ico"
SectionEnd

Section "添加 ckck 到系统 PATH 环境变量" SecPath
  ; Append $INSTDIR to Machine PATH safely via PowerShell (avoids NSIS 1024-char string truncation)
  nsExec::ExecToLog 'powershell -NoProfile -ExecutionPolicy Bypass -Command "$$p = [Environment]::GetEnvironmentVariable(\"Path\", \"Machine\"); $$d = \"$INSTDIR\"; if ($$p -and ($$p.Split(\";\") -notcontains $$d)) { [Environment]::SetEnvironmentVariable(\"Path\", ($$p.TrimEnd(\";\") + \";\" + $$d), \"Machine\") }"'
SectionEnd

Section "Uninstall"
  ; Remove from Machine PATH
  nsExec::ExecToLog 'powershell -NoProfile -ExecutionPolicy Bypass -Command "$$p = [Environment]::GetEnvironmentVariable(\"Path\", \"Machine\"); $$d = \"$INSTDIR\"; if ($$p) { $$n = ($$p.Split(\";\") | Where-Object { $$_ -and ($$_ -ne $$d) }) -join \";\"; [Environment]::SetEnvironmentVariable(\"Path\", $$n, \"Machine\") }"'

  Delete "$DESKTOP\ClickClick.lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\ClickClick.lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\卸载 ClickClick.lnk"
  RMDir "$SMPROGRAMS\${APP_NAME}"

  Delete "$INSTDIR\ClickClick.exe"
  Delete "$INSTDIR\ckck.exe"
  Delete "$INSTDIR\wintun.dll"
  Delete "$INSTDIR\WINTUN-LICENSE.txt"
  Delete "$INSTDIR\ClickClick.ico"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"

  DeleteRegKey HKLM "${UNINST_KEY}"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "ClickClick"
SectionEnd
