# Enable-WinRM-Remote-Bulk.ps1
param(
    [string]$HostsFile = ".\hosts.txt",            # satu host per baris (hostname atau IP)
    [string]$LogDir = "C:\Logs\Enable-WinRM-Remote",
    [int]$MaxRetries = 3,
    [int]$RetryDelaySeconds = 30,
    [int]$PerHostTimeoutSeconds = 120,
    [int]$Parallelism = 10,                        # jumlah thread/parallel run
    [switch]$ConfigureFirewall = $true,
    [switch]$UseCredentialPrompt = $true,
    [string]$CredentialUser = "",                  # jika tidak pakai prompt, isi user
    [string]$CredentialPassword = "",              # jika tidak pakai prompt, isi password (kurang aman)
    [switch]$CreateScheduledTask = $false,
    [string]$TaskName = "Enable-WinRM-Remote-Periodic"
)

# --- Helpers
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

# --- Credentials
if ($UseCredentialPrompt) {
    $cred = Get-Credential -Message "Masukkan kredensial yang memiliki hak admin di host target"
} elseif ($CredentialUser -and $CredentialPassword) {
    $secure = ConvertTo-SecureString $CredentialPassword -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential ($CredentialUser, $secure)
} else {
    $cred = $null
}

# --- Read hosts
if (-not (Test-Path $HostsFile)) { throw "Hosts file tidak ditemukan: $HostsFile" }
$hosts = Get-Content -Path $HostsFile | Where-Object { $_ -and ($_ -notmatch '^\s*#') } | ForEach-Object { $_.Trim() }
if ($hosts.Count -eq 0) { throw "Tidak ada host valid di $HostsFile" }

Write-Summary "Mulai bulk WinRM enable untuk $($hosts.Count) host. Parallelism=$Parallelism MaxRetries=$MaxRetries"

# --- Per-host worker function
function Process-Host {
    param($Host)

    $max = $using:MaxRetries
    $delay = $using:RetryDelaySeconds
    $timeout = $using:PerHostTimeoutSeconds
    $cfgFw = $using:ConfigureFirewall
    $creds = $using:cred

    $attempt = 0
    $success = $false

    while (($attempt -lt $max) -and (-not $success)) {
        $attempt++
        Write-HostLog $Host "Attempt #$attempt mulai." "INFO"

        try {
            # Cek WinRM service status via CIM/WMI remote (fallback: Test-NetConnection to 5985)
            $svc = $null
            try {
                if ($creds) {
                    $svc = Invoke-Command -ComputerName $Host -Credential $creds -ScriptBlock { Get-Service -Name WinRM } -ErrorAction Stop
                } else {
                    $svc = Invoke-Command -ComputerName $Host -ScriptBlock { Get-Service -Name WinRM } -ErrorAction Stop
                }
            } catch {
                Write-HostLog $Host "Tidak dapat query service WinRM: $_" "WARN"
            }

            $serviceRunning = $false
            if ($svc) { $serviceRunning = ($svc.Status -eq 'Running') }

            # Cek port 5985 (HTTP) reachable
            $portOpen = $false
            try {
                $tn = Test-NetConnection -ComputerName $Host -Port 5985 -WarningAction SilentlyContinue
                $portOpen = $tn.TcpTestSucceeded
            } catch { }

            Write-HostLog $Host "Status awal: ServiceRunning=$serviceRunning, Port5985Open=$portOpen" "INFO"

            if ($serviceRunning -and $portOpen) {
                # Tes respons WinRM via winrm id remote
                $ok = $false
                try {
                    if ($creds) {
                        $out = Invoke-Command -ComputerName $Host -Credential $creds -ScriptBlock { & winrm id 2>&1 } -ErrorAction Stop
                    } else {
                        $out = Invoke-Command -ComputerName $Host -ScriptBlock { & winrm id 2>&1 } -ErrorAction Stop
                    }
                    if ($out -match "ProtocolVersion") { $ok = $true; Write-HostLog $Host "WinRM responsif." "INFO" }
                } catch {
                    Write-HostLog $Host "WinRM tidak responsif pada pengecekan winrm id: $_" "WARN"
                }

                if ($ok) { $success = $true; break }
                Write-HostLog $Host "Service berjalan tapi tidak responsif; akan mencoba reconfigure." "WARN"
            }

            # Jika sampai sini, kita perlu meng-enable/configure WinRM remotely
            Write-HostLog $Host "Mencoba enabling/configure WinRM via Invoke-Command..." "INFO"

            $script = {
                param($ConfigureFirewall)
                try {
                    winrm quickconfig -q | ForEach-Object { Write-Output "winrm: $_" }
                } catch {}
                try { Set-Service -Name WinRM -StartupType Automatic -ErrorAction Stop; Start-Service -Name WinRM -ErrorAction Stop } catch {}
                # pastikan listener
                try {
                    $listeners = & winrm enumerate winrm/config/listener 2>&1
                    if (-not ($listeners -match "Transport = HTTP" -or $listeners -match "Transport = HTTPS")) {
                        & winrm create winrm/config/Listener?Address=*+Transport=HTTP 2>&1
                    }
                } catch {}
                if ($ConfigureFirewall) {
                    try {
                        if (-not (Get-NetFirewallRule -DisplayName "WinRM-HTTP-Inbound" -ErrorAction SilentlyContinue)) {
                            New-NetFirewallRule -DisplayName "WinRM-HTTP-Inbound" -Direction Inbound -Protocol TCP -LocalPort 5985 -Action Allow -Profile Any | Out-Null
                        }
                        if (-not (Get-NetFirewallRule -DisplayName "WinRM-HTTPS-Inbound" -ErrorAction SilentlyContinue)) {
                            New-NetFirewallRule -DisplayName "WinRM-HTTPS-Inbound" -Direction Inbound -Protocol TCP -LocalPort 5986 -Action Allow -Profile Any | Out-Null
                        }
                    } catch {}
                }
                # Tes respons
                try {
                    $o = & winrm id 2>&1
                    if ($o -match "ProtocolVersion") { return @{ Success = $true; Detail = $o -join " | " } }
                } catch { }
                return @{ Success = $false; Detail = "No winrm id response" }
            }

            $invokeParams = @{ ComputerName = $Host; ScriptBlock = $script; ArgumentList = @($cfgFw) ; ErrorAction = 'Stop' }
            if ($creds) { $invokeParams['Credential'] = $creds }

            $res = $null
            try {
                $res = Invoke-Command @invokeParams -ErrorAction Stop -TimeoutSec $timeout
            } catch {
                Write-HostLog $Host "Invoke-Command gagal: $_" "WARN"
            }

            if ($res -and $res.Success) {
                Write-HostLog $Host "Enable/configure WinRM berhasil: $($res.Detail)" "INFO"
                $success = $true
                break
            } else {
                Write-HostLog $Host "Enable/configure WinRM tidak sukses di attempt #$attempt. Detail: $($res.Detail -join ' | ')" "WARN"
            }
        } catch {
            Write-HostLog $Host "Error tak terduga pada attempt #$attempt: $_" "ERROR"
        }

        if (-not $success -and $attempt -lt $max) {
            Write-HostLog $Host "Menunggu $delay detik sebelum retry..." "INFO"
            Start-Sleep -Seconds $delay
        }
    }

    if ($success) {
        Write-HostLog $Host "Selesai sukses pada attempt #$attempt." "INFO"
        return @{ Host = $Host; Success = $true; Attempts = $attempt }
    } else {
        Write-HostLog $Host "Gagal setelah $max attempt." "ERROR"
        return @{ Host = $Host; Success = $false; Attempts = $attempt }
    }
}

# --- Run in parallel
$results = @()
$throttle = [System.Collections.Concurrent.ConcurrentBag[object]]::new()

$scriptBlock = {
    param($h)
    Process-Host -Host $h
}

$jobs = @()
foreach ($host in $hosts) {
    $jobs += Start-Job -Name $host -ScriptBlock {
        param($h,$ps1)
        . $ps1
        Process-Host -Host $h
    } -ArgumentList $host, $MyInvocation.MyCommand.Path
    while (($jobs | Where-Object { $_.State -eq 'Running' }).Count -ge $Parallelism) { Start-Sleep -Milliseconds 500 }
}

# Wait and collect
foreach ($j in $jobs) {
    $r = Receive-Job -Job $j -Wait -AutoRemoveJob -ErrorAction SilentlyContinue
    if ($r) { $results += $r }
}

# --- Summary write
$succ = ($results | Where-Object { $_.Success }) .Count
$fail = ($results | Where-Object { -not $_.Success }) .Count
Write-Summary "Selesai. Success=$succ, Fail=$fail. Detail ditulis di $LogDir"
if ($fail -gt 0) {
    Write-Summary "Failed hosts: $(( $results | Where-Object { -not $_.Success } | ForEach-Object { $_.Host }) -join ', ')"
}

# --- Optional: create scheduled task on local controller (untested for domain-run)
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
