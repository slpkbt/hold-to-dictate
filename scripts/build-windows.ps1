[CmdletBinding()]
param(
    [switch]$Check,
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $version = Select-Xml -LiteralPath 'Resources/Info.plist' -XPath '/plist/dict/key[.="CFBundleShortVersionString"]/following-sibling::*[1]'
    $version = $version.Node.InnerText
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid application version in Resources/Info.plist.' }
    if ($env:GITHUB_REF_TYPE -eq 'tag' -and $env:GITHUB_REF_NAME -ne "v$version") {
        throw "Git tag does not match the application version (v$version)."
    }
    if ($Check -and $Architecture -ne [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) {
        throw 'Run packaged checks on a Windows machine with the target architecture.'
    }
    if ($Check) {
        dotnet run --project windows/Smoke/Smoke.csproj -c Release
        if ($LASTEXITCODE -ne 0) { throw 'Windows smoke tests failed.' }
    }

    $product = "HoldToDictate-windows-$Architecture"
    $output = Join-Path $root "build/windows-$Architecture"
    $dist = Join-Path $root 'dist/windows'
    if (Test-Path -LiteralPath $output) {
        $resolved = (Resolve-Path -LiteralPath $output).ProviderPath
        $dir = Get-Item -LiteralPath $resolved
        $parent = Get-Item -LiteralPath $dir.Parent.FullName
        if ($dir.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
            $parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
            $resolved -ne [IO.Path]::GetFullPath($output)) { throw "Unexpected build directory: $resolved" }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    New-Item -Path $dist -ItemType Directory -Force | Out-Null
    dotnet publish windows/HoldToDictate.Windows/HoldToDictate.Windows.csproj -c Release `
        -r "win-$Architecture" --self-contained true "-p:Version=$version" -p:DebugType=None -p:DebugSymbols=false -o $output
    if ($LASTEXITCODE -ne 0) { throw 'Windows publish failed.' }
    $exe = Join-Path $output 'HoldToDictate.exe'
    if (-not (Test-Path $exe)) { throw 'Windows executable was not produced.' }

    if ($Check) {
        $process = Start-Process -FilePath $exe -ArgumentList '--self-test' -NoNewWindow -PassThru
        if (-not $process.WaitForExit(30000)) { $process.Kill(); throw 'Packaged self-test timed out.' }
        if ($process.ExitCode -ne 0) { throw "Packaged self-test failed: $($process.ExitCode)." }
    }

    Copy-Item (Join-Path $root 'LICENSE') $output
    Copy-Item (Join-Path $root 'windows/NAudio-LICENSE.txt') $output
    $runtimeNotices = Join-Path (Split-Path -Parent (Get-Command dotnet).Source) 'ThirdPartyNotices.txt'
    if (Test-Path $runtimeNotices) { Copy-Item $runtimeNotices (Join-Path $output 'DOTNET-ThirdPartyNotices.txt') }
    $zipName = "$product.zip"
    $zip = Join-Path $dist $zipName
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tempZip = "$zip.tmp"
    try {
        [IO.Compression.ZipFile]::CreateFromDirectory($output, $tempZip)
        Move-Item -LiteralPath $tempZip -Destination $zip -Force
    } finally {
        if (Test-Path -LiteralPath $tempZip) { Remove-Item -LiteralPath $tempZip -Force }
    }
    $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $zipName" | Set-Content -Encoding ascii (Join-Path $dist "$zipName.sha256")
    Write-Host "Created $zip"
} finally {
    Pop-Location
}
