# Enable-WinRM-WithRetry.ps1
param(
    [string]$LogPath = "C:\Logs\Enable-WinRM.log",
    [int]$MaxRetries = 3,
    [int]$RetryDelaySeconds = 30,
    [int]$TimeoutSeconds = 120,
    [switch]$ConfigureFirewall = $true,
    [switch]$CreateScheduledTask = $false,   # set true untuk membuat task terjadwal pada host lokal
    [string]$TaskName = "Enable-WinRM-Periodic"
)

function Write-Log {
    param([string]$Message, [ValidateSet("INFO","WARN","ERROR")] [string]$Level = "INFO")
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $entry = "$ts [$Level] $Message"
    # Pastikan folder ada
    $dir = Split-Path -Path $LogPath -Parent
    if (-not (Test-Path $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    Add-Content -Path $LogPath -Value $entry
    Write-Output $entry
}

function Test-WinRMAvailable {
    try {
        # Cek service WinRM
        $svc = Get-Service -Name WinRM -ErrorAction Stop
        $running = $svc.Status -eq 'Running'
        # Cek listener HTTP/HTTPS
        $listeners = & winrm enumerate winrm/config/listener 2>&1
        $hasListener = ($listeners -match "Transport = HTTP") -or ($listeners -match "Transport = HTTPS")
        return @{ ServiceRunning = $running; HasListener = $hasListener }
    } catch {
        Write-Log "Gagal memeriksa WinRM: $_" "ERROR"
        return @{ ServiceRunning = $false; HasListener = $false }
    }
}

function Enable-WinRM {
    param([switch]$ConfigureFirewall)
    try {
        Write-Log "Menjalankan 'winrm quickconfig -q' untuk mengaktifkan WinRM..." "INFO"
        & winrm quickconfig -q 2>&1 | ForEach-Object { Write-Log "winrm: $_" "INFO" }

        # Set service start mode dan start service
        Set-Service -Name WinRM -StartupType Automatic -ErrorAction Stop
        Start-Service -Name WinRM -ErrorAction Stop
        Write-Log "Service WinRM diset ke Automatic dan dijalankan." "INFO"

        # Pastikan listener ada (buat listener HTTP default jika tidak ada)
        $listeners = & winrm enumerate winrm/config/listener 2>&1
        if (-not ($listeners -match "Transport = HTTP" -or $listeners -match "Transport = HTTPS")) {
            Write-Log "Tidak ada listener WinRM, membuat listener HTTP pada semua alamat." "INFO"
            & winrm create winrm/config/Listener?Address=*+Transport=HTTP 2>&1 | ForEach-Object { Write-Log "winrm create: $_" "INFO" }
        } else {
            Write-Log "Listener WinRM sudah ada." "INFO"
        }

        if ($ConfigureFirewall) {
            try {
                Write-Log "Menambahkan aturan firewall untuk WinRM (HTTP/5985 dan HTTPS/5986)..." "INFO"
                if (-not (Get-NetFirewallRule -DisplayName "WinRM-HTTP-Inbound" -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName "WinRM-HTTP-Inbound" -Direction Inbound -Protocol TCP -LocalPort 5985 -Action Allow -Profile Any | Out-Null
                }
                if (-not (Get-NetFirewallRule -DisplayName "WinRM-HTTPS-Inbound" -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName "WinRM-HTTPS-Inbound" -Direction Inbound -Protocol TCP -LocalPort 5986 -Action Allow -Profile Any | Out-Null
                }
                Write-Log "Aturan firewall dipastikan ada." "INFO"
            } catch {
                Write-Log "Gagal mengatur firewall: $_" "WARN"
            }
        }

        # Konfigurasi listeners dan service selesai
        return $true
    } catch {
        Write-Log "Gagal meng-enable WinRM: $_" "ERROR"
        return $false
    }
}

function Wait-ForWinRM {
    param([int]$TimeoutSeconds = 120)
    $sw = [diagnostics.stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        try {
            # Coba query simple WinRM untuk memastikan respons (winrm id)
            $out = & winrm id 2>&1
            if ($out -match "ProtocolVersion") {
                Write-Log "WinRM responsif: $($out -join ' | ')" "INFO"
                return $true
            }
        } catch {
            # ignore
        }
        Start-Sleep -Seconds 5
    }
    Write-Log "Timeout menunggu WinRM responsif setelah $TimeoutSeconds detik." "WARN"
    return $false
}

# --- Main logic dengan retry
$attempt = 0
$success = $false
Write-Log "Mulai prosedur cek & enable WinRM. MaxRetries=$MaxRetries, RetryDelaySeconds=$RetryDelaySeconds" "INFO"

while (($attempt -lt $MaxRetries) -and (-not $success)) {
    $attempt++
    Write-Log "Attempt #$attempt mulai." "INFO"

    $status = Test-WinRMAvailable
    Write-Log "Status awal: ServiceRunning=$($status.ServiceRunning), HasListener=$($status.HasListener)" "INFO"

    if ($status.ServiceRunning -and $status.HasListener) {
        Write-Log "WinRM sudah aktif dan memiliki listener. Memverifikasi respons..." "INFO"
        if (Wait-ForWinRM -TimeoutSeconds $TimeoutSeconds) {
            Write-Log "WinRM terverifikasi aktif pada attempt #$attempt." "INFO"
            $success = $true
            break
        } else {
            Write-Log "WinRM tidak responsif meskipun service berjalan; mencoba reconfigure." "WARN"
        }
    }

    # Coba enable/configure
    $ok = Enable-WinRM -ConfigureFirewall:$ConfigureFirewall
    if ($ok) {
        # Tunggu respons
        if (Wait-ForWinRM -TimeoutSeconds $TimeoutSeconds) {
            Write-Log "Berhasil mengaktifkan dan memverifikasi WinRM pada attempt #$attempt." "INFO"
            $success = $true
            break
        } else {
            Write-Log "Enable WinRM selesai tetapi tidak responsif." "WARN"
        }
    } else {
        Write-Log "Enable-WinRM mengembalikan failure." "ERROR"
    }

    if (-not $success -and $attempt -lt $MaxRetries) {
        Write-Log "Menunggu $RetryDelaySeconds detik sebelum retry..." "INFO"
        Start-Sleep -Seconds $RetryDelaySeconds
    }
}

if (-not $success) {
    Write-Log "Semua attempt gagal setelah $MaxRetries percobaan." "ERROR"
    exit 1
} else {
    Write-Log "Prosedur selesai sukses." "INFO"
    exit 0
}

# --- Optional: Buat Scheduled Task lokal yang menjalankan script ini secara berkala
if ($CreateScheduledTask) {
    try {
        $scriptPath = $MyInvocation.MyCommand.Path
        if (-not $scriptPath) { Throw "Tidak menemukan path script saat pembuatan Scheduled Task." }
        $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`""
        # Contoh: jalankan setiap hari jam 03:00 dan pada startup
        $trigger1 = New-ScheduledTaskTrigger -AtStartup
        $trigger2 = New-ScheduledTaskTrigger -Daily -At 03:00AM
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger1,$trigger2 -Principal $principal -Force
        Write-Log "Scheduled Task '$TaskName' dibuat untuk menjalankan script pada startup dan daily 03:00." "INFO"
    } catch {
        Write-Log "Gagal membuat Scheduled Task: $_" "WARN"
    }
}
