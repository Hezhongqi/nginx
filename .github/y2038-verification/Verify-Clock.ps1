param(
    [Parameter(Mandatory)][string]$NginxPath,
    [Parameter(Mandatory)][string]$RuntimeDirectory,
    [switch]$RealClock,
    [switch]$NativeNginx,
    [string]$LoadModule
)

$ErrorActionPreference = 'Stop'
$nginx = (Resolve-Path -LiteralPath $NginxPath).Path
$runtime = (Resolve-Path -LiteralPath $RuntimeDirectory).Path.Replace('\', '/')
$moduleDirective = ''
if ($LoadModule) {
    $module = (Resolve-Path -LiteralPath $LoadModule).Path.Replace('\', '/')
    $moduleDirective = "load_module '$module';"
}
$culture = [Globalization.CultureInfo]::InvariantCulture
$testDirectory = Join-Path $PSScriptRoot ('run-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
New-Item -ItemType Directory -Path $testDirectory | Out-Null
$cases = [ordered]@{
    '2038-before' = [long]2147483647123
    '2038-after'  = [long]2147483648123
    '2039'        = [long]2177452800123
    '2106'        = [long]4294967296123
}
if ($RealClock) {
    $cases = [ordered]@{ 'current' = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
}

foreach ($case in $cases.GetEnumerator()) {
    $prefix = Join-Path $testDirectory $case.Key
    New-Item -ItemType Directory -Path (Join-Path $prefix 'logs') -Force | Out-Null
    $prefixArg = $prefix.Replace('\', '/') + '/'
    $when = [DateTimeOffset]::FromUnixTimeMilliseconds($case.Value)
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()

    $marker = 'Y2038_CLOCK_PROBE'
    $luaPath = "lua_package_path '$runtime/lualib/?.lua;$runtime/lualib/?/init.lua;;';"
    $clockLocation = @'
        location = /clock {
            content_by_lua_block {
                ngx.log(ngx.WARN, 'Y2038_CLOCK_PROBE')
                ngx.say(string.format('%.3f', ngx.now()))
            }
        }
'@
    if ($NativeNginx) {
        $luaPath = ''
        $clockLocation = '        location / { root html; }'
        $html = New-Item -ItemType Directory -Path (Join-Path $prefix 'html')
        [IO.File]::WriteAllText((Join-Path $html.FullName 'clock'), "ok`n")
    }
    $config = @'
@MODULE_DIRECTIVE@
master_process off;
pid logs/nginx.pid;
error_log logs/error.log notice;
events { worker_connections 64; }
http {
    @LUA_PATH@
    log_format probe '$time_iso8601 $msec "$request" $status';
    access_log logs/access.log probe;
    server {
        listen 127.0.0.1:@PORT@;
@CLOCK_LOCATION@
    }
}
'@
    $config = $config.Replace('@MODULE_DIRECTIVE@', $moduleDirective).Replace('@LUA_PATH@', $luaPath).Replace('@CLOCK_LOCATION@', $clockLocation).Replace('@PORT@', [string]$port)
    [IO.File]::WriteAllText((Join-Path $prefix 'nginx.conf'), $config)
    $previousValue = $env:OPENRESTY_Y2038_TEST_FILETIME
    $server = $null
    try {
        if (!$RealClock) {
            $env:OPENRESTY_Y2038_TEST_FILETIME = $when.UtcDateTime.ToFileTimeUtc().ToString($culture)
        }
        $arguments = @('-p', "`"$prefixArg`"", '-c', 'nginx.conf')
        $server = Start-Process -FilePath $nginx -ArgumentList $arguments -WorkingDirectory $runtime -WindowStyle Hidden -PassThru
        $response = $null
        for ($attempt = 0; $attempt -lt 30 -and !$server.HasExited; $attempt++) {
            try {
                $response = Invoke-WebRequest -Uri "http://127.0.0.1:$port/clock" -TimeoutSec 2 -NoProxy
                break
            }
            catch {
                Start-Sleep -Milliseconds 150
            }
        }
        if (!$response -or $response.StatusCode -ne 200) {
            throw "No HTTP 200 for $($case.Key). Inspect $prefix/logs/error.log."
        }

        if ($NativeNginx) {
            $missing = Invoke-WebRequest -Uri "http://127.0.0.1:$port/$marker" -TimeoutSec 2 -NoProxy -SkipHttpErrorCheck
            if ($missing.StatusCode -ne 404) { throw "Expected HTTP 404 for $($case.Key)." }
        }

        $accessLog = Join-Path $prefix 'logs/access.log'
        $access = $null
        for ($attempt = 0; $attempt -lt 15 -and !$access; $attempt++) {
            $access = Select-String -LiteralPath $accessLog -Pattern '^(?<wall>\S+) (?<epoch>\d+\.\d{3}) "GET /clock HTTP/\S+" 200$' | Select-Object -Last 1
            if (!$access) { Start-Sleep -Milliseconds 100 }
        }
        if (!$access) { throw "Access log entry missing for $($case.Key)." }
        $wallText = $access.Matches[0].Groups['wall'].Value
        $wall = [DateTimeOffset]::ParseExact($wallText, 'yyyy-MM-ddTHH:mm:sszzz', $culture)
        $loggedEpoch = [decimal]::Parse($access.Matches[0].Groups['epoch'].Value, $culture)
        $epoch = if ($NativeNginx) { $loggedEpoch } else { [decimal]::Parse($response.Content.Trim(), $culture) }
        $seen = [DateTimeOffset]::FromUnixTimeMilliseconds([long]($epoch * 1000))
        $observedDate = [string]$response.Headers.Date[0]
        if ($observedDate -ne $seen.ToString('r', $culture)) {
            throw "Unexpected HTTP Date for $($case.Key): $observedDate"
        }
        if ((!$RealClock -and $seen -ne $when) -or ($RealClock -and [Math]::Abs(($seen - [DateTimeOffset]::UtcNow).TotalSeconds) -gt 10)) {
            throw "Unexpected Unix timestamp for $($case.Key): $($seen.ToString('o'))"
        }
        if ($wall.ToUnixTimeSeconds() -ne $seen.ToUnixTimeSeconds() -or (!$RealClock -and $loggedEpoch -ne $epoch)) {
            throw "Unexpected access log for $($case.Key): $($access.Line)"
        }

        $errorLog = Join-Path $prefix 'logs/error.log'
        $entry = Select-String -LiteralPath $errorLog -SimpleMatch $marker | Select-Object -Last 1
        if (!$entry -or !$entry.Line.StartsWith($wall.ToString('yyyy/MM/dd HH:mm:ss', $culture))) {
            throw "Unexpected error log for $($case.Key): $($entry.Line)"
        }

        [pscustomobject]@{
            Case = $case.Key
            HttpDate = $observedDate
            AccessTime = $wallText
            UnixSeconds = $epoch.ToString('0.000', $culture)
            ErrorTime = $entry.Line.Substring(0, 19)
        }
    }
    finally {
        try {
            if ($server -and !$server.HasExited) {
                & $nginx -p $prefixArg -c nginx.conf -s stop 2>$null
                if (!$server.WaitForExit(3000)) { $server.Kill() }
            }
        }
        finally {
            $env:OPENRESTY_Y2038_TEST_FILETIME = $previousValue
        }
    }
}
