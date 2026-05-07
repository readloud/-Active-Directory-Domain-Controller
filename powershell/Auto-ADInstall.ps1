# Auto-ADInstall.ps1
# Versi dasar: otomatis menangani restart dan melanjutkan.
# Edit variabel di bawah sesuai lingkungan Anda BEFORE running.

# ---------------- Configuration ----------------
$StateFile = "C:\AdInstallState.json"
$NewHostname = "DC01"
$InterfaceAlias = "Ethernet"          # sesuaikan (cek Get-NetAdapter)
$NewIP = "192.168.1.2"
$PrefixLength = 24
$Gateway = "192.168.1.1"
$DNS = "127.0.0.1"                    # sementara; nanti DNS service akan jalan lokal
$DomainName = "contoso.local"
$Netbios = "CONTOSO"
$DSRMPwdPlain = "P@ssw0rdDSRM"        # ganti; production: minta input secure
$AdminPwdPlain = "P@ssw0rd1"          # password untuk sample user 'alice'
# ------------------------------------------------

function Save-State($state) {
    $state | ConvertTo-Json -Depth 5 | Out-File -FilePath $StateFile -Encoding UTF8
}
function Load-State() {
    if (Test-Path $StateFile) { Get-Content $StateFile -Raw | ConvertFrom-Json } else { $null }
}
function Ensure-Dir($p) { if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p | Out-Null } }

# Initialize state
$state = Load-State()
if (-not $state) {
    $state = @{
        Step = 0
        Hostname = $NewHostname
        InterfaceAlias = $InterfaceAlias
        NewIP = $NewIP
        PrefixLength = $PrefixLength
        Gateway = $Gateway
        DNS = $DNS
        DomainName = $DomainName
        Netbios = $Netbios
        DSRMPwdPlain = $DSRMPwdPlain
        AdminPwdPlain = $AdminPwdPlain
    }
    Save-State $state
}

# Convert plaintext passwords to SecureString where needed
$SecureDSRMPwd = ConvertTo-SecureString $state.DSRMPwdPlain -AsPlainText -Force
$SecureAdminPwd = ConvertTo-SecureString $state.AdminPwdPlain -AsPlainText -Force

# Helper to pause until after restart
function Wait-For-Continuation {
    Write-Host "Script paused. After restarting and logging in as Administrator, re-run this script to continue."
    exit 0
}

# Steps
switch ($state.Step) {

    0 {
        Write-Host "Step 0: Rename computer to $($state.Hostname) and schedule restart..."
        Rename-Computer -NewName $state.Hostname -Force -ErrorAction Stop
        $state.Step = 1
        Save-State $state
        Restart-Computer -Force
        Start-Sleep -Seconds 10
    }

    1 {
        Write-Host "Step 1: Configure static IP on interface $($state.InterfaceAlias)..."
        # Wait until interface exists
        $if = Get-NetAdapter -Name $state.InterfaceAlias -ErrorAction SilentlyContinue
        if (-not $if) {
            Write-Error "Interface $($state.InterfaceAlias) not found. Update InterfaceAlias and re-run."
            exit 1
        }
        # Remove existing IP addresses on interface (optional)
        Get-NetIPAddress -InterfaceAlias $state.InterfaceAlias -ErrorAction SilentlyContinue |
            Where-Object { $_.AddressFamily -eq "IPv4" } |
            ForEach-Object { Remove-NetIPAddress -InterfaceIndex $_.InterfaceIndex -Confirm:$false -ErrorAction SilentlyContinue }

        New-NetIPAddress -InterfaceAlias $state.InterfaceAlias -IPAddress $state.NewIP -PrefixLength $state.PrefixLength -DefaultGateway $state.Gateway -ErrorAction Stop
        Set-DnsClientServerAddress -InterfaceAlias $state.InterfaceAlias -ServerAddresses $state.DNS -ErrorAction Stop

        Write-Host "IP configured. Installing AD DS and DNS roles..."
        $state.Step = 2
        Save-State $state
    }

    2 {
        # Install roles
        Install-WindowsFeature -Name AD-Domain-Services, DNS -IncludeManagementTools -ErrorAction Stop
        Write-Host "Roles installed."
        $state.Step = 3
        Save-State $state
    }

    3 {
        Write-Host "Step 3: Promote to Domain Controller (new forest $($state.DomainName))..."
        # Use Install-ADDSForest which will restart the server
        Install-ADDSForest -DomainName $state.DomainName -DomainNetbiosName $state.Netbios `
            -SafeModeAdministratorPassword $SecureDSRMPwd -InstallDNS -Force -ErrorAction Stop

        # If Install-ADDSForest returns, it may have scheduled restart; update state
        $state.Step = 4
        Save-State $state
        Start-Sleep -Seconds 10
    }

    4 {
        Write-Host "Step 4: Post-promotion tasks: create OUs, user, group, and GPO link..."
        Import-Module ActiveDirectory -ErrorAction Stop
        Import-Module GroupPolicy -ErrorAction Stop

        $domainDN = ($state.DomainName.Split('.') | ForEach-Object { "DC=$_" }) -join ','

        # Create OUs if they don't exist
        if (-not (Get-ADOrganizationalUnit -Filter "Name -eq 'Workstations'" -SearchBase $domainDN -ErrorAction SilentlyContinue)) {
            New-ADOrganizationalUnit -Name "Workstations" -Path $domainDN
        }
        if (-not (Get-ADOrganizationalUnit -Filter "Name -eq 'Users'" -SearchBase $domainDN -ErrorAction SilentlyContinue)) {
            New-ADOrganizationalUnit -Name "Users" -Path $domainDN
        }
        if (-not (Get-ADOrganizationalUnit -Filter "Name -eq 'Groups'" -SearchBase $domainDN -ErrorAction SilentlyContinue)) {
            New-ADOrganizationalUnit -Name "Groups" -Path $domainDN
        }

        # Create sample user 'alice' (if not exists)
        if (-not (Get-ADUser -Filter "SamAccountName -eq 'alice'" -ErrorAction SilentlyContinue)) {
            New-ADUser -Name "Alice Admin" -GivenName "Alice" -Surname "Admin" -SamAccountName "alice" `
                -UserPrincipalName "alice@$($state.DomainName)" -AccountPassword $SecureAdminPwd -Enabled $true
        }

        # Create group IT-Admins and add alice
        if (-not (Get-ADGroup -Filter "SamAccountName -eq 'IT-Admins'" -ErrorAction SilentlyContinue)) {
            New-ADGroup -Name "IT-Admins" -SamAccountName "IT-Admins" -GroupScope Global -GroupCategory Security
            Add-ADGroupMember -Identity "IT-Admins" -Members "alice"
        }

        # Create GPO and link to Workstations OU
        $gpoName = "Workstation-Baseline"
        if (-not (Get-GPO -Name $gpoName -ErrorAction SilentlyContinue)) {
            $g = New-GPO -Name $gpoName
        } else { $g = Get-GPO -Name $gpoName }
        $ouDN = "OU=Workstations,$domainDN"
        New-GPLink -Name $g.DisplayName -Target $ouDN -Enforced:$false -ErrorAction SilentlyContinue

        Write-Host "Post-promotion objects created."
        $state.Step = 5
        Save-State $state
    }

    5 {
        Write-Host "Step 5: Run sanity checks (dcdiag, DNS lookup)..."
        dcdiag | Out-Host
        Resolve-DnsName $env:COMPUTERNAME -ErrorAction SilentlyContinue | Out-Host
        Write-Host "AD installation flow completed."
        # Cleanup state file if desired
        # Remove-Item $StateFile -Force
        $state.Step = 99
        Save-State $state
    }

    99 {
        Write-Host "Nothing to do. AD setup already completed. Delete $StateFile to re-run from scratch."
    }

    Default {
        Write-Host "Unknown state. Inspect $StateFile"
    }
}
