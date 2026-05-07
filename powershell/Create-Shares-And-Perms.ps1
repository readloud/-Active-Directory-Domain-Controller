# Create-Shares-And-Perms.ps1
# Creates SMB shares and sets NTFS permissions suitable for Folder Redirection and Home drives
# Run on the file server as Administrator

# ------------- Configuration -------------
$UsersRoot = "C:\Shares\Users"      # parent for redirected Desktop (\\fileserver\Users$\%USERNAME%)
$HomeRoot  = "C:\Shares\Home"       # parent for home drives (\\fileserver\Home\%USERNAME%)
$ShareUsersName = "Users$"
$ShareHomeName  = "Home"
$Domain = "CONTOSO"
$AdminGroup = "Administrators"
$SampleUserSam = "alice"            # optional: create sample folder
# ------------------------------------------

# Ensure paths
New-Item -Path $UsersRoot -ItemType Directory -Force | Out-Null
New-Item -Path $HomeRoot -ItemType Directory -Force | Out-Null

# Function to set NTFS rights
function Set-NTFSPermissions($path) {
    $acl = Get-Acl $path

    # Remove inheritance and convert to explicit (optional)
    $acl.SetAccessRuleProtection($true, $true)  # protect, preserve inherited for now

    # Clear existing explicit rules (keep inherited)
    $acl.Access | Where-Object { -not $_.IsInherited } | ForEach-Object { $acl.RemoveAccessRule($_) }

    # Administrators FullControl
    $adminIdentity = "$env:USERDOMAIN\$AdminGroup"
    $ruleAdmin = New-Object System.Security.AccessControl.FileSystemAccessRule($adminIdentity, "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
    $acl.AddAccessRule($ruleAdmin)

    # SYSTEM FullControl
    $ruleSys = New-Object System.Security.AccessControl.FileSystemAccessRule("SYSTEM", "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
    $acl.AddAccessRule($ruleSys)

    # Authenticated Users - special: CreateFolders / ListFolder / ReadAttributes / ReadExtendedAttributes / ReadPermissions / Traverse
    $authUsers = "Authenticated Users"
    $fileRights = [System.Security.AccessControl.FileSystemRights]"ReadAndExecute, ListDirectory, CreateDirectories"
    $ruleAuth = New-Object System.Security.AccessControl.FileSystemAccessRule($authUsers, $fileRights, "ContainerInherit,ObjectInherit", "None", "Allow")
    $acl.AddAccessRule($ruleAuth)

    # Apply
    Set-Acl -Path $path -AclObject $acl
}

Write-Host "Setting NTFS permissions..."
Set-NTFSPermissions -path $UsersRoot
Set-NTFSPermissions -path $HomeRoot

# Create SMB shares
Write-Host "Creating SMB shares..."
if (-not (Get-SmbShare -Name $ShareUsersName -ErrorAction SilentlyContinue)) {
    New-SmbShare -Name $ShareUsersName -Path $UsersRoot -FullAccess "$env:USERDOMAIN\$AdminGroup","SYSTEM" -ChangeAccess "Authenticated Users" -Description "Users redirected folders"
}
if (-not (Get-SmbShare -Name $ShareHomeName -ErrorAction SilentlyContinue)) {
    New-SmbShare -Name $ShareHomeName -Path $HomeRoot -FullAccess "$env:USERDOMAIN\$AdminGroup","SYSTEM" -ChangeAccess "Authenticated Users" -Description "Home drives"
}

# Optional: create sample user folder and set exclusive permissions for that folder
function Create-UserFolder($root, $username) {
    $userFolder = Join-Path $root $username
    if (-not (Test-Path $userFolder)) {
        New-Item -Path $userFolder -ItemType Directory | Out-Null
    }
    # Set NTFS: remove Authenticated Users for this folder, give user FullControl, Admins FullControl, SYSTEM FullControl
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)  # disable inheritance, remove inherited rules
    $ruleSys = New-Object System.Security.AccessControl.FileSystemAccessRule("SYSTEM","FullControl","ContainerInherit,ObjectInherit","None","Allow")
    $ruleAdmin = New-Object System.Security.AccessControl.FileSystemAccessRule("$env:USERDOMAIN\$AdminGroup","FullControl","ContainerInherit,ObjectInherit","None","Allow")
    $ruleUser = New-Object System.Security.AccessControl.FileSystemAccessRule("$env:USERDOMAIN\$username","Modify","ContainerInherit,ObjectInherit","None","Allow")
    $acl.AddAccessRule($ruleSys)
    $acl.AddAccessRule($ruleAdmin)
    $acl.AddAccessRule($ruleUser)
    Set-Acl -Path $userFolder -AclObject $acl
    return $userFolder
}

if ($SampleUserSam) {
    Write-Host "Creating sample user folder for $SampleUserSam..."
    $uf1 = Create-UserFolder -root $UsersRoot -username $SampleUserSam
    $uf2 = Create-UserFolder -root $HomeRoot -username $SampleUserSam
    Write-Host "Sample folders created: $uf1 and $uf2"
}

Write-Host "Shares created:"
Get-SmbShare | Where-Object Name -in $ShareUsersName,$ShareHomeName | Format-Table Name,Path,Description -AutoSize
Write-Host "Done. Verify share access and NTFS permissions."
