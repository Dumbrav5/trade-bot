# Только функции: сеть (Bybit/Binance/Bitget/MEXC), свечи, индикаторы. Подключается через dot-source из bot.ps1 и из параллельных потоков.
$script:Sources = @('Bybit', 'Binance')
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
    $ms = @{ '5' = 300000; '15' = 900000; '60' = 3600000; '240' = 14400000 }[$Interval]
    $all = New-Object System.Collections.Generic.List[object]
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $end = $now
    while ($all.Count -lt $Count) {
        $lim = [Math]::Min(1000, [Math]::Max(10, $Count - $all.Count + 2))
        if ($Source -eq 'Bybit') {
            $cat = if ($Market -eq 'spot') { 'spot' } else { 'linear' }
            $resp = Invoke-Bybit "https://api.bybit.com/v5/market/kline?category=$cat&symbol=$Symbol&interval=$Interval&limit=1000&end=$end"
            $rows = @($resp.result.list)
            if ($rows.Count -eq 0) { break }
            [array]::Reverse($rows)
            $got = $rows.Count; $lim = 1000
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
                        Volume     = [double]$r[5]
                    }
                }
            }
        }
        elseif ($Source -eq 'MEXC') {
            $bi = @{ '5' = '5m'; '15' = '15m'; '60' = '60m'; '240' = '4h' }[$Interval]
            $resp = Invoke-Mexc "https://api.mexc.com/api/v3/klines?symbol=$Symbol&interval=$bi&limit=500"
            $rows = @($resp)
            if ($rows.Count -eq 0 -or $null -eq $rows[0][0]) { break }
            $oldest = [long]$rows[0][0]
            $got = 0; $lim = 1
            $batch = foreach ($r in $rows) {
                if ([long]$r[6] -lt $now) {
                    [pscustomobject]@{
                        Time       = [long]$r[0]
                        Close_Time = [long]$r[6]
                        Open       = [double]$r[1]
                        High       = [double]$r[2]
                        Low        = [double]$r[3]
                        Close      = [double]$r[4]
                        Volume     = [double]$r[5]
                    }
                }
            }
        }
        elseif ($Source -eq 'Bitget') {
            $gr = @{ '5' = '5m'; '15' = '15m'; '60' = '1H'; '240' = '4H' }[$Interval]
            $url = "https://api.bitget.com/api/v2/mix/market/candles?symbol=$Symbol&granularity=$gr&limit=$lim&productType=usdt-futures"
            if ($all.Count -gt 0) { $url += "&endTime=$end" }
            $resp = Invoke-Bitget $url
            $rows = @($resp.data)
            if ($rows.Count -eq 0 -or $null -eq $rows[0][0]) { break }
            $got = $rows.Count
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
                        Volume     = [double]$r[5]
                    }
                }
            }
        }
        else {
            $bi = @{ '5' = '5m'; '15' = '15m'; '60' = '1h'; '240' = '4h' }[$Interval]
            $base = if ($Market -eq 'spot') { 'https://api.binance.com/api/v3/klines' } else { 'https://fapi.binance.com/fapi/v1/klines' }
            $json = Invoke-Binance "$base`?symbol=$Symbol&interval=$bi&limit=$lim&endTime=$end"
            if ($null -eq $json) { break }
            $rows = @($json)
            if ($rows.Count -eq 0 -or $null -eq $rows[0][0]) { break }
            $got = $rows.Count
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
                        Volume     = [double]$r[5]
                    }
                }
            }
        }
        $all.InsertRange(0, [object[]]@($batch))
        $end = $oldest - 1
        if ($got -lt $lim) { break }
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

function Get-StructureSeries($Candles, [int]$Pivot = 3) {
    $n = $Candles.Length
    $out = New-Object int[] $n
    if ($n -lt 40) { return , $out }
    $isH = New-Object bool[] $n
    $isL = New-Object bool[] $n
    for ($i = $Pivot; $i -lt $n - $Pivot; $i++) {
        $h = [double]$Candles[$i].High; $l = [double]$Candles[$i].Low
        $okH = $true; $okL = $true
        for ($k = $i - $Pivot; $k -le $i + $Pivot; $k++) {
            if ($k -eq $i) { continue }
            if ($Candles[$k].High -gt $h) { $okH = $false }
            if ($Candles[$k].Low -lt $l) { $okL = $false }
        }
        if ($okH) { $isH[$i] = $true }
        if ($okL) { $isL[$i] = $true }
    }
    $hi1 = $null; $hi2 = $null; $lo1 = $null; $lo2 = $null
    for ($i = 0; $i -lt $n; $i++) {
        $j = $i - $Pivot
        if ($j -ge $Pivot -and $j -lt $n - $Pivot) {
            if ($isH[$j]) { $hi2 = $hi1; $hi1 = [double]$Candles[$j].High }
            if ($isL[$j]) { $lo2 = $lo1; $lo1 = [double]$Candles[$j].Low }
        }
        if ($null -ne $hi1 -and $null -ne $hi2 -and $null -ne $lo1 -and $null -ne $lo2) {
            if ($hi1 -gt $hi2 -and $lo1 -gt $lo2) { $out[$i] = 1 }
            elseif ($hi1 -lt $hi2 -and $lo1 -lt $lo2) { $out[$i] = -1 }
        }
    }
    , $out
}

function Get-NearestLevel($Candles, [int]$Dir) {
    $n = $Candles.Length
    $last = [double]$Candles[$n - 1].Close
    $look = [Math]::Min($n, 240)
    $level = $null
    for ($i = $n - $look; $i -lt $n - 2; $i++) {
        $h = [double]$Candles[$i].High
        $l = [double]$Candles[$i].Low
        $isH = $true; $isL = $true
        for ($k = [Math]::Max(0, $i - 3); $k -le [Math]::Min($n - 1, $i + 3); $k++) {
            if ($k -eq $i) { continue }
            if ($Candles[$k].High -gt $h) { $isH = $false }
            if ($Candles[$k].Low -lt $l) { $isL = $false }
        }
        if ($Dir -eq 1 -and $isH -and $h -gt $last) {
            if ($null -eq $level -or $h -lt $level) { $level = $h }
        }
        if ($Dir -eq -1 -and $isL -and $l -lt $last) {
            if ($null -eq $level -or $l -gt $level) { $level = $l }
        }
    }
    return $level
}

function Get-VolumeRatio($Candles, [int]$Period = 20) {
    $n = $Candles.Length
    if ($n -lt $Period + 2) { return 1.0 }
    $sum = 0.0
    for ($i = $n - 1 - $Period; $i -lt $n - 1; $i++) { $sum += [double]$Candles[$i].Volume }
    $avg = $sum / $Period
    if ($avg -le 0) { return 1.0 }
    return [Math]::Round([double]$Candles[$n - 1].Volume / $avg, 2)
}

function Get-VolumeRatioSeries($Candles, [int]$Period = 20) {
    $n = $Candles.Length
    $out = New-Object double[] $n
    $sum = 0.0
    for ($i = 0; $i -lt $n; $i++) {
        if ($i -ge $Period) {
            $avg = $sum / $Period
            $out[$i] = if ($avg -gt 0) { [Math]::Round([double]$Candles[$i].Volume / $avg, 2) } else { 1.0 }
            $sum -= [double]$Candles[$i - $Period].Volume
        }
        else { $out[$i] = 1.0 }
        $sum += [double]$Candles[$i].Volume
    }
    , $out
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

function Get-TickerPrice([string]$Symbol) {
    try {
        $r = Invoke-Bitget "https://api.bitget.com/api/v2/mix/market/ticker?symbol=$Symbol&productType=usdt-futures"
        if ($r.data -and $r.data[0].lastPr) { return [double]$r.data[0].lastPr }
    }
    catch { }
    try {
        $r = Invoke-Mexc "https://api.mexc.com/api/v3/ticker/price?symbol=$Symbol"
        if ($r.price) { return [double]$r.price }
    }
    catch { }
    return $null
}

function Get-Market([string]$Symbol, [int]$Count15) {
    $m15 = Get-Candles $Symbol 'linear' '15' $Count15
    $srcMain = $script:LastSource[$Symbol]
    $h1 = Get-Candles $Symbol 'linear' '60' ([int]($Count15 / 4) + 600)
    $h4 = $null
    try { $h4 = Get-Candles $Symbol 'spot' '240' ([int]($Count15 / 16) + 600) }
    catch {
        $h4 = Get-Candles $Symbol 'linear' '240' ([int]($Count15 / 16) + 600)
    }
    if ($m15.Length -lt 250 -or $h1.Length -lt 250 -or $h4.Length -lt 250) { throw "Мало данных по $Symbol" }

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

    $close4h = [double[]]$h4.Close
    $fast4 = Get-Ema $close4h 50
    $slow4 = Get-Ema $close4h 200
    $trend4 = New-Object int[] $m15.Length
    $j = -1
    for ($i = 0; $i -lt $m15.Length; $i++) {
        while ($j + 1 -lt $h4.Length -and $h4[$j + 1].Close_Time -le $m15[$i].Close_Time) { $j++ }
        if ($j -lt 200) { continue }
        if ($close4h[$j] -gt $slow4[$j] -and $fast4[$j] -gt $slow4[$j]) { $trend4[$i] = 1 }
        elseif ($close4h[$j] -lt $slow4[$j] -and $fast4[$j] -lt $slow4[$j]) { $trend4[$i] = -1 }
    }

    @{
        Source  = $srcMain
        Candles = $m15
        Trend    = $trend
        Trend4   = $trend4
        Ema     = Get-Ema $close15 20
        Rsi     = Get-Rsi $close15
        Atr     = Get-Atr $m15
        Struct  = Get-StructureSeries $m15 2
        Res     = Get-NearestLevel $m15 1
        Sup     = Get-NearestLevel $m15 -1
        VolRatio = Get-VolumeRatio $m15
        VolRatioSeries = Get-VolumeRatioSeries $m15
    }
}