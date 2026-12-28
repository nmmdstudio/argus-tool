; ==============================================================================
; Argus — Inno Setup installer (ADR-0005)
; ------------------------------------------------------------------------------
; Installs the unpackaged WinUI 3 app (self-contained Windows App SDK) and
; registers the privileged ArgusSensorService Windows Service.
;
; Why Inno Setup over MSIX: MSIX cannot cleanly register classic Windows
; Services, and Velopack's auto-update model targets a plain install layout.
; See docs/adr/0005-windows-stack.md.
;
; Build inputs (produced on a Windows build host):
;   publish\win-x64\Argus.App\            dotnet publish src\Argus.App -r win-x64 -c Release
;   publish\win-x64\Argus.SensorService\  dotnet publish src\Argus.SensorService -r win-x64 -c Release
;
; Velopack note: `vpk pack` wraps a published build into full/delta releases
; (see windows/README.md). This script covers the classic installer path;
; Velopack releases are shipped alongside it and update in place.
; ===============================================================================

#define ArgusName "Argus"
#define ArgusVersion "0.1.0"
#define ArgusPublisher "Argus"
#define ServiceExeName "Argus.SensorService.exe"
#define ServiceName "ArgusSensorService"
#define ServiceDisplayName "Argus Sensor Service"

[Setup]
AppId={{7C1F9C6D-40B6-4E30-9B39-DFD34B35195D}
AppName={#ArgusName}
AppVersion={#ArgusVersion}
AppPublisher={#ArgusPublisher}
DefaultDirName={autopf}\{#ArgusName}
DefaultGroupName={#ArgusName}
DisableProgramGroupPage=yes
OutputDir=..\publish\installer
OutputBaseFilename=Argus-{#ArgusVersion}-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
; Uninstallers on later Windows need this to remove per-machine service registration.
UninstallDisplayName={#ArgusName}

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "service"; Description: "Install the Argus Sensor Service (privileged GPU/NPU/thermal readings)"; GroupDescription: "Components:"

[Files]
; The dashboard app (self-contained Windows App SDK, unpackaged).
Source: "..\publish\win-x64\Argus.App\*"; DestDir: "{app}\Argus.App"; Flags: recursesubdirs ignoreversion
; The privileged sensor service, only when the task is selected.
Source: "..\publish\win-x64\Argus.SensorService\*"; DestDir: "{app}\Argus.SensorService"; Flags: recursesubdirs ignoreversion; Tasks: service

[Icons]
Name: "{group}\{#ArgusName}"; Filename: "{app}\Argus.App\Argus.App.exe"
Name: "{autodesktop}\{#ArgusName}"; Filename: "{app}\Argus.App\Argus.App.exe"; Tasks: desktopicon

[Run]
; Register the service (delayed autostart: telemetry does not gate the shell).
Filename: "{sys}\sc.exe"; Parameters: "create {#ServiceName} binPath= ""{app}\Argus.SensorService\{#ServiceExeName}"" start= delayed-auto obj= LocalSystem DisplayName= ""{#ServiceDisplayName}"""; Flags: runhidden; Tasks: service
Filename: "{sys}\sc.exe"; Parameters: "description {#ServiceName} ""Read-only Argus hardware telemetry (ArgusSensorPipe) for the Argus dashboard."""; Flags: runhidden; Tasks: service
Filename: "{sys}\sc.exe"; Parameters: "failure {#ServiceName} reset= 86400 actions= restart/60000/restart/60000/restart/60000"; Flags: runhidden; Tasks: service
Filename: "{sys}\sc.exe"; Parameters: "start {#ServiceName}"; Flags: runhidden; Tasks: service
Filename: "{app}\Argus.App\Argus.App.exe"; Description: "{cm:LaunchProgram,{#ArgusName}}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
; Stop and remove the service first so the exe files are unlocked.
Filename: "{sys}\sc.exe"; Parameters: "stop {#ServiceName}"; Flags: runhidden; RunOnceId: "StopService"
Filename: "{sys}\sc.exe"; Parameters: "delete {#ServiceName}"; Flags: runhidden; RunOnceId: "DeleteService"

[UninstallDelete]
; The uninstaller leaves user data (SQLite database, TLS identity, tokens)
; alone: %LOCALAPPDATA%\Argus is user-owned and never touched by setup.

[Messages]
; Velopack updates arrive out-of-band; the classic uninstaller only removes
; the install directory, start-menu shortcuts, and the service.
