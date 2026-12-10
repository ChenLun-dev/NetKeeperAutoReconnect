<#
.SYNOPSIS
    NetKeeper 校园网客户端掉线自动重连守护脚本（秒级检测）。

.DESCRIPTION
    每 1 秒检测 PPPoE 拨号接口，链路正常时再探测外网；
    连续 2 次失败即判定断网：先给客户端 8 秒自愈窗口，
    仍不恢复则断开残留连接 -> 结束 NK.exe -> 启动 NetKeeper.exe 重新拨号，
    并以 0.5 秒粒度轮询等恢复。全程隐藏客户端窗口，动作写入日志。

.NOTES
    必须以管理员身份运行（NetKeeper 客户端清单要求 requireAdministrator）。
#>
[CmdletBinding()]
param(
    # 检测周期（秒），1 秒轮询
    [int]$CheckInterval = 1,
    # 连续检测失败多少次判定断网（2 次 ≈ 2 秒）
    [int]$FailThreshold = 2,
    # 判定断网后先等客户端自行重拨的秒数
    [int]$GraceSeconds = 2,
    # 启动时先等网络确认在线再开始守护的秒数；超时启动一次 NetKeeper 客户端后开始守护；0 = 一直等
    [int]$StartupWaitSeconds = 45,
    # 单轮最多重启客户端几次
    [int]$MaxRestartPerRound = 3,
    # 连续多少轮全部重连失败后暂停自动重连（0 = 不暂停，永远循环重试）
    # 暂停后不再重启客户端、不再干预网络，直到下次开机重新运行本脚本
    [int]$MaxConsecutiveFailedRounds = 3,
    # 客户端安装目录
    [string]$NetKeeperDir = 'D:\Program Files\NetKeeper',
    # 拨号连接 / PPP 接口名称（rasdial 里显示的名字）
    [string]$RasEntry = 'Netkeeper',
    # 外网探测目标（ICMP，任一成功即视为在线）
    [string[]]$PingTargets = @('223.5.5.5', '114.114.114.114'),
    # ICMP 全被拦截时，用该 TCP 目标做二次判断
    [string]$TcpProbeHost = '223.5.5.5',
    [int]$TcpProbePort = 443,
    # 日志文件
    [string]$LogFile,
    # 只检测一次（需要时执行一次重连）后退出，用于测试
    [switch]$Once
)

$ErrorActionPreference = 'Continue'

# 单实例保护：已有守护进程在运行时直接退出
$global:GuardianMutex = New-Object System.Threading.Mutex($false, 'Global\NetKeeperAutoReconnectGuardian')
if (-not $global:GuardianMutex.WaitOne(0)) {
    Write-Host '已有“校园网断线重连”守护进程在运行，本实例退出。'
    exit 0
}

# 全程静默：隐藏自身控制台窗口 + 隐藏 NetKeeper 客户端窗口
Add-Type -Namespace NK -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("wininet.dll")] public static extern bool InternetGetConnectedState(out int lpdwFlags, int dwReserved);
'@ -ErrorAction SilentlyContinue

function Hide-ClientWindow {
    foreach ($p in (Get-Process -Name 'NK', 'NetKeeper' -ErrorAction SilentlyContinue)) {
        $h = $p.MainWindowHandle
        if ($h -ne [IntPtr]::Zero) { [void][NK.Win]::ShowWindow($h, 0) }
    }
}

[void][NK.Win]::ShowWindow([NK.Win]::GetConsoleWindow(), 0)

if (-not $LogFile) {
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $LogFile = Join-Path $scriptDir 'NetKeeperAutoReconnect.log'
}

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '[{0}]({1}) : {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
    try {
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 5MB) {
            Move-Item $LogFile ($LogFile + '.old') -Force
        }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch {}
}

function Test-PppLink {
    # PPP 接口存在、处于 Up 且拿到了 IPv4 地址
    try {
        $nic = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.Name -eq $RasEntry -and $_.NetworkInterfaceType -eq 'Ppp' } |
            Select-Object -First 1
        if (-not $nic -or $nic.OperationalStatus -ne 'Up') { return $false }

        $hasIpv4 = $nic.GetIPProperties().UnicastAddresses |
            Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and -not $_.Address.ToString().StartsWith('169.254.') }
        return [bool]$hasIpv4
    } catch {
        return $false
    }
}

function Test-Ping {
    param([string]$Target, [int]$TimeoutMs = 800)
    try {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $reply = $ping.Send($Target, $TimeoutMs)
        return ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
    } catch {
        return $false
    }
}

function Test-Tcp {
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 800)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($Target, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Test-Online {
    # 系统层面没有可用连接时直接判离线，省掉等待超时
    $flags = 0
    if (-not [NK.Win]::InternetGetConnectedState([ref]$flags, 0)) { return $false }

    foreach ($t in $PingTargets) {
        if (Test-Ping -Target $t) { return $true }
    }
    return (Test-Tcp -Target $TcpProbeHost -Port $TcpProbePort)
}

# 当前承载外网连接的活动接口类型：'Ethernet' | 'Wireless' | 'PPP' | 'Other' | 'None'
function Get-ActiveLinkType {
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            # 只取有 IPv4 地址的接口
            $hasIpv4 = $nic.GetIPProperties().UnicastAddresses |
                Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and -not $_.Address.ToString().StartsWith('169.254.') }
            if (-not $hasIpv4) { continue }
            switch ($nic.NetworkInterfaceType) {
                'Ethernet' { return 'Ethernet' }
                'Wireless80211' { return 'Wireless' }
                'Ppp' { return 'PPP' }
            }
        }
    } catch {}
    return 'None'
}

function Test-ClientAlive {
    return [bool](Get-Process -Name 'NK' -ErrorAction SilentlyContinue)
}

# 本机 NCSI 探测应答：hosts 已将 www.msftconnecttest.com 指向 127.0.0.1。
# 仅在实际在线时返回预期内容（探测通过，图标显示已连接）；
# 离线时直接中止连接，探测失败，图标如实显示无网。
# 因为不会返回被劫持的错误页面，所以也不会触发浏览器弹窗。
$script:ActualOnline = $false
$script:NcsiListener = $null
$script:NcsiTask = $null
function Initialize-NcsiResponder {
    try {
        $script:NcsiListener = New-Object System.Net.HttpListener
        $script:NcsiListener.Prefixes.Add('http://127.0.0.1:80/')
        $script:NcsiListener.Start()
        $script:NcsiTask = $script:NcsiListener.GetContextAsync()
        Write-Log 'NCSI 本机探测应答已启动（127.0.0.1:80）'
    } catch {
        Write-Log "NCSI 本机探测应答启动失败：$($_.Exception.Message)" 'WARN'
        $script:NcsiListener = $null
    }
}
function Respond-NcsiProbe {
    if (-not $script:NcsiListener) { return }
    try {
        if ($script:NcsiTask -and $script:NcsiTask.IsCompleted) {
            $ctx = $script:NcsiTask.Result
            if ($script:ActualOnline) {
                $bytes = [Text.Encoding]::ASCII.GetBytes('Microsoft Connect Test')
                $ctx.Response.StatusCode = 200
                $ctx.Response.ContentType = 'text/plain'
                $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                $ctx.Response.Close()
            } else {
                # 实际无网：返回 204 无内容，让 Windows 认为"已连接"但不弹门户页
                # （Abort 会触发 Windows 判定门户并弹 redirect 页）
                $ctx.Response.StatusCode = 204
                $ctx.Response.Close()
            }
            $script:NcsiTask = $script:NcsiListener.GetContextAsync()
        }
    } catch {
        try { $script:NcsiTask = $script:NcsiListener.GetContextAsync() } catch {}
    }
}

function Stop-Client {
    $names = @('NK', 'NetKeeper')
    foreach ($n in $names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                Stop-Process -Id $_.Id -Force -ErrorAction Stop
                Write-Log "已结束进程 $n (PID $($_.Id))"
            } catch {
                Write-Log "结束进程 $n 失败：$($_.Exception.Message)" 'ERROR'
            }
        }
    }
    Start-Sleep -Milliseconds 800
    foreach ($n in $names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch {}
        }
    }
}

function Enter-PausedState {
    # 连续失败轮数达标：强制关闭 NetKeeper 客户端并进入暂停状态，
    # 暂停期间持续保持其关闭，直到下次开机重新运行本脚本（进程重启、计数清零）才自动恢复。
    param([int]$FailedRounds)
    Write-Log ("连续 {0} 轮重连全部失败，已强制关闭 NetKeeper 客户端并暂停自动重连；下次开机重新运行本脚本后自动恢复" -f $FailedRounds) 'ERROR'
    Stop-Client
    $script:paused = $true
}

function Wait-Online {
    param([int]$TimeoutSeconds = 60)
    # 0.5 秒一次快速轮询，恢复即返回
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        Hide-ClientWindow
        if ((Test-PppLink) -and (Test-Online)) { return $true }
    }
    return $false
}

function Invoke-Reconnect {
    param([int]$Attempt)
    Write-Log "第 $Attempt 次重连：重置拨号连接 $RasEntry"
    try { & rasdial $RasEntry /disconnect 2>$null | Out-Null } catch {}

    Stop-Client

    $exe = Join-Path $NetKeeperDir 'NetKeeper.exe'
    if (-not (Test-Path $exe)) {
        Write-Log "找不到客户端启动程序：$exe" 'ERROR'
        return $false
    }

    Write-Log "启动客户端：$exe"
    try {
        Start-Process -FilePath $exe -WorkingDirectory $NetKeeperDir | Out-Null
    } catch {
        Write-Log "启动客户端失败：$($_.Exception.Message)" 'ERROR'
        return $false
    }

    # 等待 NK.exe 起来，期间持续隐藏其窗口
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline -and -not (Test-ClientAlive)) {
        Hide-ClientWindow
        Start-Sleep -Milliseconds 300
    }

    if (Wait-Online -TimeoutSeconds 60) {
        Write-Log '重连成功，网络已恢复' 'INFO'
        return $true
    }
    Write-Log '本次重连后仍未恢复联网' 'WARN'
    return $false
}

# ---------- 入口 ----------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Log '当前不是管理员权限，无法结束/启动 NetKeeper 客户端。请右键“以管理员身份运行”。' 'ERROR'
    exit 1
}

Write-Log ("守护启动：检测周期 {0}s，失败阈值 {1} 次，自愈等待 {2}s，拨号连接 {3}" -f $CheckInterval, $FailThreshold, $GraceSeconds, $RasEntry)

# 先等网络首次确认在线，再开始守护（NetKeeper 自启拨号期间只观察、不干预）
Initialize-NcsiResponder
# 开机时 Windows 可能沿用上次的“已连接”缓存状态，这里强制重新探测一次，
# 由本机应答按当前真实状态（未联网）回答，避免开机误报有网
Write-Log '启动时刷新 NCSI，清除缓存的网络状态'
Restart-Service NlaSvc -Force -ErrorAction SilentlyContinue

# ---------- 家庭静默模式判定 ----------
# 场景识别：
#   A. 学校环境：NetKeeper PPPoE 拨号接口 (Test-PppLink) Up 且外网通 → 正常守护
#   B. 家庭环境：没有 NetKeeper PPP 接口，但通过路由器能直接上外网 → 静默模式
#                （不启动 NetKeeper、不拨号、不弹窗，直到外网断开才退出静默）
# 判定依据：在学校不拨号上不了外网；在家用路由器不拨号也能上外网。
$waitDeadline = if ($StartupWaitSeconds -gt 0) { (Get-Date).AddSeconds($StartupWaitSeconds) } else { $null }
Write-Log '启动判定中：区分校园网拨号环境 / 家庭路由器环境'
$homeMode = $false
while ($true) {
    Hide-ClientWindow
    $lu = Test-PppLink
    $directOnline = Test-Online   # 不依赖 PPP 接口，直接探测外网
    # ActualOnline 基于外网探测结果，不依赖 PPP 是否建立：
    # 开机时 PPP 还没建立好但外网可能已通（NetKeeper 自启拨号中），
    # 这时候如果 ActualOnline=false 会导致 NCSI 返回 204，Windows 弹门户页
    $script:ActualOnline = $directOnline
    Respond-NcsiProbe

    if ($script:ActualOnline) {
        # 已在线：开机初期可能"假在线"（PPP刚建立但不稳），连续验证3秒再确认
        # 避免"确认在线→立刻掉网→再杀再拨"的二次重连过程，缩短开机恢复时间
        $stable = $true
        for ($i = 0; $i -lt 3; $i++) {
            Start-Sleep -Seconds 1
            if (-not ((Test-PppLink) -and (Test-Online))) { $stable = $false; break }
        }
        if ($stable) {
            Write-Log '已确认 NetKeeper 拨号在线，开始守护'
            break
        }
        # 不稳定：继续循环，走正常重连流程
        Write-Log '开机初期拨号不稳定，继续观察' 'WARN'
    }

    # 无 PPP 拨号接口 + 以太网直连外网通 → 家里路由器环境
    # 关键：用接口类型排除 WLAN（手机热点/随身 WiFi 等不应触发静默）
    $linkType = Get-ActiveLinkType
    if (-not $lu -and $directOnline -and $linkType -eq 'Ethernet') {
        Write-Log "检测到无 PPP 拨号但以太网直连外网通（家庭路由器环境，链路类型=$linkType），进入静默模式：不启动 NetKeeper、不弹窗" 'INFO'
        $homeMode = $true
        break
    }

    if ($waitDeadline -and (Get-Date) -ge $waitDeadline) {
        # 超时仍无 PPP、且外网也不通 → 可能是刚开机还没拨号，或学校尚未联网
        # 这里仍按原逻辑启动一次 NetKeeper 客户端尝试拨号
        Write-Log "等待 $StartupWaitSeconds 秒仍未确认环境，启动一次 NetKeeper 客户端后开始守护" 'WARN'
        $exe = Join-Path $NetKeeperDir 'NetKeeper.exe'
        if (-not (Test-ClientAlive) -and (Test-Path $exe)) {
            try {
                Start-Process -FilePath $exe -WorkingDirectory $NetKeeperDir | Out-Null
                Write-Log "启动客户端：$exe"
            } catch {
                Write-Log "启动客户端失败：$($_.Exception.Message)" 'ERROR'
            }
        }
        break
    }
    if ($Once) { Write-Log '检测结果：离线（等待在线中，不干预）'; exit 0 }
    Start-Sleep -Seconds 1
}

# ---------- 家庭静默模式主循环 ----------
# 一旦判定为家庭环境，本次开机周期内彻底不启动 NetKeeper、不拨号、不弹窗，
# 并自动关闭被任何方式（NetKeeper 自身自启、系统残留等）拉起的 NetKeeper 进程，
# 仅保持 NCSI 网络图标状态正确。下次开机会重新检测环境并重新判定：
#   - 仍在家（无 PPP + 外网通）→ 继续静默
#   - 回学校（无 PPP + 外网不通）→ 不进入静默，走正常拨号守护
if ($homeMode) {
    Write-Log '家庭环境静默模式：本次开机不启动 NetKeeper，自动关闭 NetKeeper 进程，下次开机重新判定环境'
    while ($true) {
        if ($Once) { Write-Log '检测结果：家庭环境静默中'; exit 0 }
        Start-Sleep -Seconds 15
        # 静默模式下强制关闭任何被拉起的 NetKeeper / NK 进程，防止其弹窗
        if (Test-ClientAlive) {
            Write-Log '静默模式下检测到 NetKeeper 进程被拉起，自动关闭' 'WARN'
            Stop-Client
        }
        # 杀掉可能残留的拨号进程
        Get-Process -Name 'NetKeeper' -ErrorAction SilentlyContinue | ForEach-Object {
            try { Stop-Process -Id $_.Id -Force -ErrorAction Stop; Write-Log "静默模式关闭残留进程 NetKeeper (PID $($_.Id))" 'WARN' } catch {}
        }
        Hide-ClientWindow
        # 静默期间只更新 NCSI 图标状态，不启动 NetKeeper、不 rasdial
        $script:ActualOnline = Test-Online
        Respond-NcsiProbe
    }
}

$failCount = 0
$restartCount = 0
$consecutiveFailedRounds = 0
$script:paused = $false
$lastHeartbeat = Get-Date

while ($true) {
    try {
        Hide-ClientWindow

        $linkOk = Test-PppLink
        $online = $false
        if ($linkOk) { $online = Test-Online }
        $script:ActualOnline = $online
        Respond-NcsiProbe

        # 心跳：每 60 秒写一次日志，证明主循环仍在运行（便于诊断卡死/退出）
        if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 60) {
            Write-Log ("守护中：链路={0} 外网={1} 失败计数={2}" -f $(if($linkOk){'Up'}else{'Down'}), $(if($online){'通'}else{'断'}), $failCount) 'INFO'
            $lastHeartbeat = Get-Date
        }

        if ($online) {
            if ($failCount -gt 0 -or $script:paused) { Write-Log '网络恢复正常' 'INFO' }
            $failCount = 0
            $restartCount = 0
            $consecutiveFailedRounds = 0
            $script:paused = $false
            if ($Once) { Write-Log '检测结果：在线'; exit 0 }
            Start-Sleep -Milliseconds (1000 * $CheckInterval)
            continue
        }

        # 已进入暂停状态：不再重启客户端、不再干预网络，
        # 只保持 NetKeeper 客户端处于关闭状态 + NCSI 应答，直到下次开机重新运行本脚本
        # （进程退出后重启，计数清零）才自动恢复重连。
        if ($script:paused) {
            if (Test-ClientAlive) { Stop-Client }
            Start-Sleep -Seconds 30
            continue
        }

        # 链路已断属于确定性故障，立即判定；链路在但外网不通则需连续 2 次
        if ($linkOk) { $failCount++ } else { $failCount = $FailThreshold }

        if ($failCount -lt $FailThreshold) {
            Start-Sleep -Milliseconds (1000 * $CheckInterval)
            continue
        }

        $reason = if (-not $linkOk) { "拨号连接 $RasEntry 未连接" } else { '拨号已连接但外网不通' }
        Write-Log ("判定断网：{0}" -f $reason) 'WARN'

    # 链路已断时客户端自己重拨也要数秒，直接重启更快；仅“链路在但外网不通”才留自愈窗口
    $grace = if (Test-PppLink) { $GraceSeconds } else { 0 }
    if (Test-ClientAlive -and $grace -gt 0) {
        $graceDeadline = (Get-Date).AddSeconds($grace)
        while ((Get-Date) -lt $graceDeadline) {
            Start-Sleep -Milliseconds 500
            Hide-ClientWindow
            if ((Test-PppLink) -and (Test-Online)) { $online = $true; break }
            if (-not (Test-ClientAlive)) { break }
        }
        if ($online) {
            Write-Log '客户端已自行重拨成功' 'INFO'
            $failCount = 0
            $restartCount = 0
            if ($Once) { exit 0 }
            continue
        }
    }

    if ($restartCount -ge $MaxRestartPerRound) {
        Write-Log '本轮重启次数已达上限，等待 5 分钟后重新尝试' 'ERROR'
        Start-Sleep -Seconds 300
        $restartCount = 0
        $failCount = 0
        $consecutiveFailedRounds++
        if ($MaxConsecutiveFailedRounds -gt 0 -and $consecutiveFailedRounds -ge $MaxConsecutiveFailedRounds) {
            Enter-PausedState -FailedRounds $consecutiveFailedRounds
        }
        continue
    }

    $restartCount++
    if (Invoke-Reconnect -Attempt $restartCount) {
        $failCount = 0
        $restartCount = 0
        $consecutiveFailedRounds = 0
        if ($Once) { exit 0 }
    } elseif ($restartCount -ge $MaxRestartPerRound) {
        $consecutiveFailedRounds++
        if ($MaxConsecutiveFailedRounds -gt 0 -and $consecutiveFailedRounds -ge $MaxConsecutiveFailedRounds) {
            Enter-PausedState -FailedRounds $consecutiveFailedRounds
        } else {
            Write-Log '本轮重连全部失败，等待 5 分钟后重新尝试' 'ERROR'
            Start-Sleep -Seconds 300
            $restartCount = 0
            $failCount = 0
        }
    } else {
        Start-Sleep -Seconds 10
    }
    } catch {
        # 兜底：任何异常都不能让主循环退出，记录后继续下一轮
        Write-Log "主循环异常（已捕获并继续）：$($_.Exception.Message)" 'ERROR'
        Start-Sleep -Seconds 5
    }
}
