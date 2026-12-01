#Requires -Version 5.1
# Offline source-build contracts for Windows PowerShell and PowerShell Core.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$root = Join-Path ([IO.Path]::GetTempPath()) ("atp source tests " + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $root | Out-Null
$installer = Join-Path (Split-Path -Parent $PSScriptRoot) "install.ps1"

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
    & $native git (@("-C", $origin, "add", "Cargo.toml"))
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
    [IO.File]::WriteAllText($pinFile, "main")
    Assert-Failure { Get-AtpSourceRevision } "UPSTREAM_REV"
    [IO.File]::Delete($pinFile)
    $expectedRef = "main"
    Assert-Equal (Get-AtpSourceRevision) ("f" * 40) "piped install pin"

    $upstreamURL = "https://github.com/Dicklesworthstone/asupersync"
    $msvc = "x86_64-pc-windows-msvc"
    function Invoke-AtpBuildCommand([string]$Program, [string[]]$Arguments) {
        switch ($Program) {
            "git" {
                # Execute the actual shallow fetch, checkout and rev-parse against a local remote.
                & $native git (@("-c", "url.$origin.insteadOf=$upstreamURL") + $Arguments)
            }
            "rustup" { Assert-Equal ($Arguments -join " ") "target add $msvc" "toolchain target" }
            "cargo" {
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
    }
    $failed = Join-Path $root "failed fetch"
    New-Item -ItemType Directory -Path $failed | Out-Null
    $originalLocation = (Get-Location).Path
    Assert-Failure { Build-AtpFromSource $failed ("1" * 40) } "failed with exit 128"
    Assert-Equal (Get-Location).Path $originalLocation "working directory after failed checkout"
    Write-Host "PASS: source pin resolution, locked native/Zstandard builds, and failed fetch cleanup"
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
