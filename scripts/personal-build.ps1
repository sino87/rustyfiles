#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Check', 'Prepare', 'Build')]
    [string]$Action = 'Check',
    [string]$Source,
    [string]$SourceSha,
    [string]$Tag,
    [string]$ExpectedInput,
    [string]$OutputDirectory,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-GitHubApi([string]$Path) {
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
    if ($env:GH_TOKEN) { $headers.Authorization = "Bearer $env:GH_TOKEN" }
    Invoke-RestMethod -Uri "https://api.github.com/$Path" -Headers $headers
}

function Get-StableRelease($Config) {
    $release = Invoke-GitHubApi "repos/$($Config.upstream)/releases/latest"
    if ($release.draft -or $release.prerelease -or $release.tag_name -notmatch '^v\d+\.\d+\.\d+$') {
        throw 'The latest release is not a stable version.'
    }
    $ref = [Uri]::EscapeDataString($release.tag_name)
    $object = (Invoke-GitHubApi "repos/$($Config.upstream)/git/ref/tags/$ref").object
    for ($i = 0; $object.type -eq 'tag' -and $i -lt 8; $i++) {
        $object = (Invoke-GitHubApi "repos/$($Config.upstream)/git/tags/$($object.sha)").object
    }
    if ($object.type -ne 'commit' -or $object.sha -notmatch '^[0-9a-f]{40}$') {
        throw 'The release tag did not resolve to a commit.'
    }
    $comparison = Invoke-GitHubApi "repos/$($Config.upstream)/compare/$($Config.nativeCommit)...$($object.sha)?per_page=1"
    if ($comparison.status -notin @('ahead', 'behind', 'identical', 'diverged')) { throw 'The release ancestry could not be determined.' }
    [pscustomobject]@{
        Tag = $release.tag_name
        Sha = $object.sha
        Native = $comparison.status -in @('ahead', 'identical')
        Url = $release.html_url
    }
}

function Get-BuildIdentity([string]$Root, [string]$Sha) {
    $config = Get-Content -LiteralPath (Join-Path $Root 'personal-build/config.json') -Raw | ConvertFrom-Json
    $files = @(
        '.gitattributes',
        '.github/workflows/personal-build.yml',
        'personal-build/config.json',
        'personal-build/README.md',
        'personal-build/start-personal.cmd',
        'scripts/personal-build.ps1',
        'scripts/personal-build.tests.ps1',
        'scripts/cargo-guard.cmd',
        'scripts/cargo-guard.ps1'
    ) + @($config.patches)
    $parts = @($Sha) + @($files | ForEach-Object {
        $hash = (Get-FileHash -LiteralPath (Join-Path $Root $_) -Algorithm SHA256).Hash.ToLowerInvariant()
        "$_=$hash"
    })
    $bytes = [Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Test-ArtifactDownload([string]$Url) {
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    try {
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('rustyfiles-personal-build')
        if ($env:GH_TOKEN) { $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $env:GH_TOKEN) }
        $response = $client.GetAsync($Url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
            if ([int]$response.StatusCode -in @(404, 410)) { return $false }
            if ([int]$response.StatusCode -eq 302 -and $null -ne $response.Headers.Location) { return $true }
            throw "Artifact download returned HTTP $([int]$response.StatusCode)."
        } finally { $response.Dispose() }
    } finally { $client.Dispose() }
}

function Find-UsableArtifact([string]$Repository, [string]$Name) {
    $encoded = [Uri]::EscapeDataString($Name)
    for ($page = 1; ; $page++) {
        $artifacts = @((Invoke-GitHubApi "repos/$Repository/actions/artifacts?name=$encoded&per_page=100&page=$page").artifacts)
        foreach ($artifact in $artifacts) {
            if ($artifact.expired -or [DateTimeOffset]::Parse($artifact.expires_at) -le [DateTimeOffset]::UtcNow) { continue }
            $run = Invoke-GitHubApi "repos/$Repository/actions/runs/$($artifact.workflow_run.id)"
            if ($run.conclusion -eq 'success' -and $run.head_branch -eq 'personal-build' -and $run.path -eq '.github/workflows/personal-build.yml') {
                if (Test-ArtifactDownload $artifact.archive_download_url) { return $artifact }
            }
        }
        if ($artifacts.Count -lt 100) { return $null }
    }
}

function Get-BuildDecision([bool]$Native, [bool]$Forced, [bool]$HasArtifact) {
    if ($Native) { return 'native' }
    if ($Forced -or -not $HasArtifact) { return 'build' }
    'cached'
}

function Write-BuildOutput([string]$Name, [string]$Value) {
    if ($Value.Contains("`n") -or $Value.Contains("`r")) { throw "Invalid output: $Name" }
    Write-Host "$Name=$Value"
    if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value" -Encoding utf8 }
}

function Invoke-Checked([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$Program failed (exit $LASTEXITCODE)." }
}

function Assert-Source([string]$Path, [string]$Sha) {
    if ($Sha -notmatch '^[0-9a-f]{40}$') { throw 'A full source commit SHA is required.' }
    $head = & git -C $Path rev-parse HEAD
    if ($LASTEXITCODE -ne 0 -or $head -ne $Sha) { throw 'The source checkout does not match the resolved release.' }
}

function New-PersonalPackage($Config, [string]$Root, [string]$SourcePath, [string]$Destination, $Manifest) {
    if (Test-Path -LiteralPath $Destination) { throw 'The package output directory must not exist.' }
    $files = @($Config.binaries | ForEach-Object { Join-Path $SourcePath "target/release/$_" }) + @(Join-Path $SourcePath 'LICENSE')
    foreach ($file in $files) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Required package file is missing: $file" }
    }
    $stage = Join-Path $Destination 'package'
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Copy-Item -LiteralPath $files -Destination $stage
    Copy-Item -LiteralPath (Join-Path $Root 'personal-build/start-personal.cmd') -Destination $stage
    Copy-Item -LiteralPath (Join-Path $Root 'personal-build/README.md') -Destination $stage
    $Manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $stage 'build-info.json') -Encoding utf8
    $name = "rustyfiles-$($Manifest.tag)-personal-$($Manifest.input.Substring(0, 12))"
    $zip = Join-Path $Destination "$name.zip"
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $name.zip" | Set-Content -LiteralPath "$zip.sha256" -Encoding ascii
}

function Invoke-PersonalBuild {
    $root = Split-Path $PSScriptRoot -Parent
    $config = Get-Content -LiteralPath (Join-Path $root 'personal-build/config.json') -Raw | ConvertFrom-Json
    if ($Action -eq 'Check') {
        $release = Get-StableRelease $config
        $inputId = Get-BuildIdentity $root $release.Sha
        $artifactName = "personal-$($release.Tag)-$inputId"
        $artifact = $null
        if (-not $release.Native -and -not $Force) {
            if (-not $env:GITHUB_REPOSITORY) { throw 'GITHUB_REPOSITORY is required to check previous artifacts. Use -Force for a local check.' }
            $artifact = Find-UsableArtifact $env:GITHUB_REPOSITORY $artifactName
        }
        $decision = Get-BuildDecision $release.Native $Force.IsPresent ($null -ne $artifact)
        Write-BuildOutput 'decision' $decision
        Write-BuildOutput 'tag' $release.Tag
        Write-BuildOutput 'sha' $release.Sha
        Write-BuildOutput 'input' $inputId
        Write-BuildOutput 'artifact' $artifactName
        Write-BuildOutput 'toolchain' $config.toolchain
        if ($env:GITHUB_STEP_SUMMARY) {
            $message = switch ($decision) {
                native { "The official release [$($release.Tag)]($($release.Url)) includes folder defaults. No personal build is needed." }
                cached { "A successful, downloadable build of $($release.Tag) with these inputs already exists (run $($artifact.workflow_run.id))." }
                build { "Building $($release.Tag) ($($release.Sha)) with input $inputId." }
            }
            Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $message -Encoding utf8
        }
        return
    }
    if (-not $Source -or -not $ExpectedInput -or $Tag -notmatch '^v\d+\.\d+\.\d+$') { throw 'Source, SourceSha, Tag and ExpectedInput are required.' }
    $sourcePath = (Resolve-Path -LiteralPath $Source).Path
    Assert-Source $sourcePath $SourceSha
    $identity = Get-BuildIdentity $root $SourceSha
    if ($identity -cne $ExpectedInput) { throw 'The build inputs have changed since the release check.' }
    if ($Action -eq 'Prepare') {
        $status = & git -C $sourcePath status --porcelain
        if ($LASTEXITCODE -ne 0 -or $status) { throw 'The source checkout must be clean before applying patches.' }
        foreach ($patch in $config.patches) {
            $path = Join-Path $root $patch
            Invoke-Checked 'git' @('-C', $sourcePath, 'apply', '--check', $path)
            Invoke-Checked 'git' @('-C', $sourcePath, 'apply', $path)
        }
        return
    }
    if (-not $IsWindows -or -not $OutputDirectory) { throw 'Build requires Windows and OutputDirectory.' }
    $rust = & rustc --version
    if ($LASTEXITCODE -ne 0 -or $rust -notmatch "^rustc $([regex]::Escape($config.toolchain)) ") { throw 'The configured Rust toolchain is required.' }
    $hostInfo = & rustc -vV
    if ($LASTEXITCODE -ne 0 -or "host: $($config.target)" -notin $hostInfo) { throw 'The Rust host does not match the configured target.' }
    foreach ($patch in $config.patches) {
        Invoke-Checked 'git' @('-C', $sourcePath, 'apply', '--reverse', '--check', (Join-Path $root $patch))
    }
    $lockHash = (Get-FileHash -LiteralPath (Join-Path $sourcePath 'Cargo.lock')).Hash
    $targetPath = Join-Path $sourcePath 'target'
    $testArgs = @('test', '--locked', '--target-dir', $targetPath, '-p', $config.featureTests.package, '--lib', $config.featureTests.filter)
    $checkArgs = @('check', '--locked', '--all-targets', '--target-dir', $targetPath) + @($config.checkPackages | ForEach-Object { '-p'; $_ })
    $buildArgs = @('build', '--release', '--locked', '--target-dir', $targetPath) + @($config.buildPackages | ForEach-Object { '-p'; $_ })
    Push-Location $sourcePath
    try {
        $guard = Join-Path $root 'scripts/cargo-guard.cmd'
        Invoke-Checked $guard $testArgs
        Invoke-Checked $guard $checkArgs
        Invoke-Checked $guard $buildArgs
    } finally { Pop-Location }
    if ((Get-FileHash -LiteralPath (Join-Path $sourcePath 'Cargo.lock')).Hash -ne $lockHash) { throw 'Cargo.lock changed during the build.' }
    $manifest = [ordered]@{
        tag = $Tag; source = $SourceSha; upstream = $config.upstream; input = $identity
        toolchain = $rust; target = $config.target; controller = $env:GITHUB_SHA
        patches = @($config.patches | ForEach-Object { @{ path = $_; sha256 = (Get-FileHash -LiteralPath (Join-Path $root $_)).Hash.ToLowerInvariant() } })
        tests = @{ passed = $true; package = $config.featureTests.package; filter = $config.featureTests.filter }
        compileCheck = @{ passed = $true; packages = @($config.checkPackages); allTargets = $true }
        builtAt = [DateTimeOffset]::UtcNow.ToString('o')
        run = if ($env:GITHUB_RUN_ID) { "https://github.com/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID" } else { $null }
    }
    New-PersonalPackage $config $root $sourcePath $OutputDirectory $manifest
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-PersonalBuild }
