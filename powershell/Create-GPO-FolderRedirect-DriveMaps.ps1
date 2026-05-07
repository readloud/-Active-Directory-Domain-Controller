# Create-GPO-FolderRedirect-DriveMaps.ps1
# Requires: GroupPolicy module (installed on DCs or RSAT)
# Edit configuration below:

# ---------- Configuration ----------
$Domain = "contoso.local"
$GpoFolderRedirectName = "GPO-Folder-Redirection-Desktop"
$GpoDriveMapsName = "GPO-DriveMaps-Home"
$UsersOU = "OU=Users,DC=contoso,DC=local"        # OU to link folder redirection (per-user)
$ComputersOU = "OU=Workstations,DC=contoso,DC=local" # OU to link drive maps (user-targeted GPO should be linked to OU with users)
$FileServerName = "fileserver"
$DesktopTargetPath = "\\$FileServerName\Users$\%USERNAME%"
$HomeDrivePath = "\\$FileServerName\Home\%USERNAME%"
$DriveLetter = "Z:"
# ----------------------------------

Import-Module GroupPolicy -ErrorAction Stop
$TempDir = Join-Path $env:TEMP "GpoTemplates_$(Get-Random)"
New-Item -Path $TempDir -ItemType Directory -Force | Out-Null

function Cleanup { Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue }
try {
    # 1) Create empty GPOs
    Write-Host "Creating or getting GPO objects..."
    $gpoFR = Get-GPO -Name $GpoFolderRedirectName -ErrorAction SilentlyContinue
    if (-not $gpoFR) { $gpoFR = New-GPO -Name $GpoFolderRedirectName -Comment "Auto-created: Folder Redirection (Desktop)" }
    $gpoDM = Get-GPO -Name $GpoDriveMapsName -ErrorAction SilentlyContinue
    if (-not $gpoDM) { $gpoDM = New-GPO -Name $GpoDriveMapsName -Comment "Auto-created: Drive Maps (Home)" }

    # 2) Backup baseline GPOs to template folder (we will edit the files then import)
    $backupFR = Join-Path $TempDir "FRBackup"
    $backupDM = Join-Path $TempDir "DMBackup"
    Backup-GPO -Guid $gpoFR.Id -Path $backupFR -ErrorAction SilentlyContinue | Out-Null
    Backup-GPO -Guid $gpoDM.Id -Path $backupDM -ErrorAction SilentlyContinue | Out-Null

    # 3) Build XML for Folder Redirection (User Configuration)
    # We'll create a minimal Registry/Policy files using GPO Backup structure approach:
    $gpoFRPath = Join-Path $TempDir "FRGPO"
    New-Item -Path $gpoFRPath -ItemType Directory -Force | Out-Null
    $machinePath = Join-Path $gpoFRPath "User"
    New-Item -Path $machinePath -ItemType Directory -Force | Out-Null

    # Create the folder redirection.xml under \\User\Microsoft\Windows\Folder Redirection
    $frFolder = Join-Path $machinePath "Microsoft"
    $frFolder = Join-Path $frFolder "Windows"
    $frFolder = Join-Path $frFolder "Folder Redirection"
    New-Item -Path $frFolder -ItemType Directory -Force | Out-Null

    # Compose Desktop redirection XML (Group Policy Preferences Folder Redirection)
    $desktopXml = @"
<?xml version="1.0" encoding="utf-8"?>
<FolderRedirection clsid="{0C0B8A97-8A6C-4A88-9A3F-4AF2F1E78A0B}">
  <Properties action="1" uid="Desktop">
    <Target>
      <Path>$DesktopTargetPath</Path>
      <TargetType>4</TargetType> <!-- 4 = Redirect to a path that is a root + %USERNAME% -->
      <RootPath />
      <MoveContents>true</MoveContents>
      <GrantUserExclusiveRights>true</GrantUserExclusiveRights>
      <SettingsFlags>0</SettingsFlags>
    </Target>
  </Properties>
</FolderRedirection>
"@


    $desktopXmlPath = Join-Path $frFolder "Desktop.xml"
    $desktopXml | Out-File -FilePath $desktopXmlPath -Encoding UTF8

    # 4) Build Drive Maps preference XML under User\Preferences\Drive Maps
    $prefsPath = Join-Path $machinePath "Preferences"
    $prefsPath = Join-Path $prefsPath "Drive Maps"
    New-Item -Path $prefsPath -ItemType Directory -Force | Out-Null

    $driveXml = @"
<?xml version="1.0" encoding="utf-8"?>
<DriveMaps clsid="{7B1B26E5-1F59-4A5A-8D97-3F6C0B5C2E02}">
  <Properties action="1" uid="HomeDrive">
    <Properties2>
      <DriveLetter>$DriveLetter</DriveLetter>
      <Location>$HomeDrivePath</Location>
      <Reconnect>true</Reconnect>
      <Label>$env:USERNAME Home</Label>
      <UsingPersistent>true</UsingPersistent>
      <UsingPrefer>false</UsingPrefer>
    </Properties2>
    <Filters />
  </Properties>
</DriveMaps>
"@

    $driveXmlPath = Join-Path $prefsPath "HomeDrive.xml"
    $driveXml | Out-File -FilePath $driveXmlPath -Encoding UTF8

    # 5) Create GPO backup structure metadata files (gpt.ini & GPT folder) minimal to allow import
    # Create gpt.ini
    $gptIni = "Version=1`r`n"
    Set-Content -Path (Join-Path $gpoFRPath "gpt.ini") -Value $gptIni -Encoding ASCII
    Set-Content -Path (Join-Path $gpoDMPath = Join-Path $TempDir "DMGPO"; New-Item -Path $gpoDMPath -ItemType Directory -Force | Out-Null; Join-Path $gpoDMPath "gpt.ini") -Value $gptIni -Encoding ASCII

    # For Folder Redirection GPO import:
    # Use Import-GPO from the temp folder we constructed.
    Write-Host "Importing Folder Redirection GPO settings into $($gpoFR.DisplayName)..."
    Import-GPO -BackupGpoName (New-Guid).Guid -Path $gpoFRPath -TargetName $gpoFR.DisplayName -CreateIfNeeded -ErrorAction Stop

    # For Drive Maps, we will construct similar structure and import
    $gpoDMPathCustom = Join-Path $TempDir "DMGPO"
    New-Item -Path $gpoDMPathCustom -ItemType Directory -Force | Out-Null
    # create minimal structure for drive maps
    $dmUserPath = Join-Path $gpoDMPathCustom "User"
    $dmPrefsPath = Join-Path $dmUserPath "Preferences"
    $dmDriveMapsPath = Join-Path $dmPrefsPath "Drive Maps"
    New-Item -Path $dmDriveMapsPath -ItemType Directory -Force | Out-Null
    Copy-Item -Path $driveXmlPath -Destination (Join-Path $dmDriveMapsPath "HomeDrive.xml") -Force

    Set-Content -Path (Join-Path $gpoDMPathCustom "gpt.ini") -Value $gptIni -Encoding ASCII

    Write-Host "Importing Drive Maps GPO settings into $($gpoDM.DisplayName)..."
    Import-GPO -BackupGpoName (New-Guid).Guid -Path $gpoDMPathCustom -TargetName $gpoDM.DisplayName -CreateIfNeeded -ErrorAction Stop

    # 6) Link GPOs to OUs
    Write-Host "Linking GPOs..."
    New-GPLink -Name $gpoFR.DisplayName -Target $UsersOU -ErrorAction SilentlyContinue
    New-GPLink -Name $gpoDM.DisplayName -Target $UsersOU -ErrorAction SilentlyContinue

    Write-Host "GPO creation and linking complete."
}
catch {
    Write-Error "ERROR: $_"
}
finally {
    Cleanup
}
