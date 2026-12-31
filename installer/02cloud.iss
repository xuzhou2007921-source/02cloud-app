; 02 云 Windows installer (Inno Setup 6).
; Per-user install (no admin needed to install; TUN elevation is asked
; at connect time via UAC). Built in CI:
;   ISCC /DMyAppVersion=3.0.0 /DSourceDir=<Release dir> installer\02cloud.iss
; Output: installer\Output\02Cloud-<version>-windows-amd64-setup.exe

#ifndef MyAppVersion
  #define MyAppVersion "3.0.0"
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
Filename: "{app}\{#MyAppExeName}"; Description: "启动 {#MyAppName}"; Flags: nowait postinstall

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

function GetTickCount(): DWORD;
  external 'GetTickCount@kernel32.dll stdcall';

// Quote a path as a PowerShell single-quoted string literal.
function PsSingleQuoted(const S: String): String;
var
  T: String;
begin
  T := S;
  StringChangeEx(T, '''', '''''', True);
  Result := '''' + T + '''';
end;

// Install dir with a trailing backslash, so a path-prefix match can
// never match a sibling dir such as ...\Programs\02Cloud2.
function AppDirWithSlash(): String;
var
  D: String;
begin
  D := ExpandConstant('{app}');
  if (Length(D) > 0) and (Copy(D, Length(D), 1) <> '\') then
    D := D + '\';
  Result := D;
end;

// True if a 02Cloud.exe / sing-box.exe from this install dir is still
// running. Matching is by ExecutablePath under {app} only, never by
// image name alone, so a portable copy or another proxy client's
// sing-box.exe in a different folder is left alone. The pid recorded
// in core.pid also counts when it is a live sing-box.exe whose path
// is under {app} (or unreadable, which can happen for the elevated
// TUN core); a live pid pointing at another folder is ignored, so a
// portable copy connected through the shared %APPDATA% does not block
// installing this copy.
function AppProcessesRunning(const PidFile: String): Boolean;
var
  ResultCode: Integer;
  PsCmd: String;
begin
  Result := False;
  PsCmd := '-NoProfile -NonInteractive -WindowStyle Hidden -Command "' +
    '$dir = ' + PsSingleQuoted(AppDirWithSlash()) + '; ' +
    '$hit = Get-CimInstance Win32_Process -Filter \"Name=''02Cloud.exe'' OR Name=''sing-box.exe''\" -ErrorAction SilentlyContinue | ' +
    'Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase) }; ' +
    'if ($hit) { exit 1 }; ' +
    '$pidFile = ' + PsSingleQuoted(PidFile) + '; ' +
    'if (Test-Path -LiteralPath $pidFile) { ' +
    '$t = Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue; ' +
    'if ($t) { $t = $t.Trim(); ' +
    'if ($t -match ''^\d{1,10}$'') { ' +
    '$cim = Get-CimInstance Win32_Process -Filter (''ProcessId='' + $t) -ErrorAction SilentlyContinue; ' +
    'if ($cim -and $cim.Name -eq ''sing-box.exe'' -and (-not $cim.ExecutablePath -or $cim.ExecutablePath.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase))) { exit 1 } ' +
    '} } }; ' +
    'exit 0"';
  if not Exec('powershell.exe', PsCmd, '', SW_HIDE,
       ewWaitUntilTerminated, ResultCode) then
    Log('02Cloud: could not run PowerShell process check, continuing without it')
  else if ResultCode = 1 then
    Result := True
  else if ResultCode <> 0 then
    Log('02Cloud: PowerShell process check exit code ' + IntToStr(ResultCode) +
        ', treating as not running');
end;

// Force-stop 02Cloud.exe / sing-box.exe running from this install dir
// only (path match, never image name). This installer is unelevated
// (PrivilegesRequired=lowest), so Stop-Process silently fails on the
// elevated TUN helper/core; those are stopped via core.stop in
// StopAppAndWait below, which the helper polls for itself.
procedure KillAppProcessesByPath();
var
  ResultCode: Integer;
  PsCmd: String;
begin
  PsCmd := '-NoProfile -NonInteractive -WindowStyle Hidden -Command "' +
    '$dir = ' + PsSingleQuoted(AppDirWithSlash()) + '; ' +
    'Get-CimInstance Win32_Process -Filter \"Name=''02Cloud.exe'' OR Name=''sing-box.exe''\" -ErrorAction SilentlyContinue | ' +
    'Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase) } | ' +
    'ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"';
  if not Exec('powershell.exe', PsCmd, '', SW_HIDE,
       ewWaitUntilTerminated, ResultCode) then
    Log('02Cloud: could not run PowerShell to stop app processes');
end;

// Ask a connected copy to disconnect, then wait for it to be gone.
// Returns True when no process from this install dir is left, False
// when something (typically the elevated TUN helper/core) is still
// alive after waiting; the caller then aborts instead of installing
// over locked files or uninstalling under a live tunnel.
function StopAppAndWait(): Boolean;
var
  SupportDir: String;
  StopFile: String;
  PidFile: String;
  StartTick: DWORD;
  I: Integer;
  Clear: Boolean;
begin
  SupportDir := ExpandConstant('{userappdata}\02Cloud');
  StopFile := SupportDir + '\core.stop';
  PidFile := SupportDir + '\core.pid';
  Result := False;
  if not AppProcessesRunning(PidFile) then
    // Nothing of ours running (fresh install, app closed, or only a
    // portable copy connected): do not touch core.stop, so we never
    // disconnect a copy running from another folder.
    Result := True
  else
  begin
    // The elevated helper polls for core.stop and stops the core
    // itself; an unelevated installer cannot terminate it directly.
    Log('02Cloud: app/core running from install dir, writing core.stop and waiting');
    ForceDirectories(SupportDir);
    if not SaveStringToFile(StopFile, 'stop', False) then
      Log('02Cloud: could not write core.stop, still trying path-limited stop');
    KillAppProcessesByPath();
    Clear := False;
    StartTick := GetTickCount();
    I := 0;
    while not Clear do
    begin
      // Poll for core.pid to disappear and for the processes to exit.
      // Each process check spawns PowerShell, so while core.pid still
      // exists only re-check processes every few rounds (a stale pid
      // file left by a killed system-proxy core must not make us wait
      // the full timeout); once core.pid is gone the helper has
      // finished, so confirm the processes right away.
      if (not FileExists(PidFile)) or (I mod 3 = 0) then
      begin
        if not AppProcessesRunning(PidFile) then
          Clear := True;
      end;
      if not Clear then
      begin
        if (GetTickCount() - StartTick) >= 6000 then
          break;
        Sleep(250);
        I := I + 1;
      end;
    end;
    if Clear then
    begin
      // The helper normally deletes core.stop itself; clean up the
      // GUI/system-proxy case so a stale stop file never lingers.
      DeleteFile(StopFile);
      // Give any exiting helper/core a moment to release file handles.
      Sleep(600);
    end
    else
      Log('02Cloud: app/core still running after waiting about 6 seconds');
    Result := Clear;
  end;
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

// Install gate: runs after the wizard, before any file is replaced,
// with {app} already final. Returning a message aborts the install;
// Inno shows it in a message box, except in silent mode with
// /SUPPRESSMSGBOXES (the in-app updater), where it only lands in the
// log. The updater disconnects before launching us, so reaching the
// abort in silent mode means something is stuck; aborting beats a
// half-finished install over locked files, and no box blocks the
// unattended update.
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  NeedsRestart := False;
  Result := '';
  if StopAppAndWait() then
    RestoreProxyIfOurs()
  else
  begin
    Log('02Cloud: install aborted, app/core still running, disconnect first');
    Result := '02 云还在连接中，没法继续安装。请先打开 02 云断开连接，再重新安装。';
  end;
end;

// Uninstall gate: returning False aborts before anything is removed,
// so a live tunnel is never left behind by a half-done uninstall.
// Silent uninstall only logs, it never pops a box.
function InitializeUninstall(): Boolean;
begin
  Result := StopAppAndWait();
  if not Result then
  begin
    Log('02Cloud: uninstall aborted, app/core still running, disconnect first');
    if not UninstallSilent() then
      MsgBox('02 云还在连接中，没法继续卸载。请先打开 02 云断开连接，再重新卸载。',
        mbError, MB_OK);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
  begin
    // Second sweep in case the app was relaunched after
    // InitializeUninstall; aborting is no longer possible here.
    if not StopAppAndWait() then
      Log('02Cloud: app/core still running at uninstall step, continuing best-effort');
    RestoreProxyIfOurs();
    // Remove autostart entry.
    RegDeleteValue(HKCU,
      'Software\Microsoft\Windows\CurrentVersion\Run', '02Cloud');
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  // Second sweep in case the app was relaunched after
  // PrepareToInstall; aborting is no longer possible here.
  // (User data/login in %APPDATA% is untouched.)
  if CurStep = ssInstall then
  begin
    if not StopAppAndWait() then
      Log('02Cloud: app/core still running at install step, continuing best-effort');
    RestoreProxyIfOurs();
  end;
end;
