#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif

#define AppName "Ferry"
#define AppPublisher "Ferry"
#define FirewallRuleName "Ferry Tailscale HTTPS (TCP 47820)"

[Setup]
AppId={{A60205A1-39EB-4752-802E-78D8AFC90CF0}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={localappdata}\Programs\Ferry
DefaultGroupName=Ferry
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist
OutputBaseFilename=Ferry-Setup-x64
SetupIconFile=..\icon\icon.ico
UninstallDisplayIcon={app}\Ferry.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加任务："; Flags: unchecked

[Files]
Source: "..\windows\dist\publish\win-x64\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\icon\icon.ico"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\Ferry"; Filename: "{app}\Ferry.exe"
Name: "{group}\卸载 Ferry"; Filename: "{uninstallexe}"
Name: "{autodesktop}\Ferry"; Filename: "{app}\Ferry.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "Ferry"; ValueData: """{app}\Ferry.exe"" --background"; Flags: uninsdeletevalue

[Run]
Filename: "{app}\Ferry.exe"; Description: "启动 Ferry"; Flags: nowait postinstall skipifsilent

[Code]
procedure ChangeFirewallRule(const Action: String);
var
  Parameters: String;
  ErrorCode: Integer;
  Command: String;
begin
  ErrorCode := 0;
  Command := 'advfirewall firewall ' + Action + ' rule name="' + ExpandConstant('{#FirewallRuleName}') + '"';
  if Action = 'add' then
  begin
    Parameters := Command + ' dir=in action=allow program="' + ExpandConstant('{app}\Ferry.exe') + '" enable=yes protocol=tcp localport=47820 profile=any';
  end
  else
  begin
    Parameters := Command;
  end;
  if not ShellExec('runas', ExpandConstant('{sys}\netsh.exe'), Parameters, '', SW_HIDE, ewWaitUntilTerminated, ErrorCode) then
  begin
    Log('无法请求防火墙规则权限：' + IntToStr(ErrorCode))
  end
  else if ErrorCode <> 0 then
  begin
    Log('防火墙规则命令未成功：' + IntToStr(ErrorCode))
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    ChangeFirewallRule('add');
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    ChangeFirewallRule('delete');
  end;
end;
