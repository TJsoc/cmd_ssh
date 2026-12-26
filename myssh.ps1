# myssh.ps1 - SSH 主机管理器 (PowerShell 5.1 兼容,中文 Windows 下可用)
# 代码托管: https://github.com/TJsoc/cmd_ssh
#
# ============================== 存储设计 ==============================
# 完全遵循 Windows OpenSSH 的习惯,所有内容都收在 %USERPROFILE%\.ssh\ 下:
#   config        - SSH 记录以标准 "Host" 块的形式保存在这里。本脚本写入的
#                   块用 "# === myssh:begin/end:<别名> ===" 注释标记包裹,
#                   手写的条目永远不会被脚本修改或删除。
#                   文件写入始终保持 UTF-8 无 BOM (OpenSSH 的要求,
#                   PowerShell 5.1 的 Set-Content -Encoding UTF8 会带 BOM,故不用它)。
#   known_hosts   - 只读来源:按 'i' 时从中导入历史连接过的主机。
#   ssh_hosts.txt - 旧版记录文件,首次运行时自动迁移进 config,
#                   之后改名为 ssh_hosts.txt.migrated 保留(可放心删除)。
#
# ============================== 用法 ==============================
#   .\myssh.ps1                          交互式菜单
#   .\myssh.ps1 user@host                直接连接;连上后自动存入主机列表(已在列表中的忽略)
#   .\myssh.ps1 user@host -p 2222        指定端口连接并自动保存(端口一定保留)
#   .\myssh.ps1 -p 2222 user@host        同上,参数顺序随意
#   .\myssh.ps1 user@host -a aliyun      新主机以该别名保存(别名只用于记录,不传给 ssh)
#   .\myssh.ps1 -t                       打印 SCP 文件传输速查 + 当前主机列表
#   .\myssh.ps1 -h                       打印帮助(用法/菜单按键/存储说明)
#   .\myssh.ps1 -c                       把脚本目录加入用户 PATH(免输完整路径)
#   .\myssh.ps1 -g                       引导调用 ssh-keygen 生成本机密钥对
#
# ============================== 参数 ==============================
#   -p / -Port      远程 SSH 端口(对应 ssh 的 -p)
#   -a / -Alias     保存记录时使用的别名(可选;缺省自动生成 "主机名-端口")
#   -t / -Tips      打印 SCP 文件传输速查和当前主机列表,然后退出(不连接)
#   -h / -Help      打印帮助信息,然后退出(不连接)
#   -c / -SetupPath 把脚本目录加入用户级 PATH,然后退出(幂等,已配置则只提示)
#   -g / -GenKey    引导调用 ssh-keygen -t ed25519 生成本机密钥对(交互式,
#                   保存路径与口令由 ssh-keygen 自己问,myssh 不经手口令)
#   Target          第一个位置参数:user@host 或 host(必须以字母/数字开头,
#                   以 "-h" 之类选项被误存为主机记录)
#   Rest            其余参数,原样透传给 ssh.exe
#
# 注意:-p 必须在这里显式声明。因为脚本使用了 [Parameter()] 特性后会成为
#       "高级函数",PowerShell 会把未声明的 -p 当作通用参数 -PipelineVariable
#       的缩写而静默吞掉(不报错),这正是旧版"端口不保存"问题的根源。
param(
    [Alias('p')]
    [string]$Port,
    [Alias('a')]
    [string]$Alias,
    [Alias('t')]
    [switch]$Tips,
    [Alias('h')]
    [switch]$Help,
    [Alias('c')]
    [switch]$SetupPath,
    [Alias('g')]
    [switch]$GenKey,
    [Parameter(Position = 0)]
    [string]$Target,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Rest
)

$ErrorActionPreference = "Stop"
$sshConfigFile   = "$env:USERPROFILE\.ssh\config"
$knownHostsFile  = "$env:USERPROFILE\.ssh\known_hosts"
$legacyHostsFile = "$env:USERPROFILE\ssh_hosts.txt"

# 所有对 config 的写入都使用 "UTF-8 无 BOM" 编码对象(OpenSSH 要求)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# ------------------------------------------------------------------------------
# 函数:Get-SshPath
# 用途:定位 ssh.exe。优先使用系统自带路径,其次从 PATH 里找;
#       都找不到返回 $null。
# 说明:ssh 只在"真正建立连接"时才需要,因此未安装 OpenSSH 也能进菜单
#       管理记录(增/删/导入/编辑),连接时会给出安装提示。
# ------------------------------------------------------------------------------
function Get-SshPath {
    $p = "C:\Windows\System32\OpenSSH\ssh.exe"
    if (Test-Path $p) { return $p }
    $c = Get-Command ssh -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

# ------------------------------------------------------------------------------
# 函数:Invoke-Ssh
# 用途:统一的 ssh 调用入口。先确认 ssh.exe 存在(不存在则打印安装方法),
#       再把参数数组按"逐个独立参数"的方式传给 ssh.exe。
# 参数:Tokens - 要传给 ssh 的参数数组(如 @('user@host','-p','2222'))
# 退出码:记录在 $script:sshExitCode,供调用方判断连接结果——
#         0~254 = 会话正常结束(值是远端 shell 的退出状态);
#         255   = ssh 自身报错(没连上 / 认证失败 / 会话被异常掐断);
#         -1    = 本机没有 ssh.exe(没有发起连接)。
# ------------------------------------------------------------------------------
function Invoke-Ssh {
    param([string[]]$Tokens)
    $exe = Get-SshPath
    if (-not $exe) {
        Write-Host "Error: OpenSSH client not found." -ForegroundColor Red
        Write-Host "Install it: Settings > Apps > Optional Features > OpenSSH Client" -ForegroundColor Yellow
        Write-Host "  (admin PowerShell: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0)" -ForegroundColor Yellow
        $script:sshExitCode = -1
        return
    }
    & $exe @Tokens
    $script:sshExitCode = $LASTEXITCODE
}

# ------------------------------------------------------------------------------
# 函数:Invoke-SshRecord
# 用途:按"一行记录"(如 "user@host -p 2222")建立连接。
# 说明:必须先按空白拆成多个 token 再调用 ssh,否则整行会作为一个
#       参数传给 ssh,被当成主机名导致连接失败(旧版的第二个 bug)。
# ------------------------------------------------------------------------------
function Invoke-SshRecord {
    param([string]$Record)
    $tokens = @($Record -split '\s+' | Where-Object { $_ -ne "" })
    if ($tokens.Count -eq 0) {
        Write-Host "Error: Empty record." -ForegroundColor Red
        return
    }
    Invoke-Ssh -Tokens $tokens
}

# ------------------------------------------------------------------------------
# 函数:Read-HostsFile
# 用途:读取旧版记录文件 ssh_hosts.txt(一行一条记录,Default/GBK 编码)。
# 说明:仅用于首次运行的迁移逻辑,迁移完成后不再使用。
# ------------------------------------------------------------------------------
function Read-HostsFile {
    param([string]$Path)
    $list = @()
    if (Test-Path $Path) {
        foreach ($line in (Get-Content $Path -Encoding Default)) {
            $trimmed = $line.Trim()
            if ($trimmed -ne "") { $list += $trimmed }
        }
    }
    return ,$list
}

# ------------------------------------------------------------------------------
# 函数:Get-SshConfigHosts
# 用途:解析 %USERPROFILE%\.ssh\config,把每个 Host 块变成对象:
#         Alias    - 别名(Host 后第一个不含通配符的名字)
#         HostName - 主机名(缺省时回退为别名)
#         User     - 用户名
#         Port     - 端口(缺省 22)
#         Marked   - 是否为本脚本写入的标记块(可被 'd'/'r' 操作)
# 说明:通配块(如 "Host *")是全局默认配置,不算连接记录,跳过;
#       解析时顺便跟踪 myssh:begin/end 标记,给块内的条目打 Marked 标记。
# ------------------------------------------------------------------------------
function Get-SshConfigHosts {
    $list = @()
    if (-not (Test-Path $sshConfigFile)) { return ,$list }

    $current = $null
    $marked = $false
    foreach ($line in (Get-Content $sshConfigFile -Encoding UTF8)) {
        $trimmed = $line.Trim()
        if ($trimmed -eq "" -or $trimmed.StartsWith("#")) {
            if ($trimmed -match '^# === myssh:begin:') { $marked = $true }
            elseif ($trimmed -match '^# === myssh:end:') { $marked = $false }
            continue
        }

        if ($trimmed -match '^(?i:Host)[\s=]+(.+)$') {
            if ($null -ne $current) { $list += $current }
            $alias = ($Matches[1] -split '\s+' | Where-Object { $_ -notmatch '[*?]' } | Select-Object -First 1)
            if ($alias) {
                $current = [PSCustomObject]@{ Alias = $alias; HostName = ""; User = ""; Port = ""; Marked = $marked }
            } else {
                $current = $null
            }
            continue
        }

        if ($null -ne $current) {
            if     ($trimmed -match '^(?i:HostName)[\s=]+(.+)$') { $current.HostName = $Matches[1].Trim() }
            elseif ($trimmed -match '^(?i:User)[\s=]+(.+)$')     { $current.User     = $Matches[1].Trim() }
            elseif ($trimmed -match '^(?i:Port)[\s=]+(.+)$')     { $current.Port     = $Matches[1].Trim() }
        }
    }
    if ($null -ne $current) { $list += $current }
    return ,$list
}

# ------------------------------------------------------------------------------
# 函数:Add-ConfigBlock
# 用途:向 config 追加一个带 myssh 标记的 Host 块(UTF-8 无 BOM)。
# 说明:若 .ssh 目录不存在会自动创建;若 config 现有内容末尾没有换行,
#       会先补一个换行再追加,避免和已有行粘连。
# ------------------------------------------------------------------------------
function Add-ConfigBlock {
    param([string]$Alias, [string]$HostName, [string]$User, [string]$Port)
    $dir = Split-Path $sshConfigFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $nl = "`r`n"
    $block = "# === myssh:begin:$Alias ===$nl"
    $block += "Host $Alias$nl"
    $block += "    HostName $HostName$nl"
    if ($Port) { $block += "    Port $Port$nl" }
    if ($User) { $block += "    User $User$nl" }
    $block += "# === myssh:end:$Alias ===$nl"

    if (Test-Path $sshConfigFile) {
        $raw = [IO.File]::ReadAllText($sshConfigFile)
        if ($raw.Length -gt 0 -and -not $raw.EndsWith("`n")) { $block = $nl + $block }
    }
    [IO.File]::AppendAllText($sshConfigFile, $block, $utf8NoBom)
}

# ------------------------------------------------------------------------------
# 函数:Remove-ConfigBlock
# 用途:按别名删除 config 中对应的 myssh 标记块。
# 说明:用正则非贪婪匹配 begin/end 标记之间的整段(含标记行本身);
#       没有标记的手写条目永远不会被匹配到,重写后手写内容保持原样。
# ------------------------------------------------------------------------------
function Remove-ConfigBlock {
    param([string]$Alias)
    if (-not (Test-Path $sshConfigFile)) { return }
    $raw = [IO.File]::ReadAllText($sshConfigFile)
    $pat = "(?ms)^# === myssh:begin:" + [regex]::Escape($Alias) + " ===\r?\n.*?# === myssh:end:" + [regex]::Escape($Alias) + " ===\r?\n?"
    $new = $raw -replace $pat, ''
    [IO.File]::WriteAllText($sshConfigFile, $new, $utf8NoBom)
}

# ------------------------------------------------------------------------------
# 函数:Rename-ConfigBlock
# 用途:重命名一个 myssh 标记块的别名(供菜单 'r' 使用)。
# 说明:同时改写块内的 "Host 别名" 行和首尾两个标记行,保证三者一致,
#       之后 'd' 删除、再次 'r' 重命名仍然可用。
#       只在标记块内做替换,手写条目和其他块不受影响。
# 返回:$true = 改名成功;$false = 没找到对应标记块
# ------------------------------------------------------------------------------
function Rename-ConfigBlock {
    param([string]$OldAlias, [string]$NewAlias)
    if (-not (Test-Path $sshConfigFile)) { return $false }
    $raw = [IO.File]::ReadAllText($sshConfigFile)
    $pat = "(?ms)^# === myssh:begin:" + [regex]::Escape($OldAlias) + " ===\r?\n.*?# === myssh:end:" + [regex]::Escape($OldAlias) + " ===\r?\n?"
    $m = [regex]::Match($raw, $pat)
    if (-not $m.Success) { return $false }

    $block = $m.Value
    $block = $block -replace ('myssh:begin:' + [regex]::Escape($OldAlias)), ('myssh:begin:' + $NewAlias)
    $block = $block -replace ('myssh:end:' + [regex]::Escape($OldAlias)), ('myssh:end:' + $NewAlias)
    $block = $block -replace ("(?m)^Host " + [regex]::Escape($OldAlias) + "\r?$"), ("Host " + $NewAlias)

    $raw = $raw.Remove($m.Index, $m.Length).Insert($m.Index, $block)
    [IO.File]::WriteAllText($sshConfigFile, $raw, $utf8NoBom)
    return $true
}

# ------------------------------------------------------------------------------
# 函数:Get-ConfigMarkerIssues
# 用途:校验 config 里 myssh 标记块的一致性,返回问题描述列表(空 = 一致)。
# 检查:begin/end 标记必须成对出现且别名相同;标记别名必须与块内
#       Host 行的别名一致(否则 'd' 删除、'r' 重命名会找不到块)。
# 场景:用户按 'e' 在记事本里手改了标记块内容后,由 'e' 分支自动调用。
# ------------------------------------------------------------------------------
function Get-ConfigMarkerIssues {
    $issues = @()
    if (-not (Test-Path $sshConfigFile)) { return ,$issues }

    $marker = $null
    $hostAlias = $null
    foreach ($line in (Get-Content $sshConfigFile -Encoding UTF8)) {
        $t = $line.Trim()
        if ($t -match '^# === myssh:begin:(.+?) ===$') {
            if ($null -ne $marker) { $issues += "unclosed marker block '$marker' (missing end marker)" }
            $marker = $Matches[1]
            $hostAlias = $null
            continue
        }
        if ($t -match '^# === myssh:end:(.+?) ===$') {
            $endAlias = $Matches[1]
            if ($null -eq $marker) {
                $issues += "end marker '$endAlias' without a begin marker"
            } else {
                if ($marker -ne $endAlias) { $issues += "begin marker '$marker' does not match end marker '$endAlias'" }
                if ($null -eq $hostAlias) { $issues += "marked block '$marker' contains no usable Host line" }
                elseif ($hostAlias -ne $marker) { $issues += "alias mismatch: markers say '$marker' but Host line says '$hostAlias'" }
            }
            $marker = $null
            $hostAlias = $null
            continue
        }
        if ($null -ne $marker -and $null -eq $hostAlias -and $t -match '^(?i:Host)[\s=]+(.+)$') {
            $hostAlias = ($Matches[1] -split '\s+' | Where-Object { $_ -notmatch '[*?]' } | Select-Object -First 1)
        }
    }
    if ($null -ne $marker) { $issues += "unclosed marker block '$marker' (missing end marker)" }
    return ,$issues
}

# ------------------------------------------------------------------------------
# 函数:Repair-ConfigMarkers
# 用途:自动修复"标记别名与块内 Host 别名不一致"的标记块——
#       以 Host 行的别名为准(那是用户手改的结果),同步改写首尾标记行。
# 返回:修复的块数(0 = 没有可自动修复的,如缺少标记行、缺少 Host 行)。
# ------------------------------------------------------------------------------
function Repair-ConfigMarkers {
    if (-not (Test-Path $sshConfigFile)) { return 0 }
    $raw = [IO.File]::ReadAllText($sshConfigFile)
    $pattern = "(?ms)^# === myssh:begin:(?<begin>.+?) ===\r?\n.*?^# === myssh:end:(?<end>.+?) ===(?:\r?\n|$)"

    $fixed = 0
    $sb = New-Object System.Text.StringBuilder
    $pos = 0
    foreach ($m in [regex]::Matches($raw, $pattern)) {
        [void]$sb.Append($raw.Substring($pos, $m.Index - $pos))
        $block = $m.Value
        $markAlias = $m.Groups['begin'].Value
        $endAlias = $m.Groups['end'].Value

        # 匹配段里又出现了新的 begin 标记,说明中间夹着未闭合的块,
        # 自动修复可能跨块误改 —— 跳过,留给手工处理。
        if (([regex]::Matches($block, 'myssh:begin:')).Count -gt 1) {
            [void]$sb.Append($block)
            $pos = $m.Index + $m.Length
            continue
        }

        # 块内第一行有效 Host 的别名(与 Get-SshConfigHosts 同规则:第一个非通配 token)
        $hostAlias = $null
        foreach ($bl in ($block -split "\r?\n")) {
            $t = $bl.Trim()
            if ($t -match '^(?i:Host)[\s=]+(.+)$') {
                $hostAlias = ($Matches[1] -split '\s+' | Where-Object { $_ -notmatch '[*?]' } | Select-Object -First 1)
                break
            }
        }

        if ($hostAlias -and $hostAlias -ne $markAlias) {
            $block = $block -replace ('myssh:begin:' + [regex]::Escape($markAlias)), ('myssh:begin:' + $hostAlias)
            $block = $block -replace ('myssh:end:' + [regex]::Escape($endAlias)), ('myssh:end:' + $hostAlias)
            $fixed++
        }
        [void]$sb.Append($block)
        $pos = $m.Index + $m.Length
    }
    [void]$sb.Append($raw.Substring($pos))

    if ($fixed -gt 0) { [IO.File]::WriteAllText($sshConfigFile, $sb.ToString(), $utf8NoBom) }
    return $fixed
}

# ------------------------------------------------------------------------------
# 函数:Add-SshRecord  (核心写入逻辑)
# 用途:把一行记录 "user@host -p port" 解析后写入 config(带标记块)。
# 去重:同一 user@host:port 已存在时不再添加,直接复用现有别名;
#       开关 -AnyUser 表示只按 host:port 去重(供 'i' 导入使用,
#       因为 known_hosts 里没有用户名信息)。
# 别名:优先使用 -PreferredAlias 指定的别名(合法且未被占用时);
#       否则自动生成 "主机名-端口"(-p 22 时省略端口);若与现有别名冲突,
#       依次尝试加 "-用户名"、"-2"、"-3" ...,保证全局唯一,
#       且绝不会撞上手写的 Host 别名。
# 返回:@{ Alias = 别名; Added = $true/$false(是否新写入) }
# ------------------------------------------------------------------------------
function Add-SshRecord {
    param([string]$Record, [switch]$AnyUser, [string]$PreferredAlias)
    $tokens = @($Record -split '\s+' | Where-Object { $_ -ne "" })
    if ($tokens.Count -eq 0) { return $null }

    $user = ""
    $hostName = $tokens[0]
    if ($hostName -match '^(.+)@(.+)$') {
        $user = $Matches[1]
        $hostName = $Matches[2]
    }
    $port = ""
    for ($k = 0; $k -lt ($tokens.Count - 1); $k++) {
        if ($tokens[$k] -eq '-p') { $port = $tokens[$k + 1]; break }
    }

    # 已配置过(同 user@host:port)?-> 复用现有别名
    $all = Get-SshConfigHosts
    $myPort = $port; if ($myPort -eq "") { $myPort = "22" }
    foreach ($e in $all) {
        $eh = $e.HostName; if ($eh -eq "") { $eh = $e.Alias }
        $ep = $e.Port;     if ($ep -eq "") { $ep = "22" }
        $userMatch = ($e.User -eq $user) -or $AnyUser
        if ($eh -eq $hostName -and $ep -eq $myPort -and $userMatch) {
            return @{ Alias = $e.Alias; Added = $false }
        }
    }

    # 生成别名:优先用指定的,不合法或被占用则回落到自动生成
    $taken = @($all | ForEach-Object { $_.Alias })
    if ($PreferredAlias -notmatch '^[A-Za-z0-9._-]+$') { $PreferredAlias = "" }
    $alias = ""
    if ($PreferredAlias -ne "" -and $taken -notcontains $PreferredAlias) {
        $alias = $PreferredAlias
    }
    if ($alias -eq "") {
        $base = ($hostName -replace '[^A-Za-z0-9._-]', '-')
        if ($port -ne "" -and $port -ne "22") { $base = "$base-$port" }
        $alias = $base
        if ($taken -contains $alias -and $user -ne "") {
            $cand = "$base-$user"
            if ($taken -notcontains $cand) { $alias = $cand }
        }
        $n = 2
        while ($taken -contains $alias) { $alias = "$base-$n"; $n++ }
    }

    Add-ConfigBlock -Alias $alias -HostName $hostName -User $user -Port $port
    return @{ Alias = $alias; Added = $true }
}

# ------------------------------------------------------------------------------
# 函数:Format-Entry
# 用途:一条记录的"目标"显示串:"user@host"
#       (别名由调用方按列宽对齐后拼接;端口由调用方单独配色显示)。
# ------------------------------------------------------------------------------
function Format-Entry {
    param($e)
    $h = $e.HostName; if ($h -eq "") { $h = $e.Alias }
    $s = ""
    if ($e.User) { $s += "$($e.User)@" }
    $s += $h
    return $s
}

# ------------------------------------------------------------------------------
# 函数:Write-HostTable
# 用途:按统一配色输出主机表格行(菜单与 -t 速查共用):
#       编号(Yellow) + 别名(White) + 目标(Gray) + 端口(DarkYellow)。
#       所有条目同一样式(单一列表),不区分是否由脚本管理。
# 依赖:$script:aliasWidth 需由调用方预先计算。
# ------------------------------------------------------------------------------
function Write-HostTable {
    param($Rows, [int]$StartIndex)
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        $e = $Rows[$i]
        Write-Host ("  {0,3}  " -f ($StartIndex + $i)) -ForegroundColor Yellow -NoNewline
        Write-Host $e.Alias.PadRight($script:aliasWidth) -ForegroundColor White -NoNewline
        Write-Host (Format-Entry $e) -ForegroundColor Gray -NoNewline
        if ($e.Port) {
            Write-Host "  -p $($e.Port)" -ForegroundColor DarkYellow
        } else {
            Write-Host ""
        }
    }
}

# ------------------------------------------------------------------------------
# 函数:Setup-MysshPath
# 用途:把脚本所在目录追加到用户级 PATH(注册表 HKCU\Environment\Path),
#       让用户在任意位置直接输入 myssh 调用。幂等:已在 PATH 中则只提示。
# 实现:- 以 ExpandString 类型写回,保住已有 %VAR% 引用不被写死;
#       - 写入后广播 WM_SETTINGCHANGE,让资源管理器新开的进程立即可见;
#       - 同步更新当前进程 $env:Path;
#       - 只动用户级,不需要管理员权限。
# ------------------------------------------------------------------------------
function Setup-MysshPath {
    $dir = $PSScriptRoot
    if (-not $dir) { $dir = (Get-Location).Path }
    $dirNorm = $dir.TrimEnd('\').ToLower()

    # 已在当前进程 PATH 中 -> 视为已配置
    $sessParts = @($env:Path -split ';' | Where-Object { $_ -ne '' })
    foreach ($p in $sessParts) {
        if ($p.TrimEnd('\').ToLower() -eq $dirNorm) {
            Write-Host "[i] Already configured: $dir is in PATH." -ForegroundColor Yellow
            return
        }
    }

    # 读用户级注册表 PATH(不展开变量,保留原样)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    $cur = $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $parts = @()
    if ($cur) { $parts = @($cur -split ';' | Where-Object { $_ -ne '' }) }
    foreach ($p in $parts) {
        if ($p.TrimEnd('\').ToLower() -eq $dirNorm) {
            # 注册表里已有但当前进程未继承(比如刚写入还没开新终端)
            $key.Close()
            $env:Path = "$env:Path;$dir"
            Write-Host "[i] Already in user PATH: $dir (open a NEW terminal to use)." -ForegroundColor Yellow
            return
        }
    }

    # 追加并写回(ExpandString)
    $new = ($parts + $dir) -join ';'
    $key.SetValue('Path', $new, [Microsoft.Win32.RegistryValueKind]::ExpandString)
    $key.Close()

    # 广播环境变量变更(WM_SETTINGCHANGE),新开的终端立即生效
    Add-Type -Namespace Win32 -Name NativeMethods -MemberDefinition @'
        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
        public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@ -ErrorAction SilentlyContinue
    $res = [UIntPtr]::Zero
    [void][Win32.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$res)

    # 当前进程立即生效
    $env:Path = "$env:Path;$dir"

    Write-Host "[+] Added to user PATH: $dir" -ForegroundColor Green
    Write-Host "    Open a NEW terminal, then 'myssh' works from anywhere." -ForegroundColor Gray
    Write-Host "    Undo: Settings > System > About > Advanced system settings >" -ForegroundColor DarkGray
    Write-Host "          Environment Variables > user 'Path' -> remove this directory." -ForegroundColor DarkGray
}

# ==============================
# 开关:-c -> 把脚本目录加入用户 PATH,然后退出
# ==============================
if ($SetupPath) {
    Setup-MysshPath
    exit 0
}

# ------------------------------------------------------------------------------
# 函数:Get-KeygenPath
# 用途:定位 ssh-keygen.exe(与 ssh.exe 同目录:优先系统自带,其次 PATH);
#       找不到返回 $null。
# ------------------------------------------------------------------------------
function Get-KeygenPath {
    $p = "C:\Windows\System32\OpenSSH\ssh-keygen.exe"
    if (Test-Path $p) { return $p }
    $c = Get-Command ssh-keygen -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

# ------------------------------------------------------------------------------
# 函数:Test-KeyNoPassphrase
# 用途:判断私钥是否"没有口令"——直接解析私钥文件,不调用 ssh-keygen。
#       旧 PEM 格式:加密文件含 "Proc-Type: ...,ENCRYPTED" 头;
#       新 OpenSSH 格式:base64 解码后含 "bcrypt"/"aes256-ctr" 即有口令。
#       解析失败按"有口令"处理(保守方向:不去动它)。
# 说明:不用 `ssh-keygen -y -P ""` 检测——PowerShell 5.1 传给原生命令的
#       空字符串参数会被丢弃,-P 变成缺参,检测行为不可靠。
# ------------------------------------------------------------------------------
function Test-KeyNoPassphrase {
    param([string]$KeyPath)
    try {
        $lines = Get-Content $KeyPath -Encoding ASCII
    } catch { return $false }
    if ($lines -match '^Proc-Type: .*ENCRYPTED') { return $false }
    $body = ($lines | Where-Object { $_ -notmatch '^-----' }) -join ''
    if ($body -eq '') { return $false }
    try {
        $raw = [Text.Encoding]::ASCII.GetString([Convert]::FromBase64String($body))
        return ($raw -notmatch 'bcrypt|aes256-ctr')
    } catch { return $false }
}

# ------------------------------------------------------------------------------
# 函数:Show-GenKeyFooter
# 用途:-g 流程结束时的公共收尾:密钥位置说明、推送公钥命令模板(仅新生成
#       时显示)、ssh-agent 提示(只打印命令,不自动修改系统服务)。
# ------------------------------------------------------------------------------
function Show-GenKeyFooter {
    param([bool]$ShowPush)
    $sshDir = "$env:USERPROFILE\.ssh"
    Write-Host ""
    Write-Host ("    {0}  " -f "$sshDir\id_ed25519") -NoNewline
    Write-Host "(私钥:保密,绝不外传/提交 git)" -ForegroundColor DarkGray
    Write-Host ("    {0}  " -f "$sshDir\id_ed25519.pub") -NoNewline
    Write-Host "(公钥:可放心分发)" -ForegroundColor DarkGray
    if ($ShowPush) {
        Write-Host "    下一步:把公钥推到服务器实现免密(推送时需输一次服务器密码):" -ForegroundColor Cyan
        Write-Host '      ssh <别名> "echo ''$(Get-Content ~\.ssh\id_ed25519.pub)'' >> ~/.ssh/authorized_keys"' -ForegroundColor Gray
    }
    Write-Host "    提示:设置口令后每次连接会要求输入一次;想少输可启用 ssh-agent" -ForegroundColor DarkGray
    Write-Host "          (管理员 PowerShell): Get-Service ssh-agent | Set-Service -StartupType Automatic" -ForegroundColor DarkGray
    Write-Host "                             Start-Service ssh-agent" -ForegroundColor DarkGray
    Write-Host "          启用后首次使用输一次口令,agent 记在内存;myssh 不会自动修改该服务。" -ForegroundColor DarkGray
}

# ==============================
# 开关:-g -> 引导生成 SSH 密钥对 / 给现有密钥设置口令,然后退出
# 说明:生成只传必须参数 -t ed25519;保存路径与口令由 ssh-keygen 交互式询问
#       (刻意不用 -N:口令上命令行会进进程列表/历史,myssh 不经手口令)。
# ==============================
if ($GenKey) {
    $kg = Get-KeygenPath
    if (-not $kg) {
        Write-Host "错误: 未找到 ssh-keygen,请先安装 OpenSSH 客户端" -ForegroundColor Red
        Write-Host "      设置 > 应用 > 可选功能 > OpenSSH 客户端" -ForegroundColor Yellow
        exit 1
    }

    $sshDir = "$env:USERPROFILE\.ssh"

    # ---------- 检测已有密钥 ----------
    $found = @()
    foreach ($n in @('id_ed25519', 'id_ecdsa', 'id_rsa')) {
        if ((Test-Path (Join-Path $sshDir $n)) -and (Test-Path (Join-Path $sshDir "$n.pub"))) {
            $found += $n
        }
    }

    $action = ""    # new / addpass:<名称>

    if ($found.Count -eq 0) {
        $action = "new"
    }
    else {
        Write-Host "[i] 检测到已有密钥对:" -ForegroundColor Yellow
        foreach ($n in $found) {
            $comment = ((Get-Content (Join-Path $sshDir "$n.pub") -TotalCount 1) -split '\s+') | Select-Object -Last 1
            $state = "已设口令"
            if (Test-KeyNoPassphrase (Join-Path $sshDir $n)) { $state = "无口令" }
            Write-Host ("    {0}  注释: {1}  [{2}]" -f $n, $comment, $state) -ForegroundColor Yellow
        }
        Write-Host ""

        $noPassKeys = @()
        foreach ($n in $found) {
            if (Test-KeyNoPassphrase (Join-Path $sshDir $n)) { $noPassKeys += $n }
        }

        if ($noPassKeys.Count -gt 0) {
            # 有无口令的密钥:默认就地加口令(公钥不变,服务器零影响)
            $target = $noPassKeys[0]
            Write-Host ("[!] {0} 没有口令保护:文件被拿走即可冒用。" -f $target) -ForegroundColor DarkYellow
            Write-Host "[i] 推荐:就地给它加口令——公钥不变,所有已配置的服务器不受影响;" -ForegroundColor Cyan
            Write-Host "    也可以改为生成一把全新密钥(需要向所有服务器重新推送公钥)。" -ForegroundColor Gray
            $ans = (Read-Host "给 $target 加口令?(回车/y=加口令[推荐] / n=生成新密钥)").Trim()
            if ($ans -eq '' -or $ans -eq 'y' -or $ans -eq 'Y') { $action = "addpass:$target" }
            else { $action = "new" }
        }
        else {
            Write-Host "[i] 现有密钥均已设置口令,处于保护状态。" -ForegroundColor Green
            $ans = (Read-Host "仍要生成一把新密钥?(y/n)").Trim()
            if ($ans -eq 'y' -or $ans -eq 'Y') { $action = "new" }
            else {
                Write-Host "[i] 完成,未做任何更改。" -ForegroundColor Yellow
                exit 0
            }
        }
    }

    # ---------- 分支一:给现有密钥就地加口令 ----------
    if ($action -like "addpass:*") {
        $keyPath = Join-Path $sshDir ($action -replace '^addpass:', '')
        Write-Host ""
        Write-Host "[i] 即将运行: ssh-keygen -p(修改口令)" -ForegroundColor Cyan
        Write-Host "    它会依次问:旧口令(当前为空,直接回车)、新口令两遍。" -ForegroundColor Gray
        Write-Host "    口令只交给 ssh-keygen,myssh 不经手;忘记口令无法找回。" -ForegroundColor DarkGray
        Write-Host ""
        & $kg -p -f $keyPath
        if ($LASTEXITCODE -eq 0 -and -not (Test-KeyNoPassphrase $keyPath)) {
            Write-Host ""
            Write-Host "[+] 口令设置成功。" -ForegroundColor Green
            Show-GenKeyFooter -ShowPush $false
        }
        else {
            Write-Host "[-] 口令未设置成功(退出码 $LASTEXITCODE)。" -ForegroundColor Yellow
        }
        exit 0
    }

    # ---------- 分支二:生成新密钥 ----------
    Write-Host ""
    Write-Host "[i] 即将运行: ssh-keygen -t ed25519" -ForegroundColor Cyan
    Write-Host "    它会依次问三件事:" -ForegroundColor Gray
    Write-Host "      1. 保存路径        -> 直接回车,使用默认 (~\.ssh\id_ed25519)" -ForegroundColor Gray
    Write-Host "      2. passphrase 口令  -> 建议设置:给私钥文件上锁,每次连接时输入一次" -ForegroundColor Gray
    Write-Host "      3. 再输一遍口令确认" -ForegroundColor Gray
    Write-Host "    口令只交给 ssh-keygen,myssh 不经手;忘记口令无法找回。" -ForegroundColor DarkGray
    if (Test-Path (Join-Path $sshDir 'id_ed25519')) {
        Write-Host "    注意:默认路径已有密钥,它还会问一次 Overwrite (y/n)。" -ForegroundColor DarkYellow
    }
    Write-Host ""

    & $kg -t ed25519
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[-] ssh-keygen 退出码 $LASTEXITCODE(未生成或已取消)。" -ForegroundColor Yellow
        exit 0
    }

    $newKey = Join-Path $sshDir "id_ed25519"
    $newPub = "$newKey.pub"
    if (-not (Test-Path $newPub)) {
        Write-Host "[-] 未检测到新生成的公钥($newPub)。" -ForegroundColor Yellow
        exit 0
    }

    # ---------- 生成后验证:口令为空则提供补救 ----------
    if (Test-KeyNoPassphrase $newKey) {
        Write-Host ""
        $ans = (Read-Host "[!] 检测到口令为空——使用时不会被要求输口令,文件被拿走即可冒用。现在补设吗?(y/n)").Trim()
        if ($ans -eq 'y' -or $ans -eq 'Y') {
            & $kg -p -f $newKey
            if (-not (Test-KeyNoPassphrase $newKey)) {
                Write-Host "[+] 口令设置成功。" -ForegroundColor Green
            }
            else {
                Write-Host "[!] 仍未设置口令。" -ForegroundColor Red
            }
        }
        else {
            Write-Host "[!] 已跳过:此密钥没有口令保护,任何拿到私钥文件的人都可以冒用你。" -ForegroundColor Red
            Write-Host "    后悔随时可补: ssh-keygen -p -f ~\.ssh\id_ed25519" -ForegroundColor DarkYellow
        }
    }
    else {
        Write-Host "[+] 密钥已生成,且带有口令保护。" -ForegroundColor Green
    }

    Show-GenKeyFooter -ShowPush $true
    exit 0
}

# ==============================
# 开关:-h -> 打印帮助信息,然后退出
# ==============================
if ($Help) {
    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "  ║         myssh - Usage & Help         ║" -ForegroundColor Cyan
    Write-Host "  ╚══════════════════════════════════════╝" -ForegroundColor Cyan
    Write-Host ""

    Write-Host "  用法:" -ForegroundColor Cyan
    Write-Host "    myssh                          交互式菜单" -ForegroundColor Gray
    Write-Host "    myssh user@host                直接连接;连上后自动存入主机列表(已有则忽略)" -ForegroundColor Gray
    Write-Host "    myssh user@host -p 2222        指定端口连接(端口一定保留)" -ForegroundColor Gray
    Write-Host "    myssh user@host -a aliyun      新主机以该别名保存(别名不传给 ssh)" -ForegroundColor Gray
    Write-Host "    myssh -t                       SCP 文件传输速查 + 当前主机列表" -ForegroundColor Gray
    Write-Host "    myssh -c                       把脚本目录加入用户 PATH(免完整路径)" -ForegroundColor Gray
    Write-Host "    myssh -g                       引导生成 SSH 密钥对 / 给现有密钥加口令" -ForegroundColor Gray
    Write-Host "    myssh -h                       本帮助" -ForegroundColor Gray
    Write-Host ""

    Write-Host "  菜单按键:" -ForegroundColor Cyan
    Write-Host "    数字 连接  |  n 添加  |  r 重命名  |  d 删除(myssh 记录)" -ForegroundColor Gray
    Write-Host "    c 加入 PATH  |  e 编辑 config  |  i 导入 known_hosts" -ForegroundColor Gray
    Write-Host "    k 推送公钥到主机(免密)  |  q 退出" -ForegroundColor Gray
    Write-Host ""

    Write-Host "  存储(遵循 Windows OpenSSH 习惯,都在 ~/.ssh\ 下):" -ForegroundColor Cyan
    Write-Host "    记录   = config(标准 Host 块,脚本写入的带标记)" -ForegroundColor Gray
    Write-Host "    导入源 = known_hosts(只读)" -ForegroundColor Gray
    Write-Host ""

    Write-Host "  提示:主机记录必须是 user@host 或 host,以字母/数字开头;" -ForegroundColor DarkGray
    Write-Host "        连接正常结束后主机自动进入列表;ssh 以 255 结束(没连上)则不记录。" -ForegroundColor DarkGray
    Write-Host "        其余 ssh 选项(-i、-o、-v 等)写在 -- 之后: myssh user@host -- -i key.pem" -ForegroundColor DarkGray
    Write-Host ""
    exit 0
}

# ==============================
# 开关:-t -> 打印 SCP 文件传输速查 + 当前主机列表,然后退出
# ==============================
if ($Tips) {
    $all = Get-SshConfigHosts
    # 单一列表:脚本管理的记录在前、手写条目在后,连续编号(与菜单一致)
    $tipRows = @(@($all | Where-Object { $_.Marked }) + @($all | Where-Object { -not $_.Marked }))

    # 示例命令里代入第一个别名(没有记录时用占位符)
    $first = $null
    if ($tipRows.Count -gt 0) { $first = $tipRows[0].Alias }
    if (-not $first) { $first = "<别名>" }

    # 别名列宽(与菜单同规则:最长别名 + 2)
    $script:aliasWidth = 5
    foreach ($e in $all) {
        if ($e.Alias.Length -gt $script:aliasWidth) { $script:aliasWidth = $e.Alias.Length }
    }
    $script:aliasWidth += 2

    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "  ║        SCP File Transfer Tips        ║" -ForegroundColor Cyan
    Write-Host "  ╚══════════════════════════════════════╝" -ForegroundColor Cyan
    Write-Host ""

    Write-Host ("  {0,-56}" -f "scp report.pdf ${first}:/tmp/") -ForegroundColor Gray -NoNewline
    Write-Host "# 上传(端口自动生效,不用 -P)" -ForegroundColor DarkGray
    Write-Host ("  {0,-56}" -f "scp ${first}:/var/log/app.log .") -ForegroundColor Gray -NoNewline
    Write-Host "# 下载到当前目录" -ForegroundColor DarkGray
    Write-Host ("  {0,-56}" -f "scp -r mydir ${first}:/opt/") -ForegroundColor Gray -NoNewline
    Write-Host "# 整个目录" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  提示:把 $first 换成下面任意别名;远程路径是 Linux 风格(/tmp/、~/);路径带空格要加引号" -ForegroundColor DarkGray
    Write-Host ""

    Write-Host "  当前已保存的主机:" -ForegroundColor Cyan
    if ($tipRows.Count -eq 0) {
        Write-Host "    (还没有记录 - 先运行 .\myssh.ps1 用 'n' 添加或 'i' 导入)" -ForegroundColor DarkGray
    } else {
        Write-Host ("    #  {0}TARGET" -f "ALIAS".PadRight($script:aliasWidth)) -ForegroundColor DarkGray
        Write-HostTable -Rows $tipRows -StartIndex 1
    }
    Write-Host ""
    exit 0
}

# ==============================
# 模式一:带参数调用 -> 直接连接,连接成功后自动保存到主机列表
# 说明:记录在 ssh 退出之后才写入——
#       连接过(ssh 正常结束)的主机  -> 写入列表,下次可按编号/别名直连;
#       列表里已有同一 user@host:port -> 忽略,不重复添加;
#       没连上(地址/用户名打错、密码错误、认证时取消,ssh 以 255 结束)
#                                    -> 不写入,不把连不上的主机塞进列表。
# ==============================
$sshArgs = @()
if ($Target) { $sshArgs += @($Target -split '\s+' | Where-Object { $_ -ne "" }) }
if ($Port)   { $sshArgs += @('-p', $Port) }
if ($Rest)   { $sshArgs += @($Rest) }

if ($sshArgs.Count -gt 0) {
    $cmd = ($sshArgs -join " ").Trim()

    if ([string]::IsNullOrEmpty($cmd)) {
        Write-Host "Error: Empty command." -ForegroundColor Red
        exit 1
    }

    # 第一个 token 必须是 host 或 user@host(以字母/数字开头,防止把 -h 之类选项误存为记录)
    if ($sshArgs[0] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*(@[A-Za-z0-9][A-Za-z0-9._-]*)?$') {
        Write-Host "Error: Invalid target '$($sshArgs[0])' (expected user@host)." -ForegroundColor Red
        exit 1
    }

    # 先连接。每个 token(含 -p <端口>)都作为独立参数传给 ssh.exe
    Invoke-Ssh -Tokens $sshArgs
    $sshCode = $script:sshExitCode

    # 255 = 没连上 / 会话被异常掐断;负数 = 未正常结束(本机没有 ssh.exe 时为 -1)
    if ($sshCode -eq 255 -or $sshCode -lt 0) {
        if ($sshCode -ne -1) {
            Write-Host "[-] ssh exited with code $sshCode; host not added." -ForegroundColor Yellow
        }
        exit $sshCode
    }

    # 连接成功过 -> 写入主机列表。-a 指定的别名只用于保存记录,不会传给 ssh;
    # 已在列表中的主机由 Add-SshRecord 识别并直接返回现有别名,不重复添加
    $r = Add-SshRecord $cmd -PreferredAlias $Alias
    if ($r -and $r.Added) {
        Write-Host "[+] Added new host: $cmd  (alias: $($r.Alias))" -ForegroundColor Green
    }
    exit $sshCode
}

# ==============================
# 模式二:交互式菜单
# ==============================

# ------------------------------------------------------------------------------
# 函数:Write-SectionHeader
# 用途:输出分节标题,形如 "── 标题 ─────────"(与顶部标题框同宽,深青色)。
# ------------------------------------------------------------------------------
function Write-SectionHeader {
    param([string]$Text)
    $label = " $Text "
    $lineLen = 40 - $label.Length
    if ($lineLen -lt 3) { $lineLen = 3 }
    Write-Host ("  {0}{1}" -f $label, ("─" * $lineLen)) -ForegroundColor DarkCyan
}

# ------------------------------------------------------------------------------
# 函数:Show-Menu
# 用途:重新解析 config 并渲染彩色菜单(Windows Terminal 16 色):
#         顶部标题框 Cyan;分节标题 DarkCyan 带横线;表头 DarkGray;
#         记录行 = 编号 Yellow + 别名 White + 目标 Gray + 端口 DarkYellow;
#         底部按键帮助 = 键名 Yellow + 说明 DarkGray。
#       主机列表为单一列表、统一编号:config 里的全部条目(脚本管理的
#       标记块 + 手写条目)一视同仁,不区分来源;别名列宽按最长别名动态对齐。
#       'd' 删除 / 'r' 重命名仍只作用于标记块(手写条目请用 'e' 编辑)。
# ------------------------------------------------------------------------------
function Show-Menu {
    $script:configHosts = Get-SshConfigHosts
    $script:marked = @($script:configHosts | Where-Object { $_.Marked })
    $script:manual = @($script:configHosts | Where-Object { -not $_.Marked })

    # 别名列宽 = 所有条目里最长的别名 + 2(至少容纳表头 "ALIAS" + 间距)
    $script:aliasWidth = 5
    foreach ($e in $script:configHosts) {
        if ($e.Alias.Length -gt $script:aliasWidth) { $script:aliasWidth = $e.Alias.Length }
    }
    $script:aliasWidth += 2

    try { Clear-Host } catch { }

    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "  ║           SSH Host Manager           ║" -ForegroundColor Cyan
    Write-Host "  ╚══════════════════════════════════════╝" -ForegroundColor Cyan
    Write-Host ""

    # 单一列表:脚本管理的记录在前、手写条目在后,统一编号、统一配色,
    # 不区分由谁管理(与 -t 打印的列表一致)
    $script:rows = @($script:marked + $script:manual)
    Write-SectionHeader "SSH records"
    if ($script:rows.Count -eq 0) {
        Write-Host "    (no records yet - 'n' to add, 'i' to import known_hosts)" -ForegroundColor DarkGray
    } else {
        Write-Host ("    #  {0}TARGET" -f "ALIAS".PadRight($script:aliasWidth)) -ForegroundColor DarkGray
        Write-HostTable -Rows $script:rows -StartIndex 1
    }

    Write-Host ""
    $total = $script:rows.Count
    $keys = @()
    if ($total -gt 0) { $keys += @("[1-$total]", "connect") }
    $keys += @("[n]", "add"), @("[r]", "rename"), @("[d]", "delete"), @("[c]", "PATH"), @("[e]", "edit"), @("[i]", "import"), @("[k]", "pushkey"), @("[q]", "quit")
    Write-Host "  " -NoNewline
    for ($k = 0; $k -lt $keys.Count; $k += 2) {
        Write-Host $keys[$k] -ForegroundColor Yellow -NoNewline
        Write-Host " $($keys[$k + 1])   " -ForegroundColor DarkGray -NoNewline
    }
    Write-Host ""

    # 未配置 PATH 时显示一行非阻塞提示(已配置则不显示)
    $dirNorm = "$PSScriptRoot".TrimEnd('\').ToLower()
    $pathConfigured = $false
    foreach ($p in @($env:Path -split ';' | Where-Object { $_ -ne '' })) {
        if ($p.TrimEnd('\').ToLower() -eq $dirNorm) { $pathConfigured = $true; break }
    }
    if (-not $pathConfigured) {
        Write-Host "  Tip: press 'c' (or run 'myssh -c') to add this directory to PATH," -ForegroundColor DarkYellow
        Write-Host "  then 'myssh' works from anywhere. New terminals pick it up." -ForegroundColor DarkYellow
    }
    Write-Host ""
}

# ------------------------------------------------------------------------------
# 函数:Get-LocalPubKey
# 用途:选择本机要推送的公钥,返回 .pub 完整路径(没有/取消返回 $null)。
# 规则:优先 id_ed25519;只有一把直接用;多把列出让用户选(回车默认 1);
#       一把都没有则引导先运行 myssh -g 生成。
# ------------------------------------------------------------------------------
function Get-LocalPubKey {
    $sshDir = "$env:USERPROFILE\.ssh"
    $cands = @()
    foreach ($n in @('id_ed25519', 'id_ecdsa', 'id_rsa')) {
        if ((Test-Path (Join-Path $sshDir $n)) -and (Test-Path (Join-Path $sshDir "$n.pub"))) {
            $cands += (Join-Path $sshDir "$n.pub")
        }
    }
    if ($cands.Count -eq 0) {
        Write-Host "[!] 未检测到本机密钥对(~/.ssh/id_ed25519 等)。" -ForegroundColor Red
        Write-Host "    先运行: myssh -g  生成密钥(建议同时设置口令)。" -ForegroundColor Yellow
        return $null
    }
    if ($cands.Count -eq 1) { return $cands[0] }

    Write-Host "[i] 检测到多把密钥:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $cands.Count; $i++) {
        $cmt = (((Get-Content $cands[$i] -TotalCount 1) -split ' ') | Select-Object -Last 1)
        Write-Host ("    {0}. {1}  ({2})" -f ($i + 1), (Split-Path $cands[$i] -Leaf), $cmt) -ForegroundColor Yellow
    }
    $ans = (Read-Host "选择要推送的公钥 (回车=1)").Trim()
    $idx = 1
    if ($ans -match '^\d+$') { $idx = [int]$ans }
    if ($idx -lt 1 -or $idx -gt $cands.Count) { $idx = 1 }
    return $cands[$idx - 1]
}

# ------------------------------------------------------------------------------
# 函数:Invoke-KeyPush  (菜单 'k')
# 用途:把本机公钥推送到选中的主机,等效 ssh-copy-id(Windows OpenSSH 没带)。
# 选主机:输入菜单编号(含手写区)或别名——别名决定"用户@主机",所见即所得。
# 推送:单连接幂等命令(建目录+修权限+grep 查重+按需追加),重复执行无副作用;
#       公钥作为命令行参数传递(echo '...'),避开 PowerShell 管道写入 CRLF 的坑。
# 验证:可选运行 ssh -o PasswordAuthentication=no(不用 BatchMode——它会连
#       密钥口令提示一起禁掉,密钥带口令且未开 agent 时会假失败);
#       失败时提示检查服务器 PubkeyAuthentication(常见坑)。
# ------------------------------------------------------------------------------
function Invoke-KeyPush {
    if (-not (Get-SshPath)) {
        Write-Host "Error: OpenSSH client not found (install it first)." -ForegroundColor Red
        return
    }
    $pubPath = Get-LocalPubKey
    if (-not $pubPath) { return }

    $total = $script:marked.Count + $script:manual.Count
    if ($total -eq 0) {
        Write-Host "[!] 还没有任何主机记录,先 'n' 添加或 'i' 导入。" -ForegroundColor Red
        return
    }

    $sel = (Read-Host "推送到哪台?输入编号 (1-$total) 或别名").Trim()
    if ([string]::IsNullOrEmpty($sel)) { return }

    $entry = $null
    $mc = $script:marked.Count
    if ($sel -match '^\d+$') {
        $num = [int]$sel
        if ($num -ge 1 -and $num -le $mc) { $entry = $script:marked[$num - 1] }
        elseif ($num -gt $mc -and $num -le $total) { $entry = $script:manual[$num - $mc - 1] }
        else {
            Write-Host "Error: Number out of range (1-$total)." -ForegroundColor Red
            return
        }
    }
    else {
        foreach ($e in ($script:marked + $script:manual)) {
            if ($e.Alias -eq $sel) { $entry = $e; break }
        }
        if (-not $entry) {
            Write-Host "Error: 没有叫 '$sel' 的别名(输入菜单编号,或列表中的别名)。" -ForegroundColor Red
            return
        }
    }

    $pub = (Get-Content $pubPath -TotalCount 1).Trim()
    $body = ($pub -split ' ')[1]
    $cmt = ($pub -split ' ') | Select-Object -Last 1
    if ($pub -match "'") {
        Write-Host "Error: 公钥内容包含单引号,为避免破坏远端命令已中止。" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host ("[i] 将把 {0} ({1}) 推送到: {2}  ({3})" -f (Split-Path $pubPath -Leaf), $cmt, $entry.Alias, (Format-Entry $entry)) -ForegroundColor Cyan
    Write-Host "    已装过会自动跳过(幂等);执行时可能要输一次服务器密码或密钥口令。" -ForegroundColor Gray
    $ans = (Read-Host "确认? (y/n)").Trim()
    if ($ans -ne 'y' -and $ans -ne 'Y') {
        Write-Host "[i] 已取消。" -ForegroundColor Yellow
        return
    }

    $remote = "mkdir -p ~/.ssh && chmod 700 ~/.ssh && grep -qF '$body' ~/.ssh/authorized_keys 2>/dev/null || echo '$pub' >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys"
    Invoke-Ssh -Tokens @($entry.Alias, $remote)
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[-] 推送失败(退出码 $LASTEXITCODE):密码错误,或目标不是 Linux 服务器。" -ForegroundColor Red
        return
    }
    Write-Host "[+] 推送命令执行完成(已装过则为无操作)。" -ForegroundColor Green

    $ans = (Read-Host "现在验证公钥登录? (y/n)").Trim()
    if ($ans -eq 'y' -or $ans -eq 'Y') {
        Invoke-Ssh -Tokens @('-o', 'PasswordAuthentication=no', $entry.Alias, 'exit')
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[+] 公钥登录已生效:以后连接这台不再需要服务器密码。" -ForegroundColor Green
        }
        else {
            Write-Host "[!] 公钥登录未生效。推送成功但服务器不认公钥时,最常见原因:" -ForegroundColor Red
            Write-Host "    服务器 /etc/ssh/sshd_config 里 PubkeyAuthentication no" -ForegroundColor Yellow
            Write-Host "    -> 改为 yes 并 systemctl restart ssh,然后回来再按 k 验证。" -ForegroundColor Yellow
        }
    }
}

# ------------------------------------------------------------------------------
# 一次性迁移:旧版 %USERPROFILE%\ssh_hosts.txt -> config 标记块
# 迁移完成后旧文件改名为 ssh_hosts.txt.migrated 保留(可删除)
# ------------------------------------------------------------------------------
if (Test-Path $legacyHostsFile) {
    $legacy = Read-HostsFile $legacyHostsFile
    if ($legacy.Count -gt 0) {
        Write-Host "[i] Migrating legacy records into ~/.ssh/config ..." -ForegroundColor Yellow
        $cnt = 0
        foreach ($rec in $legacy) {
            $r = Add-SshRecord $rec
            if ($r -and $r.Added) { $cnt++ }
        }
        Write-Host "[+] Migrated $cnt record(s) from ssh_hosts.txt" -ForegroundColor Green
    }
    Rename-Item -Path $legacyHostsFile -NewName "ssh_hosts.txt.migrated" -Force
    Write-Host "[i] Old file kept as $legacyHostsFile.migrated (safe to delete)" -ForegroundColor Yellow
    Read-Host "Press Enter to continue..."
}

# ------------------------------------------------------------------------------
# 主循环:显示菜单 -> 读取选择 -> 分发
#   数字 - 连接(单一列表统一编号;连接用别名,ssh 自己读 config)
#   n    - 手动添加一条记录(可指定别名)并立即连接
#   r    - 重命名 myssh 记录的别名(同步改写 Host 行与标记行)
#   d    - 删除 myssh 记录(只删标记块,手写条目请用 'e' 编辑)
#   c    - 把脚本目录加入用户级 PATH(幂等,已配置则只提示)
#   e    - 用记事本编辑 ~/.ssh/config(文件不存在会自动创建;
#          关闭后自动校验标记块一致性,不一致时提示一键修复)
#   i    - 从 known_hosts 导入历史主机(端口从 [host]:port 形式恢复;
#          哈希条目 |1|... 与 @revoked/@cert-authority 标记行跳过)
#   k    - 把本机公钥推送到选中主机(等效 ssh-copy-id;单连接幂等,
#          推送后可选验证公钥登录)
#   q    - 退出
# ------------------------------------------------------------------------------
do {
    Show-Menu
    Write-Host "  > " -ForegroundColor Cyan -NoNewline
    $choice = Read-Host
    $markedCount = $script:marked.Count

    switch ($choice) {
        'q' { exit }

        'n' {
            $new = (Read-Host "Enter new connection (e.g.: user@host -p port)").Trim()
            if ([string]::IsNullOrEmpty($new)) { continue }

            if ($new -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*(@[A-Za-z0-9][A-Za-z0-9._-]*)?(\s|$)') {
                Write-Host "Error: Invalid format (expected user@host [-p port])." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }

            $myAlias = (Read-Host "Alias for this record (Enter = auto, e.g. aliyun)").Trim()
            $r = Add-SshRecord $new -PreferredAlias $myAlias
            if ($r -and $r.Added) {
                Write-Host "[+] Added: $new  (alias: $($r.Alias))" -ForegroundColor Green
            } else {
                Write-Host "[i] Record already exists (alias: $($r.Alias))." -ForegroundColor Yellow
            }

            Invoke-SshRecord $new
            exit
        }

        'r' {
            if ($script:marked.Count -eq 0) {
                Write-Host "No myssh-managed records to rename (hand-written entries: use 'e')."
                Read-Host "Press Enter to continue..."
                continue
            }

            $rnNumStr = Read-Host "Enter the number to rename (myssh-managed records only)"
            if (-not ($rnNumStr -match "^\d+$")) {
                Write-Host "Error: Please enter a valid number." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }

            $rnNum = [int]$rnNumStr
            $rnTotal = $script:marked.Count + $script:manual.Count
            if ($rnNum -lt 1 -or $rnNum -gt $rnTotal) {
                Write-Host "Error: Number out of range (1-$rnTotal)." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }
            if ($rnNum -gt $script:marked.Count) {
                Write-Host "[!] #$rnNum is a hand-written config entry; myssh never modifies those." -ForegroundColor Yellow
                Write-Host "    Rename it with 'e' (edit the file) instead." -ForegroundColor Yellow
                Read-Host "Press Enter to continue..."
                continue
            }

            $entry = $script:marked[$rnNum - 1]
            $newAlias = (Read-Host "New alias for '$($entry.Alias)' (e.g. aliyun)").Trim()
            if ([string]::IsNullOrEmpty($newAlias)) { continue }

            if ($newAlias -notmatch '^[A-Za-z0-9._-]+$') {
                Write-Host "Error: Alias may only contain letters, digits, dot, underscore and dash." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }
            if ($newAlias -eq $entry.Alias) {
                Write-Host "[i] Alias unchanged." -ForegroundColor Yellow
                Read-Host "Press Enter to continue..."
                continue
            }

            $dup = $false
            foreach ($e in $script:configHosts) {
                if ($e.Alias -eq $newAlias) { $dup = $true; break }
            }
            if ($dup) {
                Write-Host "Error: Alias '$newAlias' is already in use." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }

            if (Rename-ConfigBlock -OldAlias $entry.Alias -NewAlias $newAlias) {
                Write-Host "[~] Renamed: $($entry.Alias) -> $newAlias" -ForegroundColor Green
            } else {
                Write-Host "Error: Marked block not found for '$($entry.Alias)'." -ForegroundColor Red
            }
            Read-Host "Press Enter to continue..."
        }

        'd' {
            if ($script:marked.Count -eq 0) {
                Write-Host "No myssh-managed records to delete (hand-written entries: use 'e')."
                Read-Host "Press Enter to continue..."
                continue
            }

            $delNumStr = Read-Host "Enter the number to delete (myssh-managed records only)"
            if (-not ($delNumStr -match "^\d+$")) {
                Write-Host "Error: Please enter a valid number." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }

            $delNum = [int]$delNumStr
            $delTotal = $script:marked.Count + $script:manual.Count
            if ($delNum -lt 1 -or $delNum -gt $delTotal) {
                Write-Host "Error: Number out of range (1-$delTotal)." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }
            if ($delNum -gt $script:marked.Count) {
                Write-Host "[!] #$delNum is a hand-written config entry; myssh never touches those." -ForegroundColor Yellow
                Write-Host "    Remove it with 'e' (edit the file) instead." -ForegroundColor Yellow
                Read-Host "Press Enter to continue..."
                continue
            }

            $entry = $script:marked[$delNum - 1]
            Remove-ConfigBlock -Alias $entry.Alias
            Write-Host "[-] Deleted record #${delNum}: $($entry.Alias)" -ForegroundColor Magenta
            Read-Host "Press Enter to continue..."
        }

        'c' {
            Setup-MysshPath
            Read-Host "Press Enter to continue..."
        }

        'e' {
            if (-not (Test-Path $sshConfigFile)) {
                New-Item -ItemType Directory -Path (Split-Path $sshConfigFile) -Force | Out-Null
                Set-Content -Path $sshConfigFile -Value "" -Encoding Default
            }
            Start-Process notepad.exe -ArgumentList $sshConfigFile -Wait

            # 记事本关闭后:校验 myssh 标记块一致性。
            # 手改标记块里的 Host 行而没同步标记行时,'d'/'r' 会失效,
            # 这里检测出来并提供一键修复(以 Host 行的别名为准,反向同步标记行)。
            $issues = Get-ConfigMarkerIssues
            if ($issues.Count -gt 0) {
                Write-Host "[!] Config consistency problems found after editing:" -ForegroundColor Yellow
                foreach ($iss in $issues) { Write-Host "    - $iss" -ForegroundColor Yellow }
                $ans = (Read-Host "Sync marker lines to the Host aliases now? (y/n)").Trim()
                if ($ans -eq 'y' -or $ans -eq 'Y') {
                    $fixed = Repair-ConfigMarkers
                    if ($fixed -gt 0) {
                        Write-Host "[~] Repaired $fixed marker block(s); 'd'/'r' are back in sync." -ForegroundColor Green
                    } else {
                        Write-Host "[i] Nothing auto-repairable; fix those marker lines manually." -ForegroundColor Yellow
                    }
                }
                Read-Host "Press Enter to continue..."
            }
        }

        'i' {
            # 导入 known_hosts 中的历史主机:
            # 行格式形如 "host1,host2 ssh-ed25519 AAAA..." 或 "[host]:2222 ssh-rsa AAAA..."
            # 逗号分隔的多个主机分别导入;known_hosts 不含用户名,
            # 需要用户名时按 'e' 编辑对应条目补充 User 行。
            if (-not (Test-Path $knownHostsFile)) {
                Write-Host "No known_hosts file found ($knownHostsFile)." -ForegroundColor Yellow
                Read-Host "Press Enter to continue..."
                continue
            }

            $imported = 0
            foreach ($line in (Get-Content $knownHostsFile -Encoding UTF8)) {
                $fields = ($line.Trim() -split '\s+')
                if ($fields.Count -lt 2) { continue }
                $entryHosts = $fields[0]
                if ($entryHosts -eq "" -or $entryHosts -like "|1|*" -or $entryHosts.StartsWith("@")) { continue }

                foreach ($h in ($entryHosts -split ',')) {
                    if ($h -eq "" -or $h -match '[*?]') { continue }
                    $port = ""
                    if ($h -match '^\[(.+)\]:(\d+)$') {
                        $port = $Matches[2]
                        $h = $Matches[1]
                    }

                    $rec = $h
                    if ($port -ne "") { $rec = "$h -p $port" }
                    $r = Add-SshRecord $rec -AnyUser
                    if ($r -and $r.Added) { $imported++ }
                }
            }

            Write-Host "[+] Imported $imported host(s) from known_hosts." -ForegroundColor Green
            Write-Host "    (known_hosts has no user names - press 'e' to add User lines if needed)" -ForegroundColor Yellow
            Read-Host "Press Enter to continue..."
        }

        'k' {
            Invoke-KeyPush
            Read-Host "Press Enter to continue..."
        }

        default {
            # 按编号连接:先匹配上区(myssh 记录),再匹配下区(手写条目)
            if ($choice -match "^\d+$") {
                $num = [int]$choice
                if ($num -ge 1 -and $num -le $markedCount) {
                    $e = $script:marked[$num - 1]
                    $extra = ""; if ($e.Port) { $extra = " -p $($e.Port)" }
                    Write-Host "Connecting to: $($e.Alias)  ($(Format-Entry $e)$extra)" -ForegroundColor Cyan
                    Invoke-Ssh -Tokens @($e.Alias)
                    exit
                }
                elseif ($num -gt $markedCount -and $num -le ($markedCount + $script:manual.Count)) {
                    $e = $script:manual[$num - $markedCount - 1]
                    $extra = ""; if ($e.Port) { $extra = " -p $($e.Port)" }
                    Write-Host "Connecting to: $($e.Alias)  ($(Format-Entry $e)$extra)" -ForegroundColor Cyan
                    Invoke-Ssh -Tokens @($e.Alias)
                    exit
                }
                else {
                    Write-Host "Error: Number out of range." -ForegroundColor Red
                    Read-Host "Press Enter to continue..."
                }
            } else {
                Write-Host "Error: Invalid input." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
            }
        }
    }
} while ($true)
