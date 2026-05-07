<#
Deploy-Fileserver-And-GPOs.ps1
- Creates SMB shares and NTFS permissions on file server (remote or local).
- Creates AD group and sample user, creates/links GPOs, imports Folder Redirection and Drive Maps preferences with item-level targeting.
Requirements:
- Run as Domain Admin.
- GPMC installed where script runs (or on DC).
- WinRM enabled on file server for remote commands (if using remote).
Edit configuration below.
#>

# --------------- Configuration ----------------
$DomainFQDN      = "contoso.local"
$UsersOU         = "OU=Users,DC=contoso,DC=local"    # OU where users reside and where GPOs will be linked
$FileServerName  = "fileserver"                     # NetBIOS name or FQDN of file server
$UseRemoteFS     = $true                             # $true = run share creation remotely via WinRM; $false = run locally
$FileServerCred  = $null                             # If remote and different creds needed, set PSCredential here or leave $null to use current user
$UsersRootPath   = "C:\Shares\Users"                 # path on file server
$HomeRootPath    = "C:\Shares\Home"
$ShareUsersName  = "Users$"
$ShareHomeName   = "Home"
$GPONameFR       = "GPO-FR-Desktop"
$GPONameDM       = "GPO-DriveMaps-Home"
$FRPathTemplate  = "\\$FileServerName\Users$\%USERNAME%"
$HomePathTemplate= "\\$FileServerName\Home\%USERNAME%"
$DriveLetter     = "Z:"
$TargetGroupName = "Dept-Users"
$SampleUserSam   = "alice"
# ----------------------------------------------

# Helper: prompt for credential if needed for file server
if ($UseRemoteFS -and -not $FileServerCred) {
    Write-Host "Using current credentials for remote file server operations."
}

# ---------------- Part 1: Create shares & set NTFS perms on file server ----------------
$shareScript = {
    param($UsersRoot, $HomeRoot, $ShareUsersName, $ShareHomeName, $SampleUserSam)

    function Set-NTFSPermissions($path) {
        # Ensure directory exists
        if (-not (Test-Path $path)) { New-Item -Path $path -ItemType Directory -Force | Out-Null }
        $acl = Get-Acl $path
        $acl.SetAccessRuleProtection($true, $true) # protect, keep inherited
        # Remove explicit non-inherited rules
        $acl.Access | Where-Object { -not $_.IsInherited } | ForEach-Object { $acl.RemoveAccessRule($_) }
        $adminIdentity = "BUILTIN\Administrators"
        $ruleAdmin = New-Object System.Security.AccessControl.FileSystemAccessRule($adminIdentity, "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
        $acl.AddAccessRule($ruleAdmin)
        $ruleSys = New-Object System.Security.AccessControl.FileSystemAccessRule("NT AUTHORITY\SYSTEM", "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
        $acl.AddAccessRule($ruleSys)
        $authUsers = "NT AUTHORITY\Authenticated Users"
        $fileRights = [System.Security.AccessControl.FileSystemRights]"ReadAndExecute, ListDirectory, CreateDirectories"
        $ruleAuth = New-Object System.Security.AccessControl.FileSystemAccessRule($authUsers, $fileRights, "ContainerInherit,ObjectInherit", "None", "Allow")
        $acl.AddAccessRule($ruleAuth)
        Set-Acl -Path $path -AclObject $acl
    }

    function Create-UserFolder($root, $username) {
        $userFolder = Join-Path $root $username
        if (-not (Test-Path $userFolder)) { New-Item -Path $userFolder -ItemType Directory | Out-Null }
        # set exclusive perms for user
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false) # disable inheritance, remove inherited rules
        $ruleSys = New-Object System.Security.AccessControl.FileSystemAccessRule("NT AUTHORITY\SYSTEM","FullControl","ContainerInherit,ObjectInherit","None","Allow")
        $ruleAdmin = New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Administrators","FullControl","ContainerInherit,ObjectInherit","None","Allow")
        $ruleUser = New-Object System.Security.AccessControl.FileSystemAccessRule($username,"Modify","ContainerInherit,ObjectInherit","None","Allow")
        $acl.AddAccessRule($ruleSys); $acl.AddAccessRule($ruleAdmin); $acl.AddAccessRule($ruleUser)
        Set-Acl -Path $userFolder -AclObject $acl
        return $userFolder
    }

    # Create roots and set NTFS
    Set-NTFSPermissions -path $UsersRoot
    Set-NTFSPermissions -path $HomeRoot

    # Create SMB shares
    if (-not (Get-SmbShare -Name $ShareUsersName -ErrorAction SilentlyContinue)) {
        New-SmbShare -Name $ShareUsersName -Path $UsersRoot -FullAccess "BUILTIN\Administrators","NT AUTHORITY\SYSTEM" -ChangeAccess "Authenticated Users" -Description "Users redirected folders"
    }
    if (-not (Get-SmbShare -Name $ShareHomeName -ErrorAction SilentlyContinue)) {
        New-SmbShare -Name $ShareHomeName -Path $HomeRoot -FullAccess "BUILTIN\Administrators","NT AUTHORITY\SYSTEM" -ChangeAccess "Authenticated Users" -Description "Home drives"
    }

    # Optionally create sample user folders (username should be in DOMAIN\sam format)
    param($SampleUserSam)
    if ($SampleUserSam) {
        # Try domain-qualified name for ACL; if not resolvable, fallback to local name
        $domain = (Get-WmiObject -Class Win32_ComputerSystem).Domain
        $userIdentity = "$domain\$SampleUserSam"
        Create-UserFolder -root $UsersRoot -username $userIdentity | Out-Null
        Create-UserFolder -root $HomeRoot  -username $userIdentity | Out-Null
        Write-Output "Sample folders created for $userIdentity"
    }
    return "Shares and NTFS configured on file server."
}

if ($UseRemoteFS) {
    if ($FileServerCred) {
        $res = Invoke-Command -ComputerName $FileServerName -ScriptBlock $shareScript -ArgumentList $UsersRootPath, $HomeRootPath, $ShareUsersName, $ShareHomeName, $SampleUserSam -Credential $FileServerCred
    } else {
        $res = Invoke-Command -ComputerName $FileServerName -ScriptBlock $shareScript -ArgumentList $UsersRootPath, $HomeRootPath, $ShareUsersName, $ShareHomeName, $SampleUserSam
    }
    Write-Host $res
} else {
    & $shareScript -UsersRoot $UsersRootPath -HomeRoot $HomeRootPath -ShareUsersName $ShareUsersName -ShareHomeName $ShareHomeName -SampleUserSam $SampleUserSam
}

# ---------------- Part 2: AD/GPO tasks on domain (run locally where GPMC and AD module available) ----------------

# Load modules and GPMC COM
Import-Module ActiveDirectory -ErrorAction Stop
$gpmType = [type]::GetTypeFromProgID("GPMgmt.GPM")
if (-not $gpmType) { Write-Error "GPMC not installed or accessible on this machine. Install RSAT/GPMC or run this on a DC."; exit 1 }
$gpm = [activator]::CreateInstance($gpmType)
$gpmDomain = $gpm.GetDomain($DomainFQDN, "", $null)

# Create group if missing
if (-not (Get-ADGroup -Filter "SamAccountName -eq '$TargetGroupName'" -ErrorAction SilentlyContinue)) {
    New-ADGroup -Name $TargetGroupName -SamAccountName $TargetGroupName -GroupScope Global -GroupCategory Security -Path $UsersOU
    Write-Host "Created group $TargetGroupName"
} else { Write-Host "Group $TargetGroupName exists." }

# Create sample user if missing and add to group
if (-not (Get-ADUser -Filter "SamAccountName -eq '$SampleUserSam'" -ErrorAction SilentlyContinue)) {
    $pwd = Read-Host -Prompt "Enter password for sample user $SampleUserSam" -AsSecureString
    New-ADUser -Name "Alice Admin" -SamAccountName $SampleUserSam -UserPrincipalName "$SampleUserSam@$DomainFQDN" -AccountPassword $pwd -Enabled $true -Path $UsersOU
    Add-ADGroupMember -Identity $TargetGroupName -Members $SampleUserSam
    Write-Host "Created user $SampleUserSam and added to $TargetGroupName"
} else {
    Add-ADGroupMember -Identity $TargetGroupName -Members $SampleUserSam -ErrorAction SilentlyContinue
    Write-Host "User $SampleUserSam exists; ensured membership in $TargetGroupName"
}

# Helper: get or create GPO via GPMC
function Get-OrCreateGpo($domainObj, $gpoName) {
    $found = $domainObj.SearchGPOs($gpoName, 0)
    if ($found.Count -ge 1) { return $found.Item(1) }
    return $domainObj.CreateGPO($gpoName)
}

$gpoFR = Get-OrCreateGpo $gpmDomain $GPONameFR
$gpoDM = Get-OrCreateGpo $gpmDomain $GPONameDM

# Link GPOs to Users OU
function Link-GpoToOU($domainObj, $gpoObj, $ouDN) {
    $links = $domainObj.GetGPOLinkCollection($ouDN)
    $exists = $false
    for ($i=1; $i -le $links.Count; $i++) { if ($links.Item($i).GPO.ID -eq $gpoObj.ID) { $exists = $true; break } }
    if (-not $exists) { $links.Add($gpoObj, $null) }
}
Link-GpoToOU $gpmDomain $gpoFR $UsersOU
Link-GpoToOU $gpmDomain $gpoDM $UsersOU

# Build XML for Folder Redirection (Desktop)
$frXml = @"
<?xml version='1.0' encoding='utf-8'?>
<FolderRedirection clsid='{0C0B8A97-8A6C-4A88-9A3F-4AF2F1E78A0B}'>
  <Properties action='1' uid='{Desktop}'>
    <Target>
      <Path>$FRPathTemplate</Path>
      <TargetType>0</TargetType>
      <MoveContents>true</MoveContents>
      <GrantUserExclusiveRights>true</GrantUserExclusiveRights>
    </Target>
  </Properties>
</FolderRedirection>
"@

# Build Drive Maps XML with item-level targeting for group membership
$targetingXml = @"
<Targeting>
  <Filter>
    <And>
      <Match Name='Security Group' Property='Membership' Flags='0'>
        <Value>$TargetGroupName</Value>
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
      <Location>$HomePathTemplate</Location>
      <Reconnect>true</Reconnect>
      <Label>Home</Label>
      <UsingPersistent>true</UsingPersistent>
    </Properties2>
    $targetingXml
  </Properties>
</DriveMaps>
"@

# Function to import xml into GPO (backup/load technique)
function Import-XmlToGpo($gpoObj, $xmlContent, $subPath, $fileName) {
    $tempFile = New-TemporaryFile
    Set-Content -Path $tempFile -Value $xmlContent -Encoding UTF8

    $backupDir = Join-Path $env:TEMP ("gpoimp_"+([guid]::NewGuid().ToString()))
    New-Item -Path $backupDir -ItemType Directory -Force | Out-Null

    # Save current GPO state
    $gpoObj.Save($backupDir)

    # Ensure target subfolders
    $targetDir = Join-Path $backupDir $subPath
    New-Item -Path $targetDir -ItemType Directory -Force | Out-Null

    # Copy xml to target filename
    Copy-Item -Path $tempFile -Destination (Join-Path $targetDir $fileName) -Force

    # Load modified backup into GPO
    $gpoObj.Load($backupDir)

    Remove-Item $tempFile -Force
    Remove-Item $backupDir -Recurse -Force
}

# Import configs
Import-XmlToGpo -gpoObj $gpoFR -xmlContent $frXml -subPath "User\Folder Redirection" -fileName "Desktop.xml"
Write-Host "Imported Folder Redirection into GPO $GPONameFR"

Import-XmlToGpo -gpoObj $gpoDM -xmlContent $dmXml -subPath "User\Preferences\Drive Maps" -fileName "HomeDrive.xml"
Write-Host "Imported Drive Maps with targeting into GPO $GPONameDM"

# Optionally adjust Security Filtering: remove Authenticated Users and add target group to GPO DM
try { $gpoDM.RemoveSecurityFiltering("Authenticated Users") } catch {}
try { $gpoDM.AddSecurityFiltering($TargetGroupName) } catch {}
Write-Host "Adjusted security filtering on $GPONameDM to $TargetGroupName"

Write-Host "Deployment complete. Next steps:"
Write-Host "1) On clients: run gpupdate /force, then logoff/logon with a user who is member of $TargetGroupName (e.g., $SampleUserSam)."
Write-Host "2) Verify Desktop redirected to $FRPathTemplate and Z: mapped to $HomePathTemplate for targeted users."
Write-Host "3) Check Event Viewer (GroupPolicy, Folder Redirection) and share/NTFS permissions if issues occur."
