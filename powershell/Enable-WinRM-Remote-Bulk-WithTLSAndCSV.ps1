# Enable-WinRM-Remote-Bulk-WithTLSAndCSV.ps1
param(
    [string]$HostsFile = ".\hosts.txt",
    [string]$LogDir = "C:\Logs\Enable-WinRM-Remote",
    [string]$CsvOutput = "C:\Logs\Enable-WinRM-Remote\results.csv",
    [int]$MaxRetries = 3,
    [int]$RetryDelaySeconds = 30,
    [int]$PerHostTimeoutSeconds = 120,
    [int]$Parallelism = 10,
    [switch]$ConfigureFirewall = $true,
    [switch]$UseCredentialPrompt = $true,
    [string]$CredentialUser = "",
    [string]$CredentialPassword = "",
    [switch]$CreateScheduledTask = $false,
    [string]$TaskName = "Enable-WinRM-Remote-Periodic",
    # TLS/HTTPS options:
    [ValidateSet("Thumbprint","Subject","FriendlyName","AutoCreateSelfSigned")] [string]$TlsSelectionMethod = "Thumbprint",
    [string]$TlsValue = "",                    # nilai sesuai method; jika AutoCreateSelfSigned maka kosongkan
    [string]$TlsCertStore = "My",              # store tempat mencari sertifikat (My = Personal)
    [string]$TlsCertStoreLocation = "LocalMachine", # LocalMachine atau CurrentUser
    [int]$TlsCertValidityDays = 365            # jika AutoCreateSelfSigned dipilih
)

function Ensure-LogDir { param($d) if (-not (Test-Path $d)) { New-Item -Path $d -ItemType Directory -Force | Out-Null } }
function Write-HostLog {
    param($Host,$Message,[ValidateSet("INFO","WARN","ERROR")] $Level="INFO")
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $entry = "$ts [$Level] $Message"
    $file = Join-Path $LogDir "$Host.log"
    Ensure-LogDir $LogDir
    Add-Content -Path $file -Value $entry
    Write-Output "$Host: $entry"
}
function Write-Summary {
    param($Message)
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $file = Join-Path $LogDir "summary.log"
    Add-Content -Path $file -Value "$ts $Message"
}

# Credentials
if ($UseCredentialPrompt) {
    $cred = Get-Credential -Message "Masukkan kredensial admin untuk host target"
} elseif ($CredentialUser -and $CredentialPassword) {
    $secure = ConvertTo-SecureString $CredentialPassword -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential ($CredentialUser, $secure)
} else { $cred = $null }

# Read hosts
if (-not (Test-Path $HostsFile)) { throw "Hosts file tidak ditemukan: $HostsFile" }
$hosts = Get-Content -Path $HostsFile | Where-Object { $_ -and ($_ -notmatch '^\s*#') } | ForEach-Object { $_.Trim() }
if ($hosts.Count -eq 0) { throw "Tidak ada host valid di $HostsFile" }

Ensure-LogDir $LogDir
Write-Summary "Mulai bulk WinRM enable for $($hosts.Count) hosts. TLSMethod=$TlsSelectionMethod Parallelism=$Parallelism"

# Helper untuk memilih/buat sertifikat pada host target (dijalankan remote)
$remoteCertScript = {
    param($Method,$Value,$Store,$StoreLocation,$ValidityDays)
    function Find-Cert {
        param($m,$v,$s,$sl)
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store($s,$sl)
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
        try {
            switch ($m) {
                "Thumbprint" { $cert = $store.Certificates | Where-Object { $_.Thumbprint -eq ($v -replace '\s','') } | Select-Object -First 1 }
                "Subject" { $cert = $store.Certificates | Where-Object { $_.Subject -match $v } | Sort-Object NotAfter -Descending | Select-Object -First 1 }
                "FriendlyName" { $cert = $store.Certificates | Where-Object { $_.FriendlyName -match $v } | Sort-Object NotAfter -Descending | Select-Object -First 1 }
                default { $cert = $null }
            }
            return $cert
        } finally { $store.Close() }
    }

    if ($Method -eq "AutoCreateSelfSigned") {
        # create self-signed cert in LocalMachine\My
        $cn = $env:COMPUTERNAME
        $cert = New-SelfSignedCertificate -DnsName $cn -CertStoreLocation "Cert:\LocalMachine\My" -NotAfter (Get-Date).AddDays($ValidityDays)
        return @{ Success = $true; Thumbprint = $cert.Thumbprint; Message = "Created self-signed cert with thumbprint $($cert.Thumbprint)" }
    } else {
        $cert = Find-Cert -m $Method -v $Value -s $Store -sl $StoreLocation
        if ($null -ne $cert) {
            return @{ Success = $true; Thumbprint = $cert.Thumbprint; Message = "Found cert thumbprint $($cert.Thumbprint)" }
        } else {
            return @{ Success = $false; Thumbprint = $null; Message = "Cert not found with method $Method and value $Value in $StoreLocation\$Store" }
        }
    }
}

# Per-host worker
function Process-Host {
    param($Host)
    $max = $using:MaxRetries; $delay = $using:RetryDelaySeconds; $timeout = $using:PerHostTimeoutSeconds
    $cfgFw = $using:ConfigureFirewall; $creds = $using:cred
    $tlsMethod = $using:TlsSelectionMethod; $tlsVal = $using:TlsValue
    $tlsStore = $using:TlsCertStore; $tlsStoreLoc = $using:TlsCertStoreLocation; $tlsDays = $using:TlsCertValidityDays

    $attempt = 0; $success = $false; $lastMsg = ""
    $hostLogPath = Join-Path $LogDir "$Host.log"

    while (($attempt -lt $max) -and (-not $success)) {
        $attempt++; Write-HostLog $Host "Attempt #$attempt mulai." "INFO"
        try {
            # Cek service & port
            $svc = $null
            try {
                if ($creds) {
                    $svc = Invoke-Command -ComputerName $Host -Credential $creds -ScriptBlock { Get-Service -Name WinRM } -ErrorAction Stop
                } else {
                    $svc = Invoke-Command -ComputerName $Host -ScriptBlock { Get-Service -Name WinRM } -ErrorAction Stop
                }
            } catch { Write-HostLog $Host "Tidak dapat query service WinRM: $_" "WARN" }

            $serviceRunning = $false
            if ($svc) { $serviceRunning = ($svc.Status -eq 'Running') }

            $portOpen = $false
            try { $tn = Test-NetConnection -ComputerName $Host -Port 5985 -WarningAction SilentlyContinue; $portOpen = $tn.TcpTestSucceeded } catch {}

            Write-HostLog $Host "Status awal: ServiceRunning=$serviceRunning, Port5985Open=$portOpen" "INFO"

            if ($serviceRunning -and $portOpen) {
                # tes winrm id remote
                $ok = $false
                try {
                    if ($creds) { $out = Invoke-Command -ComputerName $Host -Credential $creds -ScriptBlock { & winrm id 2>&1 } -ErrorAction Stop }
                    else { $out = Invoke-Command -ComputerName $Host -ScriptBlock { & winrm id 2>&1 } -ErrorAction Stop }
                    if ($out -match "ProtocolVersion") { $ok = $true; Write-HostLog $Host "WinRM responsif." "INFO" }
                } catch { Write-HostLog $Host "WinRM tidak responsif pada pengecekan winrm id: $_" "WARN" }
                if ($ok) { $success = $true; $lastMsg = "Already active and responsive"; break }
                Write-HostLog $Host "Service berjalan tapi tidak responsif; mencoba reconfigure." "WARN"
            }

            # Prepare remote script to enable WinRM and optionally bind HTTPS listener
            $script = {
                param($ConfigureFirewall,$TlsMethod,$TlsValue,$TlsStore,$TlsStoreLocation,$TlsDays)
                function Ensure-WinRM {
                    try {
                        winrm quickconfig -q | ForEach-Object { Write-Output "winrm: $_" }
                    } catch {}
                    try { Set-Service -Name WinRM -StartupType Automatic -ErrorAction Stop; Start-Service -Name WinRM -ErrorAction Stop } catch {}
                    # ensure HTTP listener exists (will keep)
                    try {
                        $listeners = & winrm enumerate winrm/config/listener 2>&1
                        if (-not ($listeners -match "Transport = HTTP" -or $listeners -match "Transport = HTTPS")) {
                            & winrm create winrm/config/Listener?Address=*+Transport=HTTP 2>&1
                        }
                    } catch {}
                }

                function Ensure-Firewall {
                    param($cfg)
                    if (-not $cfg) { return }
                    try {
                        if (-not (Get-NetFirewallRule -DisplayName "WinRM-HTTP-Inbound" -ErrorAction SilentlyContinue)) {
                            New-NetFirewallRule -DisplayName "WinRM-HTTP-Inbound" -Direction Inbound -Protocol TCP -LocalPort 5985 -Action Allow -Profile Any | Out-Null
                        }
                        if (-not (Get-NetFirewallRule -DisplayName "WinRM-HTTPS-Inbound" -ErrorAction SilentlyContinue)) {
                            New-NetFirewallRule -DisplayName "WinRM-HTTPS-Inbound" -Direction Inbound -Protocol TCP -LocalPort 5986 -Action Allow -Profile Any | Out-Null
                        }
                    } catch {}
                }

                function Ensure-HTTPSListener {
                    param($Method,$Value,$Store,$StoreLocation,$Days)
                    # find or create cert
                    $certResult = & {
                        if ($Method -eq "AutoCreateSelfSigned") {
                            $cn = $env:COMPUTERNAME
                            $cert = New-SelfSignedCertificate -DnsName $cn -CertStoreLocation "Cert:\LocalMachine\$Store" -NotAfter (Get-Date).AddDays($Days)
                            return @{ Success=$true; Thumbprint=$cert.Thumbprint; Message="Created self-signed $($cert.Thumbprint)" }
                        } else {
                            $storeObj = New-Object System.Security.Cryptography.X509Certificates.X509Store($Store,$StoreLocation)
                            $storeObj.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
                            try {
                                switch ($Method) {
                                    "Thumbprint" { $cert = $storeObj.Certificates | Where-Object { $_.Thumbprint -eq ($Value -replace '\s','') } | Select-Object -First 1 }
                                    "Subject" { $cert = $storeObj.Certificates | Where-Object { $_.Subject -match $Value } | Sort-Object NotAfter -Descending | Select-Object -First 1 }
                                    "FriendlyName" { $cert = $storeObj.Certificates | Where-Object { $_.FriendlyName -match $Value } | Sort-Object NotAfter -Descending | Select-Object -First 1 }
                                    default { $cert = $null }
                                }
                                if ($null -eq $cert) { return @{ Success=$false; Thumbprint=$null; Message="Cert not found" } }
                                return @{ Success=$true; Thumbprint=$cert.Thumbprint; Message="Found cert $($cert.Thumbprint)" }
                            } finally { $storeObj.Close() }
                        }
                    }
                    if (-not $certResult.Success) { return @{ Success=$false; Message=$certResult.Message } }

                    $thumb = $certResult.Thumbprint
                    # Check existing HTTPS listener
                    try {
                        $listeners = & winrm enumerate winrm/config/listener 2>&1
                        if ($listeners -match "Transport = HTTPS") {
                            # update existing listener to use cert if needed
                            # find listener selectors and set CertificateThumbprint
                            & winrm set winrm/config/Listener?Address=*+Transport=HTTPS @{CertificateThumbprint="$thumb"} 2>&1 | Out-Null
                        } else {
                            # create HTTPS listener bound to the cert
                            & winrm create winrm/config/Listener?Address=*+Transport=HTTPS @{Hostname="$env:COMPUTERNAME"; CertificateThumbprint="$thumb"} 2>&1 | Out-Null
                        }
                        return @{ Success=$true; Thumbprint=$thumb; Message="HTTPS listener created/updated with $thumb" }
                    } catch { return @{ Success=$false; Message="Failed to create HTTPS listener: $_" } }
                }

                # Run steps
                Ensure-WinRM
                Ensure-Firewall -cfg $ConfigureFirewall

                $httpsResult = Ensure-HTTPSListener -Method $TlsMethod -Value $TlsValue -Store $TlsStore -StoreLocation $TlsStoreLocation -Days $TlsDays
                # Test winrm id
                try {
                    $o = & winrm id 2>&1
                    $ok = ($o -match "ProtocolVersion")
                } catch { $ok = $false; $o = @("no response") }

                return @{ WinRMok = $ok; WinRMDetail = ($o -join " | "); HTTPS = $httpsResult }
            }

            $invokeParams = @{ ComputerName = $Host; ScriptBlock = $script; ArgumentList = @($cfgFw,$tlsMethod,$tlsVal,$tlsStore,$tlsStoreLoc,$tlsDays) ; ErrorAction = 'Stop' }
            if ($creds) { $invokeParams['Credential'] = $creds }

            $res = $null
            try {
                $res = Invoke-Command @invokeParams -ErrorAction Stop -TimeoutSec $timeout
            } catch {
                Write-HostLog $Host "Invoke-Command gagal: $_" "WARN"
            }

            if ($res) {
                if ($res.WinRMok) {
                    $success = $true
                    $lastMsg = "WinRM responsive; HTTPS result: $($res.HTTPS.Message)"
                    Write-HostLog $Host "Enable/configure WinRM berhasil: $lastMsg" "INFO"
                    break
                } else {
                    $lastMsg = "WinRM not responsive after config; HTTPS: $($res.HTTPS.Message)"
                    Write-HostLog $Host $lastMsg "WARN"
                }
            } else {
                $lastMsg = "No response from remote invoke"
                Write-HostLog $Host $lastMsg "WARN"
            }
        } catch {
            $lastMsg = "Exception: $_"
            Write-HostLog $Host $lastMsg "ERROR"
        }

        if (-not $success -and $attempt -lt $max) {
            Write-HostLog $Host "Menunggu $delay detik sebelum retry..." "INFO"
            Start-Sleep -Seconds $delay
        }
    }

    $timestamp = (Get-Date).ToString("s")
    $result = [PSCustomObject]@{
        Host = $Host
        Success = $success
        Attempts = $attempt
        Message = $lastMsg
        LogPath = $hostLogPath
        Timestamp = $timestamp
    }
    return $result
}

# Run parallel jobs
$jobs = @()
foreach ($host in $hosts) {
    $jobs += Start-Job -Name $host -ScriptBlock {
        param($h,$ps1)
        . $ps1
        Process-Host -Host $h
    } -ArgumentList $host, $MyInvocation.MyCommand.Path
    while (($jobs | Where-Object { $_.State -eq 'Running' }).Count -ge $Parallelism) { Start-Sleep -Milliseconds 500 }
}

$results = @()
foreach ($j in $jobs) {
    $r = Receive-Job -Job $j -Wait -AutoRemoveJob -ErrorAction SilentlyContinue
    if ($r) { $results += $r }
}

# Export CSV
Ensure-LogDir (Split-Path -Path $CsvOutput -Parent)
$results | Sort-Object -Property Host | Export-Csv -Path $CsvOutput -NoTypeInformation -Force
Write-Summary "Selesai. Results exported to $CsvOutput. Success=$(($results|Where-Object{ $_.Success }).Count), Fail=$(($results|Where-Object{ -not $_.Success }).Count)"

# Optional scheduled task creation (same as sebelumnya)
if ($CreateScheduledTask) {
    try {
        $scriptPath = $MyInvocation.MyCommand.Path
        $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`""
        $trigger1 = New-ScheduledTaskTrigger -AtStartup
        $trigger2 = New-ScheduledTaskTrigger -Daily -At 03:00AM
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger1,$trigger2 -Principal $principal -Force
        Write-Summary "Scheduled Task '$TaskName' dibuat."
    } catch {
        Write-Summary "Gagal membuat Scheduled Task: $_"
    }
}
