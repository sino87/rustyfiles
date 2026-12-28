#Requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/personal-build.ps1"

function Assert-Equal($Actual, $Expected, [string]$Message) {
    if ($Actual -cne $Expected) { throw "$Message (expected $Expected, got $Actual)" }
}

function Assert-Throws([scriptblock]$Body, [string]$Message) {
    $threw = $false
    try { & $Body } catch { $threw = $true }
    if (-not $threw) { throw $Message }
}

Assert-Equal (Get-BuildDecision $false $false $false) 'build' 'No artifact needs a build.'
Assert-Equal (Get-BuildDecision $false $false $true) 'cached' 'A usable artifact skips the build.'
Assert-Equal (Get-BuildDecision $false $true $true) 'build' 'Force rebuilds cached inputs.'
Assert-Equal (Get-BuildDecision $true $false $false) 'native' 'A native release needs no patch.'
Assert-Equal (Get-BuildDecision $true $true $true) 'native' 'Force must never double-apply the feature.'

$root = Split-Path $PSScriptRoot -Parent
$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$fixture = Join-Path $tempBase "rustyfiles-personal-tests-$([Guid]::NewGuid().ToString('N'))"
try {
    $config = Get-Content -LiteralPath (Join-Path $root 'personal-build/config.json') -Raw | ConvertFrom-Json
    $files = @('.gitattributes', '.github/workflows/personal-build.yml', 'personal-build/config.json', 'personal-build/README.md', 'personal-build/start-personal.cmd', 'scripts/personal-build.ps1', 'scripts/personal-build.tests.ps1', 'scripts/cargo-guard.cmd', 'scripts/cargo-guard.ps1') + @($config.patches)
    foreach ($file in $files) {
        $destination = Join-Path $fixture $file
        New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $root $file) -Destination $destination
    }
    $sha = '2b7940947639e814be8354182bf47145d4df56d2'
    $identity = Get-BuildIdentity $fixture $sha
    Assert-Equal (Get-BuildIdentity $fixture $sha) $identity 'The same inputs must hash identically.'
    Assert-Equal ((Get-BuildIdentity $fixture ('a' * 40)) -eq $identity) $false 'A new stable SHA needs a build.'
    Add-Content -LiteralPath (Join-Path $fixture $config.patches[0]) -Value 'fixture change'
    Assert-Equal ((Get-BuildIdentity $fixture $sha) -eq $identity) $false 'A patch change needs a build.'
    Copy-Item -LiteralPath (Join-Path $root $config.patches[0]) -Destination (Join-Path $fixture $config.patches[0]) -Force
    Add-Content -LiteralPath (Join-Path $fixture '.github/workflows/personal-build.yml') -Value '# fixture change'
    Assert-Equal ((Get-BuildIdentity $fixture $sha) -eq $identity) $false 'A recipe change needs a build.'

    $sourcePath = Join-Path $fixture 'source'
    $releasePath = Join-Path $sourcePath 'target/release'
    New-Item -ItemType Directory -Path $releasePath -Force | Out-Null
    $manifest = [ordered]@{ tag = 'v1.3.4'; input = $identity; source = $sha }
    $out = Join-Path $fixture 'dist'
    Assert-Throws { New-PersonalPackage $config $root $sourcePath $out $manifest } 'Missing binaries must prevent packaging.'
    Assert-Equal (Test-Path -LiteralPath $out) $false 'A failed package must not create output.'
    foreach ($binary in $config.binaries) { [IO.File]::WriteAllText((Join-Path $releasePath $binary), 'package fixture') }
    [IO.File]::WriteAllText((Join-Path $sourcePath 'LICENSE'), 'license fixture')
    New-PersonalPackage $config $root $sourcePath $out $manifest
    $zip = Get-ChildItem -LiteralPath $out -Filter '*.zip'
    $archive = [IO.Compression.ZipFile]::OpenRead($zip.FullName)
    try {
        foreach ($name in @($config.binaries) + @('LICENSE', 'README.md', 'start-personal.cmd', 'build-info.json')) {
            Assert-Equal ($null -ne $archive.GetEntry($name)) $true "Package must contain $name."
        }
        Assert-Equal ($null -eq $archive.GetEntry('data/settings.json')) $true 'The package must not contain personal settings.'
    } finally { $archive.Dispose() }
    $checksum = Get-Content -LiteralPath "$($zip.FullName).sha256"
    Assert-Equal $checksum.Split(' ')[0] (Get-FileHash -LiteralPath $zip.FullName).Hash.ToLowerInvariant() 'The ZIP checksum must match.'
    Assert-Throws { New-PersonalPackage $config $root $sourcePath $out $manifest } 'Existing output must not be overwritten.'

    function Invoke-GitHubApi([string]$Path) {
        if ($Path -like '*/releases/latest') { return @{ draft = $script:draft; prerelease = $false; tag_name = 'v1.3.4'; html_url = 'https://github.com/fixture' } }
        if ($Path -like '*/git/ref/tags/*') { return @{ object = @{ type = 'tag'; sha = 'b' * 40 } } }
        if ($Path -like '*/git/tags/*') { return @{ object = @{ type = 'commit'; sha = $sha } } }
        if ($Path -like '*/compare/*') { return @{ status = $script:ancestry } }
        if ($Path -like '*/actions/artifacts?*') { return @{ artifacts = $script:artifacts } }
        if ($Path -like '*/actions/runs/*') { return $script:run }
        throw "Unexpected API request: $Path"
    }
    function Test-ArtifactDownload([string]$Url) { return $script:downloadable }
    $script:draft = $false
    $script:ancestry = 'diverged'
    $stable = Get-StableRelease $config
    Assert-Equal $stable.Sha $sha 'An annotated release tag must resolve to its commit.'
    Assert-Equal $stable.Native $false 'A diverged release does not yet contain the feature.'
    $script:ancestry = 'ahead'
    Assert-Equal (Get-StableRelease $config).Native $true 'A native stable release ends backporting.'
    $script:ancestry = 'unknown'
    Assert-Throws { Get-StableRelease $config } 'An unknown ancestry must stop the build.'
    $script:draft = $true
    Assert-Throws { Get-StableRelease $config } 'A draft release must never be built.'
    $script:artifacts = @(@{
        expired = $false; expires_at = [DateTimeOffset]::UtcNow.AddDays(1).ToString('o')
        workflow_run = @{ id = 42 }; archive_download_url = 'https://api.github.com/fixture'
    })
    $script:run = @{ conclusion = 'success'; head_branch = 'personal-build'; path = '.github/workflows/personal-build.yml' }
    $script:downloadable = $true
    Assert-Equal ($null -ne (Find-UsableArtifact 'owner/repo' 'fixture')) $true 'A successful artifact is reusable.'
    $script:run.conclusion = 'failure'
    Assert-Equal ($null -eq (Find-UsableArtifact 'owner/repo' 'fixture')) $true 'A failed run cannot suppress a build.'
    $script:run.conclusion = 'in_progress'
    Assert-Equal ($null -eq (Find-UsableArtifact 'owner/repo' 'fixture')) $true 'An unfinished run cannot suppress a build.'
    $script:run.conclusion = 'success'
    $script:artifacts[0].expired = $true
    Assert-Equal ($null -eq (Find-UsableArtifact 'owner/repo' 'fixture')) $true 'An expired artifact needs a build.'
    $script:artifacts[0].expired = $false
    $script:downloadable = $false
    Assert-Equal ($null -eq (Find-UsableArtifact 'owner/repo' 'fixture')) $true 'An unavailable download needs a build.'
    $script:artifacts = @()
    Assert-Equal ($null -eq (Find-UsableArtifact 'owner/repo' 'fixture')) $true 'A deleted artifact needs a build.'
    Write-Host 'Personal build checks passed.'
} finally {
    $resolved = [IO.Path]::GetFullPath($fixture)
    if (-not $resolved.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notlike 'rustyfiles-personal-tests-*') { throw 'Unexpected fixture cleanup path.' }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
