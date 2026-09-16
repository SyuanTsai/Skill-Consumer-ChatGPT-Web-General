[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PinPath,
    [Parameter(Mandatory)] [string] $CatalogPath,
    [Parameter(Mandatory)] [string] $SourcePinsPath,
    [Parameter(Mandatory)] [string] $LockPath,
    [Parameter(Mandatory)] [string] $SourcePackageZip,
    [Parameter(Mandatory)] [string] $InstalledExportZip,
    [Parameter(Mandatory)] [string] $ReportPath,
    [string] $ProjectionContractPath,
    [switch] $ForRelease
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Get-FileSha256 {
    param([string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-BytesSha256 {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Assert-Equal {
    param([string] $Label, [string] $Actual, [string] $Expected)
    if ($Actual -cne $Expected) { throw "$Label mismatch: actual=$Actual expected=$Expected" }
}

function Get-ZipFiles {
    param([string] $Path, [string] $RootPrefix)
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $files = @()
    $seen = @{}
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName.EndsWith('/')) { continue }
            $name = [string] $entry.FullName
            if ($name.StartsWith('/') -or $name.Contains('\') -or $name -match '(^|/)\.\.?(/|$)') {
                throw "Unsafe ZIP entry path: $name"
            }
            if ($RootPrefix -and -not $name.StartsWith($RootPrefix, [System.StringComparison]::Ordinal)) {
                throw "Web export entry is outside selected Skill root: $name"
            }
            $relative = if ($RootPrefix) { $name.Substring($RootPrefix.Length) } else { $name }
            if (-not $relative -or $seen.ContainsKey($relative)) { throw "Empty or duplicate ZIP entry: $name" }
            $seen[$relative] = $true
            $stream = $entry.Open()
            try { $digest = ([System.BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
            finally { $stream.Dispose() }
            $files += [pscustomobject]@{ path = $relative; bytes = [long] $entry.Length; sha256 = $digest }
        }
    }
    finally { $sha.Dispose(); $zip.Dispose() }
    return $files
}

function Get-ContentInventorySha256 {
    param([object[]] $Files, [string] $SourcePath)
    $paths = [string[]] @($Files | ForEach-Object { [string] $_.path })
    [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
    $byPath = @{}
    foreach ($file in $Files) { $byPath[[string]$file.path] = [string]$file.sha256 }
    $lines = @($paths | ForEach-Object { "$SourcePath/$_`t$($byPath[$_])`n" }) -join ''
    return Get-BytesSha256 ([System.Text.Encoding]::UTF8.GetBytes($lines))
}

$pin = Get-Content -LiteralPath $PinPath -Raw | ConvertFrom-Json
$catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json
$pins = Get-Content -LiteralPath $SourcePinsPath -Raw | ConvertFrom-Json
$lock = Get-Content -LiteralPath $LockPath -Raw | ConvertFrom-Json

if ([string]$pin.authority.commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Central commit must be a full SHA.' }
Assert-Equal 'Central Catalog raw SHA-256' (Get-FileSha256 $CatalogPath) ([string]$pin.authority.catalogSha256)
Assert-Equal 'Central source pins raw SHA-256' (Get-FileSha256 $SourcePinsPath) ([string]$pin.authority.sourcePinsSha256)
Assert-Equal 'Central Lock raw SHA-256' (Get-FileSha256 $LockPath) ([string]$pin.authority.lockSha256)
Assert-Equal 'Lock Catalog SHA-256' ([string]$lock.catalogSha256) ([string]$pin.authority.catalogSha256)
Assert-Equal 'Catalog ID' ([string]$lock.catalogId) ([string]$catalog.catalogId)
Assert-Equal 'Source pins Catalog ID' ([string]$pins.catalogId) ([string]$catalog.catalogId)

$skillId = [string] $pin.selection.skillId
$catalogSkill = @($catalog.skills | Where-Object { $_.id -ceq $skillId })
$skillLock = @($lock.skills | Where-Object { $_.id -ceq $skillId })
if ($catalogSkill.Count -ne 1 -or $skillLock.Count -ne 1) { throw 'Selected Skill must resolve uniquely in Catalog and Lock.' }
$sourceId = [string] $skillLock[0].sourceId
$catalogSource = @($catalog.sources | Where-Object { $_.id -ceq $sourceId })
$sourcePin = @($pins.sources | Where-Object { $_.id -ceq $sourceId })
$sourceLock = @($lock.sources | Where-Object { $_.id -ceq $sourceId })
if ($catalogSource.Count -ne 1 -or $sourcePin.Count -ne 1 -or $sourceLock.Count -ne 1) {
    throw 'Selected source must resolve uniquely in Catalog, pins and Lock.'
}
Assert-Equal 'Skill source ID' ([string]$catalogSkill[0].source.sourceId) $sourceId
Assert-Equal 'Skill source path' ([string]$catalogSkill[0].source.sourcePath) ([string]$skillLock[0].sourcePath)
Assert-Equal 'Skill target projection' ([string]$catalogSkill[0].source.targetPath) ([string]$skillLock[0].targetPath)
Assert-Equal 'Source repository' ([string]$catalogSource[0].repository) ([string]$sourceLock[0].repository)
Assert-Equal 'Source pin full SHA' ([string]$sourcePin[0].resolvedCommit) ([string]$sourceLock[0].resolvedCommit)
if ([string]$sourceLock[0].resolvedCommit -cnotmatch '^[0-9a-f]{40}$') { throw 'Source commit must be a full SHA.' }

Assert-Equal 'Source input ZIP SHA-256' (Get-FileSha256 $SourcePackageZip) ([string]$pin.evidence.sourceInputZipSha256)
Assert-Equal 'Web installed export ZIP SHA-256' (Get-FileSha256 $InstalledExportZip) ([string]$pin.evidence.installedExportZipSha256)
$sourceFiles = @(Get-ZipFiles $SourcePackageZip '')
$webFiles = @(Get-ZipFiles $InstalledExportZip "$skillId/")
if (@($sourceFiles.path) -cnotcontains 'SKILL.md' -or @($webFiles.path) -cnotcontains 'SKILL.md') {
    throw 'Source and Web export must both include SKILL.md.'
}
$sourcePath = [string] $skillLock[0].sourcePath
$sourceContentSha = Get-ContentInventorySha256 $sourceFiles $sourcePath
$webContentSha = Get-ContentInventorySha256 $webFiles $sourcePath
Assert-Equal 'Source package content SHA-256' $sourceContentSha ([string]$skillLock[0].contentSha256)

$webByPath = @{}
foreach ($file in $webFiles) { $webByPath[[string]$file.path] = $file }
$sourceByPath = @{}
foreach ($file in $sourceFiles) { $sourceByPath[[string]$file.path] = $file }
$resourceChecks = @($sourceFiles | ForEach-Object {
    $web = $webByPath[[string]$_.path]
    [pscustomobject]@{
        path = [string] $_.path
        sourceSha256 = [string] $_.sha256
        sourceBytes = [long] $_.bytes
        installedSha256 = if ($null -eq $web) { $null } else { [string] $web.sha256 }
        installedBytes = if ($null -eq $web) { $null } else { [long] $web.bytes }
        rawMatch = ($null -ne $web -and [string]$web.sha256 -ceq [string]$_.sha256)
    }
})
$extraFiles = @($webFiles | Where-Object { -not $sourceByPath.ContainsKey([string]$_.path) })
$allRawMatch = @($resourceChecks | Where-Object { -not $_.rawMatch }).Count -eq 0 -and $extraFiles.Count -eq 0
$skillMdCheck = @($resourceChecks | Where-Object { $_.path -ceq 'SKILL.md' })[0]
$projectionPass = $false
$projectionName = $null
$projectionContractSha256 = $null
$projectionChecks = @()
if (-not [string]::IsNullOrWhiteSpace($ProjectionContractPath)) {
    if (-not (Test-Path -LiteralPath $ProjectionContractPath)) { throw 'Web projection contract is missing.' }
    $projectionContractSha256 = Get-FileSha256 $ProjectionContractPath
    if (-not [string]::IsNullOrWhiteSpace([string]$pin.evidence.projectionContractSha256)) {
        Assert-Equal 'Web projection contract SHA-256' $projectionContractSha256 ([string]$pin.evidence.projectionContractSha256)
    }
    $contract = Get-Content -LiteralPath $ProjectionContractPath -Raw | ConvertFrom-Json
    Assert-Equal 'Web projection contract host' ([string]$contract.host) ([string]$pin.selection.host)
    Assert-Equal 'Web projection contract Skill ID' ([string]$contract.skillId) $skillId
    Assert-Equal 'Web projection history authority' ([string]$contract.historyAuthority) 'git-commit-and-central-lock'
    $matchedProjections = @($contract.projections | Where-Object {
        [string]$_.centralCommit -ceq [string]$pin.authority.commit -and
        [string]$_.sourceCommit -ceq [string]$sourceLock[0].resolvedCommit -and
        [string]$_.uploadArtifactZipSha256 -ceq (Get-FileSha256 $SourcePackageZip) -and
        [string]$_.installedExportZipSha256 -ceq (Get-FileSha256 $InstalledExportZip)
    })
    if ($matchedProjections.Count -ne 1) { throw 'Installed export does not resolve to one immutable Web projection contract entry.' }
    $projection = $matchedProjections[0]
    $projectionName = [string]$projection.name
    Assert-Equal 'Projected installed content SHA-256' $webContentSha ([string]$projection.installedExportContentSha256)
    $expectedFiles = @($projection.installedFiles)
    $expectedByPath = @{}
    foreach ($expectedFile in $expectedFiles) {
        $expectedPath = [string]$expectedFile.path
        if (-not $expectedPath -or $expectedByPath.ContainsKey($expectedPath)) { throw "Empty or duplicate projection contract path: $expectedPath" }
        $expectedByPath[$expectedPath] = $expectedFile
    }
    $projectionChecks = @($webFiles | ForEach-Object {
        $expected = $expectedByPath[[string]$_.path]
        [pscustomobject]@{
            path = [string]$_.path
            installedSha256 = [string]$_.sha256
            installedBytes = [long]$_.bytes
            expectedSha256 = if ($null -eq $expected) { $null } else { [string]$expected.sha256 }
            expectedBytes = if ($null -eq $expected) { $null } else { [long]$expected.bytes }
            match = ($null -ne $expected -and [string]$_.sha256 -ceq [string]$expected.sha256 -and [long]$_.bytes -eq [long]$expected.bytes)
        }
    })
    $projectionPass = (
        [bool]$skillMdCheck.rawMatch -and
        $webFiles.Count -eq $expectedFiles.Count -and
        @($projectionChecks | Where-Object { -not $_.match }).Count -eq 0
    )
}
$webProjectionPinPass = $allRawMatch -or $projectionPass

$report = [ordered]@{
    verdict = if ($allRawMatch) { 'exact-installed-source-resources' } elseif ($projectionPass) { 'validated-web-projection' } else { 'web-installed-projection-mismatch' }
    candidateOnly = [bool] $pin.candidateOnly
    centralCommit = [string] $pin.authority.commit
    selectedSkillId = $skillId
    observedWebSkillId = [string] $pin.selection.webSkillId
    sourceCommitFromLock = [string] $sourceLock[0].resolvedCommit
    sourcePathFromLock = $sourcePath
    sourcePackageContentSha256 = $sourceContentSha
    installedExportContentSha256 = $webContentSha
    skillMdRawMatch = [bool] $skillMdCheck.rawMatch
    exactInstalledResourceMatch = [bool] $allRawMatch
    webProjectionPinPass = [bool] $webProjectionPinPass
    projectionContractSha256 = $projectionContractSha256
    projectionName = $projectionName
    projectionContractMatch = [bool] $projectionPass
    projectionChecks = $projectionChecks
    releaseReadyFromThisVerifierAlone = $false
    sourceFiles = $sourceFiles
    installedFiles = $webFiles
    resourceChecks = $resourceChecks
    extraInstalledFiles = $extraFiles
    workConversation = [string] $pin.evidence.webConversation
    note = 'Installed Web export is a host artifact. This audit does not substitute for source archive, Standard/Security Gate, approval or merged production Pin evidence.'
}
$json = $report | ConvertTo-Json -Depth 8
[System.IO.File]::WriteAllText($ReportPath, $json, [System.Text.UTF8Encoding]::new($false))
Write-Output $json

if ($ForRelease) {
    if ([bool]$pin.candidateOnly -or -not [bool]$pin.authority.merged) { throw 'Release blocked: central authority is an unmerged candidate.' }
    if (-not $webProjectionPinPass) { throw 'Release blocked: installed Web resources match neither the pinned source package nor an immutable Web projection contract.' }
}
