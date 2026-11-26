param(
    [Parameter(Mandatory)][ValidateSet('msvc', 'mingw')][string]$Compiler,
    [Parameter(Mandatory)][ValidateSet('x86', 'x64')][string]$Architecture
)

$ErrorActionPreference = 'Stop'
$expected = 'ede6cb30e4c475b0fda7285cb54dffab92472a6d'
$source = (Get-Location).Path
$probe = Join-Path $source 'objs/legacy-timeval-probe.dll'
$nginx = Join-Path $source 'objs/nginx.exe'
$verify = Join-Path $PSScriptRoot 'Verify-Clock.ps1'
$fixture = Join-Path $PSScriptRoot 'legacy-timeval-probe.c'
$machine = if ($Architecture -eq 'x86') { 0x014c } else { 0x8664 }

& git.exe diff --exit-code $expected -- auto src
if ($LASTEXITCODE -ne 0) { throw 'The checkout does not match the PR source.' }

function Assert-PeMachine([string]$File) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($File))
    try {
        $reader.BaseStream.Position = 0x3c
        $reader.BaseStream.Position = $reader.ReadInt32()
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $machine) {
            throw "Wrong PE architecture for $File. Expected $Architecture."
        }
    }
    finally { $reader.Dispose() }
}

if ($Compiler -eq 'msvc') {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($LASTEXITCODE -ne 0 -or !$vs) { throw 'Visual Studio C++ tools were not found.' }
    $vcvars = Join-Path $vs 'VC/Auxiliary/Build/vcvarsall.bat'
    $target = if ($Architecture -eq 'x86') { 'x64_x86' } else { 'x64' }
}

function Invoke-Build([switch]$Configure) {
    if ($Compiler -eq 'msvc') {
        $configureLine = if ($Configure) {
            '"C:\msys64\usr\bin\bash.exe" --noprofile --norc -c "exec ./auto/configure --with-cc=cl --with-select_module --without-http_rewrite_module --without-http_gzip_module --prefix=."'
        } else { 'rem Incremental build for the injected clock' }
        $probeLine = if ($Configure) {
            'rem Compile the legacy DLL with the test build'
        } else {
            "cl.exe /nologo /LD /MT /W3 /WX /Foobjs\legacy-timeval-probe.obj `"$fixture`" /link /OUT:`"$probe`""
        }
        $commandPath = Join-Path $env:RUNNER_TEMP 'build-nginx-msvc.cmd'
        $command = @"
@echo off
call "$vcvars" $target
if errorlevel 1 exit /b 1
set "VSLANG=1033"
set "MSYSTEM=MSYS"
set "MSYS2_ARG_CONV_EXCL=*"
set "PATH=%VCToolsInstallDir%bin\HostX64\$Architecture;C:\msys64\usr\bin;%PATH%"
where.exe cl.exe
where.exe sed.exe
$configureLine
if errorlevel 1 exit /b 1
nmake.exe /nologo
if errorlevel 1 exit /b 1
$probeLine
exit /b %ERRORLEVEL%
"@
        [IO.File]::WriteAllText($commandPath, ($command -replace '\r?\n', "`r`n"))
        & cmd.exe /d /c $commandPath
    }
    elseif ($Configure) {
        & bash.exe -c 'set -e; gcc --version; ./auto/configure --with-cc=gcc --with-cc-opt=-D_TIME_BITS=64 --with-select_module --without-http_rewrite_module --without-http_gzip_module --prefix=.; make -j4'
    }
    else {
        & bash.exe -c 'set -e; make -j4; gcc -std=c99 -Wall -Wextra -Werror -O2 -shared -o objs/legacy-timeval-probe.dll .github/y2038-verification/legacy-timeval-probe.c'
    }
    if ($LASTEXITCODE -ne 0) {
        $status = $LASTEXITCODE
        if (Test-Path -LiteralPath 'objs/Makefile') { Get-Content -LiteralPath 'objs/Makefile' -TotalCount 18 }
        throw "$Compiler $Architecture build failed ($status)."
    }
}

Invoke-Build -Configure
Assert-PeMachine $nginx
$version = (& $nginx -V 2>&1 | ForEach-Object { $_.ToString() })
if ($LASTEXITCODE -ne 0) { throw 'nginx -V failed.' }
$version | Write-Output
$real = @(& $verify -NginxPath $nginx -RuntimeDirectory $source -NativeNginx -RealClock)
if ($real.Count -ne 1) { throw 'Normal HTTP request did not verify.' }

$clock = Join-Path $source 'src/os/win32/ngx_time.c'
$before = [IO.File]::ReadAllText($clock).Replace("`r`n", "`n")
$include = '#include <ngx_core.h>'
$shim = @'

/* Test harness only. Keep the source and export surface of the first build. */
typedef char test_time_t_is_64_bit[(sizeof(time_t) == 8) ? 1 : -1];

#if defined(_MSC_VER) && defined(_M_IX86)
#pragma comment(linker, "/export:ngx_gettimeofday=_ngx_gettimeofday")
#elif defined(_MSC_VER)
#pragma comment(linker, "/export:ngx_gettimeofday")
#endif

static void WINAPI
test_filetime(LPFILETIME result)
{
    char input[32], *end;
    DWORD length;
    uint64_t ticks;

    length = GetEnvironmentVariableA("OPENRESTY_Y2038_TEST_FILETIME", input,
                                     (DWORD) sizeof(input));
    if (length == 0 || length >= sizeof(input)) {
        ExitProcess(79);
    }

    ticks = strtoull(input, &end, 10);
    if (ticks == 0 || *end != '\0') {
        ExitProcess(79);
    }

    result->dwLowDateTime = (DWORD) ticks;
    result->dwHighDateTime = (DWORD) (ticks >> 32);
}

#define GetSystemTimeAsFileTime test_filetime
'@
if ([regex]::Matches($before, [regex]::Escape($include)).Count -ne 1) { throw 'Clock injection anchor changed.' }
[IO.File]::WriteAllText($clock, $before.Replace($include, "$include`n$shim".Replace("`r`n", "`n")))

Invoke-Build
Assert-PeMachine $nginx
Assert-PeMachine $probe
$cases = @(& $verify -NginxPath $nginx -RuntimeDirectory $source -NativeNginx -LoadModule $probe)
if ($cases.Count -ne 4) { throw 'Expected four clock and legacy ABI results.' }
$cases | Format-Table -AutoSize
if ($env:GITHUB_STEP_SUMMARY) {
    $summary = @(
        "### $Compiler $Architecture",
        ($version | Select-Object -First 2),
        '',
        'Normal HTTP smoke test: PASS',
        'Four boundary / legacy DLL cases: PASS',
        '',
        '| Case | Unix seconds | HTTP Date |',
        '| --- | ---: | --- |'
    )
    $summary += $cases | ForEach-Object { "| $($_.Case) | $($_.UnixSeconds) | $($_.HttpDate) |" }
    $summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8
}
exit 0
