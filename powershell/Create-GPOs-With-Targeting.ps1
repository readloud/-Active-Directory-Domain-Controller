# Create-GPOs-With-Targeting.ps1
# Requires Domain Admin privileges and GPMC installed (on DC or RSAT)
# ---------------- Configuration ----------------
$Domain = "contoso.local"
$UsersOU = "OU=Users,DC=contoso,DC=local"
$GPONameFR = "GPO-FR-Desktop"
$GPONameDM = "GPO-DriveMaps-Home"
$FileServer = "fileserver"
$FRPath = "\\$FileServer\Users$\%USERNAME%"
$HomePath = "\\$FileServer\Home\%USERNAME%"
$DriveLetter = "Z:"
$TargetGroup = "Dept-Users"
$SampleUserSam = "alice"
# ----------------------------------------------

# Load modules / COM
$gpmType = [type]::GetTypeFromProgID("GPMgmt.GPM")
if (-not $gpmType) { Write-Error "GPMC not available. Install GPMC/RSAT and rerun."; exit 1 }
$gpm = [activator]::CreateInstance($gpmType)
$gpmDomain = $gpm.GetDomain($Domain, "", $null)
if (-not $gpmDomain) { Write-Error "Cannot access domain via GPMC"; exit 1 }

# AD module for group/user creation
Import-Module ActiveDirectory -ErrorAction Stop

# Create group if missing
if (-not (Get-ADGroup -Filter "SamAccountName -eq '$TargetGroup'" -ErrorAction SilentlyContinue)) {
    New-ADGroup -Name $TargetGroup -SamAccountName $TargetGroup -GroupScope Global -GroupCategory Security -Path $UsersOU
    Write-Host "Group $TargetGroup created."
} else { Write-Host "Group $TargetGroup exists." }

# Create sample user if missing and add to group
if (-not (Get-ADUser -Filter "SamAccountName -eq '$SampleUserSam'" -ErrorAction SilentlyContinue)) {
    $pwd = Read-Host -Prompt "Enter initial password for sample user $SampleUserSam (will be enabled)" -AsSecureString
    New-ADUser -Name "Alice Admin" -GivenName "Alice" -Surname "Admin" -SamAccountName $SampleUserSam `
        -UserPrincipalName "$SampleUserSam@$Domain" -AccountPassword $pwd -Enabled $true -Path $UsersOU
    Add-ADGroupMember -Identity $TargetGroup -Members $SampleUserSam
    Write-Host "Sample user $SampleUserSam created and added to $TargetGroup."
} else {
    # ensure membership
    Add-ADGroupMember -Identity $TargetGroup -Members $SampleUserSam -ErrorAction SilentlyContinue
    Write-Host "Sample user exists; ensured membership in $TargetGroup."
}

# Helper to get or create GPO
function Get-OrCreateGpo($domainObj, $name) {
    $found = $domainObj.SearchGPOs($name, 0)
    if ($found.Count -ge 1) { return $found.Item(1) }
    return $domainObj.CreateGPO($name)
}

$gpoFR = Get-OrCreateGpo $gpmDomain $GPONameFR
$gpoDM = Get-OrCreateGpo $gpmDomain $GPONameDM

# Link GPOs to OU
function Link-Gpo($domainObj, $gpo, $target) {
    $links = $domainObj.GetGPOLinkCollection($target)
    $exists = $false
    for ($i=1; $i -le $links.Count; $i++) { if ($links.Item($i).GPO.ID -eq $gpo.ID) { $exists = $true; break } }
    if (-not $exists) { $links.Add($gpo, $null) }
}
Link-Gpo $gpmDomain $gpoFR $UsersOU
Link-Gpo $gpmDomain $gpoDM $UsersOU

# Build Folder Redirection XML (Desktop) - Basic redirect to path
$frXml = @"
<?xml version='1.0' encoding='utf-8'?>
<FolderRedirection clsid='{0C0B8A97-8A6C-4A88-9A3F-4AF2F1E78A0B}'>
  <Properties action='1' uid='{Desktop}'>
    <Target>
      <Path>$FRPath</Path>
      <TargetType>0</TargetType>
      <MoveContents>true</MoveContents>
      <GrantUserExclusiveRights>true</GrantUserExclusiveRights>
    </Target>
  </Properties>
</FolderRedirection>
"@

# Build Drive Maps XML with item-level targeting (group membership)
# Preferences targeting XML snippet for membership:
$targetingXml = @"
<Targeting>
  <Filter>
    <And>
      <Match Name='Security Group' Property='Membership' Flags='0'>
        <Value>$TargetGroup</Value>
      </Match>
    </And>
  </Filter>
</Targeting>
"@

$dmXml = @"
<?xml version='1.0' encoding='utf-8'?>
<DriveMaps clsid='{7B1B26E5-1F59-4A5A-8D97-3F6C0B5C2E02}'>
  <Properties action='1' uid='{HomeDrive}'>
    <Properties2>
      <DriveLetter>$DriveLetter</DriveLetter>
      <Location>$HomePath</Location>
      <Reconnect>true</Reconnect>
      <Label>Home</Label>
      <UsingPersistent>true</UsingPersistent>
    </Properties2>
    $targetingXml
  </Properties>
</DriveMaps>
"@

# Function to import XML into GPO via backup/restore
function Import-XmlToGpo($gpoObj, $xmlContent, $subPath, $fileName) {
    $temp = New-TemporaryFile
    Set-Content -Path $temp -Value $xmlContent -Encoding UTF8

    $backupDir = Join-Path $env:TEMP ("gpoimp_"+([guid]::NewGuid().ToString()))
    New-Item -Path $backupDir -ItemType Directory -Force | Out-Null

    # Save existing GPO to backupDir
    $gpoObj.Save($backupDir)

    # Ensure target subfolders exist
    $targetDir = Join-Path $backupDir $subPath
    New-Item -Path $targetDir -ItemType Directory -Force | Out-Null

    # Copy xml to target location with expected filename
    Copy-Item -Path $temp -Destination (Join-Path $targetDir $fileName) -Force

    # Load backup into GPO (overwrites GPO settings with backup content)
    $gpoObj.Load($backupDir)

    Remove-Item $temp -Force
    Remove-Item $backupDir -Recurse -Force
}

# Import Folder Redirection under "User\Folder Redirection\Desktop.xml"
Import-XmlToGpo -gpoObj $gpoFR -xmlContent $frXml -subPath "User\Folder Redirection" -fileName "Desktop.xml"
Write-Host "Folder Redirection imported into $($gpoFR.DisplayName)."

# Import Drive Maps under "User\Preferences\Drive Maps\HomeDrive.xml"
Import-XmlToGpo -gpoObj $gpoDM -xmlContent $dmXml -subPath "User\Preferences\Drive Maps" -fileName "HomeDrive.xml"
Write-Host "Drive Maps (with targeting) imported into $($gpoDM.DisplayName)."

Write-Host "All done. Run gpupdate /force on clients and verify."
