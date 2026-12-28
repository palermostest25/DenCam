; Inno Setup script. Build with: iscc /DVersion=1.0.0 /DSource=<publish folder> /DArch=x64 DenCamStudio.iss
#ifndef Arch
  #define Arch "x64"
#endif
[Setup]
AppId={{6C0B0D4E-6E0C-4D1B-9E0B-2F0F5E3E9C11}
AppName=DenCam Studio
AppVersion={#Version}
AppPublisher=DenCam
AppPublisherURL=https://github.com/palermostest25/DenCam
DefaultDirName={autopf}\DenCam Studio
DisableProgramGroupPage=yes
OutputBaseFilename=DenCamStudio-{#Version}-windows-{#Arch}-setup
Compression=lzma2
SolidCompression=yes
MinVersion=10.0.22000
#if Arch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
SetupIconFile=..\src\DenCam.Studio\Assets\DenCam.ico
UninstallDisplayIcon={app}\DenCamStudio.exe
; Never restart or close a running Studio by itself: it may be coordinating a recording.
CloseApplications=no
AppMutex=DenCamStudioSetupGuard
WizardStyle=modern

[Tasks]
Name: desktopicon; Description: "Create a desktop shortcut"
Name: firewall; Description: "Let cameras on private networks reach DenCam Studio (Windows Firewall)"

[Files]
Source: "{#Source}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\DenCam Studio"; Filename: "{app}\DenCamStudio.exe"
Name: "{autodesktop}\DenCam Studio"; Filename: "{app}\DenCamStudio.exe"; Tasks: desktopicon

[Run]
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""DenCam Studio"""; Flags: runhidden; Tasks: firewall
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""DenCam Studio"" dir=in action=allow program=""{app}\DenCamStudio.exe"" protocol=TCP profile=private remoteip=localsubnet"; Flags: runhidden; Tasks: firewall
Filename: "{app}\DenCamStudio.exe"; Description: "Open DenCam Studio"; Flags: postinstall nowait skipifsilent

[UninstallRun]
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""DenCam Studio"""; Flags: runhidden; RunOnceId: "firewall"
