param([string]$Configuration="Release",[ValidateSet("win-x64")][string]$Runtime="win-x64")
$ErrorActionPreference="Stop"
$Project=Join-Path $PSScriptRoot "V2Dex.WindowsApp\V2Dex.WindowsApp.csproj"
$Output=Join-Path $PSScriptRoot "artifacts\V2Dex-win-x64"
if(-not(Get-Command dotnet -ErrorAction SilentlyContinue)){throw "Install Microsoft's .NET 8 SDK to rebuild. Running the packaged app does not require installing .NET."}
dotnet run --project (Join-Path $PSScriptRoot "Tests\V2Dex.Windows.Tests.csproj") -c Release
if($LASTEXITCODE -ne 0){throw "Source validation failed."}
dotnet publish $Project -c $Configuration -r $Runtime --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true -o $Output
if($LASTEXITCODE -ne 0){throw "Build failed."}
foreach($Name in @("xray.exe","firefox-vpn-core.exe")){
 $Candidates=@((Join-Path $PSScriptRoot "..\..\App\$Name"),(Join-Path $PSScriptRoot "..\.build-artifacts\windows-portable\App\$Name"),(Join-Path $PSScriptRoot "..\.local\bin\$Name"))
 $Binary=$Candidates|Where-Object {Test-Path $_}|Select-Object -First 1
 if(-not $Binary){throw "Missing $Name. Use the matching verified runtime from the App folder."}
 Copy-Item $Binary (Join-Path $Output $Name) -Force
}
Copy-Item (Join-Path $PSScriptRoot "assets\flags") $Output -Recurse -Force
Write-Host "Ready: $Output\V2Dex.exe"
