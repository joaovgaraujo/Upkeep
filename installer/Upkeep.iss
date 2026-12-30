; Upkeep.iss - Inno Setup script for the Upkeep installer.
; Build with Build-Installer.ps1 (or: ISCC.exe installer\Upkeep.iss)

#define MyAppName "Upkeep"
#define MyAppVersion "1.10.0"
#define MyAppExeName "Upkeep.exe"
#define MyOutputBase "Upkeep-Setup"

[Setup]
; Stable AppId so upgrades replace the existing install
AppId={{B7E3F2A9-51C4-4D8B-9E67-0A2D84C11A55}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher=joaovguedes
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
; The app itself requires admin (UAC manifest); install machine-wide
PrivilegesRequired=admin
OutputDir=..\dist
OutputBaseFilename={#MyOutputBase}
SetupIconFile=..\gui\assets\upkeep.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
; ArchitecturesAllowed is the other half of the pair and was missing. Without
; it the installer RUNS on 32-bit x86 Windows, the directive above evaluates
; false, and an x86_64 exe lands in 32-bit Program Files where it cannot
; execute. Refuse the install instead.
ArchitecturesAllowed=x64compatible
; Defaults to Windows 7 SP1 otherwise. The engine needs winget/topgrade and
; the GUI assumes PerMonitorV2 DPI, so anything below 10 is not supported.
MinVersion=10.0
; Gives the setup exe its own version resource - absent by default, which
; hurts SmartScreen reputation and IT deployment tooling. Company/Description
; fall back to AppPublisher/AppName, but Copyright and OriginalFileName have no
; fallback and ship blank unless set here.
VersionInfoVersion={#MyAppVersion}
VersionInfoCompany=joaovguedes
VersionInfoProductName={#MyAppName}
VersionInfoDescription={#MyAppName} Setup
VersionInfoCopyright=Copyright (C) 2026 joaovguedes. MIT licensed.
VersionInfoOriginalFileName={#MyOutputBase}.exe
LicenseFile=..\LICENSE

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "brazilianportuguese"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\gui\target\release\{#MyAppExeName}"; DestDir: "{app}"; Flags: ignoreversion
; restartreplace: another signed-in user's monitor can still hold the file.
Source: "..\gui\target\release\UpkeepMonitor.exe"; DestDir: "{app}"; Flags: ignoreversion restartreplace uninsrestartdelete
Source: "..\SystemUpdate_Topgrade.bat"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\steps\*.ps1"; DestDir: "{app}\steps"; Flags: ignoreversion
Source: "..\apps.json"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\skill-sources.json"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\presets\*.json"; DestDir: "{app}\presets"; Flags: ignoreversion
Source: "..\presets\*.cfg"; DestDir: "{app}\presets"; Flags: ignoreversion
Source: "..\vendor\winutil\*"; DestDir: "{app}\vendor\winutil"; Flags: ignoreversion
Source: "..\Install-Apps.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Export-InstalledApps.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Setup-NewPC.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Repair-Usb4Driver.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Export-StartupReport.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Get-NVCleanstall.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Get-NvidiaDriver.ps1"; DestDir: "{app}"; Flags: ignoreversion
; Optional: not in the repo (one machine's startup timings). Ship it only if
; the person building has made their own.
Source: "..\boot-times.json"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#MyAppName}}"; Flags: nowait postinstall skipifsilent shellexec

[UninstallRun]
Filename: "{app}\UpkeepMonitor.exe"; Parameters: "--quit"; Flags: runhidden skipifdoesntexist; RunOnceId: "QuitMonitor"
Filename: "{sys}\schtasks.exe"; Parameters: "/Delete /F /TN ""Upkeep Pending Installs"""; Flags: runhidden; RunOnceId: "PendingInstalls"

[Code]
// The monitor runs from the program folder, so close it before its file is
// replaced. Upkeep starts it again the next time it opens.
procedure CurStepChanged(CurStep: TSetupStep);
var
  Code: Integer;
begin
  if (CurStep = ssInstall) and FileExists(ExpandConstant('{app}\UpkeepMonitor.exe')) then
    Exec(ExpandConstant('{app}\UpkeepMonitor.exe'), '--quit', '', SW_HIDE, ewWaitUntilTerminated, Code);
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'UpkeepMonitor');
end;

[UninstallDelete]
; Files the app creates at runtime next to itself
Type: files; Name: "{app}\settings.json"
; Installers saved for the next start (steps\Pending.ps1)
Type: filesandordirs; Name: "{app}\Pending"
Type: files; Name: "{app}\SystemUpdate_Topgrade.bat.bak"
Type: filesandordirs; Name: "{app}\Logs"
