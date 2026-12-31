param(
    [string[]]$Symbols = @('BTCUSDT', 'ETHUSDT', 'SOLUSDT', 'XRPUSDT', 'DOGEUSDT', 'INJUSDT', 'AAVEUSDT', 'NEARUSDT', 'ZROUSDT', 'ZECUSDT', 'HYPEUSDT', 'ENAUSDT', 'SUIUSDT', 'ADAUSDT', 'ONDOUSDT', 'LINKUSDT', 'LTCUSDT', 'ARBUSDT', 'AVAXUSDT', 'MAGMAUSDT', 'PENGUUSDT', 'WIFUSDT', 'VIRTUALUSDT', 'POPCATUSDT'),
    [ValidateSet('Futures', 'Binary', 'Both')][string]$Mode = 'Both',
    [ValidateSet('Auto', 'Bybit', 'Binance')][string]$Exchange = 'Auto',
    [switch]$Backtest,
    [ValidateRange(1, 365)][int]$Days = 30,
    [switch]$Once,
    [double]$StopAtr = 1.5,
    [double]$RewardRisk = 2.0,
    [double]$CostPerSide = 0.00055,
    [double]$Payout = 0.8
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Symbols = $Symbols -split ',' | ForEach-Object { $_.Trim().ToUpper() } | Where-Object { $_ }
$ConfigPath = Join-Path $PSScriptRoot 'telegram.json'
$StatePath = Join-Path $PSScriptRoot 'state.json'
$script:Sources = switch ($Exchange) { 'Bybit' { @('Bybit') } 'Binance' { @('Binance') } default { @('Bybit', 'Binance') } }
$script:LastSource = @{}

$script:Blocked = @{}

function Get-HttpStatus($ErrorRecord) {
    $e = $ErrorRecord.Exception
    while ($e) {
        if ($e -is [Net.WebException] -and $e.Response) { return [int]$e.Response.StatusCode }
        $e = $e.InnerException
    }
    return 0
}

function Invoke-Retry([scriptblock]$Request, [string]$Name, [int]$Tries = 3) {
    $status = 0
    for ($try = 1; $try -le $Tries; $try++) {
        try { return & $Request }
        catch {
            $status = Get-HttpStatus $_
            if ($status -in 403, 451) { throw "${Name} $status (доступ с этого IP закрыт)" }
            if ($try -eq $Tries) { throw "$Name : $($_.Exception.Message)" }
            Start-Sleep -Seconds (3 * $try)
        }
    }
}

function Invoke-Bybit([string]$Url) {
    $r = Invoke-Retry { Invoke-RestMethod -Uri $Url -TimeoutSec 30 } 'Bybit'
    if ($r.retCode -ne 0 -and $r.retCode -ne 10001) { throw "Bybit: $($r.retMsg)" }
    $r
}

function Invoke-Binance([string]$Url) {
    $r = Invoke-Retry { Invoke-RestMethod -Uri $Url -TimeoutSec 30 } 'Binance'
    if ($r.PSObject.Properties.Name -contains 'code' -and $null -ne $r.code) { throw "Binance: $($r.msg)" }
    $r
}

function Invoke-Mexc([string]$Url) {
    Invoke-Retry { Invoke-RestMethod -Uri $Url -TimeoutSec 30 } 'MEXC'
}

function Invoke-Bitget([string]$Url) {
    $r = Invoke-Retry { Invoke-RestMethod -Uri $Url -TimeoutSec 30 } 'Bitget'
    if ($r.code -ne '00000') { throw "Bitget: $($r.msg)" }
    $r
}

function Get-CandlesFrom([string]$Source, [string]$Symbol, [string]$Market, [string]$Interval, [int]$Count) {
    $ms = @{ '5' = 300000; '15' = 900000; '60' = 3600000 }[$Interval]
    $all = New-Object System.Collections.Generic.List[object]
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $end = $now
    while ($all.Count -lt $Count) {
        if ($Source -eq 'Bybit') {
            $cat = if ($Market -eq 'spot') { 'spot' } else { 'linear' }
            $resp = Invoke-Bybit "https://api.bybit.com/v5/market/kline?category=$cat&symbol=$Symbol&interval=$Interval&limit=1000&end=$end"
            $rows = @($resp.result.list)
            if ($rows.Count -eq 0) { break }
            [array]::Reverse($rows)
            $oldest = [long]$rows[0][0]
            $batch = foreach ($r in $rows) {
                if ([long]$r[0] + $ms -le $now) {
                    [pscustomobject]@{
                        Time       = [long]$r[0]
                        Close_Time = [long]$r[0] + $ms - 1
                        Open       = [double]$r[1]
                        High       = [double]$r[2]
                        Low        = [double]$r[3]
                        Close      = [double]$r[4]
                    }
                }
            }
        }
        elseif ($Source -eq 'MEXC') {
            $bi = @{ '5' = '5m'; '15' = '15m'; '60' = '60m' }[$Interval]
            $resp = Invoke-Mexc "https://api.mexc.com/api/v3/klines?symbol=$Symbol&interval=$bi&limit=500"
            $rows = @($resp)
            if ($rows.Count -eq 0 -or $null -eq $rows[0][0]) { break }
            $oldest = [long]$rows[0][0]
            $batch = foreach ($r in $rows) {
                if ([long]$r[6] -lt $now) {
                    [pscustomobject]@{
                        Time       = [long]$r[0]
                        Close_Time = [long]$r[6]
                        Open       = [double]$r[1]
                        High       = [double]$r[2]
                        Low        = [double]$r[3]
                        Close      = [double]$r[4]
                    }
                }
            }
        }
        elseif ($Source -eq 'Bitget') {
            $gr = @{ '5' = '5m'; '15' = '15m'; '60' = '1H' }[$Interval]
            $url = "https://api.bitget.com/api/v2/mix/market/candles?symbol=$Symbol&granularity=$gr&limit=1000&productType=usdt-futures"
            if ($all.Count -gt 0) { $url += "&endTime=$end" }
            $resp = Invoke-Bitget $url
            $rows = @($resp.data)
            if ($rows.Count -eq 0 -or $null -eq $rows[0][0]) { break }
            $rows = @($rows | Sort-Object { [long]$_[0] })
            $oldest = [long]$rows[0][0]
            $batch = foreach ($r in $rows) {
                if ([long]$r[0] + $ms -le $now) {
                    [pscustomobject]@{
                        Time       = [long]$r[0]
                        Close_Time = [long]$r[0] + $ms - 1
                        Open       = [double]$r[1]
                        High       = [double]$r[2]
                        Low        = [double]$r[3]
                        Close      = [double]$r[4]
                    }
                }
            }
        }
        else {
            $bi = @{ '5' = '5m'; '15' = '15m'; '60' = '1h' }[$Interval]
            $base = if ($Market -eq 'spot') { 'https://api.binance.com/api/v3/klines' } else { 'https://fapi.binance.com/fapi/v1/klines' }
            $json = Invoke-Binance "$base`?symbol=$Symbol&interval=$bi&limit=1000&endTime=$end"
            if ($null -eq $json) { break }
            $rows = @($json)
            if ($rows.Count -eq 0 -or $null -eq $rows[0][0]) { break }
            $oldest = [long]$rows[0][0]
            $batch = foreach ($r in $rows) {
                if ([long]$r[6] -lt $now) {
                    [pscustomobject]@{
                        Time       = [long]$r[0]
                        Close_Time = [long]$r[6]
                        Open       = [double]$r[1]
                        High       = [double]$r[2]
                        Low        = [double]$r[3]
                        Close      = [double]$r[4]
                    }
                }
            }
        }
        $all.InsertRange(0, [object[]]@($batch))
        $end = $oldest - 1
        if ($rows.Count -lt 1000) { break }
    }
    , $all.ToArray()
}

function Get-Candles([string]$Symbol, [string]$Market, [string]$Interval, [int]$Count) {
    $errors = @()
    $chain = @()
    foreach ($src in $script:Sources) {
        $chain += "$src/primary"
        if ($src -eq 'Bybit' -or $src -eq 'Binance') { $chain += "$src/fallback" }
    }
    $tried = @{}
    foreach ($entry in $chain) {
        $src, $mode = $entry -split '/'
        if ($mode -eq 'fallback') {
            if ($Market -eq 'spot') { $src = 'MEXC'; $mkt = 'spot' } else { $src = 'Bitget'; $mkt = 'linear' }
        }
        elseif ($src -eq 'MEXC') {
            $mkt = 'spot'
        }
        else {
            $mkt = $Market
        }
        $key = "$src/$mkt"
        if ($tried.ContainsKey($key)) { continue }
        $tried[$key] = $true
        if ($script:Blocked.ContainsKey($key)) {
            $errors += "$src/${mkt}: недоступен с этого IP ($($script:Blocked[$key]))"
            continue
        }
        try {
            $c = Get-CandlesFrom $src $Symbol $mkt $Interval $Count
            if ($c.Length -ge [Math]::Min(60, $Count)) {
                $script:LastSource[$Symbol] = "$src $(if ($mkt -eq 'spot') { 'spot' } else { 'fut' })"
                return $c
            }
            $errors += "$src/${mkt}: мало свечей ($($c.Length))"
        }
        catch {
            $msg = $_.Exception.Message
            if ($msg -match '^(\w+) (403|451)') { $script:Blocked[$key] = $Matches[2] }
            $errors += "$src/${mkt}: $msg"
        }
    }
    throw "$Symbol ${Market}: нет данных ($($errors -join '; '))"
}

$script:NoSpot = @{}
function Get-Binary-Candles([string]$Symbol, [string]$Interval, [int]$Count) {
    if (-not $script:NoSpot.ContainsKey($Symbol)) {
        try { return Get-Candles $Symbol 'spot' $Interval $Count }
        catch {
            $script:NoSpot[$Symbol] = $true
            Write-Host "${Symbol}: спота нет, беру свечи фьючерсов" -ForegroundColor DarkGray
        }
    }
    return Get-Candles $Symbol 'linear' $Interval $Count
}

function Get-Ema([double[]]$Values, [int]$Period) {
    $out = New-Object double[] $Values.Length
    $k = 2.0 / ($Period + 1)
    $out[0] = $Values[0]
    for ($i = 1; $i -lt $Values.Length; $i++) {
        $out[$i] = $Values[$i] * $k + $out[$i - 1] * (1 - $k)
    }
    , $out
}

function Get-Rsi([double[]]$Close, [int]$Period = 14) {
    $out = New-Object double[] $Close.Length
    $gain = 0.0; $loss = 0.0
    for ($i = 1; $i -lt $Close.Length; $i++) {
        $d = $Close[$i] - $Close[$i - 1]
        $n = [Math]::Min($i, $Period)
        $gain = ($gain * ($n - 1) + [Math]::Max($d, 0)) / $n
        $loss = ($loss * ($n - 1) + [Math]::Max(-$d, 0)) / $n
        if ($loss -eq 0) { $out[$i] = 100 } else { $out[$i] = 100 - 100 / (1 + $gain / $loss) }
    }
    , $out
}

function Get-Atr($Candles, [int]$Period = 14) {
    $out = New-Object double[] $Candles.Length
    $out[0] = $Candles[0].High - $Candles[0].Low
    for ($i = 1; $i -lt $Candles.Length; $i++) {
        $c = $Candles[$i]; $p = $Candles[$i - 1].Close
        $tr = [Math]::Max($c.High - $c.Low, [Math]::Max([Math]::Abs($c.High - $p), [Math]::Abs($c.Low - $p)))
        $n = [Math]::Min($i + 1, $Period)
        $out[$i] = ($out[$i - 1] * ($n - 1) + $tr) / $n
    }
    , $out
}

function Get-Market([string]$Symbol, [int]$Count15) {
    $m15 = Get-Candles $Symbol 'linear' '15' $Count15
    $h1 = Get-Candles $Symbol 'linear' '60' ([int]($Count15 / 4) + 600)
    if ($m15.Length -lt 250 -or $h1.Length -lt 250) { throw "Мало данных по $Symbol" }

    $close15 = [double[]]$m15.Close
    $close1h = [double[]]$h1.Close
    $fast = Get-Ema $close1h 50
    $slow = Get-Ema $close1h 200

    $trend = New-Object int[] $m15.Length
    $j = -1
    for ($i = 0; $i -lt $m15.Length; $i++) {
        while ($j + 1 -lt $h1.Length -and $h1[$j + 1].Close_Time -le $m15[$i].Close_Time) { $j++ }
        if ($j -lt 200) { continue }
        if ($close1h[$j] -gt $slow[$j] -and $fast[$j] -gt $slow[$j]) { $trend[$i] = 1 }
        elseif ($close1h[$j] -lt $slow[$j] -and $fast[$j] -lt $slow[$j]) { $trend[$i] = -1 }
    }

    @{
        Candles = $m15
        Trend   = $trend
        Ema     = Get-Ema $close15 20
        Rsi     = Get-Rsi $close15
        Atr     = Get-Atr $m15
    }
}

function Get-Signal-Futures($M, [int]$i) {
    $c = $M.Candles[$i]; $p = $M.Candles[$i - 1]
    $ema = $M.Ema[$i]; $rsi = $M.Rsi[$i]

    if ($M.Trend[$i] -eq 1 -and ($c.Low -le $ema -or $p.Low -le $M.Ema[$i - 1]) -and
        $c.Close -gt $ema -and $c.Close -gt $c.Open -and $c.Close -gt $p.High -and
        $rsi -ge 45 -and $rsi -le 65) { return 1 }

    if ($M.Trend[$i] -eq -1 -and ($c.High -ge $ema -or $p.High -ge $M.Ema[$i - 1]) -and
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
        $side = Get-Signal-Futures $m $i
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

function Get-Config {
    if ($env:TELEGRAM_TOKEN -and $env:TELEGRAM_CHAT_ID) {
        return [pscustomobject]@{ Token = $env:TELEGRAM_TOKEN.Trim(); ChatId = $env:TELEGRAM_CHAT_ID.Trim() }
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

    $config = [pscustomobject]@{ Token = $token; ChatId = $chat }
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
        Invoke-Telegram $config.Token 'sendMessage' @{ chat_id = $config.ChatId; text = $text } | Out-Null
    }
}

$sentF = @{}
$sentB = @{}
if ($cloud -and -not $Backtest -and (Test-Path $StatePath)) {
    try {
        $prev = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $prev.Futures.PSObject.Properties) { $sentF[$p.Name] = [long]$p.Value }
        foreach ($p in $prev.Binary.PSObject.Properties) { $sentB[$p.Name] = [long]$p.Value }
    }
    catch {
        Write-Host "state.json не прочитан, начинаю с чистого состояния: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Find-Signals-Futures {
    foreach ($s in $Symbols) {
        try {
            $m = Get-Market $s 1000
            $i = $m.Candles.Length - 1
            $c = $m.Candles[$i]
            $side = Get-Signal-Futures $m $i
            $time = [DateTimeOffset]::FromUnixTimeMilliseconds($c.Close_Time + 1).ToLocalTime().ToString('dd.MM HH:mm')
            $trendName = @{ -1 = 'вниз'; 0 = 'нет'; 1 = 'вверх' }[$m.Trend[$i]]
            $src = $script:LastSource[$s]

            if ($side -eq 0) {
                Write-Host ("{0}  ФЬЮЧЕРС  {1,-10} [{2}] цена {3}  тренд 1h: {4}  RSI {5:N0}  - входа нет" -f $time, $s, $src, (Format-Price $c.Close), $trendName, $m.Rsi[$i])
                continue
            }
            if ($sentF[$s] -eq $c.Time) { continue }
            $sentF[$s] = $c.Time

            $risk = $m.Atr[$i] * $StopAtr
            $name = if ($side -eq 1) { 'LONG' } else { 'SHORT' }
            $color = if ($side -eq 1) { 'Green' } else { 'Red' }
            $stop = Format-Price ($c.Close - $side * $risk)
            $take = Format-Price ($c.Close + $side * $risk * $RewardRisk)
            $until = [DateTimeOffset]::FromUnixTimeMilliseconds($c.Time + 1800000).ToLocalTime().ToString('HH:mm')
            Write-Host "$time  ФЬЮЧЕРС  $s [$src] >>> $name  вход $(Format-Price $c.Close)  стоп $stop  тейк $take  актуален до $until" -ForegroundColor $color
            try { [Console]::Beep(1000, 400) } catch { }

            [pscustomobject]@{ Time = $time; Symbol = $s; Source = $src; Side = $name; Entry = Format-Price $c.Close; Stop = $stop; Take = $take; Until = $until } |
                Export-Csv -Path (Join-Path $PSScriptRoot 'signals-futures.csv') -Append -NoTypeInformation -Encoding UTF8

            if ($config) {
                $text = "$s фьючерс ($src): $name`nВход: $(Format-Price $c.Close)`nСтоп: $stop`nТейк: $take`nСигнал актуален до $until (закрытие следующей 15-минутной свечи).`nРиск на сделку - не больше 1-2% депозита."
                Invoke-Telegram $config.Token 'sendMessage' @{ chat_id = $config.ChatId; text = $text } | Out-Null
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
                Invoke-Telegram $config.Token 'sendMessage' @{ chat_id = $config.ChatId; text = $text } | Out-Null
            }
        }
        catch {
            Write-Host "$s (бинарный): ошибка - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

Write-Host "Слежу за: $($Symbols -join ', '). Режим: $Mode. Источник: $($script:Sources -join ' → '). Запасной: Bitget (фьючерсы) / MEXC (спот). Остановить: Ctrl+C"
while ($true) {
    if ($useFutures) { Find-Signals-Futures }
    if ($useBinary -and -not $cloud) { Find-Signals-Binary }
    if ($cloud) {
        try {
            [pscustomobject]@{ Futures = $sentF; Binary = $sentB } | ConvertTo-Json -Depth 5 | Set-Content $StatePath -Encoding UTF8
        }
        catch {
            Write-Host "state.json не сохранён: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    if ($Once -or $cloud) { break }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    Start-Sleep -Seconds (300 - $now % 300 + 3)
}
