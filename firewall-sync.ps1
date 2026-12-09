# 按 mcp-relay.config.json 同步宿主机防火墙（VMnet8 网段只放行配置里的端口）
# 原理：Windows 防火墙 Block 规则优先于 Allow 规则。
#       给配置里每个监听端口建 Allow，再把 1-65535 的其余部分用端口段 Block 掉；
#       Block 段避让当前已在监听的其它服务端口（如 7890），不干涉它们。
#
# 用法：
#   powershell -File firewall-sync.ps1            只比对，不修改（退出码 0=已一致，1=有差异）
#   powershell -File firewall-sync.ps1 -Apply     实际写入（需要管理员/UAC）
#
# 由 start-mcp-relay.ps1 自动调用：发现差异才提权执行一次 -Apply。
param(
    [switch]$Apply,
    # 展开「决策明细」（SYNC / LISTEN / MANUAL_ALLOW / MANUAL_BLOCK / SEGMENT / DESIRED 逐条）。
    # 平时只记 PLAN 一行摘要 + 真正改动的规则，日志不再一次十几行。
    [switch]$Detail
)
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
. (Join-Path $root 'relay-config.ps1')

# 提权 -Apply 经 Shell 拉起时宿主可能带一个控制台窗口；进程起来后先把自己藏掉（双保险）。
try {
    $fwSig = @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]  public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
    $fwUtil = Add-Type -MemberDefinition $fwSig -Name XmcpFwUtil -Namespace Win32 -PassThru
    $fwHwnd = $fwUtil::GetConsoleWindow()
    if ($fwHwnd -ne [IntPtr]::Zero) { [void]$fwUtil::ShowWindow($fwHwnd, 0) }
} catch { }

$GROUP = 'XMCP relay'
$LEGACY = @(
    'XMCP block VMnet8 TCP 1-12334',
    'XMCP block VMnet8 TCP 12336-65535',
    'XMCP block VMnet8 UDP all',
    'XMCP block VMnet8 UDP 1-65535',
    'XTerminal MCP relay 12335 (VMnet8)'
)

# 同步过程落盘 firewall-sync.log（控制台"运行日志 -> 防火墙日志"读这份），超 256KB 挪成 .old
# 每次操作（一次比对/写入进程）开头写一条 60 个等号的分隔线，按操作分段
$fwLogPath = Join-Path $root 'firewall-sync.log'
try {
    if ((Test-Path -LiteralPath $fwLogPath) -and ((Get-Item -LiteralPath $fwLogPath).Length -gt 262144)) {
        Move-Item -LiteralPath $fwLogPath -Destination ($fwLogPath + '.old') -Force
    }
} catch { }

function Say($msg) {
    Write-Host $msg
    try {
        $line = '[' + (Get-Date -Format 'MM-dd HH:mm:ss') + '] ' + $msg
        [IO.File]::AppendAllText($fwLogPath, $line + "`r`n", (New-Object Text.UTF8Encoding($false)))
    } catch { }
}
# 本次同步会话的短 ID（一次比对/写入进程一条），后续事件都带 fw=<id> 归到同一会话
$fwSessionId = [guid]::NewGuid().ToString('N').Substring(0, 8)
function Fw-Field($v) {
    $s = [string]$v
    # 含空白/逗号/等号/分号就包引号，避免一行被拆乱（与链路日志 _tv 同口径）
    if ($s -match '[ ,=;]') { return '"' + ($s -replace '"', "'") + '"' }
    return $s
}
# 规则名 -> 端口标签：把一整批改动压成一行用（"XMCP allow TCP 7890 manual (VMnet8)" -> "7890"）
function ConvertTo-RuleTags($Names) {
    $out = @()
    foreach ($n in @($Names)) {
        $t = [string]$n
        $t = $t -replace '^XMCP (allow|block) (TCP|UDP) ', ''
        $t = $t -replace ' manual', ''
        $t = $t -replace ' \(VMnet8\)$', ''
        $out += $t
    }
    return (($out | Sort-Object -Unique) -join ',')
}
function Fw-Event($Kind, $Fields) {
    $parts = @('fw=' + $fwSessionId, 'event=' + $Kind)
    if ($Fields) {
        # 按字段名排序输出，保证同一种事件每次的字段顺序一致，日志好读也好 diff
        foreach ($k in @($Fields.Keys | Sort-Object)) {
            $v = $Fields[$k]
            if ($null -eq $v -or [string]::IsNullOrEmpty("$v")) { continue }
            $parts += ($k + '=' + (Fw-Field $v))
        }
    }
    Say ($parts -join ' ')
}
# 一次操作的分界：先落一条分割线，紧接着落 START —— 这两行就是本次比对/写入的「开头」。
# 控制台日志框是「最新在最上」，所以这条线会显示在每组的最下面，正好把新旧两次操作分开；
# 这样也不会再出现「线比第一条事件早十几秒」的观感（START 是进程一启动就写的，与线同秒）。
function Write-FwDivider {
    try {
        [IO.File]::AppendAllText($fwLogPath, ('[' + (Get-Date -Format 'MM-dd HH:mm:ss') + '] ' + ('=' * 60) + "`r`n"), (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Write-FirewallFingerprint {
    try {
        $fp = Get-RelayFirewallFingerprint -Config $cfg
        if ($fp) {
            [IO.File]::WriteAllText((Join-Path $root 'firewall-fingerprint.txt'), $fp, (New-Object Text.UTF8Encoding($false)))
        }
    } catch { }
}
function Write-FirewallAddr($Value) {
    # 记住本次成功写入（或确认一致）时用的 本机地址|远端网段；下次据此判断能不能走增量
    try {
        if ($Value) {
            [IO.File]::WriteAllText((Join-Path $root 'firewall-addr.txt'), [string]$Value, (New-Object Text.UTF8Encoding($false)))
        }
    } catch { }
}
function Clear-FirewallPending {
    # 清掉「后台提权更新中」标记：控制台状态页看到这个文件就提示用户去点 UAC
    try { Remove-Item -LiteralPath (Join-Path $root 'firewall-pending.txt') -Force -ErrorAction SilentlyContinue } catch { }
}
function Write-FirewallState($Rules) {
    # 只写名称/启用/动作：端口明细已编码在规则名里（"XMCP block TCP 1-134"这种），
    # 不再逐条调 Get-NetFirewallPortFilter——那个每条要几百毫秒，20 条规则就是好几秒。
    try {
        $lines = @()
        $lines += ('# 生成于 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        $rules = @($Rules)
        if ($rules.Count -eq 0 -or -not $rules[0]) {
            $lines += '（没有 XMCP relay 规则）'
        } else {
            foreach ($r in $rules) {
                $lines += ($r.DisplayName + ' | Enabled=' + $r.Enabled + ' | ' + $r.Action)
            }
        }
        [IO.File]::WriteAllText((Join-Path $root 'firewall-state.txt'), ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

$cfg = Get-RelayConfig -Root $root
if ($cfg.Error) { Fw-Event 'ERROR' @{ reason = 'config-error'; detail = $cfg.Error }; exit 3 }

if (-not $cfg.Firewall.Enabled) {
    Fw-Event 'SKIPPED' @{ reason = 'firewall-disabled' }
    exit 0
}

$fwOp = if ($Apply) { 'apply' } else { 'compare' }

# 先落分割线，再落 START：这两行就是一次操作的「开头」。
# 真正的事件（SYNC/LISTEN/…）要等第一次 Get-NetFirewallRule 触发 NetSecurity 模块自动加载，
# 冷启动那一下要 10 秒左右，START 写在前面，用户点完开关就能立刻看到反应。
Write-FwDivider
Fw-Event 'START' @{ op = $fwOp; pid = $PID }

# 防火墙参数只有一处来源：firewall-manual.json（防火墙页保存的那份）。
#   总开关关 -> 名单全部不生效，目标规则只剩反代端口 Allow；
#   总开关开 -> 白名单并入 Allow、黑名单并入 Block；端口段机制再按 block_unused_ports 决定。
#   local_address/remote_address 必须在这份文件里写明，缺了直接报 config-error，不再回落主配置（避免两处各写一份）。
$manual = Get-RelayFirewallManual -Root $root
$localIp  = $manual.LocalAddress
$remoteIp = $manual.RemoteAddress
if (-not $localIp -or -not $remoteIp) {
    $miss = @()
    if (-not $localIp)  { $miss += 'local_address' }
    if (-not $remoteIp) { $miss += 'remote_address' }
    Fw-Event 'ERROR' @{ reason = 'config-error'; detail = ('防火墙配置缺 ' + ($miss -join '/') + '，请打开控制台「防火墙」页保存一次') }
    exit 2
}
$ports    = @(Get-RelayFirewallPorts -Config $cfg -LocalAddress $localIp)
$effBlockUdp = if ($null -ne $manual.BlockUdp) { [bool]$manual.BlockUdp } else { $true }
$effEnabled = if ($manual.Enabled -ne $null) { [bool]$manual.Enabled } else { $true }
$effBlockUnused = if ($manual.BlockUnused -ne $null) { [bool]$manual.BlockUnused } else { $false }

# ---- 目标规则清单 ----
$desired = @()
foreach ($p in $ports) {
    $desired += [pscustomobject]@{ Name = "XMCP allow TCP $p (VMnet8)"; Action = 'Allow'; Protocol = 'TCP'; Port = "$p" }
}
$usedPorts = @()
if ($effEnabled) {
    # 手动白名单：与反代端口重复的跳过（那条端口已有 Allow）
    $allowSet = @($ports)
    foreach ($p in $manual.Allow) {
        if ($allowSet -contains $p) { continue }
        $desired += [pscustomobject]@{ Name = "XMCP allow TCP $p manual (VMnet8)"; Action = 'Allow'; Protocol = 'TCP'; Port = "$p" }
        $allowSet += $p
    }
    # 手动黑名单：撞上放行端口的跳过（Block 优先于 Allow，撞上会把反代/白名单端口拦死）
    foreach ($p in $manual.Block) {
        if ($allowSet -contains $p) { Fw-Event 'CONFLICT' @{ port = $p; reason = 'skipped-overlap-allow' }; continue }
        $desired += [pscustomobject]@{ Name = "XMCP block TCP $p manual (VMnet8)"; Action = 'Block'; Protocol = 'TCP'; Port = "$p" }
    }
    if ($effBlockUnused) {
        $usedPorts = @(Get-UsedListenPorts $localIp)
        # 反代端口 + 当前在用端口都不进 Block 段：只封"既没被反代用、也没被其它服务占"的端口
        $protected = @($ports + $usedPorts | Sort-Object -Unique)
        $ranges   = @(Get-BlockRanges -Ports $protected)
        foreach ($r in $ranges) {
            $a = $r[0]; $b = $r[1]
            $spec = if ($a -eq $b) { "$a" } else { "$a-$b" }
            $desired += [pscustomobject]@{ Name = "XMCP block TCP $spec (VMnet8)"; Action = 'Block'; Protocol = 'TCP'; Port = $spec }
        }
        if ($effBlockUdp -ne $false) {
            $desired += [pscustomobject]@{ Name = 'XMCP block UDP all (VMnet8)'; Action = 'Block'; Protocol = 'UDP'; Port = '1-65535' }
        }
    }
}

# ---- 现状 ----
$currentObjs = @()
foreach ($name in $LEGACY) {
    $r = Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue
    if ($r) { $currentObjs += $r }
}
$currentObjs += @(Get-NetFirewallRule -Group $GROUP -ErrorAction SilentlyContinue)
Write-FirewallState $currentObjs

$current = @($currentObjs | ForEach-Object { [pscustomobject]@{ Name = $_.DisplayName } })

$desiredNames = @($desired | ForEach-Object { $_.Name })
# 旧规则名集合里可能同时被 LEGACY 和组查询命中（同一条规则出现两次），去重后再比对，日志不重复打印
$currentNames = @($current | ForEach-Object { $_.Name } | Sort-Object -Unique)

$missing = @($desiredNames | Where-Object { $currentNames -notcontains $_ })
$extra   = @($currentNames | Where-Object { $desiredNames -notcontains $_ })

# 按 Action 真实统计，别把"手动白名单的 Allow"算进 Block 数
$fwAllowN = @($desired | Where-Object { $_.Action -eq 'Allow' }).Count
$fwBlockN = $desired.Count - $fwAllowN
$changedAdd = @($missing).Count
$changedDel = @($extra).Count
# 增量还是整组重建：规则名里已经编码了动作/协议/端口，所以名单增删靠名字 diff 就够；
# 唯一没法从名字看出来的只有「本地/远端网段」。用 firewall-addr.txt 记住上次成功写入时用的网段，
# 跟现在的网段一致 -> 用增量（只删多的、建缺的）；网段变了或没有这个文件 -> 整组重建。
$storedAddr = ''
try { $storedAddr = ([IO.File]::ReadAllText((Join-Path $root 'firewall-addr.txt'))).Trim() } catch { }
$curAddr = ([string]$localIp).Trim() + '|' + ([string]$remoteIp).Trim()
$mode = if (($storedAddr -ne '') -and ($storedAddr -eq $curAddr)) { 'incremental' } else { 'rebuild' }
Fw-Event 'PLAN' @{ allow = $fwAllowN; block = $fwBlockN; segment = $(if ($effBlockUnused) { 'on' } else { 'off' }); add = $changedAdd; del = $changedDel; mode = $mode }
if ($Detail) {
    Fw-Event 'SYNC' @{ op = $fwOp; local = $localIp; remote = $remoteIp; master = $(if ($effEnabled) { 'on' } else { 'off' }); segment = $(if ($effBlockUnused) { 'on' } else { 'off' }) }
    foreach ($p in $ports) { Fw-Event 'LISTEN' @{ port = $p } }
    if ($effEnabled) {
        Fw-Event 'MANUAL_ALLOW' @{ ports = (@($manual.Allow) -join ',') }
        Fw-Event 'MANUAL_BLOCK' @{ ports = (@($manual.Block) -join ',') }
        if ($effBlockUnused) {
            $carved = @($usedPorts | Where-Object { $ports -notcontains $_ })
            Fw-Event 'SEGMENT' @{ state = 'on'; carved = ($carved -join ',') }
        } else {
            Fw-Event 'SEGMENT' @{ state = 'off' }
        }
    }
    Fw-Event 'DESIRED' @{ total = $desired.Count; allow = $fwAllowN; block = $fwBlockN }
}

if ($missing.Count -eq 0 -and $extra.Count -eq 0) {
    Fw-Event 'DONE' @{ state = 'consistent'; rules = $desired.Count; add = 0; del = 0 }
    Write-FirewallFingerprint
    Write-FirewallAddr $curAddr
    Clear-FirewallPending
    exit 0
}

# 差异清单：≤3 条逐条打（看得见具体端口）；更多就压成一行 n=几 + tags=端口清单，
# 免得关一次总开关、删七条白名单就刷十几行
$compactAt = 3
if ($Detail -or $missing.Count -le $compactAt) { foreach ($m in $missing) { Fw-Event 'MISSING' @{ rule = $m } } }
else { Fw-Event 'MISSING' @{ n = $missing.Count; tags = (ConvertTo-RuleTags $missing) } }
if ($Detail -or $extra.Count -le $compactAt) { foreach ($e in $extra) { Fw-Event 'EXTRA' @{ rule = $e } } }
else { Fw-Event 'EXTRA' @{ n = $extra.Count; tags = (ConvertTo-RuleTags $extra) } }
# 有差异时不保留指纹，避免下次启动误判"一致"而跳过
Remove-Item -LiteralPath (Join-Path $root 'firewall-fingerprint.txt') -Force -ErrorAction SilentlyContinue

if (-not $Apply) { exit 1 }

# ---- 实际写入（需管理员）----
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Fw-Event 'ERROR' @{ reason = 'needs-admin' }; exit 2 }

Fw-Event 'APPLY' @{ mode = $mode; del = $changedDel; add = $changedAdd }
if ($mode -eq 'incremental') {
    # 只动真正多的/缺的那几条，其余规则原样留着：日志干净，也避免「整组删光再重建」那几十毫秒的规则真空
    if ($extra.Count -gt 0) {
        # 整批一次删：逐条 Get+Remove 每条要 1~2 秒，删七条就是十几秒
        Remove-NetFirewallRule -DisplayName $extra -ErrorAction SilentlyContinue
        $leftOver = @(Get-NetFirewallRule -Group $GROUP -ErrorAction SilentlyContinue |
            Where-Object { $extra -contains $_.DisplayName } | ForEach-Object { $_.DisplayName })
        foreach ($n in $leftOver) { Remove-NetFirewallRule -DisplayName $n -ErrorAction SilentlyContinue }
        if ($leftOver.Count -gt 0) {
            # 批量没删干净：成功/失败分开列，便于定位（正常全删成功的话这里不打，EXTRA 已经说了要删哪些）
            $okNames = @($extra | Where-Object { $leftOver -notcontains $_ })
            Fw-Event 'DELETED' @{ n = $extra.Count; ok = (ConvertTo-RuleTags $okNames); fail = (ConvertTo-RuleTags $leftOver) }
        } elseif ($Detail) {
            foreach ($n in $extra) { Fw-Event 'DELETED' @{ rule = $n } }
        }
    }
    $toCreate = @($desired | Where-Object { $missing -contains $_.Name })
} else {
    # 网段/开关/指纹都变了，名字对不对已经不能代表内容对不对，只能整组重建（不再逐条报 DELETED，避免又刷屏）
    foreach ($name in $LEGACY) {
        Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    }
    Get-NetFirewallRule -Group $GROUP -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    $toCreate = @($desired)
}

$createdNames = @()
foreach ($d in $toCreate) {
    $params = @{
        DisplayName = $d.Name
        Group       = $GROUP
        Direction   = 'Inbound'
        Action      = $d.Action
        Protocol    = $d.Protocol
        LocalPort   = $d.Port
        LocalAddress  = $localIp
        RemoteAddress = $remoteIp
        Profile     = 'Any'
        Enabled     = 'True'
    }
    if ($d.Action -eq 'Allow') {
        $params.Description = 'XMCP relay: configured listen port, reachable from the VM subnet'
    } else {
        $params.Description = 'XMCP relay: block everything else from the VM subnet (allow rule wins on its own port)'
    }
    New-NetFirewallRule @params | Out-Null
    $createdNames += $d.Name
}
# 全部建成时不再打 CREATED：MISSING 已经说了要建哪些，DONE 里有 add 计数；
# 建失败的由下面的 create-failed 校验报出来。只有 -Detail 才逐条展开。
if ($Detail) {
    foreach ($n in $createdNames) { Fw-Event 'CREATED' @{ rule = $n } }
}

# ---- 校验 ----
$after = @(Get-NetFirewallRule -Group $GROUP -ErrorAction SilentlyContinue)
Write-FirewallState $after
$afterNames = @($after | ForEach-Object { $_.DisplayName })
$stillMissing = @($desiredNames | Where-Object { $afterNames -notcontains $_ })
if ($stillMissing.Count -gt 0) {
    Fw-Event 'ERROR' @{ reason = 'create-failed'; rules = ($stillMissing -join ', ') }
    exit 2
}
# 该删的没删干净也要说一声（例如旧规则不在本组、批量删除只命中一部分），不然下次比对又冒出 EXTRA 看不懂
$stillExtra = @($afterNames | Where-Object { $extra -contains $_ })
if ($stillExtra.Count -gt 0) {
    Fw-Event 'WARN' @{ reason = 'delete-failed'; n = $stillExtra.Count; tags = (ConvertTo-RuleTags $stillExtra) }
}
Fw-Event 'DONE' @{ state = 'ok'; rules = $after.Count; mode = $mode; add = $changedAdd; del = $changedDel }
Write-FirewallFingerprint
Write-FirewallAddr $curAddr
Clear-FirewallPending
exit 0
