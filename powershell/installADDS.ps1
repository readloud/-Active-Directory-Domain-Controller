# Variables - edit sesuai kebutuhan
$NewHostname = "DC01"
$NewIP = "192.168.1.2"
$PrefixLength = 24
$Gateway = "192.168.1.1"
$DNS = "127.0.0.1"
$DomainName = "contoso.local"
$Netbios = "CONTOSO"
$SafeModePassword = (ConvertTo-SecureString "P@ssw0rdDSRM" -AsPlainText -Force)
$AdminPassword = (ConvertTo-SecureString "P@ssw0rd1" -AsPlainText -Force)

# 1. Rename computer
Rename-Computer -NewName $NewHostname -Force -Restart

# After restart, run the rest of the script as Administrator

# 2. Set static IP
New-NetIPAddress -InterfaceAlias "Ethernet" -IPAddress $NewIP -PrefixLength $PrefixLength -DefaultGateway $Gateway
Set-DnsClientServerAddress -InterfaceAlias "Ethernet" -ServerAddresses $DNS

# 3. Install AD DS role and DNS
Install-WindowsFeature -Name AD-Domain-Services, DNS -IncludeManagementTools

# 4. Promote to Domain Controller (new forest)
Install-ADDSForest -DomainName $DomainName -DomainNetbiosName $Netbios `
  -SafeModeAdministratorPassword $SafeModePassword -InstallDNS -Force

# Server will restart during promotion. After restart, continue.

# 5. Create OUs
Import-Module ActiveDirectory
New-ADOrganizationalUnit -Name "Workstations" -Path "DC=contoso,DC=local"
New-ADOrganizationalUnit -Name "Users" -Path "DC=contoso,DC=local"
New-ADOrganizationalUnit -Name "Groups" -Path "DC=contoso,DC=local"

# 6. Create sample user and group
New-ADUser -Name "Alice Admin" -GivenName "Alice" -Surname "Admin" -SamAccountName "alice" `
  -UserPrincipalName "alice@contoso.local" -AccountPassword $AdminPassword -Enabled $true
New-ADGroup -Name "IT-Admins" -SamAccountName "IT-Admins" -GroupScope Global -GroupCategory Security
Add-ADGroupMember -Identity "IT-Admins" -Members "alice"

# 7. Create GPO and set a simple password policy (links to domain)
Import-Module GroupPolicy
$gpo = New-GPO -Name "Workstation-Baseline" -Domain $DomainName
New-GPLink -Name $gpo.DisplayName -Target "OU=Workstations,DC=contoso,DC=local"

# Example: set minimum password length to 8 in Default Domain Policy via secedit (domain-level)
# It's safer to edit Default Domain Policy via GPMC; below is a basic example using LGPO not ideal for production.

# 8. Output basic checks
dcdiag | Out-Host
Get-Service -Name DNS | Select-Object Name, Status

