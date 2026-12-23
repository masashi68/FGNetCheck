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
. (Get-FunctionText @('Get-Settings', 'Get-CongestionNote', 'Test-HybridCpu', 'Test-LsoIPv6', 'Get-MediaLabel'))
$Win11Build = 22000
$GpuKey = 'HKLM:\SOFTWARE\NoSuchKey_FGNetCheckTest'
$testBuild = 22631
# PC を調べる関数は、決まった答えを返すものに置き換える
function Get-WindowsBuild { $testBuild }
function Get-TargetAdapters { }
$testClasses = @(0, 0, 0, 0)
function Get-CpuClasses { $testClasses }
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

# ---- 性能の違うコアを持つ CPU ----
Write-Host '性能の違うコアを持つ CPU'
$one = @(Get-Settings)
Assert (@($one | Where-Object { $_.Id -eq 'pcfg|ProcMax1' }).Count -eq 0) 'コアが 1 種類なら、高性能コアの項目を出さない'
$testClasses = @(1, 1, 1, 1, 0, 0, 0, 0)
$two = @(Get-Settings)
$p1 = @($two | Where-Object { $_.Id -eq 'pcfg|ProcMax1' })
Assert ($p1.Count -eq 1 -and $p1[0].Setting -eq 'PROCTHROTTLEMAX1' -and $p1[0].Want -eq '100' -and $p1[0].Scheme) 'コアが 2 種類なら、高性能コアの項目を出す'
Assert ($two.Count -eq $one.Count + 1 -and @($two | Where-Object { $_.Id -eq 'pcfg|ProcMax' }).Count -eq 1) 'ほかの項目は変わらない'
$testClasses = @()
Assert (@(Get-Settings | Where-Object { $_.Id -eq 'pcfg|ProcMax1' }).Count -eq 0) '調べられないときは、項目を出さない'
$testClasses = @(0, 0, 0, 0)

# ---- IPv6 の LSO ----
Write-Host 'IPv6 の LSO'
function Get-LsoIds([bool]$v4, [bool]$v6, [string[]]$keys) {
    # アダプターを読む関数も、この中だけ決まった答えを返すものに置き換える
    function Get-TargetAdapters { [pscustomobject]@{ Name = 'テスト'; NdisPhysicalMedium = 14; InterfaceGuid = '{0}' } }
    function Get-NetAdapterLso { [pscustomobject]@{ IPv4Enabled = $v4; IPv6Enabled = $v6 } }
    function Get-NetAdapterAdvancedProperty { foreach ($k in $keys) { [pscustomobject]@{ RegistryKeyword = $k; ValidRegistryValues = @(); ValidDisplayValues = @() } } }
    function Get-NetAdapterPowerManagement { }
    @(Get-Settings | Where-Object { $_.Kind -eq 'lso' } | ForEach-Object { $_.Key }) -join ','
}
Assert ((Get-LsoIds $true $true @('*LsoV2IPv4', '*LsoV2IPv6')) -eq 'IPv4,IPv6') '両方に対応していれば、両方が対象'
Assert ((Get-LsoIds $true $false @('*LsoV2IPv4', '*LsoV2IPv6')) -eq 'IPv4,IPv6') 'IPv6 をオフにしただけなら、対象のまま'
Assert ((Get-LsoIds $true $false @('*LsoV2IPv4')) -eq 'IPv4') 'IPv6 がオフで設定名も無ければ、IPv6 だけ外す'
Assert ((Get-LsoIds $true $true @()) -eq 'IPv4,IPv6') '設定名が読めなくても、IPv6 がオンなら対象'

# ---- アダプターの設定を読む ----
# Windows の Get-NetAdapterAdvancedProperty は、名前の * を「何でも一致」と扱う。*EEE を頼むと AdvancedEEE も返る
Write-Host 'アダプターの設定を読む'
. (Get-FunctionText @('Get-Value'))
function Get-AdvValue([string]$key, [string[]]$order) {
    $values = @{ '*EEE' = '1'; 'AdvancedEEE' = '2'; 'GigaLite' = '3' }
    function Resolve-AdapterName { 'テスト' }
    function Get-NetAdapterAdvancedProperty([string]$Name, [string]$RegistryKeyword) {
        foreach ($k in $order) { if ($k -like $RegistryKeyword) { [pscustomobject]@{ RegistryKeyword = $k; RegistryValue = @($values[$k]) } } }
    }
    Get-Value ([pscustomobject]@{ Kind = 'adv'; Guid = '{0}'; Key = $key })
}
Assert ((Get-AdvValue '*EEE' @('*EEE', 'AdvancedEEE')) -eq '1') '*EEE の値を読む'
Assert ((Get-AdvValue '*EEE' @('AdvancedEEE', '*EEE')) -eq '1') 'AdvancedEEE が先に返っても、*EEE の値を読む' (Get-AdvValue '*EEE' @('AdvancedEEE', '*EEE'))
Assert ((Get-AdvValue 'AdvancedEEE' @('*EEE', 'AdvancedEEE')) -eq '2') 'AdvancedEEE の値を読む'
Assert ($null -eq (Get-AdvValue '*EEE' @('AdvancedEEE', 'GigaLite'))) '*EEE が無ければ、AdvancedEEE の値で代用しない' (Get-AdvValue '*EEE' @('AdvancedEEE', 'GigaLite'))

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

# ---- 復元 ----
Write-Host '復元'
. (Get-FunctionText @('Get-BackupFiles', 'Read-BackupRecords', 'Get-RecordKey', 'Select-FirstRecords', 'Invoke-Restore', 'Format-Val'))
# 画面の質問には用意した答えを返し、設定を変える関数は、渡された記録を覚えるだけのものに置き換える
$answers = New-Object System.Collections.Generic.Queue[string]
function Read-Host([string]$prompt) { $answers.Dequeue() }
function Invoke-Change($records, [string]$field) { $script:changed = @($records); $script:changedField = $field }
function Invoke-TestRestore([string[]]$reply) {
    $script:changed = $null; $script:changedField = $null
    $answers.Clear(); foreach ($r in $reply) { $answers.Enqueue($r) }
    (Invoke-Restore 6>&1 | Out-String)
}
function New-Record([string]$id, [string]$kind, $old, [string]$scheme, [string]$path) {
    [pscustomobject]@{ Id = $id; Kind = $kind; Label = $id; Target = 'テスト'; Scheme = $(if ($scheme) { $scheme }); Path = $(if ($path) { $path }); Old = $old; New = '0' }
}
$BackupFile = ''
$OtherUser = $false
$BackupDir = Join-Path ([IO.Path]::GetTempPath()) ('FGNetCheckTest [1] ' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $BackupDir | Out-Null
try {
    # 12 件。1 件目がいちばん古い。pcfg|ASPM は 3 件目から別のプランでも記録される
    for ($i = 1; $i -le 12; $i++) {
        $rec = @(New-Record 'tcp|InitialRtoMs' 'tcp' "$(3000 + $i)")
        $rec += New-Record 'pcfg|ASPM' 'pcfg' "$(10 + $i)" 'plan-a'
        if ($i -ge 3) { $rec += New-Record 'pcfg|ASPM' 'pcfg' "$(20 + $i)" 'plan-b' }
        if ($i -ge 5) { $rec += New-Record 'reg|GameMode' 'reg' '0' '' 'HKCU:\Software\Microsoft\GameBar' }
        if ($i -eq 7) { $rec += New-Record 'regraw||TdrLevel' 'regraw' '0' '' 'HKLM:\x' }
        ConvertTo-Json -InputObject @($rec) -Depth 3 | Set-Content -LiteralPath (Join-Path $BackupDir ('backup_202601{0:00}_120000.json' -f $i)) -Encoding UTF8
    }
    function Get-Old([string]$id, [string]$scheme) { @($script:changed | Where-Object { $_.Id -eq $id -and "$($_.Scheme)" -eq $scheme } | ForEach-Object { $_.Old }) -join ',' }

    $o = Invoke-TestRestore @('', 'y')
    Assert ((Get-Old 'tcp|InitialRtoMs' '') -eq '3012' -and $script:changedField -eq 'Old') 'Enter だけなら、いちばん新しいもの' $o
    Assert ($o -like '*12. backup_20260101_120000.json*') '一覧に 12 件すべて出る' $o
    $o = Invoke-TestRestore @('12', 'y')
    Assert ((Get-Old 'tcp|InitialRtoMs' '') -eq '3001' -and $script:changed.Count -eq 2) 'いちばん古い 12 番を選べる' $o
    $o = Invoke-TestRestore @('13')
    Assert ($null -eq $script:changed) '範囲外の番号では何もしない' $o

    $o = Invoke-TestRestore @('0', 'y')
    Assert ((Get-Old 'tcp|InitialRtoMs' '') -eq '3001') '最初の状態: 複数回変わった設定は、いちばん古い値' $o
    Assert ((Get-Old 'pcfg|ASPM' 'plan-a') -eq '11' -and (Get-Old 'pcfg|ASPM' 'plan-b') -eq '23') '最初の状態: 2 つの電源プランが混ざらない' $o
    Assert ((Get-Old 'regraw||TdrLevel' '') -eq '0' -and $script:changed.Count -eq 5) '最初の状態: 途中の 1 件だけにある設定も集める' $o
    Assert ($o -like '*pcfg|ASPM: 11*pcfg|ASPM: 23*') '最初の状態: 戻す内容を先に一覧で示す' $o
    $o = Invoke-TestRestore @('0', 'n')
    Assert ($null -eq $script:changed) 'n なら何もしない' $o

    $OtherUser = $true
    $o = Invoke-TestRestore @('0', 'y')
    $OtherUser = $false
    Assert ($script:changed.Count -eq 4 -and (Get-Old 'reg|GameMode' '') -eq '' -and $o -like '*ゲームモードとマウスの設定は戻しません*') '別の人なら E の記録を飛ばして知らせる' $o

    foreach ($bad in @('[ { "Id": "tcp|x", ', '', '[]', '{ "a": 1 }')) {
        Set-Content -LiteralPath (Join-Path $BackupDir 'backup_20260106_120000.json') -Value $bad -Encoding UTF8
        $o = Invoke-TestRestore @('0', 'y')
        Assert ($null -eq $script:changed -and $o -like '*backup_20260106_120000.json*中止しました*') "壊れた JSON ($bad) は、ファイル名を示して中止" $o
    }
    $o = Invoke-TestRestore @('', 'y')
    Assert ((Get-Old 'tcp|InitialRtoMs' '') -eq '3012') '壊れたものがあっても、選んだ 1 件は戻せる' $o
} finally {
    Remove-Item -LiteralPath $BackupDir -Recurse -Force
}

# ---- グループごとの適用 ----
Write-Host 'グループごとの適用'
. (Get-FunctionText @('ConvertFrom-GroupAnswer', 'Select-ChangeGroups', 'Invoke-Apply'))
foreach ($c in @(@('', '1,2,3'), @('2', '2'), @('1,3', '1,3'), @('3 1', '3,1'), @('１、３', '1,3'), @('2,2', '2'), @(' 1 , 2 ', '1,2'))) {
    $r = ConvertFrom-GroupAnswer $c[0] 3
    Assert (($r -join ',') -eq $c[1]) "答え [$($c[0])] は $($c[1]) 番" "$($r -join ',')"
}
foreach ($c in @('0', '4', 'x', '1,x', '-1', '1.5', ',', '99999999999')) {
    Assert ($null -eq (ConvertFrom-GroupAnswer $c 3)) "答え [$c] は受け付けない"
}

foreach ($name in @('$GroupName', '$RestartKinds')) {
    $def = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq $name }, $true)
    . ([ScriptBlock]::Create($def.Extent.Text))
}
function Show-Adapters { }
function Show-Plan { }
function New-State([string]$id, [string]$group, [string]$kind, [bool]$ok) {
    [pscustomobject]@{ Id = $id; Group = $group; Kind = $kind; Label = $id; Target = 'テスト'; Current = '1'; Want = '0'; Ok = $ok
        Guid = $null; Key = $null; Path = $null; Name = $null; RegType = $null; Scheme = $null; Sub = $null; Setting = $null; Prop = $null }
}
function Get-State { $testState }
function Invoke-TestApply($state, [string[]]$reply) {
    $testState = $state
    $script:changed = $null; $script:changedField = $null
    $answers.Clear(); foreach ($r in $reply) { $answers.Enqueue($r) }
    (Invoke-Apply 6>&1 | Out-String)
}
function Get-ChangedIds { @($script:changed | ForEach-Object { $_.Id }) -join ',' }
$BackupDir = Join-Path ([IO.Path]::GetTempPath()) ('FGNetCheckTest [1] ' + [Guid]::NewGuid().ToString('N'))
try {
    $all = @((New-State 'a1' 'A' 'adv' $false), (New-State 'a2' 'A' 'pm' $false), (New-State 'b1' 'B' 'tcp' $true),
        (New-State 'd1' 'D' 'pcfg' $false), (New-State 'e1' 'E' 'reg' $false))
    $drop = '*途中でネットが数秒切れるので*'

    $o = Invoke-TestApply $all @('n')
    Assert ($null -eq $script:changed -and $o -like '*中止しました*' -and -not (Test-Path -LiteralPath $BackupDir)) 'n なら何も変えず、バックアップも作らない' $o
    Assert ($o -like '*1. アダプターの省電力を切る（2 件）※*2. 電源プラン（電源接続時）（1 件）*3. Windows のゲーム設定（1 件）*' -and $o -notlike '*通信を Windows 既定に戻す*') '変更があるグループだけを、件数を付けて並べる' $o
    Assert (@([regex]::Matches($o, '※')).Count -eq 1) 'ネットが切れる印は、アダプターのグループだけに付く' $o
    $o = Invoke-TestApply $all @('5')
    Assert ($null -eq $script:changed -and $o -like '*番号が違います*') '範囲外の番号では何もしない' $o
    $o = Invoke-TestApply $all @('2,3', 'n')
    Assert ($null -eq $script:changed -and $o -like '*2 件を変更します。*中止しました*' -and -not (Test-Path -LiteralPath $BackupDir)) '選んだあとでも n で中止できる' $o

    $o = Invoke-TestApply $all @('2,3', 'y')
    Assert ((Get-ChangedIds) -eq 'd1,e1' -and $script:changedField -eq 'New') '選んだグループだけを変える' $o
    Assert ($o -notlike $drop) 'アダプターを変えないなら、ネットが切れるとは言わない' $o
    $file = @(Get-ChildItem -LiteralPath $BackupDir -Filter 'backup_*.json')
    $saved = @(Read-BackupRecords $file[0].FullName | ForEach-Object { $_.Id }) -join ','
    Assert ($file.Count -eq 1 -and $saved -eq 'd1,e1') 'バックアップにも、選んだものだけが入る' $saved
    $o = Invoke-TestApply $all @('', 'y')
    Assert ((Get-ChangedIds) -eq 'a1,a2,d1,e1' -and $o -like $drop) 'Enter だけならすべて。ネットが切れる注意も出る' $o

    $o = Invoke-TestApply @($all[2], $all[3]) @('y')
    Assert ((Get-ChangedIds) -eq 'd1' -and $o -notlike '*変更があるグループ*') '変更が 1 グループだけなら、番号は聞かない' $o
    $o = Invoke-TestApply @($all[2]) @()
    Assert ($null -eq $script:changed -and $o -like '*変更はありません*') '変更が無ければ何も聞かない' $o
} finally {
    if (Test-Path -LiteralPath $BackupDir) { Remove-Item -LiteralPath $BackupDir -Recurse -Force }
}

# ---- GPU の自動復旧 (TDR) ----
Write-Host 'GPU の自動復旧 (TDR)'
. (Get-FunctionText @('Test-GpuTdrTweak'))
$cases = @(
    @('TdrLevel', [int]0, $true), @('TdrLevel', [int]3, $false), @('TdrLevel', [long]10000000000, $true),
    @('TdrDelay', [int]0, $true), @('TdrDelay', [int]1, $true), @('TdrDelay', [int]2, $false), @('TdrDelay', [int]60, $false),
    @('TdrDelay', [long]10000000000, $false), @('TdrDelay', [int]-1, $false), @('TdrDelay', [long]-1, $false),
    @('TdrDdiDelay', [int]0, $true), @('TdrDdiDelay', [long]10000000000, $false), @('HwSchMode', [int]0, $false)
)
foreach ($c in $cases) {
    $r = try { Test-GpuTdrTweak $c[0] $c[1] } catch { "例外: $($_.Exception.Message)" }
    Assert ($r -is [bool] -and $r -eq $c[2]) "$($c[0]) = $($c[1]) ($($c[1].GetType().Name)) は $(if ($c[2]) { '戻す' } else { '残す' })" "$r"
}

# ---- GPU ドライバーの案内 ----
Write-Host 'GPU ドライバーの案内'
. (Get-FunctionText @('Get-GpuDriverFix'))
Assert ((Get-GpuDriverFix 'PCI\VEN_10DE&DEV_2191&SUBSYS_00000000&REV_A1\4&0&0&0008') -like 'NVIDIA / AMD*') 'NVIDIA'
Assert ((Get-GpuDriverFix 'PCI\VEN_1002&DEV_73BF&SUBSYS_00000000&REV_C1\6&0&0&0') -like 'NVIDIA / AMD*') 'AMD'
Assert ((Get-GpuDriverFix 'PCI\VEN_8086&DEV_9BC4&SUBSYS_00000000&REV_05\3&0&0&10') -like 'Intel*') 'Intel'
foreach ($id in @('ROOT\DISPLAY\0000', 'USB\VID_17E9&PID_4307\1', 'SWD\X\Y', 'PCI\VEN_15AD&DEV_0405&SUBSYS_0&REV_00\3&0', '')) {
    Assert ($null -eq (Get-GpuDriverFix $id)) "案内しない: [$id]"
}

# ---- DisableOverlays ----
Write-Host 'DisableOverlays'
. (Get-FunctionText @('Get-OverlayNote'))
$names = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$GpuTweakNames' }, $true)
$tweaks = @(& ([ScriptBlock]::Create($names.Right.Extent.Text)))
Assert ($tweaks.Count -gt 50 -and $tweaks -notcontains 'DisableOverlays') '自動で消す値に入っていない' "$($tweaks.Count) 個"
$n = Get-OverlayNote 1
Assert ($n.Level -eq '情報' -and $n.Text -like '*DisableOverlays*今の値: 1*' -and $n.Fix -like '*そのままで構いません*') '入っていれば情報だけを出す' $n.Text
Assert ($null -eq (Get-OverlayNote $null) -and $null -eq (Get-OverlayNote 0)) '無いか 0 なら何も言わない'

# ---- 画面のリフレッシュレート ----
Write-Host '画面のリフレッシュレート'
. (Get-FunctionText @('Get-ScreenNote'))
function New-Screen([int]$rate, [int]$max, [string]$name = 'Test Monitor') { [pscustomobject]@{ Name = $name; Gpu = 'Test GPU'; Width = 1920; Height = 1080; Rate = $rate; MaxRate = $max } }
$n = Get-ScreenNote (New-Screen 60 144)
Assert ($n.Level -eq '注意' -and $n.Text -like '*Test Monitor*60Hz*1920x1080*144Hz*') '最大より低ければ、画面の名前と値を付けて注意' $n.Text
Assert ((Get-ScreenNote (New-Screen 144 144)).Level -eq 'OK') '最大なら OK'
Assert ((Get-ScreenNote (New-Screen 59 60)).Level -eq 'OK') '59Hz と 60Hz は同じとみなす'
Assert ((Get-ScreenNote (New-Screen 60 75)).Level -eq '注意') '60Hz と 75Hz は注意'
Assert ($null -eq (Get-ScreenNote (New-Screen 0 144)) -and $null -eq (Get-ScreenNote (New-Screen 1 144))) '値が 0 か 1（既定の意味）なら何も言わない'
$n = Get-ScreenNote (New-Screen 144 144 '')
Assert ($n.Text -like '*(Test GPU)*') '画面の名前が読めなければ、GPU の名前だけを出す' $n.Text

# ---- [ ] を含むフォルダー ----
# 読む側は、上の「復元」を [1] を含むフォルダーで試している。書く側と起動は、指定の有無を見る
Write-Host '[ ] を含むフォルダー'
foreach ($name in @('Get-Content', 'Set-Content', 'Add-Content', 'Get-ChildItem')) {
    $calls = @($ast.FindAll($isCommand, $true) | Where-Object { $_.GetCommandName() -eq $name })
    $bad = @($calls | Where-Object { $_.Extent.Text -notmatch ' -LiteralPath ' })
    Assert ($calls.Count -gt 0 -and $bad.Count -eq 0) "$name は -LiteralPath を使う" "$($calls.Count) か所のうち $($bad.Count) か所に無い"
}
$calls = @($ast.FindAll($isCommand, $true) | Where-Object { $_.GetCommandName() -eq 'Start-Process' })
Assert ($calls.Count -eq 2 -and @($calls | Where-Object { $_.Extent.Text -notmatch ' -WorkingDirectory ' }).Count -eq 0) 'Start-Process は作業フォルダーを指定する'

# ---- 起動し直すときの引数 ----
Write-Host '起動し直すときの引数'
. (Get-FunctionText @('Get-RelaunchArgs', 'ConvertFrom-PathArg', 'Get-FullPath'))
Assert ((Get-RelaunchArgs 'Menu' $me '') -eq "-Mode Menu -UserSid $me") '-BackupFile が無ければ、モードと SID だけ'
foreach ($p in @('C:\a b\backup_1.json', "C:\a & b\it's [1] 100%\backup_1.json", 'C:\設定 保存\backup_1.json')) {
    $r = Get-RelaunchArgs 'Restore' $me $p
    $ok = $r -match '^-Mode Restore -UserSid [S0-9-]+ -BackupFile64 ([A-Za-z0-9+/=]+)$'
    Assert ($ok -and (ConvertFrom-PathArg $Matches[1]) -eq $p) "パスがそのまま届く: $p" $r
}
Assert ((Get-FullPath 'backup\backup_1.json' 'C:\w [1] x') -eq 'C:\w [1] x\backup\backup_1.json') '相対パスは、起動した場所からの完全なパスになる'
Assert ((Get-FullPath 'D:\b\backup_1.json' 'C:\w') -eq 'D:\b\backup_1.json') '完全なパスはそのまま'

# ---- ここまで ----
Write-Host ''
Write-Host "成功 $($script:passCount) 件、失敗 $($script:failCount) 件"
if ($script:failCount -gt 0) { exit 1 }
exit 0
