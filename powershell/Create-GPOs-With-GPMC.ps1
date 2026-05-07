# Create-GPOs-With-GPMC.ps1
# Uses GPMC COM interfaces to programmatically create Folder Redirection (Desktop) and Drive Maps preferences
# Requires: Run as user with GPO creation privileges; GPMC installed (on DCs or with RSAT)
# EDIT configuration below:

# ---------- Configuration ----------
$Domain = "contoso.local"
$UsersOU = "OU=Users,DC=contoso,DC=local"      # OU to link GPOs to (users)
$GPONameFR = "GPO-FR-Desktop"
$GPONameDM = "GPO-DriveMaps-Home"
$FileServer = "fileserver"
$FRPath = "\\$FileServer\Users$\%USERNAME%"    # Folder Redirection target
$HomePath = "\\$FileServer\Home\%USERNAME%"    # Home drive target
$DriveLetter = "Z:"
$TargetGroupForDrive = "Dept-Users"           # Optional: only members of this group get the drive mapping; set to $null to apply to all users
# ----------------------------------

# Helper: get GPMC COM objects
$gpmType = [type]::GetTypeFromProgID("GPMgmt.GPM")
if (-not $gpmType) { Write-Error "GPMC not available. Install GPMC/RSAT and rerun."; exit 1 }
$gpm = [activator]::CreateInstance($gpmType)

# Get domain object
$gpmDomain = $gpm.GetDomain($Domain, "", $null)
if (-not $gpmDomain) { Write-Error "Unable to get GPM domain object for $Domain"; exit 1 }

# Create or open GPOs
function Get-OrCreateGpo($domainObj, $gpoName) {
    $gpoSearch = $domainObj.SearchGPOs($gpoName, 0) # 0 = GPO_SEARCH_GPO_NAME
    if ($gpoSearch.Count -ge 1) {
        return $gpoSearch.Item(1)
    } else {
        return $domainObj.CreateGPO($gpoName)
    }
}

$gpoFR = Get-OrCreateGpo $gpmDomain $GPONameFR
$gpoDM = Get-OrCreateGpo $gpmDomain $GPONameDM

# Link GPOs to OU if not already linked
function Link-GpoToTarget($domainObj, $gpo, $target) {
    $links = $domainObj.GetGPOList()
    # Use domainObj.GetGPOLinkCollection for link management
    $linksColl = $gpmDomain.GetGPOLinkCollection($target)
    # Check if already linked
    $exists = $false
    for ($i=1; $i -le $linksColl.Count; $i++) {
        if ($linksColl.Item($i).GPO.ID -eq $gpo.ID) { $exists = $true; break }
    }
    if (-not $exists) {
        $linksColl.Add($gpo, $null)
    }
}

# Link to Users OU
Link-GpoToTarget $gpmDomain $gpoFR $UsersOU
Link-GpoToTarget $gpmDomain $gpoDM $UsersOU

# Prepare to edit GPO XML using GPO's XML backup/restore approach
# Use the GPMC COM CreateReport/Save method to inject XML preference items.
# Build XML for Folder Redirection (Desktop) using Group Policy Preferences schema
$frXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Root clsid="{1a28f334-3b6b-4f2e-8b92-6f3a8f9f3b2f}">
  <Categories>
    <Category name="Folder Redirection" />
  </Categories>
  <Documents>
    <Document name="Folder Redirection">
      <FolderRedirection clsid="{0C0B8A97-8A6C-4A88-9A3F-4AF2F1E78A0B}">
        <Properties action="1" uid="{Desktop}">
          <Target>
            <Path>$FRPath</Path>
            <TargetType>0</TargetType>
            <Options>
              <MoveContents>true</MoveContents>
              <ExclusiveRights>true</ExclusiveRights>
            </Options>
          </Target>
        </Properties>
      </FolderRedirection>
    </Document>
  </Documents>
</Root>
"@

# Build XML for Drive Maps preference
$dmXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Root clsid="{1a28f334-3b6b-4f2e-8b92-6f3a8f9f3b2f}">
  <Categories>
    <Category name="Drive Maps" />
  </Categories>
  <Documents>
    <Document name="Drive Maps">
      <DriveMaps clsid="{7B1B26E5-1F59-4A5A-8D97-3F6C0B5C2E02}">
        <Properties action="1" uid="{HomeDrive}">
          <DriveLetter>$DriveLetter</DriveLetter>
          <Location>$HomePath</Location>
          <Reconnect>true</Reconnect>
          <Label>Home</Label>
        </Properties>
      </DriveMaps>
    </Document>
  </Documents>
</Root>
"@

# Helper: import XML into GPO - use GPO's Save/Restore backup trick
function Import-XmlToGpo($gpoObj, $xmlContent, $subPath) {
    $tmp = New-TemporaryFile
    Set-Content -Path $tmp -Value $xmlContent -Encoding UTF8

    # Backup current GPO
    $backupFolder = Join-Path $env:TEMP ("GPOBackup_" + ([guid]::NewGuid().ToString()))
    New-Item -Path $backupFolder -ItemType Directory -Force | Out-Null
    $gpoObj.Save($backupFolder)   # Save current GPO to folder

    # Place our xml into proper folder structure inside backup; subPath e.g. "User\Preferences\Drive Maps"
    $targetDir = Join-Path $backupFolder $subPath
    New-Item -Path $targetDir -ItemType Directory -Force | Out-Null
    $destFile = Join-Path $targetDir ("prefs.xml")
    Copy-Item -Path $tmp -Destination $destFile -Force

    # Restore (this overwrites GPO with backup content)
    $gpoObj.Load($backupFolder)

    # Cleanup
    Remove-Item $tmp -Force
    Remove-Item $backupFolder -Recurse -Force
}

# Import XML into GPOs
# For Folder Redirection: subPath under backup would be "User\Folder Redirection"
Import-XmlToGpo -gpoObj $gpoFR -xmlContent $frXml -subPath "User\Folder Redirection"

# For Drive Maps: "User\Preferences\Drive Maps"
Import-XmlToGpo -gpoObj $gpoDM -xmlContent $dmXml -subPath "User\Preferences\Drive Maps"

# If item-level targeting required for drive map, add targeting for group membership
if ($TargetGroupForDrive) {
    # Use GPO's scripting to add item level targeting via the GPO preference XML - more complex; fallback: create WMI or Group filter
    Write-Host "Adding security filtering to GPO so only members of $TargetGroupForDrive apply (alternative to item-level targeting)."
    # Remove Authenticated Users and add group to GPO security filter
    try {
        $gpoDM.RemoveSecurityFiltering("Authenticated Users")
    } catch {}
    $gpoDM.AddSecurityFiltering($TargetGroupForDrive)
}

Write-Host "Done. GPOs created/updated and linked:"
Write-Host " - $GPONameFR linked to $UsersOU"
Write-Host " - $GPONameDM linked to $UsersOU"
