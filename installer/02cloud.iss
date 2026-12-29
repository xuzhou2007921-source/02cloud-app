; 02 云 Windows installer (Inno Setup 6).
; Per-user install (no admin needed to install; TUN elevation is asked
; at connect time via UAC). Built in CI:
;   ISCC /DMyAppVersion=2.0.2 /DSourceDir=<Release dir> installer\02cloud.iss
; Output: installer\Output\02Cloud-<version>-windows-amd64-setup.exe

#ifndef MyAppVersion
  #define MyAppVersion "2.0.2"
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
// Stop the app/core and make sure we never leave the WinINET system
// proxy pointing at a dead local core after uninstall. The app itself
// restores the exact previous values on disconnect/quit; this is the
// last-resort guard for uninstalling while connected. An elevated TUN
// core cannot be killed from here, but it exits on its own when the
// app process dies (helper parent watch).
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
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ResultCode: Integer;
begin
  if CurUninstallStep = usUninstall then
  begin
    // Ask the app to quit via its single-instance window first is not
    // reliable from here; terminate app + unelevated core directly.
    Exec('taskkill.exe', '/IM 02Cloud.exe /F', '', SW_HIDE,
         ewWaitUntilTerminated, ResultCode);
    Exec('taskkill.exe', '/IM sing-box.exe /F', '', SW_HIDE,
         ewWaitUntilTerminated, ResultCode);
    RestoreProxyIfOurs();
    // Remove autostart entry.
    RegDeleteValue(HKCU,
      'Software\Microsoft\Windows\CurrentVersion\Run', '02Cloud');
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
begin
  // Upgrading over a running copy: stop it so files can be replaced.
  // (User data/login in %APPDATA% is untouched.)
  if CurStep = ssInstall then
  begin
    Exec('taskkill.exe', '/IM 02Cloud.exe /F', '', SW_HIDE,
         ewWaitUntilTerminated, ResultCode);
    Exec('taskkill.exe', '/IM sing-box.exe /F', '', SW_HIDE,
         ewWaitUntilTerminated, ResultCode);
    RestoreProxyIfOurs();
  end;
end;
