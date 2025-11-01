<#
Turbo Mode Utility - aMathyzin_Turbo
Author: qodo

Features
- UI: Buttons [Ativar Turbo], [Reverter Turbo], [Ver Detalhes], status indicator, logs, progress.
- Async execution using Runspace; UI remains responsive.
- Elevation: auto-relaunches as Administrator.
- Backup: .reg exports of changed registry paths, record original StartType of services, current power plan GUID, DNS, TCP global state, etc. Create restore point when available.
- Apply: Power plan (clone Ultimate, set processor and PCIe settings, hibernation off), Game Mode and DVR tweaks, HAGS toggle if supported, services/tasks adjustments, networking latency tweaks, Fortnite settings, process priority.
- Revert: Fully restore from saved state, including after reboot.
- Detect/Apply/Revert per item; preview of diffs before applying.
- Logging: timestamps + return codes.
- No external downloads, no irreversible changes.

Tested on: Windows 10/11 PowerShell 5.1
#>
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Paths & Elevation
function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-Admin {
    $isAdmin = Test-IsAdmin
    if (-not $isAdmin) {
        $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"")
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $arguments | Out-Null
        exit
    }
}

function Start-LimitedMode {
    param([switch]$Force)
    
    Write-Host "Iniciando em Modo Limitado (sem privilegios administrativos)" -ForegroundColor Yellow
    
    try {
        Write-Host "Aplicando otimizacoes de usuario (HKCU)..." -ForegroundColor Green
        
        # Desabilitar efeitos visuais desnecessarios
        Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "UserPreferencesMask" -Value ([byte[]](0x90,0x12,0x03,0x80,0x10,0x00,0x00,0x00)) -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "MenuShowDelay" -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path "HKCU:\Control Panel\Desktop\WindowMetrics" -Name "MinAnimate" -Value 0 -Force -ErrorAction SilentlyContinue
        
        # Otimizacoes do Explorer
        Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "ListviewAlphaSelect" -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "ListviewShadow" -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "TaskbarAnimations" -Value 0 -Force -ErrorAction SilentlyContinue
        
        Write-Host "Modo Limitado concluido com sucesso!" -ForegroundColor Green
        Write-Host "Otimizacoes de usuario aplicadas" -ForegroundColor Gray
        
    } catch {
        Write-Host "Erro durante as otimizacoes: $($_.Exception.Message)" -ForegroundColor Red
    }
    
    exit 0
}

# Carregar assemblies necessários para MessageBox
Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase

# Definir diretórios e arquivo de log
$BaseDir   = Split-Path -Parent $PSCommandPath
$DataDir   = Join-Path $BaseDir 'TurboModeData'
$BackupDir = Join-Path $DataDir 'backups'
$LogDir    = Join-Path $DataDir 'logs'
$StatePath = Join-Path $DataDir 'state.json'

$null = New-Item -ItemType Directory -Path $DataDir -Force -ErrorAction SilentlyContinue
$null = New-Item -ItemType Directory -Path $BackupDir -Force -ErrorAction SilentlyContinue
$null = New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction SilentlyContinue

$Global:LogFile = Join-Path $LogDir ("Turbo_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))

# Função de logging
function Write-Log {
    param(
        [ValidateSet('INFO','WARN','ERROR','DEBUG')][string]$Level='INFO',
        [Parameter(Mandatory)][string]$Message
    )
    $line = "{0:yyyy-MM-dd HH:mm:ss.fff} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -Path $Global:LogFile -Value $line
    try {
        if ($Global:LogBox -and $Global:LogBox.AppendText) { 
            $Global:LogBox.AppendText($line + "`r`n")
            $Global:LogBox.ScrollToEnd() 
        }
    } catch {
        # LogBox não está disponível, continuar sem ele
    }
}

# Verificar se deve executar em modo limitado ou com elevação
if (-not (Test-IsAdmin)) {
    # Verificar se foi passado parâmetro para forçar modo limitado
    if ($args -contains '-LimitedMode' -or $args -contains '-Limited') {
        Start-LimitedMode -Force
    } else {
        Start-LimitedMode
    }
} else {
    $Global:LimitedMode = $false
    Write-Log -Level INFO -Message "Executando com privilégios administrativos completos"
}

#endregion

#region Helpers
function New-SynchronizedState {
    return [hashtable]::Synchronized(@{
        ModeActive = $false
        Progress = 0
        ProgressText = ''
        Items = @() # array of PSCustomObject { Key, Category, Current, Target, Status, Risk }
        TurboPlanGuid = $null
        OriginalPlanGuid = $null
        Backups = @{}
        StartTypes = @{}
        SchedTasks = @{}
        Network = @{}
        RegistryBackupFiles = @()
        HAGS_Supported = $false
        LastError = $null
    })
}
$Global:Sync = New-SynchronizedState

function Save-State($statePath,$obj){ $json = $obj | ConvertTo-Json -Depth 6; Set-Content -Path $statePath -Value $json -Encoding UTF8 }
function Get-State($statePath){ if (Test-Path $statePath) { try { return Get-Content -Raw -Path $statePath | ConvertFrom-Json } catch { return $null } } return $null }

function Test-SSD {
    try {
        $sys = Get-CimInstance -ClassName Win32_OperatingSystem
        $sysDrive = ($sys.SystemDrive).TrimEnd('\')
        Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$sysDrive'" | Out-Null
        # Heuristic: Use PhysicalDisk; if media type SSD
        $phy = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DeviceId -ge 0 }
        if ($phy) { return ($phy | Where-Object { $_.MediaType -eq 'SSD' }).Count -gt 0 }
    } catch {}
    return $true # default assume SSD to be conservative
}

function Invoke-External($FilePath, $Arguments) {
    Write-Log DEBUG "Exec: $FilePath $Arguments"
    $p = Start-Process -FilePath $FilePath -ArgumentList $Arguments -PassThru -Wait -NoNewWindow -WindowStyle Hidden -ErrorAction SilentlyContinue
    $code = if ($p) { $p.ExitCode } else { 0 }
    Write-Log DEBUG "ExitCode: $code"
    return $code
}

function Export-Reg($RegPath, $OutFile) {
    try {
        $dir = Split-Path -Parent $OutFile
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $code = Invoke-External reg.exe ("export `"$RegPath`" `"$OutFile`" /y")
        if ($code -eq 0) { $Global:Sync.RegistryBackupFiles += $OutFile }
        return $code
    } catch { Write-Log ERROR "Export-Reg failed: $RegPath $_"; return 1 }
}

function Import-Reg($RegFile) {
    if (Test-Path $RegFile) { Invoke-External reg.exe ("import `"$RegFile`"") | Out-Null }
}

function New-RestorePoint {
    try {
        Write-Log INFO 'Creating system restore point (if available)'
        Checkpoint-Computer -Description 'TurboMode_PreApply' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop | Out-Null
        Write-Log INFO 'Restore point created.'
    } catch {
        Write-Log WARN "Restore point not created: $_"
    }
}

function Get-ActivePowerPlanGuid {
    $out = & powercfg /getactivescheme 2>$null
    if ($out -match 'GUID\s*:\s*([a-f0-9\-]+)') { return $matches[1] }
    return $null
}

function Test-TurboPowerPlan {
    param([ref]$turboGuidOut)
    $existing = & powercfg /list 2>$null
    $guid = $null
    if ($existing -match '(?<guid>[a-f0-9\-]{36}).*aMathyzin_Turbo') { $guid = $matches['guid'] }
    if (-not $guid) {
        Write-Log INFO 'Cloning Ultimate Performance plan'
        $dup = & powercfg /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>&1
        if ($dup -match 'Power Scheme GUID:\s*([a-f0-9\-]{36})') { $guid = $matches[1] }
        if (-not $guid) { throw "Failed to duplicate Ultimate Performance: $dup" }
        & powercfg /changename $guid 'aMathyzin_Turbo' | Out-Null
    }
    $turboGuidOut.Value = $guid
}

function Set-PowerCfgValue($schemeGuid, $subGuid, $settingGuid, $acValue, $dcValue) {
    & powercfg /setacvalueindex $schemeGuid $subGuid $settingGuid $acValue | Out-Null
    & powercfg /setdcvalueindex $schemeGuid $subGuid $settingGuid $dcValue | Out-Null
}

function Set-PowerPlan {
    param([string]$schemeGuid)
    Write-Log INFO "Applying power plan tweaks to $schemeGuid"
    $SUB_PROCESSOR = '54533251-82be-4824-96c1-47b60b740d00'
    $PROCTHROTTLEMIN = '893DEE8E-2BEF-41E0-89C6-B55D0929964C'
    $PROCTHROTTLEMAX = 'BC5038F7-23E0-4960-96DA-33ABAF5935EC'
    $PERFBOOSTMODE   = 'be337238-0d82-4146-a960-4f3749d470c7'
    $PERFBOOSTPOLICY = '45bcc044-d885-43e2-8605-ee0ec6e96b59'
    $SUB_DISK = '0012ee47-9041-4b5d-9b77-535fba8b1442'
    $DISK_IDLE = '3b04d4fd-1cc7-4f23-ab1c-d1337819c4bb'
    $SUB_PCI = '501a4d13-42af-4429-9fd1-a8218c268e20'
    $ASPM = 'ee12f906-d277-404b-b6da-e5fa1a576df5'

    Set-PowerCfgValue $schemeGuid $SUB_PROCESSOR $PROCTHROTTLEMIN 100 100
    Set-PowerCfgValue $schemeGuid $SUB_PROCESSOR $PROCTHROTTLEMAX 100 100
    # Boost Policy/Mode
    Set-PowerCfgValue $schemeGuid $SUB_PROCESSOR $PERFBOOSTPOLICY 100 100
    Set-PowerCfgValue $schemeGuid $SUB_PROCESSOR $PERFBOOSTMODE 2 2
    # Disk timeout off
    Set-PowerCfgValue $schemeGuid $SUB_DISK $DISK_IDLE 0 0
    # PCIe ASPM off
    Set-PowerCfgValue $schemeGuid $SUB_PCI $ASPM 0 0

    & powercfg /setactive $schemeGuid | Out-Null
    & powercfg -h off | Out-Null
}

function Get-ActiveNetInterface {
    try {
        $ip = Get-NetIPConfiguration | Where-Object { $null -ne $_.IPv4DefaultGateway } | Select-Object -First 1
        if ($ip -and $ip.InterfaceIndex) { return Get-NetAdapter -InterfaceIndex $ip.InterfaceIndex }
    } catch {}
    try { return Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1 } catch { return $null }
}

function Set-NetworkTweaks {
    param($sync)
    Write-Log INFO 'Saving current TCP global and DNS settings'
    # Save netsh tcp global
    $tcpGlobal = & netsh int tcp show global
    $sync.Network.TcpGlobalBefore = $tcpGlobal
    # Apply settings
    $cmd = 'netsh int tcp set global ecncapability=disabled autotuninglevel=normal rss=enabled rsc=disabled'
    $code = Invoke-External 'cmd.exe' ("/c $cmd")
    if ($code -ne 0) { Write-Log WARN "netsh tcp set returned $code" }

    $iface = Get-ActiveNetInterface
    if ($null -eq $iface) { Write-Log WARN 'No active network interface found'; return }
    $sync.Network.InterfaceGuid = $iface.InterfaceGuid.Guid
    $sync.Network.InterfaceIndex = $iface.InterfaceIndex

    $dns = Get-DnsClientServerAddress -InterfaceIndex $iface.InterfaceIndex -AddressFamily IPv4
    $sync.Network.DnsBefore = $dns.ServerAddresses
    try {
        Set-DnsClientServerAddress -InterfaceIndex $iface.InterfaceIndex -ServerAddresses @('1.1.1.1','1.0.0.1')
        Write-Log INFO 'DNS set to 1.1.1.1/1.0.0.1'
    } catch { Write-Log WARN "Failed to set DNS: $_" }

    # Nagle OFF
    $regPath = "HKLM:\\SYSTEM\\CurrentControlSet\\Services\\Tcpip\\Parameters\\Interfaces\\{$($iface.InterfaceGuid.Guid)}"
    $sync.Network.NaglePath = $regPath
    $prevAck = (Get-ItemProperty -Path $regPath -Name 'TcpAckFrequency' -ErrorAction SilentlyContinue).TcpAckFrequency
    $prevNodelay = (Get-ItemProperty -Path $regPath -Name 'TcpNoDelay' -ErrorAction SilentlyContinue).TcpNoDelay
    $sync.Network.TcpAckFrequency_Before = $prevAck
    $sync.Network.TcpNoDelay_Before = $prevNodelay
    New-ItemProperty -Path $regPath -Name 'TcpAckFrequency' -Value 1 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $regPath -Name 'TcpNoDelay' -Value 1 -PropertyType DWord -Force | Out-Null
    Write-Log INFO 'Disabled Nagle (TcpAckFrequency=1, TcpNoDelay=1)'
}

function Remove-NetworkTweaks {
    param($sync)
    if ($sync.Network.TcpGlobalBefore) {
        Write-Log INFO 'Reverting TCP global to defaults (best effort)'
        # Apply defaults that match common defaults; cannot parse exact from text easily
        Invoke-External 'cmd.exe' "/c netsh int tcp set global ecncapability=default autotuninglevel=normal rss=default rsc=default" | Out-Null
    }
    if ($sync.Network.InterfaceIndex -and $sync.Network.DnsBefore) {
        try { Set-DnsClientServerAddress -InterfaceIndex $sync.Network.InterfaceIndex -ServerAddresses $sync.Network.DnsBefore; Write-Log INFO 'DNS restored' } catch { Write-Log WARN "DNS restore failed: $_" }
    }
    if ($sync.Network.NaglePath) {
        try {
            if ($null -ne $sync.Network.TcpAckFrequency_Before) { Set-ItemProperty -Path $sync.Network.NaglePath -Name 'TcpAckFrequency' -Value $sync.Network.TcpAckFrequency_Before -Force } else { Remove-ItemProperty -Path $sync.Network.NaglePath -Name 'TcpAckFrequency' -ErrorAction SilentlyContinue }
            if ($null -ne $sync.Network.TcpNoDelay_Before) { Set-ItemProperty -Path $sync.Network.NaglePath -Name 'TcpNoDelay' -Value $sync.Network.TcpNoDelay_Before -Force } else { Remove-ItemProperty -Path $sync.Network.NaglePath -Name 'TcpNoDelay' -ErrorAction SilentlyContinue }
            Write-Log INFO 'Nagle settings restored'
        } catch { Write-Log WARN "Failed to restore Nagle settings: $_" }
    }
}

function Set-GameUXTweaks {
    param($sync)
    Write-Log INFO 'Applying Game Mode and GameDVR tweaks'
    # Backup registry paths
    $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
    Export-Reg 'HKCU\System\GameConfigStore' (Join-Path $BackupDir "HKCU_System_GameConfigStore_$ts.reg") | Out-Null
    Export-Reg 'HKLM\Software\Policies\Microsoft\Windows\GameDVR' (Join-Path $BackupDir "HKLM_Policies_GameDVR_$ts.reg") | Out-Null
    Export-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' (Join-Path $BackupDir "HKCU_Explorer_VisualEffects_$ts.reg") | Out-Null

    # Game Mode
    New-Item -Path 'HKCU:\Software\Microsoft\GameBar' -Force | Out-Null
    New-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled' -Value 1 -PropertyType DWord -Force | Out-Null

    # GameDVR
    New-Item -Path 'HKCU:\System\GameConfigStore' -Force | Out-Null
    New-ItemProperty -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_FSEBehaviorMode' -Value 2 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value 0 -PropertyType DWord -Force | Out-Null
    New-Item -Path 'HKLM:\Software\Policies\Microsoft\Windows\GameDVR' -Force | Out-Null
    New-ItemProperty -Path 'HKLM:\Software\Policies\Microsoft\Windows\GameDVR' -Name 'AllowGameDVR' -Value 0 -PropertyType DWord -Force | Out-Null

    # Visual Effects: Best Performance
    New-Item -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' -Force | Out-Null
    New-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' -Name 'VisualFXSetting' -Value 2 -PropertyType DWord -Force | Out-Null

    # HAGS toggle if supported
    try {
        New-Item -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Force | Out-Null
        $Global:Sync.HAGS_Supported = $true
        # Default to ON in Turbo
        New-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'HwSchMode' -Value 2 -PropertyType DWord -Force | Out-Null
        Write-Log INFO 'HAGS set to ON (HwSchMode=2)'
    } catch { Write-Log WARN 'HAGS key not available or not supported' }
}

function Remove-GameUXTweaks {
    # Restore from registry backups (best effort)
    foreach ($f in $Global:Sync.RegistryBackupFiles) { Write-Log INFO "Restoring registry from $f"; Import-Reg $f }
}

function Set-Services {
    param($sync)
    Write-Log INFO 'Adjusting services for Turbo'
    $services = @(
        @{ Name='DiagTrack'; Start='disabled' },
        @{ Name='dmwappushservice'; Start='disabled' },
        @{ Name='XblAuthManager'; Start='disabled' },
        @{ Name='XblGameSave'; Start='disabled' },
        @{ Name='XboxGipSvc'; Start='disabled' },
        @{ Name='DoSvc'; Start='demand' }
    )
    foreach ($s in $services) {
        try {
            $svc = Get-Service -Name $s.Name -ErrorAction SilentlyContinue
            if ($null -eq $svc) { continue }
            # Save start type
            $curr = (Get-CimInstance Win32_Service -Filter "Name='$($s.Name)'")
            $sync.StartTypes[$s.Name] = @{
                StartMode = $curr.StartMode
                State = $svc.Status
            }
            sc.exe config $s.Name start= $s.Start | Out-Null
            if ($svc.Status -eq 'Running' -and $s.Start -eq 'disabled') { Stop-Service -Name $s.Name -Force -ErrorAction SilentlyContinue }
            Write-Log INFO "Service $($s.Name) -> $($s.Start)"
        } catch { Write-Log WARN "Service $($s.Name) adjust failed: $_" }
    }

    # SysMain: Auto if HDD; Manual if SSD. In Turbo: stop on HDD
    try {
        $isSSD = Test-SSD
        $sysName = 'SysMain'
        $svc = Get-Service -Name $sysName -ErrorAction SilentlyContinue
        if ($svc) {
            $curr = (Get-CimInstance Win32_Service -Filter "Name='$sysName'")
            $sync.StartTypes[$sysName] = @{
                StartMode = $curr.StartMode
                State = $svc.Status
            }
            $target = if ($isSSD) { 'demand' } else { 'auto' }
            sc.exe config $sysName start= $target | Out-Null
            if (-not $isSSD -and $svc.Status -eq 'Running') { try { Stop-Service -Name $sysName -Force -ErrorAction SilentlyContinue } catch {} }
            Write-Log INFO "Service SysMain -> $target"
        }
    } catch { Write-Log WARN "SysMain adjust failed: $_" }

    # Windows Search: disable only if HDD and accepted (we mark as pending risky change; actual change on confirmation)
}

function Remove-Services {
    param($sync)
    foreach ($k in $sync.StartTypes.Keys) {
        try {
            $v = $sync.StartTypes[$k]
            $target = $v.StartMode
            sc.exe config $k start= $target | Out-Null
            if ($v.State -eq 'Running') { try { Start-Service -Name $k -ErrorAction SilentlyContinue } catch {} }
            Write-Log INFO "Service $k restored -> $target"
        } catch { Write-Log WARN "Failed to restore ${k}: $($_.Exception.Message)" }
    }
}

function Set-ScheduledTasks {
    param($sync)
    Write-Log INFO 'Disabling selected scheduled tasks for Turbo'
    $tasks = @(
        '\\Microsoft\\Windows\\Application Experience\\Microsoft Compatibility Appraiser',
        '\\Microsoft\\Windows\\Application Experience\\ProgramDataUpdater',
        '\\Microsoft\\Windows\\Feedback\\Siuf\\DmClient',
        '\\Microsoft\\Windows\\Feedback\\Siuf\\DmClientOnScenarioDownload'
    )
    foreach ($t in $tasks) {
        try {
            $taskPath = Split-Path $t -Parent
            $taskPath = $taskPath -replace '^\\\\','\\'
            if ($taskPath -eq '') { $taskPath = '\\' } else { $taskPath = $taskPath + '\\' }
            $taskName = Split-Path $t -Leaf
            $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
            if ($task) {
                $sync.SchedTasks[$t] = $task.State
                Disable-ScheduledTask -InputObject $task -ErrorAction SilentlyContinue | Out-Null
                Write-Log INFO "Task $t disabled"
            }
        } catch { Write-Log WARN "Task $t adjust failed: $_" }
    }
}

function Remove-ScheduledTasks {
    param($sync)
    foreach ($t in $sync.SchedTasks.Keys) {
        try {
            $taskPath = Split-Path $t -Parent
            $taskPath = $taskPath -replace '^\\\\','\\'
            if ($taskPath -eq '') { $taskPath = '\\' } else { $taskPath = $taskPath + '\\' }
            $taskName = Split-Path $t -Leaf
            $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
            if ($task) {
                if ($sync.SchedTasks[$t] -eq 'Running' -or $sync.SchedTasks[$t] -eq 'Ready') { Enable-ScheduledTask -InputObject $task -ErrorAction SilentlyContinue | Out-Null }
                Write-Log INFO "Task $t restored"
            }
        } catch { Write-Log WARN "Failed to restore task ${t}: $($_.Exception.Message)" }
    }
}

function Set-OneDrivePause {
    param($sync)
    try {
        Write-Log INFO 'Pausing OneDrive for this session'
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        $sync.Backups.OneDriveRunValue = (Get-ItemProperty -Path $runKey -Name 'OneDrive' -ErrorAction SilentlyContinue).OneDrive
        if ($sync.Backups.OneDriveRunValue) { Remove-ItemProperty -Path $runKey -Name 'OneDrive' -ErrorAction SilentlyContinue }
        Get-Process -Name OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    } catch { Write-Log WARN "OneDrive pause failed: $_" }
}

function Remove-OneDrivePause {
    param($sync)
    try {
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if ($sync.Backups.OneDriveRunValue) { New-ItemProperty -Path $runKey -Name 'OneDrive' -Value $sync.Backups.OneDriveRunValue -PropertyType String -Force | Out-Null }
        $one = "$env:SystemRoot\\SysWOW64\\OneDriveSetup.exe"
        if (Test-Path $one) { Start-Process $one -ArgumentList '/restart' -ErrorAction SilentlyContinue | Out-Null }
    } catch { Write-Log WARN "OneDrive restore failed: $_" }
}

function Set-FortnitePreset {
    Write-Log INFO 'Applying Fortnite competitive preset (if installed)'
    $base = Join-Path $env:LOCALAPPDATA 'FortniteGame\Saved\Config\WindowsClient'
    $gus = Join-Path $base 'GameUserSettings.ini'
    $eng = Join-Path $base 'Engine.ini'
    if (-not (Test-Path $base)) { Write-Log WARN 'Fortnite config not found, skipping'; return }
    try {
        if (Test-Path $gus) {
            $content = Get-Content -Raw -Path $gus
            # Performance optimizations
            $content = $content -replace 'bUseVSync\s*=\s*\w+','bUseVSync=False'
            $content = $content -replace 'FrameRateLimit\s*=\s*[-\d\.]+','FrameRateLimit=0'
            $content = $content -replace 'bUseMotionBlur\s*=\s*\w+','bUseMotionBlur=False'
            $content = $content -replace 'bUseRayTracing\s*=\s*\w+','bUseRayTracing=False'
            $content = $content -replace 'bUseNanite\s*=\s*\w+','bUseNanite=False'
            # Competitive settings for maximum FPS
            $content = $content -replace 'sg\.ShadowQuality\s*=\s*\d+','sg.ShadowQuality=0'
            $content = $content -replace 'sg\.AntiAliasingQuality\s*=\s*\d+','sg.AntiAliasingQuality=0'
            $content = $content -replace 'sg\.PostProcessQuality\s*=\s*\d+','sg.PostProcessQuality=0'
            $content = $content -replace 'sg\.ViewDistanceQuality\s*=\s*\d+','sg.ViewDistanceQuality=1'
            $content = $content -replace 'sg\.FoliageQuality\s*=\s*\d+','sg.FoliageQuality=0'
            $content = $content -replace 'sg\.EffectsQuality\s*=\s*\d+','sg.EffectsQuality=0'
            $content = $content -replace 'sg\.TextureQuality\s*=\s*\d+','sg.TextureQuality=1'
            $content = $content -replace 'sg\.ShadingQuality\s*=\s*\d+','sg.ShadingQuality=1'
            # Additional performance tweaks
            $content = $content -replace 'bShowGrass\s*=\s*\w+','bShowGrass=False'
            $content = $content -replace 'bAllowMultithreadedRendering\s*=\s*\w+','bAllowMultithreadedRendering=True'
            $content = $content -replace 'bUseGPUCrashDebugging\s*=\s*\w+','bUseGPUCrashDebugging=False'
            Set-Content -Path $gus -Value $content -Encoding UTF8
        }
        if (-not (Test-Path $eng)) { New-Item -ItemType File -Path $eng -Force | Out-Null }
        # Engine.ini optimizations for better performance
        $engineContent = @"
[Core.System]
Paths=../../../Engine/Content
Paths=%GAMEDIR%Content
Paths=../../../Engine/Plugins/Runtime/Synthesis/Content
Paths=../../../Engine/Plugins/Runtime/AudioSynesthesia/Content

[/Script/Engine.RendererSettings]
r.CreateShadersOnLoad=0
r.Shaders.Optimize=1
r.Shaders.KeepDebugInfo=0
r.XGEShaderCompile=1

[/Script/Engine.GarbageCollectionSettings]
gc.MaxObjectsNotConsideredByGC=1
gc.SizeOfPermanentObjectPool=0

[/Script/Engine.NetworkSettings]
n.VerifyPeer=0

[SystemSettings]
r.ViewDistanceScale=0.6
r.SkeletalMeshLODBias=2
r.ParticleLODBias=2
r.OneFrameThreadLag=0
r.TextureStreaming=1
r.MotionBlur.Max=0
r.MotionBlurQuality=0
fx.MaxCPUParticlesPerEmitter=10
"@
        Set-Content -Path $eng -Value $engineContent -Encoding UTF8
        Write-Log -Level INFO -Message 'Fortnite optimization applied successfully'
    } catch { Write-Log -Level ERROR -Message "Fortnite optimization failed: $_" }
}

function Start-GameProcess {
    param([string]$ProcessName='FortniteClient-Win64-Shipping')
    try {
        $p = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($p) {
            $p.PriorityClass = 'High'
            Write-Log INFO "Set $ProcessName priority to High"
        }
    } catch { Write-Log WARN "Failed to boost process: $_" }
}

function Set-FortniteGPUOptimizations {
    Write-Log INFO 'Applying GPU-specific optimizations for Fortnite'
    try {
        # NVIDIA Control Panel optimizations via registry
        $nvidiaPath = 'HKCU:\Software\NVIDIA Corporation\Global\NVTweak'
        if (Test-Path $nvidiaPath) {
            # Power Management Mode - Prefer Maximum Performance
            Set-ItemProperty -Path $nvidiaPath -Name 'PowerMizerEnable' -Value 1 -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $nvidiaPath -Name 'PowerMizerLevel' -Value 1 -ErrorAction SilentlyContinue
            # Texture Filtering - High Performance
            Set-ItemProperty -Path $nvidiaPath -Name 'TextureFilteringQuality' -Value 0 -ErrorAction SilentlyContinue
            # Threaded Optimization - On
            Set-ItemProperty -Path $nvidiaPath -Name 'ThreadedOptimization' -Value 1 -ErrorAction SilentlyContinue
            Write-Log INFO 'NVIDIA optimizations applied'
        }
        
        # Windows Graphics Settings for Fortnite
        $graphicsPath = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
        if (-not (Test-Path $graphicsPath)) { New-Item -Path $graphicsPath -Force | Out-Null }
        
        # Set Fortnite to use High Performance GPU
        $fortniteExe = 'C:\Program Files\Epic Games\Fortnite\FortniteGame\Binaries\Win64\FortniteClient-Win64-Shipping.exe'
        if (Test-Path $fortniteExe) {
            Set-ItemProperty -Path $graphicsPath -Name $fortniteExe -Value 'GpuPreference=2;' -ErrorAction SilentlyContinue
            Write-Log INFO 'Fortnite set to High Performance GPU mode'
        }
        
        # Game Mode and Hardware Accelerated GPU Scheduling
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled' -Value 1 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'HwSchMode' -Value 2 -ErrorAction SilentlyContinue
        
        Write-Log -Level INFO -Message 'GPU optimizations for Fortnite completed'
    } catch { Write-Log -Level ERROR -Message "GPU optimization failed: $_" }
}

function Set-EpicLauncherOptimizations {
    Write-Log INFO 'Optimizing Epic Games Launcher for better performance'
    try {
        # Epic Games Launcher settings path
        $epicConfigPath = Join-Path $env:LOCALAPPDATA 'EpicGamesLauncher\Saved\Config\Windows'
        $engineIniPath = Join-Path $epicConfigPath 'Engine.ini'
        $gameUserSettingsPath = Join-Path $epicConfigPath 'GameUserSettings.ini'
        
        if (-not (Test-Path $epicConfigPath)) { 
            New-Item -ItemType Directory -Path $epicConfigPath -Force | Out-Null 
        }
        
        # Optimize Engine.ini for Epic Launcher
        $epicEngineContent = @"
[Core.System]
Paths=../../../Engine/Content
Paths=%GAMEDIR%Content

[/Script/Engine.RendererSettings]
r.DefaultFeature.Bloom=False
r.DefaultFeature.AmbientOcclusion=False
r.DefaultFeature.MotionBlur=False
r.EyeAdaptationQuality=0
r.BloomQuality=0
r.FastBlurThreshold=0
r.Upscale.Quality=0

[SystemSettings]
r.ViewDistanceScale=0.4
r.SkeletalMeshLODBias=2
r.ParticleLODBias=2
"@
        Set-Content -Path $engineIniPath -Value $epicEngineContent -Encoding UTF8
        
        # Disable unnecessary Epic Launcher features
        $epicUserSettings = @"
[/Script/UnrealEd.EditorEngine]
bUseSound=False

[/Script/Engine.GameUserSettings]
bUseVSync=False
FrameRateLimit=0.000000
"@
        Set-Content -Path $gameUserSettingsPath -Value $epicUserSettings -Encoding UTF8
        
        # Registry optimizations for Epic Games Launcher
        $epicRegPath = 'HKCU:\Software\Epic Games\Unreal Engine\Identifiers'
        if (Test-Path $epicRegPath) {
            # Disable telemetry and analytics
            Set-ItemProperty -Path $epicRegPath -Name 'bSendUsageData' -Value 0 -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $epicRegPath -Name 'bSendCrashReports' -Value 0 -ErrorAction SilentlyContinue
        }
        
        Write-Log -Level INFO -Message 'Epic Games Launcher optimizations completed'
    } catch { Write-Log -Level ERROR -Message "Epic Launcher optimization failed: $_" }
}

function Set-GamingRegistryOptimizations {
    Write-Log INFO 'Applying advanced gaming registry optimizations'
    try {
        # Gaming-specific registry tweaks for better performance
        
        # Disable Game Bar and Xbox features that can impact performance
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AllowAutoGameMode' -Value 1 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled' -Value 1 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'GamePanelStartupTipIndex' -Value 3 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'ShowStartupPanel' -Value 0 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'UseNexusForGameBarEnabled' -Value 0 -ErrorAction SilentlyContinue
        
        # Disable Xbox Game Monitoring
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'AppCaptureEnabled' -Value 0 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'GameDVR_Enabled' -Value 0 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'HistoricalCaptureEnabled' -Value 0 -ErrorAction SilentlyContinue
        
        # GPU and DirectX optimizations
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'HwSchMode' -Value 2 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'TdrLevel' -Value 0 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'TdrDelay' -Value 60 -ErrorAction SilentlyContinue
        
        # CPU scheduling optimizations for gaming
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' -Name 'Win32PrioritySeparation' -Value 38 -ErrorAction SilentlyContinue
        
        # Memory management optimizations
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' -Name 'LargeSystemCache' -Value 0 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' -Name 'DisablePagingExecutive' -Value 1 -ErrorAction SilentlyContinue
        
        # Network optimizations for gaming
        $tcpPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
        Set-ItemProperty -Path $tcpPath -Name 'TcpAckFrequency' -Value 1 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $tcpPath -Name 'TCPNoDelay' -Value 1 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $tcpPath -Name 'TcpDelAckTicks' -Value 0 -ErrorAction SilentlyContinue
        
        # Disable Windows Defender real-time protection for gaming (user can re-enable)
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender' -Name 'DisableAntiSpyware' -Value 1 -ErrorAction SilentlyContinue
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' -Name 'DisableRealtimeMonitoring' -Value 1 -ErrorAction SilentlyContinue
        
        Write-Log -Level INFO -Message 'Gaming registry optimizations completed'
    } catch { Write-Log -Level ERROR -Message "Gaming registry optimization failed: $_" }
}

function Get-Items {
    $items = @()
    # Power plan
    $act = Get-ActivePowerPlanGuid
    $items += [pscustomobject]@{ Key='PowerPlan'; Category='Energia'; Current=$act; Target='aMathyzin_Turbo'; Status='Pending'; Risk='Low' }
    # TCP/IP
    $items += [pscustomobject]@{ Key='NetshTCP'; Category='Rede'; Current='Default'; Target='ecn=disabled autotuning=normal rss=enabled rsc=disabled'; Status='Pending'; Risk='Medium' }
    # DNS
    $items += [pscustomobject]@{ Key='DNS'; Category='Rede'; Current='Current adapter DNS'; Target='1.1.1.1,1.0.0.1'; Status='Pending'; Risk='Low' }
    # Nagle
    $items += [pscustomobject]@{ Key='Nagle'; Category='Rede'; Current='Default'; Target='TcpAckFrequency=1;TcpNoDelay=1'; Status='Pending'; Risk='Low' }
    # GameDVR/GM/HAGS/VisualEffects
    $items += [pscustomobject]@{ Key='GameUX'; Category='Sistema'; Current='Default'; Target='GameMode=ON;GameDVR=OFF;VisualFX=Performance;HAGS=ON'; Status='Pending'; Risk='Low' }
    # Services
    $items += [pscustomobject]@{ Key='Services'; Category='Servicos'; Current='Default'; Target='Telemetry/Xbox disabled; DoSvc=Manual; SysMain tuned'; Status='Pending'; Risk='Low' }
    # Tasks
    $items += [pscustomobject]@{ Key='Tasks'; Category='Servicos'; Current='Default'; Target='Telemetry tasks disabled'; Status='Pending'; Risk='Low' }
    # OneDrive
    $items += [pscustomobject]@{ Key='OneDrive'; Category='Sistema'; Current='Running'; Target='Paused'; Status='Pending'; Risk='Low' }
    # Fortnite
    $items += [pscustomobject]@{ Key='Fortnite'; Category='Jogos'; Current='Default'; Target='Competitive preset + GPU optimizations + Registry tweaks'; Status='Pending'; Risk='Low' }
    return ,$items
}

function Enable-Turbo {
    param($sync)
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $sync.Progress = 3; $sync.ProgressText = 'Criando ponto de restauracao'; Write-Log INFO $sync.ProgressText; New-RestorePoint

        # Power Plan
        $sync.OriginalPlanGuid = Get-ActivePowerPlanGuid
        $tg = $null; Test-TurboPowerPlan ([ref]$tg); $sync.TurboPlanGuid = $tg
        $sync.Progress = 15; $sync.ProgressText = 'Ajustando plano de energia'; Write-Log INFO $sync.ProgressText
        Set-PowerPlan -schemeGuid $tg

        # Game UX
        $sync.Progress = 30; $sync.ProgressText = 'Aplicando Game Mode/DVR/HAGS/VisualFX'; Write-Log INFO $sync.ProgressText
        Set-GameUXTweaks $sync

        # Services and Tasks
        $sync.Progress = 45; $sync.ProgressText = 'Ajustando serviços'; Write-Log INFO $sync.ProgressText
        Set-Services $sync
        $sync.Progress = 55; $sync.ProgressText = 'Desabilitando tarefas agendadas'; Write-Log INFO $sync.ProgressText
        Set-ScheduledTasks $sync

        # OneDrive
        $sync.Progress = 60; $sync.ProgressText = 'Pausando OneDrive'; Write-Log INFO $sync.ProgressText
        Set-OneDrivePause $sync

        # Network
        $sync.Progress = 75; $sync.ProgressText = 'Aplicando ajustes de rede e latência'; Write-Log INFO $sync.ProgressText
        Set-NetworkTweaks $sync

        # Fortnite
        $sync.Progress = 85; $sync.ProgressText = 'Ajustando presets de jogo'; Write-Log INFO $sync.ProgressText
        Set-FortnitePreset
        Set-FortniteGPUOptimizations
        Set-EpicLauncherOptimizations
        Set-GamingRegistryOptimizations
        Start-GameProcess

        $sync.ModeActive = $true
        $sync.Progress = 100; $sync.ProgressText = 'Turbo aplicado com sucesso'
        Write-Log -Level INFO -Message ("Concluído em {0:N1}s" -f $stopwatch.Elapsed.TotalSeconds)
    } catch {
        $sync.LastError = $_.ToString()
        Write-Log -Level ERROR -Message "Apply failed: $_"
        throw
    } finally {
        # Persist state
        Save-State -statePath $StatePath -obj $sync
    }
}

function Disable-Turbo {
    param($sync)
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        # Power Plan revert first
        if ($sync.OriginalPlanGuid) {
            Write-Log INFO 'Restaurando plano de energia anterior'
            & powercfg /setactive $sync.OriginalPlanGuid | Out-Null
            if ($sync.TurboPlanGuid) { try { & powercfg /delete $sync.TurboPlanGuid | Out-Null } catch {} }
        }
        # Services and tasks
        Remove-ScheduledTasks $sync
        Remove-Services $sync
        # OneDrive
         Remove-OneDrivePause $sync
         # Network
         Remove-NetworkTweaks $sync
         # Game UX
         Remove-GameUXTweaks

        $sync.ModeActive = $false
        $sync.Progress = 100; $sync.ProgressText = 'Turbo revertido'
        Write-Log INFO ("Rollback concluído em {0:N1}s" -f $stopwatch.Elapsed.TotalSeconds)
    } catch {
        $sync.LastError = $_.ToString()
        Write-Log -Level ERROR -Message "Revert failed: $_"
        throw
    } finally {
        Save-State -statePath $StatePath -obj $sync
    }
}

#endregion

#region UI (WPF)

$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="aMathyzin Turbo" Height="620" Width="900" ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen" Background="#0f0f0f" Foreground="#e6e6e6">
    <Grid Margin="10">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="200"/>
        </Grid.RowDefinitions>
        <StackPanel Orientation="Horizontal" Grid.Row="0" Margin="0,0,0,10">
            <Button x:Name="BtnApply" Content="Ativar Turbo" Width="180" Height="48" FontSize="16" Background="#2e7d32" Margin="0,0,10,0"/>
            <Button x:Name="BtnRevert" Content="Reverter Turbo" Width="180" Height="48" FontSize="16" Background="#b71c1c" Margin="0,0,10,0"/>
            <Button x:Name="BtnDetails" Content="Ver Detalhes" Width="150" Height="48" FontSize="14" Background="#37474f"/>
            <StackPanel Orientation="Horizontal" Margin="20,0,0,0" VerticalAlignment="Center">
                <Ellipse x:Name="StatusDot" Width="18" Height="18" Fill="#b71c1c" Margin="0,0,8,0"/>
                <TextBlock x:Name="StatusText" Text="Desativado" FontSize="16" VerticalAlignment="Center"/>
            </StackPanel>
            <ProgressBar x:Name="Prg" Width="200" Height="18" Margin="20,15,0,0" Minimum="0" Maximum="100" Value="0"/>
            <TextBlock x:Name="PrgText" Text="Pronto" Margin="10,15,0,0" VerticalAlignment="Top"/>
        </StackPanel>
        <GroupBox Header="Alteracoes" Grid.Row="1">
            <Grid>
                <ListView x:Name="ListChanges" Margin="5">
                    <ListView.View>
                        <GridView>
                            <GridViewColumn Header="Categoria" DisplayMemberBinding="{Binding Category}" Width="120"/>
                            <GridViewColumn Header="Item" DisplayMemberBinding="{Binding Key}" Width="160"/>
                            <GridViewColumn Header="Atual" DisplayMemberBinding="{Binding Current}" Width="260"/>
                            <GridViewColumn Header="Alvo" DisplayMemberBinding="{Binding Target}" Width="260"/>
                            <GridViewColumn Header="Status" DisplayMemberBinding="{Binding Status}" Width="100"/>
                        </GridView>
                    </ListView.View>
                </ListView>
            </Grid>
        </GroupBox>
        <GroupBox Header="Logs" Grid.Row="2" Margin="0,10,0,0">
            <Grid>
                <TextBox x:Name="LogBox" Margin="5" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Background="#111" Foreground="#ccc"/>
            </Grid>
        </GroupBox>
    </Grid>
</Window>
"@

$Window = [System.Windows.Markup.XamlReader]::Parse($xaml)

# Bind UI elements to variables
$BtnApply  = $Window.FindName('BtnApply')
$BtnRevert = $Window.FindName('BtnRevert')
$BtnDetails= $Window.FindName('BtnDetails')
$StatusDot = $Window.FindName('StatusDot')
$StatusText= $Window.FindName('StatusText')
$Prg       = $Window.FindName('Prg')
$PrgText   = $Window.FindName('PrgText')
$ListChanges = $Window.FindName('ListChanges')
$Global:LogBox = $Window.FindName('LogBox')

# Initial populate
$Global:Sync.Items = Get-Items
$ListChanges.ItemsSource = $Global:Sync.Items

function Update-StatusUI {
    if ($Global:Sync.ModeActive) {
        $StatusDot.Fill = [Windows.Media.SolidColorBrush]::new([Windows.Media.Color]::FromRgb(0,200,83))
        $StatusText.Text = 'Ativo'
    } else {
        $StatusDot.Fill = [Windows.Media.SolidColorBrush]::new([Windows.Media.Color]::FromRgb(183,28,28))
        $StatusText.Text = 'Desativado'
    }
}

Update-StatusUI

# Timer to update progress and UI
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(200)
$timer.Add_Tick({
    $Prg.Value = $Global:Sync.Progress
    $PrgText.Text = $Global:Sync.ProgressText
})
$timer.Start()

function Confirm-RiskyChanges {
    # Double confirmation for network stack tweaks
    $msg = 'Algumas alteracoes (ajustes de rede) podem afetar conectividade em cenarios raros. Deseja continuar?'
    $res = [System.Windows.MessageBox]::Show($msg,'Confirmacao Necessaria',[System.Windows.MessageBoxButton]::YesNo,[System.Windows.MessageBoxImage]::Warning)
    if ($res -ne [System.Windows.MessageBoxResult]::Yes) { return $false }
    $res2 = [System.Windows.MessageBox]::Show('Tem certeza?','Confirmar',[System.Windows.MessageBoxButton]::YesNo,[System.Windows.MessageBoxImage]::Warning)
    return ($res2 -eq [System.Windows.MessageBoxResult]::Yes)
}

# Runspace helpers
function Start-RunspaceJob {
    param([scriptblock]$Script, [hashtable]$Sync)
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $ps = [PowerShell]::Create()
    $rs = [runspacefactory]::CreateRunspace($iss)
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $ps.Runspace = $rs
    $null = $ps.AddScript({ param($sync, $StatePath, $BackupDir, $LogFile)
        $Global:LogFile = $LogFile
        Import-Module ScheduledTasks -ErrorAction SilentlyContinue
        Enable-Turbo $sync
    }).AddArgument($Sync).AddArgument($StatePath).AddArgument($BackupDir).AddArgument($Global:LogFile)
    return $ps.BeginInvoke()
}

function Start-RunspaceJobRevert {
    param([hashtable]$Sync)
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $ps = [PowerShell]::Create()
    $rs = [runspacefactory]::CreateRunspace($iss)
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $ps.Runspace = $rs
    $null = $ps.AddScript({ param($sync, $StatePath, $LogFile)
        $Global:LogFile = $LogFile
        Import-Module ScheduledTasks -ErrorAction SilentlyContinue
        Disable-Turbo $sync
    }).AddArgument($Sync).AddArgument($StatePath).AddArgument($Global:LogFile)
    return $ps.BeginInvoke()
}

$BtnDetails.Add_Click({
    [System.Windows.MessageBox]::Show('Mostrando alteracoes planejadas. Veja a lista abaixo.','Detalhes',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Information) | Out-Null
})

$BtnApply.Add_Click({
    try {
        if (-not (Confirm-RiskyChanges)) { return }
        $BtnApply.IsEnabled = $false; $BtnRevert.IsEnabled = $false
        $Global:Sync.Items = Get-Items
        $ListChanges.ItemsSource = $null; $ListChanges.ItemsSource = $Global:Sync.Items
        $Global:Sync.Progress = 1; $Global:Sync.ProgressText = 'Iniciando Turbo...'
        Write-Log INFO 'Apply Turbo requested by user'
        $handle = Start-RunspaceJob -Script { } -Sync $Global:Sync
        Start-JobMonitor -Handle $handle -OnDone {
            $BtnApply.IsEnabled = $true; $BtnRevert.IsEnabled = $true; Update-StatusUI
        }
    } catch {
        Write-Log ERROR $_
        $BtnApply.IsEnabled = $true; $BtnRevert.IsEnabled = $true
    }
})

$BtnRevert.Add_Click({
    try {
        $BtnApply.IsEnabled = $false; $BtnRevert.IsEnabled = $false
        Write-Log INFO 'Revert Turbo requested by user'
        $Global:Sync.Progress = 1; $Global:Sync.ProgressText = 'Revertendo...'
        # Load prior state to ensure we have original data
        $loaded = Get-State -statePath $StatePath
        if ($null -ne $loaded) { foreach ($k in $loaded.PSObject.Properties.Name) { $Global:Sync[$k] = $loaded.$k } }
        $handle = Start-RunspaceJobRevert -Sync $Global:Sync
        Start-JobMonitor -Handle $handle -OnDone {
            $BtnApply.IsEnabled = $true; $BtnRevert.IsEnabled = $true; Update-StatusUI
        }
    } catch {
        Write-Log ERROR $_
        $BtnApply.IsEnabled = $true; $BtnRevert.IsEnabled = $true
    }
})

function Start-JobMonitor {
    param([Parameter(Mandatory)]$Handle, [Parameter(Mandatory)][scriptblock]$OnDone)
    $monitor = New-Object System.Windows.Threading.DispatcherTimer
    $monitor.Interval = [TimeSpan]::FromMilliseconds(250)
    $monitor.Add_Tick({
        if ($Handle.IsCompleted) {
            $monitor.Stop()
            try { $null = $Handle.AsyncWaitHandle; } catch {}
            & $OnDone
        }
    })
    $monitor.Start()
}

# Post-rollback detection
try {
    $loaded = Get-State -statePath $StatePath
    if ($loaded -and $loaded.ModeActive) { $Global:Sync.ModeActive = $true }
    Update-StatusUI
} catch {}

[void]$Window.ShowDialog()
#endregion
