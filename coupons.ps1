# coupons.ps1 - 공식 소식에서 쿠폰 코드를 찾아 data\coupons.js 로 저장 (collect.ps1 이 불러 씀)
# 공지에 없는 쿠폰은 coupons.manual.json 에 직접 적음 (end 가 없으면 무기한)

$CouponState  = Join-Path $DataDir 'coupons.json'
$CouponJs     = Join-Path $DataDir 'coupons.js'
$CouponManual = Join-Path $AppDir 'coupons.manual.json'
$NewsApi      = 'https://playeternalreturn.com/api/v1/posts/news?hl=ko-KR&page='
$Kst          = [TimeSpan]::FromHours(9)
$MaintHour    = 11   # 정기 점검 시작 시각 (공식 점검 안내 기준 11:00 ~ 15:00)

# HTML 을 줄 단위 글자로
function ConvertTo-Lines([string]$html) {
    $t = $html -replace '(?i)<br\s*/?>|</(p|li|div|h[1-6]|tr|td|th)>|<(ul|ol)[^>]*>', "`n"
    $t = [Net.WebUtility]::HtmlDecode(($t -replace '<[^>]+>', '')).Replace([string][char]0xA0, ' ')
    @($t -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function ConvertTo-PostDate($v) {
    if ($v -is [DateTime]) { return ([DateTimeOffset]$v.ToUniversalTime()).ToOffset($Kst) }
    [DateTimeOffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture).ToOffset($Kst)
}

# '2026년 12월 23일 점검 후 ~ 2027년 2월 18일(목) 점검 전' → 만료 시각(ms). 못 읽으면 $null
function Get-CouponEnd([string]$period, [DateTimeOffset]$posted) {
    $s = ($period -split '[~∼～]')[-1]
    if ($s -notmatch '(?:(\d{4})\s*(?:년|\.|-)\s*)?(\d{1,2})\s*(?:월|\.|-)\s*(\d{1,2})\s*일?\s*(?:\([^)]*\))?\s*(?:(\d{1,2}):(\d{2}))?') { return $null }
    $m = $Matches
    $year = if ($m[1]) { [int]$m[1] } else { $posted.Year }
    if ($m[4]) { $h = [int]$m[4]; $min = [int]$m[5] }
    elseif ($s -match '점검\s*전') { $h = $MaintHour; $min = 0 }
    else { $h = 23; $min = 59 }
    try { $end = [DateTimeOffset]::new($year, [int]$m[2], [int]$m[3], $h, $min, 0, $Kst) } catch { return $null }
    if (-not $m[1] -and $end -lt $posted) { $end = $end.AddYears(1) }   # 연도가 없고 해를 넘기는 경우
    $end.ToUnixTimeMilliseconds()
}

function Find-Coupons([string[]]$lines, [string]$postTitle, [DateTimeOffset]$posted, [int]$postId) {
    $hits = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '쿠폰\s*(?:번호|코드)\s*[:：]\s*([A-Za-z0-9]{6,30})(?![A-Za-z0-9])') { $hits += , @($i, $Matches[1]) }
        elseif ($i -gt 0 -and $lines[$i] -cmatch '^(?=.*[A-Z])[A-Z0-9]{8,30}$' -and $lines[$i - 1] -match '쿠폰') { $hits += , @($i, $lines[$i]) }
    }
    $lastName = ''
    for ($n = 0; $n -lt $hits.Count; $n++) {
        $i = $hits[$n][0]
        $next = if ($n + 1 -lt $hits.Count) { $hits[$n + 1][0] } else { $lines.Count }

        # 이름: 바로 윗줄이 '○○ 쿠폰' 같은 짧은 제목이면 사용
        if ($i -gt 0) {
            $prev = $lines[$i - 1] -replace '^[-※■▶•\s]*(이벤트\s*\d+\s*[:：]\s*)?', ''
            if ($prev -match '쿠폰' -and $prev.Length -le 40 -and $prev -notmatch '[:：]|입력|니다') { $lastName = $prev }
        }
        $name = if ($lastName) { $lastName } else { $postTitle }

        # 기간: 코드 아래에서 처음 나오는 기간 줄 (여러 코드가 기간 하나를 같이 쓰기도 함)
        $period = ''; $end = $null
        for ($j = $i + 1; $j -lt [Math]::Min($i + 11, $lines.Count); $j++) {
            if ($lines[$j] -match '(사용|유효)\s*(가능\s*)?기간') {
                $period = $lines[$j] -replace '^.*?(사용|유효)\s*(가능\s*)?기간\s*[:：]?\s*', ''
                if (-not $period -and $j + 1 -lt $lines.Count) { $period = $lines[$j + 1] }
                $end = Get-CouponEnd $period $posted
                break
            }
        }
        if ($null -eq $end) {   # 기간을 못 읽으면 글 올라온 뒤 30일만 보여 줌
            $period = '원문에서 확인'
            $end = $posted.AddDays(30).ToUnixTimeMilliseconds()
        }

        $reward = ''
        for ($j = $i + 1; $j -lt $next; $j++) {
            if ($lines[$j] -match '쿠폰\s*(?:리워드|보상)\s*[:：]\s*(.+)') { $reward = $Matches[1]; break }
        }

        @{ code = $hits[$n][1]; name = $name; reward = $reward; period = $period; end = [long]$end; post = $postId }
    }
}

function Update-Coupons {
    $scanned = New-Object System.Collections.ArrayList
    $found = New-Object System.Collections.ArrayList
    $oldJson = ''
    if (Test-Path $CouponState) {
        $oldJson = [IO.File]::ReadAllText($CouponState, [Text.Encoding]::UTF8)
        $j = $oldJson | ConvertFrom-Json
        foreach ($id in $j.scanned) { [void]$scanned.Add([int]$id) }
        foreach ($c in $j.coupons) {
            # '점검 전'까지인 쿠폰은 저장된 날짜의 점검 시작 시각으로 맞춤
            if ($c -and ([string]$c.period -split '[~∼～]')[-1] -match '점검\s*전') {
                $day = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$c.end).ToOffset($Kst).Date
                $c.end = [DateTimeOffset]::new($day.AddHours($MaintHour), $Kst).ToUnixTimeMilliseconds()
            }
            if ($c) { [void]$found.Add(@{ code = [string]$c.code; name = [string]$c.name; reward = [string]$c.reward; period = [string]$c.period; end = [long]$c.end; post = [int]$c.post }) }
        }
    }

    $articles = @()
    foreach ($page in 1..3) {
        $articles += @((Get-Text ($NewsApi + $page) | ConvertFrom-Json).articles | Where-Object { $_.i18ns.ko_KR -and -not $_.i18ns.ko_KR.is_hidden })
    }
    $recheck = @($articles | Select-Object -First 10 | ForEach-Object { [int]$_.id })   # 최근 글은 수정될 수 있어 다시 확인

    foreach ($a in $articles) {
        $id = [int]$a.id
        if ($scanned -contains $id -and $recheck -notcontains $id) { continue }
        try {
            $lines = ConvertTo-Lines (Get-ArticleHtml $a.url)
            $new = @(Find-Coupons $lines ([string]$a.i18ns.ko_KR.title) (ConvertTo-PostDate $a.created_at) $id)
        } catch { Write-Host "쿠폰 확인 실패 (글 $id): $_"; continue }
        foreach ($c in @($found | Where-Object { $_.post -eq $id })) { $found.Remove($c) }
        foreach ($c in $new) { [void]$found.Add($c) }
        if ($scanned -notcontains $id) { [void]$scanned.Add($id) }
    }

    # 만료된 쿠폰은 버리고, 같은 코드는 최신 글 것만 남김
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $seen = @{}
    $live = @($found | Sort-Object { $_.post } -Descending | Where-Object {
        $key = $_.code.ToUpper()
        if ($_.end -le $now -or $seen.ContainsKey($key)) { return $false }
        $seen[$key] = $true
        $true
    })

    $state = @{ scanned = @($scanned | Sort-Object -Descending | Select-Object -First 100); coupons = $live }
    $json = ConvertTo-Json -InputObject $state -Depth 4 -Compress
    if ($json -ne $oldJson) { Write-Utf8 $CouponState $json }
    $live
}

function Write-CouponJs {
    $auto = @()
    try { $auto = @(Update-Coupons) }
    catch {
        # 수집에 실패해도 패치노트는 계속 갱신. 지난번에 저장한 목록을 그대로 씀
        Write-Host "쿠폰 수집 실패: $_"
        if (Test-Path $CouponState) { $auto = @(([IO.File]::ReadAllText($CouponState, [Text.Encoding]::UTF8) | ConvertFrom-Json).coupons) }
    }

    $all = New-Object System.Collections.ArrayList
    $manualCodes = @{}
    if (Test-Path $CouponManual) {
        try {
            $manual = [IO.File]::ReadAllText($CouponManual, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($m in $manual) { [void]$all.Add($m); $manualCodes[([string]$m.code).ToUpper()] = $true }
        } catch { Write-Host "coupons.manual.json 형식 오류: $_" }
    }
    foreach ($c in $auto) {
        if ($c -and -not $manualCodes.ContainsKey(([string]$c.code).ToUpper())) { [void]$all.Add($c) }
    }

    $js = 'window.ER_COUPONS = ' + (ConvertTo-Json -InputObject @($all) -Depth 4 -Compress) + ';'
    if (-not (Test-Path $CouponJs) -or [IO.File]::ReadAllText($CouponJs, [Text.Encoding]::UTF8) -ne $js) { Write-Utf8 $CouponJs $js }
    Write-Host ("쿠폰 {0}개: {1}" -f $all.Count, (($all | ForEach-Object { $_.code }) -join ', '))
}
