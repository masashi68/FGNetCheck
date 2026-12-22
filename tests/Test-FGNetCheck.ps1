<#
Test-FGNetCheck.ps1  本体の関数のうち、PC の設定にも外部にも触らないものを試す

  powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-FGNetCheck.ps1

本体をそのまま実行するとメニューや昇格が動くので、構文解析で必要な関数だけを取り出す。
失敗が 1 つでもあれば終了コード 1 を返す。
#>
$ErrorActionPreference = 'Stop'
$src = Join-Path (Split-Path -Parent (Split-Path -Parent $PSCommandPath)) 'src\FGNetCheck.ps1'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($src, [ref]$tokens, [ref]$errs)
if ($errs.Count -gt 0) { Write-Host "本体に構文エラーがあります: $($errs[0].Message)"; exit 1 }

$script:failCount = 0
$script:passCount = 0
function Assert([bool]$ok, [string]$name, [string]$detail) {
    if ($ok) { $script:passCount++; Write-Host "  [OK]   $name" }
    else { $script:failCount++; Write-Host "  [失敗] $name  $detail" -ForegroundColor Red }
}
function Get-FunctionAst([string]$name) {
    $f = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    if (-not $f) { throw "本体に関数がありません: $name" }
    $f
}
# 本体の関数を、このスクリプトの中に定義する
function Get-FunctionText([string[]]$names) {
    [ScriptBlock]::Create((($names | ForEach-Object { (Get-FunctionAst $_).Extent.Text }) -join "`n"))
}

# ---- 通信の判定 ----
Write-Host '通信の判定'
. (Get-FunctionText @('Get-Percentile', 'Get-PingStats', 'Get-BadIndexes', 'Get-LongestLossSeconds', 'Test-PingBad', 'Get-MeasureVerdict'))
$SpikeMs = 17

# ルーターは全回 1ms、インターネットは 8ms。$events は「回の番号 = 値」（-1 はロス）
function Get-SampleVerdict([int]$count, [hashtable]$events, [hashtable]$gwEvents = @{}) {
    $gw = New-Object System.Collections.Generic.List[double]
    $net = New-Object System.Collections.Generic.List[double]
    $at = New-Object System.Collections.Generic.List[double]
    $now = 0.0
    for ($i = 0; $i -lt $count; $i++) {
        $g = if ($gwEvents.ContainsKey($i)) { [double]$gwEvents[$i] } else { 1.0 }
        $v = if ($events.ContainsKey($i)) { [double]$events[$i] } else { 8.0 }
        $gw.Add($g); $net.Add($v); $at.Add([math]::Round($now, 1))
        # 返事が無い回は 1 秒待つ
        $now += $(if ($v -lt 0 -or $g -lt 0) { 1.0 } else { 0.105 })
    }
    $run = [pscustomobject]@{ Rtt = @($gw, $net); At = $at; Seconds = $now }
    $stats = @((Get-PingStats 'ルーター' '192.0.2.1' $gw), (Get-PingStats 'インターネット' '1.1.1.1' $net))
    @(Get-MeasureVerdict $stats $run) -join "`n"
}
$good = '大きな問題は見えません。*'
$once = '*跳ねが {0} 回、ロスが {1} 回ありました*'

$v = Get-SampleVerdict 1689 @{ 800 = -1; 801 = -1; 802 = -1 }
Assert ($v -like '注意*') '180 秒・連続ロス 3 回は注意' $v
Assert ($v -like '*3 回続けて*約 2 秒以上途切れた可能性*目安*') '途切れた秒数の目安が出る' $v
$v = Get-SampleVerdict 1698 @{ 800 = -1; 801 = -1 }
Assert ($v -like '注意*') '180 秒・連続ロス 2 回は注意' $v
$v = Get-SampleVerdict 191 @{ 90 = 26 }
Assert ($v -like $good -and $v -like ($once -f 1, 0)) '20 秒・跳ね 1 回は問題なし（回数は表示）' $v
$v = Get-SampleVerdict 191 @{ 90 = -1 }
Assert ($v -like $good -and $v -like ($once -f 0, 1)) '20 秒・ロス 1 回は問題なし（回数は表示）' $v
Assert ($v -notlike '*途切れた*') 'ロス 1 回では途切れたと言わない' $v
$v = Get-SampleVerdict 191 @{ 50 = 26; 140 = 26 }
Assert ($v -like '注意*') '20 秒・離れた跳ね 2 回は注意' $v
$v = Get-SampleVerdict 1715 @{ 800 = 26 }
Assert ($v -like $good -and $v -like ($once -f 1, 0)) '180 秒・跳ね 1 回は問題なし（回数は表示）' $v
$v = Get-SampleVerdict 191 @{}
Assert ($v -eq '大きな問題は見えません。') '何も無ければ問題なしだけ' $v
$v = Get-SampleVerdict 1689 @{ 800 = -1; 801 = -1; 802 = -1 } @{ 800 = -1; 801 = -1; 802 = -1 }
Assert ($v -like '注意: ルーターまでの区間で*同じタイミング*途切れた可能性*') '両方が同時に切れたら家の中を疑う' $v
$v = Get-SampleVerdict 1689 @{} @{ 800 = -1; 801 = -1 }
Assert ($v -like '情報: ルーターあての ping だけ*' -and $v -notlike '*途切れた*') 'ルーターだけの連続ロスは情報どまり' $v

# ---- NAT の型の表示 ----
Write-Host 'NAT の型の表示'
. (Get-FunctionText @('New-Note', 'Get-NatTypeNote'))
function New-Mapping([string]$address, [int]$port) { [pscustomobject]@{ Address = $address; Port = $port } }
$n = Get-NatTypeNote (New-Mapping '203.0.113.5' 40000) (New-Mapping '203.0.113.5' 40000)
Assert ($n.Level -eq 'OK') '同じアドレスとポートなら OK' $n.Text
$n = Get-NatTypeNote (New-Mapping '203.0.113.5' 40000) (New-Mapping '203.0.113.5' 40001)
Assert ($n.Level -eq '注意' -and $n.Text -like '*40000 と 40001*') 'ポートだけ違えば 2 つのポートを出す' $n.Text
Assert ("$($n.Text) $($n.Fix)" -notmatch '\d+\.\d+\.\d+\.\d+') 'ポートだけ違うとき、アドレスを出さない' $n.Text
$n = Get-NatTypeNote (New-Mapping '203.0.113.5' 40000) (New-Mapping '198.51.100.7' 40001)
Assert ($n.Level -eq '注意' -and $n.Text -like '*アドレスも違います*') 'アドレスも違えば、違うことだけを出す' $n.Text
Assert ("$($n.Text) $($n.Fix)" -notmatch '\d+\.\d+\.\d+\.\d+') 'アドレスも違うとき、アドレスを出さない' $n.Text
$inText = @($ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and $x.Extent.Text -match '\$[ab]\.Address' }, $true))
Assert ($inText.Count -eq 0) '外から見たアドレスを埋め込む文字列が本体に無い' "$($inText.Count) か所"

# ---- 設定の一覧 ----
Write-Host '設定の一覧'
. (Get-FunctionText @('Get-Settings', 'Get-CongestionNote'))
$Win11Build = 22000
$GpuKey = 'HKLM:\SOFTWARE\NoSuchKey_FGNetCheckTest'
$testBuild = 22631
# PC を調べる関数は、決まった答えを返すものに置き換える
function Get-WindowsBuild { $testBuild }
function Get-TargetAdapters { }
function Get-ActivePlan { [pscustomobject]@{ Guid = '381b4222-f694-41f0-9685-ff5bb260df2e'; Name = 'バランス' } }
$ids = @(Get-Settings | ForEach-Object { $_.Id })
Assert ($ids -contains 'tcp|CongestionProvider') 'Windows 11 では輻輳制御が対象' ($ids -join ', ')
$testBuild = 19045
$ids10 = @(Get-Settings | ForEach-Object { $_.Id })
Assert ($ids10 -notcontains 'tcp|CongestionProvider') 'Windows 10 では輻輳制御が対象外' ($ids10 -join ', ')
Assert ($ids10 -contains 'tcp|InitialRtoMs' -and $ids10.Count -eq $ids.Count - 1) 'Windows 10 でも、ほかの項目は変わらない' ($ids10 -join ', ')
$testBuild = 22631
$n = Get-CongestionNote 19045 'CTCP'
Assert ($n.Level -eq '情報' -and $n.Text -like '*CTCP*') 'Windows 10 で CUBIC 以外なら情報を出す' $n.Text
Assert ($null -eq (Get-CongestionNote 19045 'CUBIC') -and $null -eq (Get-CongestionNote 19045 '') -and $null -eq (Get-CongestionNote 22631 'CTCP')) 'CUBIC・読めない・Windows 11 では情報を出さない'

# ---- 失敗を捕まえる指定 ----
Write-Host '失敗を捕まえる指定'
function Test-StopOnError($cmd) {
    $e = $cmd.CommandElements
    for ($i = 0; $i -lt $e.Count - 1; $i++) {
        if ($e[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $e[$i].ParameterName -eq 'ErrorAction' -and $e[$i + 1].Extent.Text -eq 'Stop') { return $true }
    }
    return $false
}
$isCommand = { param($n) $n -is [System.Management.Automation.Language.CommandAst] }
foreach ($name in @('Set-NetAdapterAdvancedProperty', 'Set-NetOffloadGlobalSetting', 'Set-NetTCPSetting', 'Restart-NetAdapter')) {
    $calls = @($ast.FindAll($isCommand, $true) | Where-Object { $_.GetCommandName() -eq $name })
    $bad = @($calls | Where-Object { -not (Test-StopOnError $_) })
    Assert ($calls.Count -gt 0 -and $bad.Count -eq 0) "$name に -ErrorAction Stop がある" "$($calls.Count) か所のうち $($bad.Count) か所に無い"
}
foreach ($name in @('Get-NetAdapterPowerManagement', 'Get-NetAdapterLso', 'Get-NetOffloadGlobalSetting', 'Get-NetTCPSetting')) {
    $calls = @((Get-FunctionAst 'Get-Value').FindAll($isCommand, $true) | Where-Object { $_.GetCommandName() -eq $name })
    $bad = @($calls | Where-Object { -not (Test-StopOnError $_) })
    Assert ($calls.Count -gt 0 -and $bad.Count -eq 0) "Get-Value の $name に -ErrorAction Stop がある" "$($calls.Count) か所のうち $($bad.Count) か所に無い"
}
# Set-NetAdapterPowerManagement と Set-NetAdapterLso は Invoke-NoRestart を通る。受け取った指定を返すだけの関数で確かめる
. (Get-FunctionText @('Invoke-NoRestart'))
function Show-Preference { [CmdletBinding()] param([string]$Name, [switch]$NoRestart) "$ErrorActionPreference $NoRestart" }
Assert ((Invoke-NoRestart 'Show-Preference' @{ Name = 'x' }) -eq 'Stop True') 'Invoke-NoRestart が ErrorAction Stop を渡す'

# ---- 別のアカウントでの昇格 ----
Write-Host '別のアカウントでの昇格'
. (Get-FunctionText @('Test-OtherUser', 'Test-UserRecord'))
$me = 'S-1-5-21-1-2-3-1001'
Assert (-not (Test-OtherUser '' $me)) 'SID が渡されなければ同じ人とみなす'
Assert (-not (Test-OtherUser $me $me)) '同じ SID なら同じ人'
Assert (Test-OtherUser 'S-1-5-21-1-2-3-1002' $me) '違う SID なら別の人'
$OtherUser = $false
$same = @(Get-Settings | ForEach-Object { $_.Id })
$OtherUser = $true
$other = @(Get-Settings | ForEach-Object { $_.Id })
$OtherUser = $false
Assert ($same -contains 'reg|GameMode' -and $same -contains 'mouse|Acceleration') '同じ人なら E が対象' ($same -join ', ')
Assert ($other -notcontains 'reg|GameMode' -and $other -notcontains 'mouse|Acceleration' -and $other.Count -eq $same.Count - 2) '別の人なら E だけが対象外' ($other -join ', ')
Assert ((Test-UserRecord ([pscustomobject]@{ Kind = 'mouse' })) -and (Test-UserRecord ([pscustomobject]@{ Kind = 'reg'; Path = 'HKCU:\Software\Microsoft\GameBar' }))) 'E の記録を見分ける'
Assert (-not (Test-UserRecord ([pscustomobject]@{ Kind = 'regraw'; Path = 'HKLM:\SYSTEM\x' })) -and -not (Test-UserRecord ([pscustomobject]@{ Kind = 'pcfg' }))) 'E ではない記録は残す'

# ---- ここまで ----
Write-Host ''
Write-Host "成功 $($script:passCount) 件、失敗 $($script:failCount) 件"
if ($script:failCount -gt 0) { exit 1 }
exit 0
