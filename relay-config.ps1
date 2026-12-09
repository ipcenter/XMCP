# 读取 mcp-relay.config.json，供 start/stop/check/firewall-sync 共用（被 dot-source 引用）
# 不写死任何地址：改配置就能加代理，脚本不用动。
# 配置里允许 # 到行尾的注释（字符串内部的 # 不动），与 python 侧行为保持一致
function Remove-JsonComments {
    param([string]$Text)
    if (-not $Text) { return $Text }
    $sb = New-Object System.Text.StringBuilder
    $inStr = $false
    $esc = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inStr) {
            [void]$sb.Append($c)
            if ($esc) { $esc = $false }
            elseif ($c -eq [char]'\') { $esc = $true }
            elseif ($c -eq [char]'"') { $inStr = $false }
            continue
        }
        if ($c -eq [char]'"') { $inStr = $true; [void]$sb.Append($c); continue }
        if ($c -eq [char]'#') {
            while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
            if ($i -lt $Text.Length) { [void]$sb.Append("`n") }
            continue
        }
        [void]$sb.Append($c)
    }
    return $sb.ToString()
}

function Convert-RelayConfigText {
    param([string]$Text)
    if (-not $Text) { return $Text }
    # 先剥注释
    $sb = New-Object System.Text.StringBuilder
    $inStr = $false
    $esc = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inStr) {
            [void]$sb.Append($c)
            if ($esc) { $esc = $false }
            elseif ($c -eq [char]'\') { $esc = $true }
            elseif ($c -eq [char]'"') { $inStr = $false }
            continue
        }
        if ($c -eq [char]'"') { $inStr = $true; [void]$sb.Append($c); continue }
        if ($c -eq [char]'#') {
            while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
            if ($i -lt $Text.Length) { [void]$sb.Append("`n") }
            continue
        }
        [void]$sb.Append($c)
    }
    $clean = $sb.ToString()

    # 再去掉 ] } 前面多余的逗号（注释剥掉后留下的尾巴）
    $sb2 = New-Object System.Text.StringBuilder
    $inStr = $false
    $esc = $false
    for ($i = 0; $i -lt $clean.Length; $i++) {
        $c = $clean[$i]
        if ($inStr) {
            [void]$sb2.Append($c)
            if ($esc) { $esc = $false }
            elseif ($c -eq [char]'\') { $esc = $true }
            elseif ($c -eq [char]'"') { $inStr = $false }
            continue
        }
        if ($c -eq [char]'"') { $inStr = $true; [void]$sb2.Append($c); continue }
        if ($c -eq [char]',') {
            $j = $i + 1
            while ($j -lt $clean.Length -and " `t`r`n".IndexOf($clean[$j]) -ge 0) { $j++ }
            if ($j -lt $clean.Length -and ($clean[$j] -eq ']' -or $clean[$j] -eq '}')) { continue }
            [void]$sb2.Append($c)
            continue
        }
        [void]$sb2.Append($c)
    }
    return $sb2.ToString()
}

function Get-RelayConfig {
    param([string]$Root = $PSScriptRoot)

    $path = Join-Path $Root 'mcp-relay.config.json'
    $cfg  = [pscustomobject]@{
        Path     = $path
        Exists   = $false
        Proxies  = @()
        LogFile  = 'mcp-relay.log'
        Firewall = [pscustomobject]@{
            Enabled       = $true
            # 只留「启动时是否跑防火墙同步」这一个总闸。
            # 本机地址 / 来源网段 / block_udp / block_unused_ports 全部只在 firewall-manual.json 里保存一份，
            # 主配置不再重复保存（写了也不生效，会记进 FirewallLegacy 并在控制台提示删掉）。
        }
        FirewallLegacy = @()
        Error    = $null
    }

    if (-not (Test-Path -LiteralPath $path)) {
        # 与 python 侧内置默认值保持一致（老行为：两个地址 -> 127.0.0.1:12335）
        $cfg.Proxies = @([pscustomobject]@{
            Name        = 'xterminal-mcp'
            Raw         = @('192.168.110.1:12335', '192.168.1.20:12335')
            ListenHost  = @('192.168.110.1', '192.168.1.20')
            ListenPort  = @(12335)
            Target      = '127.0.0.1:12335'
            RewriteHost = $true
            Timeout     = 3600
        })
        return $cfg
    }

    $cfg.Exists = $true
    try {
        $text = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
        $raw = Convert-RelayConfigText $text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $cfg.Error = "配置文件不是合法 JSON: $path -> $($_.Exception.Message)"
        return $cfg
    }

    if ($raw.log -and $raw.log.file) { $cfg.LogFile = [string]$raw.log.file }

    if ($raw.firewall) {
        $fw = $raw.firewall
        if ($fw.enabled -ne $null) { $cfg.Firewall.Enabled = [bool]$fw.enabled }
        # 这些字段已经搬到 firewall-manual.json（防火墙页），主配置里残留时记下来提示，不采信
        foreach ($k in @('local_address', 'remote_address', 'block_udp', 'block_unused_ports')) {
            if ($fw.PSObject.Properties[$k] -and $null -ne $fw.$k) { $cfg.FirewallLegacy += $k }
        }
    }

    $proxies = @()
    foreach ($p in @($raw.proxies)) {
        if ($null -eq $p) { continue }
        if ($p.enabled -eq $false) { continue }

        $listenRaw = @($p.listen)
        $hosts = @(); $ports = @()
        foreach ($entry in $listenRaw) {
            $s = [string]$entry
            $i = $s.LastIndexOf(':')
            if ($i -lt 1) { $cfg.Error = "listen 格式错误（要 地址:端口）: $s"; return $cfg }
            $hosts += $s.Substring(0, $i)
            $ports += [int]$s.Substring($i + 1)
        }
        if ($hosts.Count -eq 0) { continue }

        $proxies += [pscustomobject]@{
            Name        = if ($p.name) { [string]$p.name } else { 'proxy' }
            Raw         = $listenRaw
            ListenHost  = $hosts
            ListenPort  = $ports
            Target      = [string]$p.target
            RewriteHost = if ($null -eq $p.rewrite_host) { $true } else { [bool]$p.rewrite_host }
            Timeout     = if ($p.upstream_timeout) { [int]$p.upstream_timeout } else { 3600 }
        }
    }

    if ($proxies.Count -eq 0 -and -not $cfg.Error) {
        $cfg.Error = "配置里没有 enabled=true 的 proxy"
    }
    $cfg.Proxies = $proxies
    return $cfg
}

function Get-RelayPortList {
    param($Config)
    $ports = @()
    foreach ($p in $Config.Proxies) { $ports += $p.ListenPort }
    return ($ports | Sort-Object -Unique)
}

# 需要防火墙放行的端口：凡监听在 firewall-manual.json 里 local_address（或 0.0.0.0）上的端口
# 本机地址只住 firewall-manual.json 一处，主配置不再保存；-LocalAddress 只是给已经读到值的调用方省一次文件读
function Get-RelayFirewallPorts {
    param($Config, [string]$LocalAddress)
    if (-not $LocalAddress) {
        $m = Get-RelayFirewallManual -Root $PSScriptRoot
        $LocalAddress = $m.LocalAddress
    }
    $ports = @()
    foreach ($p in $Config.Proxies) {
        for ($i = 0; $i -lt $p.ListenHost.Count; $i++) {
            $h  = $p.ListenHost[$i]
            $pt = $p.ListenPort[$i]
            if ($LocalAddress -and ($h -eq $LocalAddress -or $h -eq '0.0.0.0' -or $h -eq '*')) { $ports += $pt }
        }
    }
    return ($ports | Sort-Object -Unique)
}

# 把 1-65535 里除放行端口之外的部分，算成若干连续区间
function Get-BlockRanges {
    param([int[]]$Ports)
    $ranges = @()
    $start = 1
    foreach ($p in ($Ports | Sort-Object)) {
        if ($p -gt $start) { $ranges += ,@($start, ($p - 1)) }
        $start = $p + 1
    }
    if ($start -le 65535) { $ranges += ,@($start, 65535) }
    return $ranges
}

# Windows 动态（临时）端口区下限：49152-65535 是系统保留给临时端口的区段，
# RPC / WinNAT 等系统监听口每次开机都会在这里变，不进避让名单——
# 否则在用端口名单每次开机都不同，指纹永远对不上，每次重启都要全量重比 + 弹一次 UAC。
# 这些系统口被封从 VM 网段进不来是标准安全实践；真实服务（7890 等固定端口）都在 49152 以下，照样避让。
$script:XMCP_EPHEMERAL_PORT_FLOOR = 49152

# 取当前已在监听、且绑在本机 VMnet8 地址或通配地址上的 TCP 端口（只取 49152 以下的固定监听口）：
# 这些是其它服务在用的端口，Block 段要避让，避免重启 XMCP 把它们封掉。
# 用 netstat 文本解析而不是 Get-NetTCPConnection：后者在本机单次要约 20 秒，netstat 不到 1 秒。
function Get-UsedListenPorts {
    param([string]$LocalAddress)
    $used = @{}
    try {
        $netstatExe = Join-Path (Join-Path $env:SystemRoot 'System32') 'netstat.exe'
        if (-not (Test-Path -LiteralPath $netstatExe)) { $netstatExe = 'netstat.exe' }
        $nsText = & $netstatExe -ano | Out-String
        $rx = [regex]'(?m)^\s*TCP\s+([^\s]+):(\d+)\s+[^\s]+\s+LISTENING\s+\d+'
        foreach ($m in $rx.Matches($nsText)) {
            $port = [int]$m.Groups[2].Value
            if ($port -ge $script:XMCP_EPHEMERAL_PORT_FLOOR) { continue }
            $addr = $m.Groups[1].Value
            if ($addr -eq '0.0.0.0' -or $addr -eq '[::]' -or $addr -eq $LocalAddress -or $addr -eq ('[' + $LocalAddress + ']')) {
                $used[$port] = $true
            }
        }
    } catch { }
    return @($used.Keys | Sort-Object)
}

# 防火墙页签的"手动设置"文件（控制台防火墙 tab 写，firewall-sync 读；不存在=全部走配置默认）：
#   enabled            总开关：true=黑白名单生效；false=名单全部不生效，只保留反代端口放行
#   block_unused_ports 端口段白名单机制（仅总开关开时参与）
#   allow / block      手动白名单/黑名单，端口或端口段字符串，如 "8000"、"8000-8010"
function Get-RelayFirewallManual {
    param([string]$Root = $PSScriptRoot)
    # 本机地址/来源网段/UDP/端口段全部只在这份文件里，主配置不再保存同一份（避免两处各写一份）
    $o = [pscustomobject]@{ Enabled = $null; BlockUnused = $null; LocalAddress = $null; RemoteAddress = $null; BlockUdp = $null; Allow = @(); Block = @() }
    $p = Join-Path $Root 'firewall-manual.json'
    if (-not (Test-Path -LiteralPath $p)) { return $o }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding utf8 | ConvertFrom-Json
        if ($raw.PSObject.Properties['enabled'] -and $null -ne $raw.enabled) { $o.Enabled = [bool]$raw.enabled }
        if ($raw.PSObject.Properties['block_unused_ports'] -and $null -ne $raw.block_unused_ports) { $o.BlockUnused = [bool]$raw.block_unused_ports }
        if ($raw.PSObject.Properties['local_address'] -and $raw.local_address) { $o.LocalAddress = [string]$raw.local_address }
        if ($raw.PSObject.Properties['remote_address'] -and $raw.remote_address) { $o.RemoteAddress = [string]$raw.remote_address }
        if ($raw.PSObject.Properties['block_udp'] -and $null -ne $raw.block_udp) { $o.BlockUdp = [bool]$raw.block_udp }
        foreach ($k in @('allow', 'block')) {
            $v = $raw.PSObject.Properties[$k]
            if ($v -and $v.Value) {
                $list = @()
                foreach ($item in @($v.Value)) {
                    $t = ('' + $item).Trim()
                    if ($t -match '^\d+(\s*-\s*\d+)?$') { $list += ($t -replace '\s+', '') }
                }
                if ($k -eq 'allow') { $o.Allow = $list } else { $o.Block = $list }
            }
        }
    } catch { }
    return $o
}

# 防火墙规则的"配置指纹"：配置没变且上次比对一致时，启动脚本可以跳过重复比对（省 20–40 秒）
# 在用端口也进指纹：有新服务起停时重新比对一次，避让名单才会更新（仅端口段机制开启时参与）
# 手动名单文件也进指纹：防火墙页改了开关/名单，下次启动会自动重新比对
function Get-RelayFirewallFingerprint {
    param($Config, [string]$Root = $PSScriptRoot)
    if (-not $Config -or $Config.Error) { return '' }
    if (-not $Config.Firewall.Enabled) { return 'disabled' }
    $m = Get-RelayFirewallManual -Root $Root
    # 地址/网段只从 firewall-manual.json 取；缺了就返回空指纹，逼启动脚本重新比对（比对时会报 config-error 让人去补）
    $local = $m.LocalAddress
    $remote = $m.RemoteAddress
    if (-not $local -or -not $remote) { return '' }
    $ports = @(Get-RelayFirewallPorts -Config $Config -LocalAddress $local)
    $blockUdp = if ($null -ne $m.BlockUdp) { [bool]$m.BlockUdp } else { $true }
    $udp = if ($blockUdp -ne $false) { 'udp=1' } else { 'udp=0' }
    $sw = if ($m.Enabled -ne $null) { [bool]$m.Enabled } else { $true }
    $base = $local + '|' + $remote + '|' + ($ports -join ',') + '|' + $udp
    if (-not $sw) {
        # 总开关关：目标规则只剩反代端口 Allow，指纹不需要在用端口（保持跨开机稳定）
        return ($base + '|sw=0')
    }
    $blk = if ($m.BlockUnused -ne $null) { [bool]$m.BlockUnused } else { $false }
    if (-not $blk) {
        return ($base + '|sw=1|blk=0|ma=' + (@($m.Allow) -join ',') + '|mb=' + (@($m.Block) -join ','))
    }
    $used  = @(Get-UsedListenPorts $local | Where-Object { $ports -notcontains $_ })
    return ($base + '|sw=1|blk=1|used=' + ($used -join ',') + '|ma=' + (@($m.Allow) -join ',') + '|mb=' + (@($m.Block) -join ','))
}
