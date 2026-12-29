; 02 云 Windows installer (Inno Setup 6).
; Per-user install (no admin needed to install; TUN elevation is asked
; at connect time via UAC). Built in CI:
;   ISCC /DMyAppVersion=2.0.3 /DSourceDir=<Release dir> installer\02cloud.iss
; Output: installer\Output\02Cloud-<version>-windows-amd64-setup.exe

#ifndef MyAppVersion
  #define MyAppVersion "2.0.3"
#endif
#ifndef SourceDir
  #define SourceDir "..\build\windows\x64\runner\Release"
#endif

#define MyAppName "02 云"
#define MyAppExeName "02Cloud.exe"
#define MyAppPublisher "02 Cloud"
#define MyAppURL "https://02yun.top"

[Setup]
; Keep this AppId stable across versions so upgrades replace in place.
AppId={{8E4B2C1A-02C1-4D5E-9A02-000000000202}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
DefaultDirName={localappdata}\Programs\02Cloud
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=Output
OutputBaseFilename=02Cloud-{#MyAppVersion}-windows-amd64-setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
LicenseFile=..\LICENSE

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式："; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{group}\卸载 {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "启动 {#MyAppName}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; Runtime leftovers in the install dir (user data in %APPDATA%\02Cloud
; is intentionally kept so reinstall keeps the login).
Type: files; Name: "{app}\cache.db"
Type: files; Name: "{app}\*.log"

[Code]
const
  INTERNET_OPTION_REFRESH = 37;
  INTERNET_OPTION_SETTINGS_CHANGED = 39;

function InternetSetOption(hInternet: LongWord; dwOption: DWORD;
  lpBuffer: LongWord; dwBufferLength: DWORD): BOOL;
  external 'InternetSetOptionW@wininet.dll stdcall';

// Stop only our own 02Cloud.exe and any sing-box.exe running from {app}
// so we never kill another proxy client's sing-box.exe.
procedure StopAppProcesses();
var
  ResultCode: Integer;
  AppDir: String;
  PsCmd: String;
begin
  Exec('taskkill.exe', '/IM 02Cloud.exe /F', '', SW_HIDE,
       ewWaitUntilTerminated, ResultCode);
  AppDir := ExpandConstant('{app}');
  StringChangeEx(AppDir, '''', '''''', True);
  PsCmd := '-NoProfile -NonInteractive -WindowStyle Hidden -Command "' +
    '$dir = ''' + AppDir + '''; ' +
    'Get-CimInstance Win32_Process -Filter \"Name=''sing-box.exe''\" -ErrorAction SilentlyContinue | ' +
    'Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase) } | ' +
    'ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"';
  Exec('powershell.exe', PsCmd, '', SW_HIDE,
       ewWaitUntilTerminated, ResultCode);
  // Give any exiting helper/core a moment to release file handles.
  Sleep(600);
end;

// Make sure we never leave the WinINET system proxy pointing at a dead
// local core after uninstall or upgrade, and broadcast the change so
// browsers pick it up immediately.
procedure RestoreProxyIfOurs();
var
  Enabled: Cardinal;
  Server: String;
begin
  if RegQueryDWordValue(HKCU,
       'Software\Microsoft\Windows\CurrentVersion\Internet Settings',
       'ProxyEnable', Enabled) and (Enabled <> 0) and
     RegQueryStringValue(HKCU,
       'Software\Microsoft\Windows\CurrentVersion\Internet Settings',
       'ProxyServer', Server) and
     ((Server = '127.0.0.1:7890') or (Server = '127.0.0.1:17890')) then
  begin
    RegWriteDWordValue(HKCU,
      'Software\Microsoft\Windows\CurrentVersion\Internet Settings',
      'ProxyEnable', 0);
    InternetSetOption(0, INTERNET_OPTION_SETTINGS_CHANGED, 0, 0);
    InternetSetOption(0, INTERNET_OPTION_REFRESH, 0, 0);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
  begin
    StopAppProcesses();
    RestoreProxyIfOurs();
    // Remove autostart entry.
    RegDeleteValue(HKCU,
      'Software\Microsoft\Windows\CurrentVersion\Run', '02Cloud');
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  // Upgrading over a running copy: stop it so files can be replaced.
  // (User data/login in %APPDATA% is untouched.)
  if CurStep = ssInstall then
  begin
    StopAppProcesses();
    RestoreProxyIfOurs();
  end;
end;
