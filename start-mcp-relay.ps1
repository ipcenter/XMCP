# 启动 MCP 反代（读 mcp-relay.config.json，配置驱动、可挂多个代理）
# 位置无关：所有路径都基于本脚本所在目录
# 用法：双击 启动XMCP代理.bat，或
#       powershell -ExecutionPolicy Bypass -File .\start-mcp-relay.ps1
#       加 -ForceFirewall 可强制重读 Windows 系统防火墙的实际规则并与配置对账（配置没变时默认跳过，省 20–40 秒）
param([switch]$ForceFirewall)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
. (Join-Path $root 'relay-config.ps1')

$pyScript = Join-Path $root 'xterminal-mcp-lan-relay.py'
$pidFile  = Join-Path $root 'mcp-relay.pid'

# 绝对路径：从精简 PATH 的宿主运行时也能找到系统工具
$sys32 = Join-Path $env:SystemRoot 'System32'
$netstatExe = Join-Path $sys32 'netstat.exe'
if (-not (Test-Path -LiteralPath $netstatExe)) { $netstatExe = 'netstat.exe' }

if (-not (Test-Path -LiteralPath $pyScript)) {
    Write-Host "找不到反代脚本: $pyScript"
    exit 1
}

$cfg = Get-RelayConfig -Root $root
if ($cfg.Error) {
    Write-Host "配置有错，未启动："
    Write-Host "  $($cfg.Error)"
    Write-Host "  配置文件: $($cfg.Path)"
    exit 1
}

Write-Host "=== 配置 ==="
Write-Host "  文件: $($cfg.Path)"
foreach ($p in $cfg.Proxies) {
    $pairs = @()
    for ($i = 0; $i -lt $p.ListenHost.Count; $i++) {
        $pairs += "$($p.ListenHost[$i]):$($p.ListenPort[$i])"
    }
    $hostTag = if ($p.RewriteHost) { '（Host 改写）' } else { '' }
    Write-Host "  [$($p.Name)] $($pairs -join ', ')  ->  $($p.Target) $hostTag"
}

# 优先 pythonw（GUI 子系统，无控制台窗口）
$exe = $null
foreach ($cand in @('C:\Python314\pythonw.exe', 'C:\Python314\python.exe')) {
    if (Test-Path -LiteralPath $cand) { $exe = $cand; break }
}
if (-not $exe) {
    $cmd = Get-Command pythonw -ErrorAction SilentlyContinue
    if (-not $cmd) { $cmd = Get-Command python -ErrorAction SilentlyContinue }
    if ($cmd) { $exe = $cmd.Source }
}
if (-not $exe) {
    Write-Host "找不到 python，请先安装 Python 3 或修改本脚本里的路径"
    exit 1
}

# 已在运行则不重复启动
if (Test-Path -LiteralPath $pidFile) {
    $oldPid = (Get-Content -LiteralPath $pidFile -Raw).Trim()
    if ($oldPid -and (Get-Process -Id $oldPid -ErrorAction SilentlyContinue)) {
        Write-Host ""
        Write-Host "反代已在运行 (PID $oldPid)。"
        Write-Host "  提示: 刚改过 mcp-relay.config.json 的话，要先双击 停止XMCP代理.bat 再启动才生效。"
        exit 0
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
}

# ---- 防火墙：按配置自动同步（有差异才提权）----
if ($cfg.Firewall.Enabled) {
    $syncPath = Join-Path $root 'firewall-sync.ps1'
    $fpFile   = Join-Path $root 'firewall-fingerprint.txt'
    $fpNow    = Get-RelayFirewallFingerprint -Config $cfg
    $fpLast   = ''
    if (Test-Path -LiteralPath $fpFile) { $fpLast = (Get-Content -LiteralPath $fpFile -Raw).Trim() }
    Write-Host ""
    if ($fpNow -and $fpLast -and $fpNow -eq $fpLast -and -not $ForceFirewall) {
        # 配置指纹没变、上次比对已一致：跳过（单次查看规则要 7 秒以上，跳过能省 20–40 秒）
        Write-Host "=== 防火墙同步：配置没变、上次已一致，跳过重复比对 ==="
        Write-Host "  （要强制重新比对，启动时加 -ForceFirewall，或删掉 firewall-fingerprint.txt）"
    } else {
        Write-Host "=== 防火墙同步 ==="
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $syncPath 2>&1 |
            ForEach-Object { Write-Host "  $_" }
        $code = $LASTEXITCODE
        if ($code -eq 1) {
            # 有差异：后台异步提权，不卡启动
            # 原来这里用 -Wait 一直等到用户点 UAC（实测最坏 77 秒），
            # 但反代启动本身并不依赖防火墙同步：先让反代跑起来，规则慢慢补。
            Write-Host "  检测到差异，已在后台发起提权更新（会弹 UAC，请点“是”）。"
            Write-Host "  反代照常启动，不等它；更新完成后状态页 [防火墙] 段会变成新快照。"
            $pending = Join-Path $root 'firewall-pending.txt'
            try {
                [IO.File]::WriteAllText($pending, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (New-Object Text.UTF8Encoding($false)))
            } catch { }
            try {
                Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $syncPath + '"'), '-Apply'
                ) | Out-Null
            } catch {
                # 用户在 UAC 上点了「否」，或提权被策略拦下
                Write-Host "  提权被取消/失败（$($_.Exception.Message)）。"
                Write-Host "  需要的话以管理员身份运行 firewall-sync.ps1 -Apply，或删掉 firewall-fingerprint.txt 后重启代理重试。"
                Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue
            }
        } elseif ($code -ne 0) {
            Write-Host "  警告: 防火墙检查未通过（exit $code），继续启动但可能不通。"
        }
    }
} else {
    Write-Host ""
    Write-Host "=== 防火墙同步：已关闭（firewall.enabled=false）==="
}

# ---- 启动：用 Win32_Process.Create，完全分离，关窗口不影响 ----
# 记下启动时间戳：日志 FATAL 只认这条之后写入的，不把历史旧 FATAL 当成本次失败
$startStamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$cmdLine = '"{0}" "{1}"' -f $exe, $pyScript
$created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine      = $cmdLine
    CurrentDirectory = $root
}
if ($created.ReturnValue -ne 0 -or -not $created.ProcessId) {
    Write-Host "启动失败，Win32_Process.Create 返回 $($created.ReturnValue)"
    exit 1
}
$relayPid = $created.ProcessId
$relayPid | Set-Content -LiteralPath $pidFile -Encoding ascii

# 等进程起来：200ms 轮询，一起来就继续（原来固定 Start-Sleep 2 死等 2 秒）
$alive = $false
for ($i = 0; $i -lt 10; $i++) {
    Start-Sleep -Milliseconds 200
    if (Get-Process -Id $relayPid -ErrorAction SilentlyContinue) { $alive = $true; break }
}
if (-not $alive) {
    Write-Host "启动失败，进程已退出。日志: $(Join-Path $root $cfg.LogFile)"
    $logPath = Join-Path $root $cfg.LogFile
    if (Test-Path -LiteralPath $logPath) { Get-Content -LiteralPath $logPath -Tail 20 -Encoding utf8 | ForEach-Object { Write-Host "  $_" } }
    exit 1
}

Write-Host ""
Write-Host "反代已启动 (PID $relayPid)，解释器 $exe"
Write-Host "  运行日志: $(Join-Path $root $cfg.LogFile)"
Write-Host "--- 当前监听 ---"
# 一次 netstat 全量拿回来按端口过滤；python 冷启动绑端口要约 1 秒，
# 先轮询（最多 3 秒）等本进程在非回环地址上完成绑定，再打印快照
$nsText = ''
$rxBound = $null
$listenDeadline = (Get-Date).AddSeconds(3)
while ((Get-Date) -lt $listenDeadline) {
    Start-Sleep -Milliseconds 300
    try { $nsText = (& $netstatExe -ano | Out-String) } catch { $nsText = '' }
    foreach ($port in (Get-RelayPortList -Config $cfg)) {
        $rxBound = [regex]('(?m)^\s*TCP\s+(?!127\.0\.0\.1|::1)[^\s]+:' + [regex]::Escape([string]$port) + '\s+[^\s]+\s+LISTENING\s+' + $relayPid)
        if ($rxBound.IsMatch($nsText)) { break }
    }
    if ($rxBound -and $rxBound.IsMatch($nsText)) { break }
}
foreach ($port in (Get-RelayPortList -Config $cfg)) {
    $rx = [regex]('(?m)^\s*TCP\s+[^\s]+:' + [regex]::Escape([string]$port) + '\s+[^\s]+\s+LISTENING\s+\d+')
    foreach ($m in $rx.Matches($nsText)) {
        Write-Host ("  " + $m.Value.Trim())
    }
}
$logPath = Join-Path $root $cfg.LogFile
if (Test-Path -LiteralPath $logPath) {
    $bad = Select-String -LiteralPath $logPath -Pattern 'FATAL' -Encoding utf8 |
        Where-Object { $_.Line -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})' -and $Matches[1] -ge $startStamp } |
        Select-Object -Last 1
    if ($bad) { Write-Host "  注意: 日志里有 FATAL -> $($bad.Line)"; exit 1 }
}
