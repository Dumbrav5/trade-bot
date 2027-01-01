param(
    [string[]]$Symbols = @('BTCUSDT', 'ETHUSDT', 'SOLUSDT', 'XRPUSDT', 'DOGEUSDT', 'INJUSDT', 'AAVEUSDT', 'NEARUSDT', 'ZROUSDT', 'ZECUSDT', 'HYPEUSDT', 'ENAUSDT', 'SUIUSDT', 'ADAUSDT', 'ONDOUSDT', 'LINKUSDT', 'LTCUSDT', 'ARBUSDT', 'AVAXUSDT', 'MAGMAUSDT', 'PENGUUSDT', 'WIFUSDT', 'VIRTUALUSDT', 'POPCATUSDT', 'BANUSDT'),
    [ValidateSet('Futures', 'Binary', 'Both')][string]$Mode = 'Both',
    [ValidateSet('Auto', 'Bybit', 'Binance')][string]$Exchange = 'Auto',
    [switch]$Backtest,
    [ValidateRange(1, 365)][int]$Days = 30,
    [switch]$Once,
    [double]$StopAtr = 1.5,
    [double]$RewardRisk = 2.0,
    [double]$CostPerSide = 0.00055,
    [double]$Payout = 0.8,
    [double]$MinAtrPct = 0.15,
    [double]$MaxSlipR = 0.2,
    [double]$MinVolRatio = 0.8
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Symbols = $Symbols -split ',' | ForEach-Object { $_.Trim().ToUpper() } | Where-Object { $_ }
$ConfigPath = Join-Path $PSScriptRoot 'telegram.json'
$StatePath = Join-Path $PSScriptRoot 'state.json'
. (Join-Path $PSScriptRoot 'market.ps1')
$script:Sources = switch ($Exchange) { 'Bybit' { @('Bybit') } 'Binance' { @('Binance') } default { @('Bybit', 'Binance') } }

function Get-Signal-Futures($M, [int]$i, [double]$MinVol = 0, [double]$MinAtr = 0) {
    $c = $M.Candles[$i]; $p = $M.Candles[$i - 1]
    $ema = $M.Ema[$i]; $rsi = $M.Rsi[$i]
    if ($MinAtr -gt 0 -and $c.Close -gt 0 -and ($M.Atr[$i] / $c.Close * 100) -lt $MinAtr) { return 0 }
    if ($MinVol -gt 0 -and [double]$M.VolRatioSeries[$i] -lt $MinVol) { return 0 }

    if ($M.Trend[$i] -eq 1 -and $M.Trend4[$i] -eq 1 -and $M.Struct[$i] -ne -1 -and ($c.Low -le $ema -or $p.Low -le $M.Ema[$i - 1]) -and
        $c.Close -gt $ema -and $c.Close -gt $c.Open -and $c.Close -gt $p.High -and
        $rsi -ge 45 -and $rsi -le 65) { return 1 }

    if ($M.Trend[$i] -eq -1 -and $M.Trend4[$i] -eq -1 -and $M.Struct[$i] -ne 1 -and ($c.High -ge $ema -or $p.High -ge $M.Ema[$i - 1]) -and
        $c.Close -lt $ema -and $c.Close -lt $c.Open -and $c.Close -lt $p.Low -and
        $rsi -ge 35 -and $rsi -le 55) { return -1 }

    return 0
}

function Get-Signal-Binary($Candles, [int]$i) {
    $sum = 0.0
    for ($k = $i - 19; $k -le $i; $k++) { $sum += $Candles[$k].Close }
    $mean = $sum / 20
    $var = 0.0
    for ($k = $i - 19; $k -le $i; $k++) { $var += [Math]::Pow($Candles[$k].Close - $mean, 2) }
    $band = 2 * [Math]::Sqrt($var / 20)

    $gain = 0.0; $loss = 0.0
    for ($k = $i - 6; $k -le $i; $k++) {
        $d = $Candles[$k].Close - $Candles[$k - 1].Close
        if ($d -gt 0) { $gain += $d } else { $loss -= $d }
    }
    if ($gain + $loss -eq 0) { return 0 }
    $rsi = 100 * $gain / ($gain + $loss)

    $close = $Candles[$i].Close
    if ($close -lt $mean - $band -and $rsi -lt 20) { return 1 }
    if ($close -gt $mean + $band -and $rsi -gt 80) { return -1 }
    return 0
}

function Invoke-Backtest-Futures([string]$Symbol) {
    $m = Get-Market $Symbol ($Days * 96 + 200)
    $c = $m.Candles
    $results = New-Object System.Collections.Generic.List[double]
    $i = [Math]::Max(200, $c.Length - $Days * 96)

    while ($i -lt $c.Length - 1) {
        $side = Get-Signal-Futures $m $i $MinVolRatio $MinAtrPct
        if ($side -eq 0) { $i++; continue }

        $entry = $c[$i + 1].Open
        $risk = $m.Atr[$i] * $StopAtr
        $stop = $entry - $side * $risk
        $take = $entry + $side * $risk * $RewardRisk
        $exit = $null

        for ($k = $i + 1; $k -lt $c.Length; $k++) {
            $bar = $c[$k]
            if ($side -eq 1) {
                if ($bar.Low -le $stop) { $exit = [Math]::Min($stop, $bar.Open) }
                elseif ($bar.High -ge $take) { $exit = $take }
            }
            else {
                if ($bar.High -ge $stop) { $exit = [Math]::Max($stop, $bar.Open) }
                elseif ($bar.Low -le $take) { $exit = $take }
            }
            if ($null -ne $exit) { break }
        }
        if ($null -eq $exit) { break }

        $results.Add(($side * ($exit - $entry) - ($entry + $exit) * $CostPerSide) / $risk)
        $i = $k + 1
    }

    $total = 0.0; $peak = 0.0; $drawdown = 0.0; $wins = 0
    foreach ($r in $results) {
        $total += $r
        if ($r -gt 0) { $wins++ }
        $peak = [Math]::Max($peak, $total)
        $drawdown = [Math]::Max($drawdown, $peak - $total)
    }
    $count = $results.Count
    [pscustomobject]@{
        'Пара'        = $Symbol
        'Сделок'      = $count
        'Прибыльных'  = if ($count) { '{0:P0}' -f ($wins / $count) } else { '-' }
        'Итог, R'     = [Math]::Round($total, 2)
        'Средняя, R'  = if ($count) { [Math]::Round($total / $count, 3) } else { 0 }
        'Просадка, R' = [Math]::Round($drawdown, 2)
    }
}

function Invoke-Backtest-Binary([string]$Symbol) {
    $c = Get-Binary-Candles $Symbol '5' ($Days * 288 + 30)
    $total = 0; $wins = 0; $profit = 0.0
    for ($i = 20; $i -lt $c.Length - 1; $i++) {
        $side = Get-Signal-Binary $c $i
        if ($side -eq 0) { continue }
        $total++
        if ($side * ($c[$i + 1].Close - $c[$i + 1].Open) -gt 0) { $wins++; $profit += $Payout }
        else { $profit -= 1 }
    }
    [pscustomobject]@{
        'Пара'         = $Symbol
        'Сделок'       = $total
        'Угадано'      = if ($total) { '{0:P1}' -f ($wins / $total) } else { '-' }
        'Итог, ставок' = [Math]::Round($profit, 1)
    }
}

function Format-Price([double]$Value) {
    $Value.ToString('G6', [Globalization.CultureInfo]::InvariantCulture)
}

function Invoke-Telegram([string]$Token, [string]$Method, $Body) {
    try {
        $json = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json))
        Invoke-RestMethod -Uri "https://api.telegram.org/bot$Token/$Method" -Method Post -ContentType 'application/json' -Body $json -TimeoutSec 20
    }
    catch {
        throw ($_.Exception.Message.Replace($Token, '***'))
    }
}

function Get-ChatIds($Config) {
    $list = @()
    if ($Config.ChatIds) { $list += @($Config.ChatIds) }
    if ($Config.ChatId) { $list += @($Config.ChatId) }
    @($list | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
}

function Send-Telegram([string]$Token, [string]$Text) {
    foreach ($chat in (Get-ChatIds $config)) {
        try {
            Invoke-Telegram $Token 'sendMessage' @{ chat_id = $chat; text = $Text } | Out-Null
        }
        catch {
            Write-Host "Telegram ($chat): не отправлено - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

function Get-Config {
    if ($env:TELEGRAM_TOKEN -and $env:TELEGRAM_CHAT_ID) {
        $extra = if ($env:TELEGRAM_CHAT_IDS) { @($env:TELEGRAM_CHAT_IDS -split '[,;\s]+' | Where-Object { $_.Trim() }) } else { @() }
        return [pscustomobject]@{ Token = $env:TELEGRAM_TOKEN.Trim(); ChatId = $env:TELEGRAM_CHAT_ID.Trim(); ChatIds = $extra }
    }
    if (Test-Path $ConfigPath) { return Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json }

    Write-Host ''
    Write-Host 'Первая настройка Telegram:'
    Write-Host '1. Найди @BotFather (с синей галочкой), отправь /newbot, придумай имя и логин с bot на конце'
    Write-Host '2. Скопируй токен из ответа, вставь сюда правой кнопкой мыши'
    $token = (Read-Host 'Токен').Trim()
    $me = Invoke-Telegram $token 'getMe' @{}
    Write-Host "Открой в Telegram @$($me.result.username), нажми Start и напиши любое сообщение."
    Read-Host 'Когда отправишь, нажми Enter здесь' | Out-Null

    $updates = Invoke-Telegram $token 'getUpdates' @{}
    $chat = @($updates.result | Where-Object { $_.message.chat.type -eq 'private' })[-1].message.chat.id
    if (-not $chat) { throw 'Сообщение не найдено. Напиши боту и запусти start.bat ещё раз.' }

    $config = [pscustomobject]@{ Token = $token; ChatId = $chat; ChatIds = @() }
    $config | ConvertTo-Json | Set-Content $ConfigPath -Encoding UTF8
    Write-Host 'Готово, настройка сохранена.' -ForegroundColor Green
    $config
}

$config = $null
$useFutures = $Mode -in 'Futures', 'Both'
$useBinary = $Mode -in 'Binary', 'Both'

if ($Backtest) {
    if ($useFutures) {
        Write-Host "ФЬЮЧЕРСЫ: $Days дней, источник $($script:Sources -join ' → '), комиссия $($CostPerSide * 100)% на сторону, стоп $StopAtr ATR, тейк ${RewardRisk}R..."
        $Symbols | ForEach-Object {
            try { Invoke-Backtest-Futures $_ }
            catch { [pscustomobject]@{ 'Пара' = $_; 'Сделок' = 0; 'Прибыльных' = '-'; 'Итог, R' = "ошибка: $($_.Exception.Message)"; 'Средняя, R' = 0; 'Просадка, R' = 0 } }
        } | Format-Table -AutoSize
        Write-Host '1R = риск одной сделки.'
    }
    if ($useBinary) {
        Write-Host ''
        Write-Host "БИНАРНЫЕ: $Days дней, источник $($script:Sources -join ' → '), выплата $($Payout * 100)%. Для безубытка нужно угадывать $('{0:P1}' -f (1 / (1 + $Payout)))..."
        $Symbols | ForEach-Object {
            try { Invoke-Backtest-Binary $_ }
            catch { [pscustomobject]@{ 'Пара' = $_; 'Сделок' = 0; 'Угадано' = '-'; 'Итог, ставок' = "ошибка: $($_.Exception.Message)" } }
        } | Format-Table -AutoSize
    }
    Write-Host 'Прошлый результат не гарантирует будущий.'
    return
}

$cloud = $env:TELEGRAM_TOKEN -and $env:TELEGRAM_CHAT_ID
if ($cloud -or -not $Once) {
    $config = Get-Config
    if (-not $cloud) {
        $text = "Бот запущен. Режим: $Mode. Источник: $($script:Sources -join ' → '). Пары: $($Symbols -join ', ').`nВсе сигналы проверяются каждые 5 минут: фьючерсы - по закрытой 15-минутной свече, бинарные - по 5-минутной."
        Send-Telegram $config.Token $text
    }
}

$sentF = @{}
$sentB = @{}
$openSignals = New-Object System.Collections.ArrayList
$cohorts = @{}
$lastSummary = ''
$closedPath = Join-Path $PSScriptRoot 'trades-closed.csv'
if ($cloud -and -not $Backtest -and (Test-Path $StatePath)) {
    try {
        $prev = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $prev.Futures.PSObject.Properties) { $sentF[$p.Name] = [long]$p.Value }
        foreach ($p in $prev.Binary.PSObject.Properties) { $sentB[$p.Name] = [long]$p.Value }
        foreach ($o in @($prev.Open)) { if ($o) { [void]$openSignals.Add($o) } }
        if ($prev.Cohorts) {
            foreach ($p in $prev.Cohorts.PSObject.Properties) {
                $v = $p.Value
                $cohorts[$p.Name] = @{ Date = $p.Name; Signals = [int]$v.Signals; Results = @($v.Results | Where-Object { $null -ne $_ }) }
            }
        }
        if ($prev.LastSummary) { $lastSummary = [string]$prev.LastSummary }
    }
    catch {
        Write-Host "state.json не прочитан, начинаю с чистого состояния: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Get-Cohort([string]$Date) {
    if (-not $cohorts.ContainsKey($Date)) { $cohorts[$Date] = @{ Date = $Date; Signals = 0; Results = @() } }
    $cohorts[$Date]
}

function Close-OpenSignals {
    if ($openSignals.Count -eq 0) { return @() }
    $closed = @()
    foreach ($o in @($openSignals)) {
        try {
            $c = Get-Candles $o.Symbol 'linear' '15' 300
            $side = if ($o.Side -eq 'LONG') { 1 } else { -1 }
            $riskUnit = [Math]::Abs([double]$o.Entry - [double]$o.Stop)
            $takeR = if ($riskUnit -gt 0) { [Math]::Round([Math]::Abs([double]$o.Take - [double]$o.Entry) / $riskUnit, 2) } else { 2 }
            $result = $null
            foreach ($k in $c) {
                if ($k.Time -le [long]$o.Time) { continue }
                if ($side -eq 1) {
                    if ($k.Low -le $o.Stop) { $result = @{ Res = 'стоп'; R = -1; Time = $k.Time; Px = [double]$o.Stop }; break }
                    if ($k.High -ge $o.Take) { $result = @{ Res = 'тейк'; R = $takeR; Time = $k.Time; Px = [double]$o.Take }; break }
                }
                else {
                    if ($k.High -ge $o.Stop) { $result = @{ Res = 'стоп'; R = -1; Time = $k.Time; Px = [double]$o.Stop }; break }
                    if ($k.Low -le $o.Take) { $result = @{ Res = 'тейк'; R = $takeR; Time = $k.Time; Px = [double]$o.Take }; break }
                }
            }
            if (-not $result) {
                if ($c.Length -gt 0 -and [long]$c[-1].Close_Time -gt [long]$o.Time + 86400000) {
                    $entry = [double]$o.Entry
                    $pnl = if ($side -eq 1) { ([double]$c[-1].Close - $entry) / ($entry - [double]$o.Stop) } else { ($entry - [double]$c[-1].Close) / ([double]$o.Stop - $entry) }
                    $result = @{ Res = 'истёк'; R = [Math]::Round($pnl, 2); Time = [long]$c[-1].Close_Time; Px = [double]$c[-1].Close }
                }
            }
            if ($result) {
                $netR = [double]$result.R
                if ($riskUnit -gt 0) { $netR = $netR - ([double]$o.Entry + [double]$result.Px) * $CostPerSide / $riskUnit }
                $netR = [Math]::Round($netR, 2)
                $ts = [DateTimeOffset]::FromUnixTimeMilliseconds($result.Time).ToLocalTime().ToString('dd.MM HH:mm')
                $closed += [pscustomobject]@{ Time = $ts; Symbol = $o.Symbol; Side = $o.Side; Entry = $o.Entry; Stop = $o.Stop; Take = $o.Take; Result = $result.Res; R = $netR }
                [void]$openSignals.Remove($o)
                $entryDate = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$o.Time).ToLocalTime().ToString('yyyy-MM-dd')
                $coh = Get-Cohort $entryDate
                $coh.Results = @($coh.Results) + $netR
            }
        }
        catch {
            Write-Host "$($o.Symbol) (трекинг): ошибка - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    if ($closed.Count -gt 0) {
        $closed | Export-Csv -Path $closedPath -Append -NoTypeInformation -Encoding UTF8
        foreach ($x in $closed) { Write-Host ("СИГНАЛ {0} {1}: {2} ({3} R)" -f $x.Symbol, $x.Side, $x.Result, $x.R) }
    }
    $closed
}

function Send-DailySummary {
    $today = [DateTimeOffset]::UtcNow.ToLocalTime().ToString('yyyy-MM-dd')
    if ($lastSummary -eq $today) { return }
    $dates = @($cohorts.Keys | Where-Object { $_ -lt $today } | Sort-Object)
    if ($dates.Count -eq 0) { $script:lastSummary = $today; return }
    $d = $dates[-1]
    $c = $cohorts[$d]
    if ($config) {
        $res = @($c.Results | Where-Object { $null -ne $_ })
        $wins = @($res | Where-Object { $_ -gt 0 }).Count
        $loss = @($res | Where-Object { $_ -lt 0 }).Count
        $sum = 0.0; foreach ($r in $res) { $sum += [double]$r }
        $inWork = @($openSignals | Where-Object { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$_.Time).ToLocalTime().ToString('yyyy-MM-dd') -eq $d }).Count
        $all = 0.0
        foreach ($k in $cohorts.Keys) { foreach ($r in @($cohorts[$k].Results)) { if ($null -ne $r) { $all += [double]$r } } }
        $text = "Сводка за $d (сигналы этого дня):`nСигналов: $($c.Signals)`nЗакрыто: $($res.Count) (тейк: $wins, стоп/минус: $loss)`nЕщё в работе: $inWork`nИтог: $([Math]::Round($sum, 2)) R`nВсего за всё время: $([Math]::Round($all, 2)) R"
        Send-Telegram $config.Token $text
        Write-Host "Сводка за $d отправлена: сигналов $($c.Signals), закрыто $($res.Count), итог $([Math]::Round($sum, 2)) R"
    }
    $script:lastSummary = $today
}

function Get-Markets-Parallel {
    $path = Join-Path $PSScriptRoot 'market.ps1'
    $list = @($Symbols)
    $throttle = [Math]::Min(12, $list.Count)
    $list | ForEach-Object -Parallel {
        $ErrorActionPreference = 'Stop'
        $sym = $_
        $mktPath = $using:path
        . $mktPath
        $mkt = $null; $err = $null
        try { $mkt = Get-Market $sym 1000 } catch { $err = $_.Exception.Message }
        [pscustomobject]@{ Symbol = $sym; Market = $mkt; Error = $err }
    } -ThrottleLimit $throttle
}

function Find-Signals-Futures {
    $prefetch = @{}
    if ($cloud -and $Symbols.Count -gt 1 -and $PSVersionTable.PSVersion.Major -ge 7) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        foreach ($r in (Get-Markets-Parallel)) {
            if ($r.Market) { $prefetch[$r.Symbol] = $r.Market }
            else { Write-Host "$($r.Symbol) (фьючерс): ошибка загрузки - $($r.Error)" -ForegroundColor Yellow }
        }
        Write-Host ("Данные по $($prefetch.Count) парам загружены параллельно за {0:N0} с" -f $sw.Elapsed.TotalSeconds)
    }
    foreach ($s in $Symbols) {
        try {
            $m = if ($prefetch.ContainsKey($s)) { $prefetch[$s] } else { Get-Market $s 1000 }
            $i = $m.Candles.Length - 1
            $c = $m.Candles[$i]
            $side = Get-Signal-Futures $m $i
            $time = [DateTimeOffset]::FromUnixTimeMilliseconds($c.Close_Time + 1).ToLocalTime().ToString('dd.MM HH:mm')
            $trendName = @{ -1 = 'вниз'; 0 = 'нет'; 1 = 'вверх' }[$m.Trend[$i]]
            $trend4Name = @{ -1 = 'вниз'; 0 = 'нет'; 1 = 'вверх' }[$m.Trend4[$i]]
            $src = if ($m['Source']) { $m['Source'] } else { $script:LastSource[$s] }

            if ($side -eq 0) {
                Write-Host ("{0}  ФЬЮЧЕРС  {1,-10} [{2}] цена {3}  тренд 1h: {4}, 4h: {5}  RSI {6:N0}  - входа нет" -f $time, $s, $src, (Format-Price $c.Close), $trendName, $trend4Name, $m.Rsi[$i])
                continue
            }
            if ($sentF[$s] -eq $c.Time) { continue }

            $name = if ($side -eq 1) { 'LONG' } else { 'SHORT' }
            $busy = @($openSignals | Where-Object { $_.Symbol -eq $s })
            if ($busy.Count -gt 0) {
                $busyText = ($busy | ForEach-Object { "$($_.Side) с $([DateTimeOffset]::FromUnixTimeMilliseconds([long]$_.Time).ToLocalTime().ToString('HH:mm'))" }) -join ', '
                Write-Host ("{0}  ФЬЮЧЕРС  {1} [{2}] >>> {3} пропущен: по паре уже открыт сигнал ({4})" -f $time, $s, $src, $name, $busyText) -ForegroundColor DarkYellow
                continue
            }
            $sentF[$s] = $c.Time

            $risk = $m.Atr[$i] * $StopAtr
            $atrPct = if ($c.Close -gt 0) { $m.Atr[$i] / $c.Close * 100 } else { 0 }
            if ($atrPct -lt $MinAtrPct) {
                Write-Host ("{0}  ФЬЮЧЕРС  {1} [{2}] >>> {3} пропущен: волатильность мала, ATR {4:N2}% цены (нужно от {5:N2}%)" -f $time, $s, $src, $name, $atrPct, $MinAtrPct) -ForegroundColor DarkYellow
                continue
            }
            $volRatio = [double]$m.VolRatio
            if ($volRatio -lt $MinVolRatio) {
                Write-Host ("{0}  ФЬЮЧЕРС  {1} [{2}] >>> {3} пропущен: объём слабый, {4:N2}× от среднего (нужно от {5:N2})" -f $time, $s, $src, $name, $volRatio, $MinVolRatio) -ForegroundColor DarkYellow
                continue
            }
            $levelText = ''
            if ($side -eq 1 -and $null -ne $m.Res) { $levelText = "Уровень сопротивления рядом: $(Format-Price $m.Res)." }
            if ($side -eq -1 -and $null -ne $m.Sup) { $levelText = "Уровень поддержки рядом: $(Format-Price $m.Sup)." }
            $color = if ($side -eq 1) { 'Green' } else { 'Red' }
            $stop = Format-Price ($c.Close - $side * $risk)
            $take = Format-Price ($c.Close + $side * $risk * $RewardRisk)
            $until = [DateTimeOffset]::FromUnixTimeMilliseconds($c.Time + 1800000).ToLocalTime().ToString('HH:mm')
            $lateMin = [Math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($c.Time + 1800000)) / 60000)
            $late = if ($lateMin -gt 1) { " (⚠ получено поздно: свеча закрылась $lateMin мин назад)" } else { '' }

            $entry = [double]$c.Close
            $slipR = 0.0
            $nowPrice = Get-TickerPrice $s
            if ($null -ne $nowPrice -and $risk -gt 0) { $slipR = $side * ($nowPrice - $entry) / $risk }
            if ($slipR -gt $MaxSlipR) {
                Write-Host ("{0}  ФЬЮЧЕРС  {1} [{2}] >>> {3} пропущен: цена уже ушла на {4:N2}R от входа ({5})" -f $time, $s, $src, $name, $slipR, (Format-Price $nowPrice)) -ForegroundColor DarkYellow
                continue
            }

            $slip = if ($slipR -gt 0.05) { "`nПроверь цену: с момента закрытия свечи ушла на $([Math]::Round($slipR, 2))R, вход хуже расчётного (сейчас $(Format-Price $nowPrice))." } else { '' }

            Write-Host "$time  ФЬЮЧЕРС  $s [$src] >>> $name  вход $(Format-Price $c.Close)  стоп $stop  тейк $take  актуален до $until$late" -ForegroundColor $color
            try { [Console]::Beep(1000, 400) } catch { }

            [pscustomobject]@{ Time = $time; Symbol = $s; Source = $src; Side = $name; Entry = Format-Price $c.Close; Stop = $stop; Take = $take; Until = $until } |
                Export-Csv -Path (Join-Path $PSScriptRoot 'signals-futures.csv') -Append -NoTypeInformation -Encoding UTF8

            if ($cloud) {
                [void]$openSignals.Add([pscustomobject]@{ Symbol = $s; Side = $name; Entry = [double]$c.Close; Stop = [double]($c.Close - $side * $risk); Take = [double]($c.Close + $side * $risk * $RewardRisk); Time = [long]$c.Time; Source = $src })
                $coh = Get-Cohort ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$c.Time).ToLocalTime().ToString('yyyy-MM-dd'))
                $coh.Signals = [int]$coh.Signals + 1
            }

            if ($config) {
                $rsiNow = [Math]::Round([double]$m.Rsi[$i])
                $emaNow = Format-Price $m.Ema[$i]
                $why = if ($side -eq 1) {
                    "Тренды 1h и 4h — вверх (EMA50 выше EMA200), структура рынка не против входа (нет LH/LL). На 15m откат к EMA20: свеча закрылась выше неё и выше максимума предыдущей свечи. RSI $rsiNow (зона 45-65)."
                } else {
                    "Тренды 1h и 4h — вниз (EMA50 ниже EMA200), структура рынка не против входа (нет HH/HL). На 15m откат к EMA20: свеча закрылась ниже неё и ниже минимума предыдущей свечи. RSI $rsiNow (зона 35-55)."
                }
                $cancel = if ($side -eq 1) { "Отмена идеи: если 15m свеча закроется ниже EMA20 ($emaNow)." } else { "Отмена идеи: если 15m свеча закроется выше EMA20 ($emaNow)." }
                $badge = if ($side -eq 1) { '🟢 LONG' } else { '🔴 SHORT' }
                $bar = if ($side -eq 1) { '🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩' } else { '🟥🟥🟥🟥🟥🟥🟥🟥🟥🟥' }
                $extra = @()
                if ($levelText) { $extra += $levelText }
                $extra += "Объём: $([Math]::Round($volRatio, 2))× от среднего за 20 свечей."
                $extraText = ($extra -join "`n")
                $text = "$bar`n$badge · $s фьючерс ($src)`nВход: $(Format-Price $c.Close)`nСтоп: $stop ($StopAtr ATR, риск $([Math]::Round($risk / $c.Close * 100, 2))% цены)`nТейк: $take ($RewardRisk R)`nПочему: $why`n$extraText`n$cancel$slip`nСигнал актуален до $until (закрытие следующей 15-минутной свечи).$late`nРиск на сделку - не больше 1-2% депозита.`n$bar"
                Send-Telegram $config.Token $text
            }
        }
        catch {
            Write-Host "$s (фьючерс): ошибка - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

function Find-Signals-Binary {
    foreach ($s in $Symbols) {
        try {
            $c = Get-Binary-Candles $s '5' 100
            $src = $script:LastSource[$s]
            $i = $c.Length - 1
            $age = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($c[$i].Time + 300000)
            if ($age -gt 30000) { continue }
            $side = Get-Signal-Binary $c $i
            $time = [DateTimeOffset]::FromUnixTimeMilliseconds($c[$i].Close_Time + 1).ToLocalTime().ToString('dd.MM HH:mm')
            if ($side -eq 0) {
                Write-Host ("{0}  БИНАРНЫЙ  {1,-10} [{2}] цена {3}  - входа нет" -f $time, $s, $src, (Format-Price $c[$i].Close))
                continue
            }
            if ($sentB[$s] -eq $c[$i].Time) { continue }
            $sentB[$s] = $c[$i].Time

            $arrow = if ($side -eq 1) { 'ВВЕРХ' } else { 'ВНИЗ' }
            $color = if ($side -eq 1) { 'Green' } else { 'Red' }
            Write-Host "$time  БИНАРНЫЙ  $s [$src] >>> $arrow" -ForegroundColor $color
            try { [Console]::Beep(1000, 400) } catch { }

            [pscustomobject]@{ Time = $time; Symbol = $s; Source = $src; Side = $arrow } |
                Export-Csv -Path (Join-Path $PSScriptRoot 'signals-binary.csv') -Append -NoTypeInformation -Encoding UTF8

            if ($config) {
                $until = (Get-Date).AddSeconds(300 - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() % 300).ToString('HH:mm')
                $text = "$($s -replace 'USDT$', '/USD') (реальный график, $src): $arrow`nЭкспирация: до $until`nОткрывать сразу, позже чем через 30 секунд пропустить."
                Send-Telegram $config.Token $text
            }
        }
        catch {
            Write-Host "$s (бинарный): ошибка - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

Write-Host "Слежу за: $($Symbols -join ', '). Режим: $Mode. Источник: $($script:Sources -join ' → '). Запасной: Bitget (фьючерсы) / MEXC (спот). Остановить: Ctrl+C"
while ($true) {
    if ($cloud) { Close-OpenSignals | Out-Null }
    if ($useFutures) { Find-Signals-Futures }
    if ($useBinary -and -not $cloud) { Find-Signals-Binary }
    if ($cloud) {
        Send-DailySummary
        try {
            [pscustomobject]@{ Futures = $sentF; Binary = $sentB; Open = @($openSignals); Cohorts = $cohorts; LastSummary = $lastSummary } | ConvertTo-Json -Depth 8 | Set-Content $StatePath -Encoding UTF8
        }
        catch {
            Write-Host "state.json не сохранён: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    if ($Once -or $cloud) { break }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    Start-Sleep -Seconds (300 - $now % 300 + 3)
}
