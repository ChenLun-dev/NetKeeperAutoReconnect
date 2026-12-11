[CmdletBinding()]
param(
    [string]$TaskName = 'NetKeeper自动重连',
    [string]$Delay = 'PT5S'
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$ps1 = Join-Path $root 'NetKeeperAutoReconnect.ps1'
if (-not (Test-Path $ps1)) { Write-Host "未找到 $ps1" -ForegroundColor Red; exit 1 }

# 有改名版 powershell 就用它（进程名更直观），否则用系统 powershell
$exe = Join-Path $root '校园网断线重连.exe'
if (-not (Test-Path $exe)) { $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }

$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" `
    -Argument "--headless `"$exe`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1`""
$trigger = New-ScheduledTaskTrigger -AtLogOn
$trigger.Delay = $Delay
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "已注册并启动计划任务：$TaskName（登录后 $Delay 触发，最高权限，全程静默）" -ForegroundColor Green

# 禁用 Windows NCSI 主动探测，避免开机时弹 msftconnecttest.com/redirect 门户页
# 网络状态改用被动检测（有网关=有网），对 PPPoE 拨号场景完全够用
$ncsiKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet'
Set-ItemProperty -Path $ncsiKey -Name 'EnableActiveProbing' -Value 0
Write-Host "已禁用 NCSI 主动探测（避免弹门户页）" -ForegroundColor Green

# 注册窗口隐藏器（登录时触发，运行在用户桌面会话，负责隐藏 NetKeeper 窗口）
$hiderPs1 = Join-Path $root 'HideNetKeeperWindow.ps1'
if (Test-Path $hiderPs1) {
    $hiderAction = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" `
        -Argument "--headless `"$exe`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$hiderPs1`""
    $hiderTrigger = New-ScheduledTaskTrigger -AtLogOn
    $hiderTrigger.Delay = 'PT10S'
    Register-ScheduledTask -TaskName 'NetKeeper窗口隐藏器' -Action $hiderAction -Trigger $hiderTrigger -Principal $principal -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName 'NetKeeper窗口隐藏器'
    Write-Host "已注册并启动计划任务：NetKeeper窗口隐藏器（登录后 10 秒触发，负责隐藏客户端窗口）" -ForegroundColor Green
}
