<#
.SYNOPSIS
    在用户桌面会话中循环隐藏 NetKeeper / NK 客户端窗口。
.DESCRIPTION
    主守护脚本以 S4U 开机触发运行在 Session 0（系统会话），
    Windows 会话隔离使其无法隐藏 Session 1（用户桌面）中的 NetKeeper 窗口。
    本脚本登录时触发，运行在用户桌面会话，仅负责持续隐藏客户端窗口。
#>
[CmdletBinding()]
param(
    [int]$IntervalSeconds = 2
)

$ErrorActionPreference = 'Continue'

Add-Type -Namespace NKH -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
'@ -ErrorAction SilentlyContinue

# 隐藏自身控制台
[void][NKH.Win]::ShowWindow([NKH.Win]::GetConsoleWindow(), 0)

while ($true) {
    foreach ($p in (Get-Process -Name 'NK', 'NetKeeper' -ErrorAction SilentlyContinue)) {
        $h = $p.MainWindowHandle
        if ($h -ne [IntPtr]::Zero) {
            [void][NKH.Win]::ShowWindow($h, 0)
        }
    }
    Start-Sleep -Seconds $IntervalSeconds
}
