#requires -Version 5.1
<#
  GitHub 访问自动修复工具
  用法: 右键本脚本 -> "使用 PowerShell 运行"（会自动请求管理员权限）
  功能: 多轮探测选出稳定且最快的 GitHub IP -> 备份 hosts -> 更新映射 -> 刷新 DNS -> 验证
#>
param([switch]$NoPause)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ---------- 自动提权 ----------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "需要管理员权限，正在请求提权..." -ForegroundColor Yellow
    try {
        $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        if ($NoPause) { $argLine += " -NoPause" }
        Start-Process -FilePath "powershell.exe" -ArgumentList $argLine -Verb RunAs -Wait
    } catch {
        Write-Host "提权被拒绝。请右键脚本手动选择以管理员身份运行。" -ForegroundColor Red
        if (-not $NoPause) { Read-Host "按回车退出" }
    }
    exit
}

$ErrorActionPreference = 'SilentlyContinue'
Clear-Host
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "       GitHub 访问自动修复工具" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# 候选 IP 池：均为 GitHub 官方稳定段，已剔除已知劣质 IP（如 20.247.166.64）
$candidates = @(
    "140.82.112.3",
    "140.82.113.3",
    "140.82.114.3",
    "140.82.116.3",
    "140.82.121.3",
    "20.205.243.166",
    "20.27.177.113",
    "20.200.245.247"
)
$ROUNDS = 3   # 每个 IP 探测轮数，用于评估稳定性

# ---------- 1. 识别本地 DNS 返回的 IP（这些是需要绕过的对象）----------
Write-Host "[1/4] 读取本地 DNS 返回的 github.com 地址..." -ForegroundColor Green
$dnsIPs = @()
$nslookup = nslookup github.com 2>$null
foreach ($line in $nslookup) {
    if ($line -match 'Address\s*:\s*(\d+\.\d+\.\d+\.\d+)') {
        $ip = $Matches[1]
        if ($ip -ne '127.0.0.1' -and $ip -notmatch '^10\.') { $dnsIPs += $ip }
    }
}
if ($dnsIPs.Count -gt 0) {
    Write-Host ("   本地 DNS 返回: {0} (将降权，不作为首选)" -f ($dnsIPs -join ', ')) -ForegroundColor DarkGray
} else {
    Write-Host "   未获取到本地 DNS 返回结果" -ForegroundColor DarkGray
}

# ---------- 2. 多轮探测，评估稳定性与速度 ----------
Write-Host "`n[2/4] 多轮探测候选 IP ($ROUNDS 轮，评估稳定性)..." -ForegroundColor Green
$results = @()
foreach ($ip in $candidates) {
    $ok = 0; $totalSec = 0.0
    for ($r = 1; $r -le $ROUNDS; $r++) {
        $raw = curl.exe -s -o NUL -w "%{http_code} %{time_total}" --connect-timeout 4 --max-time 10 --resolve "github.com:443:$ip" "https://github.com" 2>$null
        $parts = ($raw -split '\s+') | Where-Object { $_ -ne '' }
        if ($parts.Count -ge 2) {
            $code = $parts[0]; $sec = 0.0
            [void][double]::TryParse($parts[1], [ref]$sec)
            if (($code -eq '200' -or $code -eq '301' -or $code -eq '302') -and $sec -gt 0) {
                $ok++; $totalSec += $sec
            }
        }
    }
    if ($ok -gt 0) {
        $avg = $totalSec / $ok
        $isDns = ($ip -in $dnsIPs)
        $results += [pscustomobject]@{ IP = $ip; OK = $ok; Avg = $avg; IsDNS = $isDns }
        $flag = if ($isDns) { " [DNS返回]" } else { "" }
        Write-Host ("   {0}  稳定 {1}/{2}  平均 {3}s{4}" -f $ip, $ok, $ROUNDS, [math]::Round($avg,3), $flag) -ForegroundColor Gray
    } else {
        Write-Host ("   {0}  全部失败，剔除" -f $ip) -ForegroundColor DarkGray
    }
}
if ($results.Count -eq 0) {
    Write-Host "`n[失败] 未找到任何可用 GitHub IP，请检查本机网络。" -ForegroundColor Red
    if (-not $NoPause) { Read-Host "`n按回车退出" }
    exit 1
}
# 排序权重：非DNS返回优先 -> 成功率(越高越好) -> 平均速度(越快越好)
$best = $results | Sort-Object IsDNS, @{Expression = 'OK'; Descending = $true}, Avg | Select-Object -First 1
Write-Host ("`n>>> 选用: {0} (稳定 {1}/{2}, 平均 {3}s)" -f $best.IP, $best.OK, $ROUNDS, [math]::Round($best.Avg,3)) -ForegroundColor Cyan

# ---------- 3. 备份并更新 hosts ----------
Write-Host "`n[3/4] 更新 hosts 文件..." -ForegroundColor Green
$hostsPath = "C:\Windows\System32\drivers\etc\hosts"
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = "$hostsPath.bak-ghfix.$stamp"
Copy-Item -LiteralPath $hostsPath -Destination $backup -Force
Write-Host ("   已备份: {0}" -f (Split-Path $backup -Leaf)) -ForegroundColor Gray

# 清除旧的加速标记块（兼容历史写入）
$lines = Get-Content -LiteralPath $hostsPath
$out = New-Object System.Collections.Generic.List[string]
$skip = $false
foreach ($line in $lines) {
    if ($line -match '(?i)^# ===== GitHub' -or $line -match 'GITHUB_ACCEL_START') { $skip = $true; continue }
    if ($line -match 'GITHUB_ACCEL_END') { $skip = $false; continue }
    if ($skip) {
        if ([string]::IsNullOrWhiteSpace($line)) { $skip = $false }
        continue
    }
    $out.Add($line)
}
$out.Add("")
$out.Add(("# >>> GITHUB_ACCEL_START (auto-generated {0}) <<<" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
$out.Add("$($best.IP) github.com")
$out.Add("$($best.IP) www.github.com")
$out.Add("$($best.IP) api.github.com")
$out.Add("$($best.IP) codeload.github.com")
$out.Add("$($best.IP) gist.github.com")
$out.Add("# <<< GITHUB_ACCEL_END <<<")
Set-Content -LiteralPath $hostsPath -Value $out -Encoding ASCII
Write-Host "   已写入 5 条域名映射" -ForegroundColor Gray
ipconfig /flushdns | Out-Null
Write-Host "   DNS 缓存已刷新" -ForegroundColor Gray

# ---------- 4. 验证 ----------
Write-Host "`n[4/4] 验证访问..." -ForegroundColor Green
$verify = curl.exe -s -o NUL -w "%{http_code} %{time_total}" --connect-timeout 5 --max-time 12 "https://github.com" 2>$null
Write-Host ("   结果: HTTP {0}" -f $verify) -ForegroundColor Cyan

Write-Host "`n============================================================" -ForegroundColor Cyan
Write-Host " 完成。浏览器按 Ctrl+F5 强制刷新即可访问。" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
if (-not $NoPause) { Read-Host "`n按回车退出" }



