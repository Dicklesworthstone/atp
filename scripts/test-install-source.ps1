#Requires -Version 5.1
# Offline source-build contracts for Windows PowerShell and PowerShell Core.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$root = Join-Path ([IO.Path]::GetTempPath()) ("atp source tests " + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $root | Out-Null
$installer = Join-Path (Split-Path -Parent $PSScriptRoot) "install.ps1"
$savedCargoHome = [Environment]::GetEnvironmentVariable("CARGO_HOME", "Process")
$savedBuildCargoHome = [Environment]::GetEnvironmentVariable("ATP_BUILD_CARGO_HOME", "Process")
$savedLocalAppData = [Environment]::GetEnvironmentVariable("LOCALAPPDATA", "Process")
$savedRustupToolchain = [Environment]::GetEnvironmentVariable("RUSTUP_TOOLCHAIN", "Process")

function Assert-Equal($actual, $expected, [string]$label) {
    if ($actual -cne $expected) { throw "${label}: expected '$expected', got '$actual'" }
}
function Assert-Failure([scriptblock]$action, [string]$expected) {
    try { & $action } catch {
        if ($_.Exception.Message -notlike "*$expected*") { throw }
        return
    }
    throw "Expected failure containing '$expected'"
}

try {
    . $installer -LoadFunctionsOnly -Quiet
    $native = ${function:Invoke-AtpBuildCommand}
    $engine = (Get-Process -Id $PID).Path
    Assert-Failure { & $native $engine @("-NoProfile", "-Command", "exit 23") } "exit 23"

    $origin = Join-Path $root "upstream"
    & $native git @("init", "-q", $origin)
    # Keep the fixture independent of user identity and signing configuration.
    $gitArgs = @("-C", $origin, "-c", "user.name=ATP Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
    [IO.File]::WriteAllText((Join-Path $origin "Cargo.toml"), "pinned")
    New-Item -ItemType Directory -Path (Join-Path $origin ".cargo") | Out-Null
    [IO.File]::WriteAllText((Join-Path $origin ".cargo/config.toml"), "# configuration owned by the pinned source")
    & $native git (@("-C", $origin, "add", "Cargo.toml", ".cargo/config.toml"))
    & $native git ($gitArgs + @("commit", "-qm", "pinned"))
    $pin = & $native git @("-C", $origin, "rev-parse", "HEAD")
    [IO.File]::WriteAllText((Join-Path $origin "Cargo.toml"), "later")
    & $native git ($gitArgs + @("commit", "-qam", "later"))

    $script:AtpInstallerDirectory = $root
    $pinFile = Join-Path $root "UPSTREAM_REV"
    [IO.File]::WriteAllText($pinFile, $pin)
    $expectedRef = "v1.2.3"
    function Get-AtpRemoteText([string]$Uri) {
        Assert-Equal $Uri "https://raw.githubusercontent.com/Dicklesworthstone/atp/$expectedRef/UPSTREAM_REV" "pin URL"
        return ("f" * 40)
    }
    Assert-Equal (Get-AtpSourceRevision) $pin "checkout pin"
    Assert-Equal (Get-AtpSourceRevision -VersionTag "v1.2.3") ("f" * 40) "release pin"
    Assert-Equal (Get-AtpSourceRevision -VersionTag "v1.2.3" -SourceRevision $pin) $pin "explicit pin overrides release lookup"
    foreach ($invalidPin in @("", "main", ("A" * 40), ($pin + "0"), ($pin + "`n"))) {
        Assert-Failure { . $installer -LoadFunctionsOnly -SourceRevision $invalidPin } "SourceRevision"
    }
    [IO.File]::WriteAllText($pinFile, "main")
    Assert-Failure { Get-AtpSourceRevision } "UPSTREAM_REV"
    [IO.File]::Delete($pinFile)
    $expectedRef = "main"
    Assert-Equal (Get-AtpSourceRevision) ("f" * 40) "piped install pin"

    $upstreamURL = "https://github.com/Dicklesworthstone/asupersync"
    $msvc = "x86_64-pc-windows-msvc"
    $ambientCargoHome = Join-Path $root "ambient cargo"
    New-Item -ItemType Directory -Path $ambientCargoHome | Out-Null
    $ambientConfig = Join-Path $ambientCargoHome "config.toml"
    $ambientConfigText = '[patch.crates-io]' + "`n" + 'serde = { path = "missing-source-test-dependency" }'
    [IO.File]::WriteAllText($ambientConfig, $ambientConfigText)
    $env:CARGO_HOME = $ambientCargoHome
    $env:RUSTUP_TOOLCHAIN = "unrelated-ambient-toolchain"
    $env:ATP_BUILD_CARGO_HOME = Join-Path $root "build cache"
    $expectedCargoHome = $env:ATP_BUILD_CARGO_HOME
    $script:rustInvocations = 0
    $returnWrongHead = $false
    $failCargo = $false
    function Invoke-AtpBuildCommand([string]$Program, [string[]]$Arguments) {
        switch ($Program) {
            "git" {
                if ($returnWrongHead -and $Arguments[0] -eq "rev-parse") { return ("0" * 40) }
                # Execute the actual shallow fetch, checkout and rev-parse against a local remote.
                & $native git (@("-c", "url.$origin.insteadOf=$upstreamURL") + $Arguments)
            }
            "rustup" {
                $script:rustInvocations++
                if (Test-Path Env:RUSTUP_TOOLCHAIN) { throw "rustup inherited the ambient toolchain override" }
                Assert-Equal $env:CARGO_HOME $expectedCargoHome "rustup Cargo home"
                Assert-Equal ($Arguments -join " ") "target add $msvc" "toolchain target"
            }
            "cargo" {
                $script:rustInvocations++
                if (Test-Path Env:RUSTUP_TOOLCHAIN) { throw "Cargo inherited the ambient toolchain override" }
                if (Test-Path -LiteralPath (Join-Path $env:CARGO_HOME "config.toml")) {
                    throw "ambient Cargo patch selected a missing dependency"
                }
                Assert-Equal $env:CARGO_HOME $expectedCargoHome "build Cargo home"
                if ($failCargo) { throw "fixture Cargo build failed" }
                Assert-Equal ([IO.File]::ReadAllText((Join-Path (Get-Location).Path "Cargo.toml"))) "pinned" "Cargo working tree"
                $index = [Array]::IndexOf($Arguments, "--target-dir")
                if ($index -lt 0) { throw "cargo missing --target-dir" }
                $output = $Arguments[$index + 1]
                Assert-Equal ($Arguments -join " ") "build --release --locked --bin atp --features $expectedFeatures --target $msvc --target-dir $output" "Cargo arguments"
                $releaseDir = Join-Path $output "$msvc/release"
                New-Item -ItemType Directory -Path $releaseDir -Force | Out-Null
                [IO.File]::WriteAllText((Join-Path $releaseDir "atp.exe"), $expectedFeatures)
            }
            default { throw "Unexpected build program: $Program" }
        }
    }
    foreach ($expectedFeatures in @("atp-cli", "atp-cli,zstd")) {
        $scratch = Join-Path $root $expectedFeatures
        New-Item -ItemType Directory -Path $scratch | Out-Null
        $artifact = Build-AtpFromSource -WorkDir $scratch -Revision $pin -WithZstd:($expectedFeatures -like "*,zstd")
        Assert-Equal ([IO.File]::ReadAllText($artifact)) $expectedFeatures "selected build artifact"
        Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after success"
        Assert-Equal $env:RUSTUP_TOOLCHAIN "unrelated-ambient-toolchain" "caller toolchain after success"
    }
    Assert-Equal ([IO.File]::ReadAllText($ambientConfig)) $ambientConfigText "ambient Cargo configuration preserved"

    foreach ($configName in @("config", "config.toml")) {
        $taintedCache = Join-Path $root ("tainted cache " + $configName)
        New-Item -ItemType Directory -Path $taintedCache | Out-Null
        $taintedConfig = Join-Path $taintedCache $configName
        [IO.File]::WriteAllText($taintedConfig, $ambientConfigText)
        $env:ATP_BUILD_CARGO_HOME = $taintedCache
        $scratch = Join-Path $root ("reject cache " + $configName)
        New-Item -ItemType Directory -Path $scratch | Out-Null
        $rustBefore = $script:rustInvocations
        $beforeLocation = (Get-Location).Path
        Assert-Failure { Build-AtpFromSource -WorkDir $scratch -Revision $pin } "Build Cargo home contains configuration"
        Assert-Equal $script:rustInvocations $rustBefore "configured cache never reaches Rust"
        Assert-Equal ([IO.File]::ReadAllText($taintedConfig)) $ambientConfigText "configured cache preserved"
        Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after cache rejection"
        Assert-Equal $env:RUSTUP_TOOLCHAIN "unrelated-ambient-toolchain" "caller toolchain after cache rejection"
        Assert-Equal (Get-Location).Path $beforeLocation "caller location after cache rejection"

        $ancestorRoot = Join-Path $root ("configured ancestor " + $configName)
        New-Item -ItemType Directory -Path (Join-Path $ancestorRoot ".cargo") -Force | Out-Null
        $ancestorConfig = Join-Path $ancestorRoot (".cargo/" + $configName)
        [IO.File]::WriteAllText($ancestorConfig, $ambientConfigText)
        $env:ATP_BUILD_CARGO_HOME = $expectedCargoHome
        $scratch = Join-Path $ancestorRoot "nested source workspace"
        New-Item -ItemType Directory -Path $scratch | Out-Null
        Assert-Failure { Build-AtpFromSource -WorkDir $scratch -Revision $pin } "Source build would inherit Cargo configuration"
        Assert-Equal $script:rustInvocations $rustBefore "configured ancestor never reaches Rust"
        Assert-Equal ([IO.File]::ReadAllText($ancestorConfig)) $ambientConfigText "ancestor configuration preserved"
        Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after ancestor rejection"
        Assert-Equal $env:RUSTUP_TOOLCHAIN "unrelated-ambient-toolchain" "caller toolchain after ancestor rejection"
        Assert-Equal (Get-Location).Path $beforeLocation "caller location after ancestor rejection"
    }

    $expectedFeatures = "atp-cli"
    $env:LOCALAPPDATA = Join-Path $root "local app data"
    [Environment]::SetEnvironmentVariable("ATP_BUILD_CARGO_HOME", $null, "Process")
    $expectedCargoHome = Join-Path $env:LOCALAPPDATA "atp-build-cargo-home"
    $scratch = Join-Path $root "default cache"
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $null = Build-AtpFromSource -WorkDir $scratch -Revision $pin
    Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after default-cache build"
    if (-not [IO.Directory]::Exists($expectedCargoHome)) { throw "Default Cargo cache was not created" }

    Push-Location -LiteralPath $root
    try {
        $env:ATP_BUILD_CARGO_HOME = "relative build cache"
        $expectedCargoHome = Join-Path $root $env:ATP_BUILD_CARGO_HOME
        $scratch = Join-Path $root "relative override"
        New-Item -ItemType Directory -Path $scratch | Out-Null
        $null = Build-AtpFromSource -WorkDir $scratch -Revision $pin
        Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after relative-cache build"
        Assert-Equal (Get-Location).Path $root "caller directory after relative-cache build"
    } finally { Pop-Location }

    $env:ATP_BUILD_CARGO_HOME = $expectedCargoHome
    Remove-Item Env:CARGO_HOME -ErrorAction SilentlyContinue
    $scratch = Join-Path $root "absent cargo home"
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $null = Build-AtpFromSource -WorkDir $scratch -Revision $pin
    if (Test-Path Env:CARGO_HOME) { throw "Build left CARGO_HOME set in the caller" }
    $env:CARGO_HOME = ""
    $hadEmptyCargoHome = Test-Path Env:CARGO_HOME
    $emptyCargoHome = [Environment]::GetEnvironmentVariable("CARGO_HOME", "Process")
    $scratch = Join-Path $root "empty cargo home"
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $null = Build-AtpFromSource -WorkDir $scratch -Revision $pin
    Assert-Equal (Test-Path Env:CARGO_HOME) $hadEmptyCargoHome "empty caller Cargo home presence"
    Assert-Equal ([Environment]::GetEnvironmentVariable("CARGO_HOME", "Process")) $emptyCargoHome "empty caller Cargo home value"
    $env:CARGO_HOME = $ambientCargoHome

    $failed = Join-Path $root "failed compilation"
    New-Item -ItemType Directory -Path $failed | Out-Null
    $originalLocation = (Get-Location).Path
    $failCargo = $true
    Assert-Failure { Build-AtpFromSource $failed $pin } "fixture Cargo build failed"
    $failCargo = $false
    Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after compilation failure"
    Assert-Equal $env:RUSTUP_TOOLCHAIN "unrelated-ambient-toolchain" "caller toolchain after compilation failure"
    Assert-Equal (Get-Location).Path $originalLocation "working directory after compilation failure"

    $failed = Join-Path $root "wrong checkout"
    New-Item -ItemType Directory -Path $failed | Out-Null
    $returnWrongHead = $true
    $rustBefore = $script:rustInvocations
    Assert-Failure { Build-AtpFromSource $failed $pin } "does not match UPSTREAM_REV"
    $returnWrongHead = $false
    Assert-Equal $script:rustInvocations $rustBefore "wrong checkout never reaches Rust"
    Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after checkout mismatch"
    Assert-Equal (Get-Location).Path $originalLocation "working directory after checkout mismatch"

    $failed = Join-Path $root "failed fetch"
    New-Item -ItemType Directory -Path $failed | Out-Null
    $originalLocation = (Get-Location).Path
    Assert-Failure { Build-AtpFromSource $failed ("1" * 40) } "failed with exit 128"
    Assert-Equal (Get-Location).Path $originalLocation "working directory after failed checkout"
    Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after failed fetch"
    Assert-Equal $env:RUSTUP_TOOLCHAIN "unrelated-ambient-toolchain" "caller toolchain after failed fetch"

    [Environment]::SetEnvironmentVariable("RUSTUP_TOOLCHAIN", $null, "Process")
    $scratch = Join-Path $root "absent toolchain override"
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $null = Build-AtpFromSource -WorkDir $scratch -Revision $pin
    if (Test-Path Env:RUSTUP_TOOLCHAIN) { throw "Build left RUSTUP_TOOLCHAIN set in the caller" }
    $env:RUSTUP_TOOLCHAIN = "unrelated-ambient-toolchain"

    # Drive the installer through source selection and publication with the
    # real Git checkout and mocked native build/executable boundary. A healthy
    # existing version must not suppress a requested source rebuild.
    $sourceBuildMock = ${function:Invoke-AtpBuildCommand}
    $destination = Join-Path $root "install destination"
    New-Item -ItemType Directory -Path $destination | Out-Null
    [IO.File]::WriteAllText((Join-Path $destination "atp.exe"), "old same-version binary")
    . $installer -LoadFunctionsOnly -Quiet -SourceRevision $pin -WithZstd -Version v1.2.3 -Dest $destination
    ${function:Invoke-AtpBuildCommand} = $sourceBuildMock
    $expectedFeatures = "atp-cli,zstd"
    function Test-AtpWindows { return $true }
    function Get-AtpWindowsTarget { return "x86_64-pc-windows-msvc" }
    function Get-AtpRemoteText([string]$Uri) { throw "Explicit revision unexpectedly requested $Uri" }
    function Test-AtpExecutable([string]$Path, [string]$ExpectedVersionTag) {
        Assert-Equal $ExpectedVersionTag "v1.2.3" "source candidate version contract"
        if (-not [IO.File]::Exists($Path)) { throw "Missing source candidate" }
        return [PSCustomObject]@{ Version = "1.2.3"; VersionLine = "atp 1.2.3" }
    }
    function Install-AtpAtomically([string]$Source, [string]$Target, [string]$ExpectedVersionTag) {
        Assert-Equal $ExpectedVersionTag "v1.2.3" "source publication version contract"
        [IO.File]::Copy($Source, $Target, $true)
    }
    Invoke-AtpInstaller
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $destination "atp.exe"))) $expectedFeatures "explicit source revision published"
    Assert-Equal $env:CARGO_HOME $ambientCargoHome "caller Cargo home after installation"
    Assert-Equal $env:RUSTUP_TOOLCHAIN "unrelated-ambient-toolchain" "caller toolchain after installation"
    $Offline = "unused.zip"
    Assert-Failure { Invoke-AtpInstaller } "Source builds cannot use -Offline"
    $Offline = ""
    $Checksum = "a" * 64
    Assert-Failure { Invoke-AtpInstaller } "Source builds cannot use -Offline"
    Write-Host "PASS: exact source pins, toolchain and Cargo isolation, source rebuilds, and failure cleanup"
} finally {
    [Environment]::SetEnvironmentVariable("CARGO_HOME", $savedCargoHome, "Process")
    [Environment]::SetEnvironmentVariable("ATP_BUILD_CARGO_HOME", $savedBuildCargoHome, "Process")
    [Environment]::SetEnvironmentVariable("LOCALAPPDATA", $savedLocalAppData, "Process")
    [Environment]::SetEnvironmentVariable("RUSTUP_TOOLCHAIN", $savedRustupToolchain, "Process")
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
