#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $CentralRepositoryPath,
    [Parameter(Mandatory)] [string] $OutputDirectory,
    [string] $SelectionPath = (Join-Path $PSScriptRoot '..\catalog\group-selection.json'),
    [string] $ProjectionContractPath = (Join-Path $PSScriptRoot '..\catalog\local-projection-contract.json'),
    [Parameter(Mandatory)] [string] $SourceArchivePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'This consumer entry point supports Windows PowerShell 7.4 or later only.' }
Add-Type -AssemblyName System.IO.Compression

function Get-Sha256Bytes {
    param([Parameter(Mandatory)] [byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-Sha256File {
    param([Parameter(Mandatory)] [string] $Path)
    $stream = [System.IO.File]::OpenRead([System.IO.Path]::GetFullPath($Path))
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([System.BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Invoke-GitBytes {
    param([Parameter(Mandatory)] [string] $RepositoryPath, [Parameter(Mandatory)] [string[]] $Arguments)
    $git = Get-Command git -CommandType Application | Select-Object -First 1
    if ($null -eq $git) { throw 'Git is required to read the immutable central commit.' }
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $process.StartInfo.FileName = $git.Source
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    foreach ($argument in @('-c', "safe.directory=$RepositoryPath", '-C', $RepositoryPath) + $Arguments) {
        $process.StartInfo.ArgumentList.Add([string]$argument)
    }
    if (-not $process.Start()) { throw 'Could not start Git.' }
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $buffer = [System.IO.MemoryStream]::new()
    try {
        $process.StandardOutput.BaseStream.CopyTo($buffer)
        $process.WaitForExit()
        $exitCode = $process.ExitCode
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $bytes = $buffer.ToArray()
    }
    finally {
        $buffer.Dispose()
        $process.Dispose()
    }
    if ($exitCode -ne 0) { throw "Git $($Arguments[0]) failed: $($stderr.Trim())" }
    return ,$bytes
}

function Invoke-GitText {
    param([Parameter(Mandatory)] [string] $RepositoryPath, [Parameter(Mandatory)] [string[]] $Arguments)
    $bytes = Invoke-GitBytes -RepositoryPath $RepositoryPath -Arguments $Arguments
    return [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimEnd([char]13, [char]10)
}

function Read-JsonBytes {
    param([Parameter(Mandatory)] [byte[]] $Bytes, [Parameter(Mandatory)] [string] $Context)
    try {
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
        $document = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -ErrorAction Stop
        if ($document -isnot [System.Collections.IDictionary]) { throw 'The JSON root must be an object.' }
        return $document
    }
    catch { throw "$Context is not valid UTF-8 JSON: $($_.Exception.Message)" }
}

function Assert-RequiredProperties {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Document, [Parameter(Mandatory)] [string[]] $Required, [Parameter(Mandatory)] [string] $Context)
    foreach ($name in $Required) {
        if (-not $Document.Contains($name)) { throw "$Context is missing required property '$name'." }
    }
}

function Assert-Properties {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Document, [Parameter(Mandatory)] [string[]] $Allowed, [Parameter(Mandatory)] [string] $Context)
    foreach ($name in $Document.Keys) {
        if ([string]$name -cnotin $Allowed) { throw "$Context has unsupported property '$name'." }
    }
}

function Get-OptionalMapValue {
    param([object] $Map, [string] $Name)
    if ($Map -is [System.Collections.IDictionary] -and $Map.Contains($Name)) { return $Map[$Name] }
    return $null
}

function Assert-Sha256 {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]$Value -cnotmatch '^[0-9a-f]{64}$') { throw "$Context must be a lowercase SHA-256 hash." }
}

function Assert-FullCommit {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]$Value -cnotmatch '^[0-9a-f]{40}$') { throw "$Context must be a full commit SHA." }
}

function Normalize-GitHubRepositoryUrl {
    param([object] $Value, [string] $Context, [switch] $AllowGitSsh)
    if ($Value -isnot [string]) { throw "$Context must identify a GitHub repository." }
    $candidate = [string]$Value
    if ($AllowGitSsh) {
        $ssh = [System.Text.RegularExpressions.Regex]::Match($candidate, '^git@github\.com:([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?$')
        if ($ssh.Success) { $candidate = "https://github.com/$($ssh.Groups[1].Value)/$($ssh.Groups[2].Value)" }
    }
    $uri = $null
    if (-not [System.Uri]::TryCreate($candidate, [System.UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -cne 'https' -or $uri.Host -cne 'github.com' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.Port -ne 443) {
        throw "$Context must be a canonical GitHub HTTPS repository URL or its canonical GitHub SSH origin."
    }
    $path = $uri.AbsolutePath.Trim('/')
    if ($path.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) { $path = $path.Substring(0, $path.Length - 4) }
    $parts = @($path.Split('/'))
    if ($parts.Count -ne 2 -or $parts[0] -notmatch '^[A-Za-z0-9_.-]+$' -or $parts[1] -notmatch '^[A-Za-z0-9_.-]+$') {
        throw "$Context must identify exactly one GitHub owner and repository."
    }
    return [pscustomobject]@{ normalized = "https://github.com/$($parts[0])/$($parts[1])"; owner = $parts[0]; name = $parts[1] }
}

function Assert-SafePortablePath {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Value)) { throw "$Context must be a non-empty path." }
    $path = [string]$Value
    if ($path.StartsWith('/') -or $path.EndsWith('/') -or $path.Contains('\') -or $path.Contains(':') -or $path.Contains('//') -or $path -match '[<>"|?*\x00-\x1F\x7F-\x9F]') {
        throw "$Context is unsafe: $path"
    }
    if ($path -cne $path.Normalize([System.Text.NormalizationForm]::FormC)) { throw "$Context is not Unicode-normalized: $path" }
    foreach ($segment in $path.Split('/')) {
        if ([string]::IsNullOrWhiteSpace($segment) -or $segment -in @('.', '..')) { throw "$Context is unsafe: $path" }
        if ($segment.EndsWith('.') -or $segment.EndsWith(' ')) { throw "$Context is unsafe: $path" }
        $deviceBaseName = ($segment.Split('.')[0]).TrimEnd([char[]]@('.', ' '))
        if ($deviceBaseName -match '^(?i:CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM(?:[1-9]|\u00B9|\u00B2|\u00B3)|LPT(?:[1-9]|\u00B9|\u00B2|\u00B3))$') {
            throw "$Context is unsafe: $path"
        }
    }
}

function Assert-StableSkillId {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]$Value -cnotmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$') { throw "$Context must be a lowercase stable Skill ID." }
}

function Assert-UniqueIds {
    param([object[]] $Records, [string] $Context)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($record in $Records) {
        if ($record -isnot [System.Collections.IDictionary] -or -not $record.Contains('id')) { throw "$Context contains a record without an ID." }
        $id = [string]$record.id
        if ([string]::IsNullOrWhiteSpace($id) -or -not $seen.Add($id)) { throw "$Context contains an empty or duplicate ID '$id'." }
    }
}

function Get-UniqueRecord {
    param([object[]] $Records, [string] $Id, [string] $Context)
    $matches = @($Records | Where-Object { $_ -is [System.Collections.IDictionary] -and [string]$_.id -ceq $Id })
    if ($matches.Count -ne 1) { throw "$Context '$Id' must resolve exactly once; found $($matches.Count)." }
    return $matches[0]
}

function Get-InventoryHash {
    param([object[]] $Files, [string] $PathProperty)
    $paths = [string[]]@($Files | ForEach-Object { [string]$_.$PathProperty })
    [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
    $byPath = @{}
    foreach ($file in $Files) { $byPath[[string]$file.$PathProperty] = [string]$file.sha256 }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $paths) { $lines.Add("$path" + [char]9 + $byPath[$path] + [char]10) }
    return Get-Sha256Bytes ([System.Text.UTF8Encoding]::new($false).GetBytes([string]::Concat($lines.ToArray())))
}

function Sort-FilesByOrdinalPath {
    param([Parameter(Mandatory)] [object[]] $Files, [Parameter(Mandatory)] [string] $PathProperty)
    $paths = [string[]]@($Files | ForEach-Object { [string]$_.$PathProperty })
    [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
    $byPath = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $Files) { $byPath[[string]$file.$PathProperty] = $file }
    $sorted = [System.Collections.Generic.List[object]]::new()
    foreach ($path in $paths) { $sorted.Add($byPath[$path]) }
    return $sorted.ToArray()
}

function Read-ZipEntryBytes {
    param([Parameter(Mandatory)] [System.IO.Compression.ZipArchiveEntry] $Entry)
    $source = $Entry.Open()
    $memory = [System.IO.MemoryStream]::new()
    try { $source.CopyTo($memory); return ,$memory.ToArray() }
    finally { $source.Dispose(); $memory.Dispose() }
}

function Write-DeterministicZip {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [object[]] $Files, [Parameter(Mandatory)] [string] $PathProperty)
    $names = [string[]]@($Files | ForEach-Object { [string]$_.$PathProperty })
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
    $byName = @{}
    foreach ($file in $Files) { $byName[[string]$file.$PathProperty] = $file }
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in $names) {
                $entry = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = [System.DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [System.TimeSpan]::Zero)
                $destination = $entry.Open()
                try { $bytes = [byte[]]$byName[$name].bytes; $destination.Write($bytes, 0, $bytes.Length) }
                finally { $destination.Dispose() }
            }
        }
        finally { $zip.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Get-CodeloadSkillFiles {
    param([Parameter(Mandatory)] [string] $ArchivePath, [Parameter(Mandatory)] [string] $RepositoryName, [Parameter(Mandatory)] [string] $Commit, [Parameter(Mandatory)] [string[]] $SkillIds)
    $rootPrefix = "$RepositoryName-$Commit/"
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    $filesBySkill = @{}
    foreach ($skillId in $SkillIds) { $filesBySkill[$skillId] = [System.Collections.Generic.List[object]]::new() }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $filePaths = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($entry in $zip.Entries) {
            $name = [string]$entry.FullName
            if ($name -cne $rootPrefix -and -not $name.StartsWith($rootPrefix, [System.StringComparison]::Ordinal)) {
                throw "Source archive entry is outside its pinned root: $name"
            }
            $relative = if ($name.StartsWith($rootPrefix, [System.StringComparison]::Ordinal)) { $name.Substring($rootPrefix.Length) } else { '' }
            if (-not $relative) { continue }
            $isDirectory = $relative.EndsWith('/')
            $portablePath = if ($isDirectory) { $relative.Substring(0, $relative.Length - 1) } else { $relative }
            Assert-SafePortablePath -Value $portablePath -Context 'Source archive path'
            if (-not $seen.Add($portablePath)) { throw "Source archive contains a duplicate or case-colliding path: $portablePath" }
            $mode = ([int]$entry.ExternalAttributes -shr 16) -band 0xF000
            if ($mode -eq 0xA000) { throw "Source archive contains a symbolic link: $portablePath" }
            if ($isDirectory) { continue }
            $filePaths.Add($portablePath)
            foreach ($skillId in $SkillIds) {
                $prefix = "skills/$skillId/"
                if (-not $portablePath.StartsWith($prefix, [System.StringComparison]::Ordinal)) { continue }
                $filePath = $portablePath.Substring($prefix.Length)
                Assert-SafePortablePath -Value $filePath -Context 'Skill package path'
                $bytes = Read-ZipEntryBytes -Entry $entry
                $filesBySkill[$skillId].Add([pscustomobject]@{
                    path = $filePath
                    repositoryPath = "$prefix$filePath"
                    bytes = $bytes
                    byteLength = [long]$bytes.Length
                    sha256 = Get-Sha256Bytes $bytes
                })
            }
        }
    }
    finally { $zip.Dispose() }

    $fileList = @($filePaths.ToArray())
    for ($index = 0; $index -lt $fileList.Count; $index++) {
        for ($otherIndex = 0; $otherIndex -lt $fileList.Count; $otherIndex++) {
            if ($index -eq $otherIndex) { continue }
            $filePath = [string]$fileList[$index]
            $otherPath = [string]$fileList[$otherIndex]
            if ($filePath.Length -lt $otherPath.Length -and $otherPath.StartsWith("$filePath/", [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Source archive file conflicts with a child path: $filePath"
            }
        }
    }

    foreach ($skillId in $SkillIds) {
        $files = @($filesBySkill[$skillId].ToArray())
        if ($files.Count -eq 0) { throw "Pinned source archive does not contain selected Skill '$skillId'." }
        if (@($files | Where-Object { $_.path -ceq 'SKILL.md' }).Count -ne 1) { throw "Selected Skill '$skillId' must contain exactly one SKILL.md." }
        $filesBySkill[$skillId] = @(Sort-FilesByOrdinalPath -Files $files -PathProperty 'path')
    }
    return $filesBySkill
}

function Read-InstalledFileBytes {
    param([Parameter(Mandatory)] [string] $Path)
    return ,[System.IO.File]::ReadAllBytes($Path)
}

function Invoke-LocalLoaderReadback {
    param([Parameter(Mandatory)] [string] $UploadPath, [Parameter(Mandatory)] [string] $InstallRoot, [Parameter(Mandatory)] [string] $SkillId)
    if (Test-Path -LiteralPath $InstallRoot) { throw 'Local loader install root already exists; refusing to merge existing data.' }
    $null = New-Item -ItemType Directory -Path $InstallRoot
    $installFullPath = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd([char[]]@('\', '/'))
    $installPrefix = $installFullPath + [System.IO.Path]::DirectorySeparatorChar
    $zip = [System.IO.Compression.ZipFile]::OpenRead($UploadPath)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $expectedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    try {
        foreach ($entry in $zip.Entries) {
            $relative = [string]$entry.FullName
            Assert-SafePortablePath -Value $relative -Context 'Upload artifact path'
            if (-not $seen.Add($relative)) { throw "Upload artifact contains a duplicate or case-colliding path: $relative" }
            if (-not $expectedPaths.Add($relative)) { throw "Upload artifact contains a duplicate path: $relative" }
            $mode = ([int]$entry.ExternalAttributes -shr 16) -band 0xF000
            if ($mode -eq 0xA000) { throw "Upload artifact contains a symbolic link: $relative" }
            $bytes = Read-ZipEntryBytes -Entry $entry
            $destination = [System.IO.Path]::GetFullPath((Join-Path $InstallRoot ($relative.Replace('/', [System.IO.Path]::DirectorySeparatorChar))))
            if (-not $destination.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { throw "Upload path escapes local loader root: $relative" }
            $parent = Split-Path -Parent $destination
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { $null = New-Item -ItemType Directory -Path $parent }
            $fileStream = [System.IO.File]::Open($destination, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try { $fileStream.Write($bytes, 0, $bytes.Length) }
            finally { $fileStream.Dispose() }
        }
    }
    finally { $zip.Dispose() }

    $allItems = @(Get-ChildItem -LiteralPath $InstallRoot -File -Recurse -Force) + @(Get-ChildItem -LiteralPath $InstallRoot -Directory -Recurse -Force)
    foreach ($item in $allItems) {
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Local loader install contains a reparse point.' }
    }
    $diskFiles = @(Get-ChildItem -LiteralPath $InstallRoot -File -Recurse -Force)
    $actualPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $actualNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($diskFile in $diskFiles) {
        $relative = [System.IO.Path]::GetRelativePath($InstallRoot, $diskFile.FullName).Replace('\', '/')
        Assert-SafePortablePath -Value $relative -Context 'Installed loader path'
        if (-not $expectedPaths.Contains($relative)) { throw "Local loader installed an unexpected or normalized path: $relative" }
        if (-not $actualNames.Add($relative) -or -not $actualPaths.Add($relative)) { throw "Local loader installed a duplicate or case-colliding path: $relative" }
        $bytes = Read-InstalledFileBytes -Path $diskFile.FullName
        $files.Add([pscustomobject]@{ path = $relative; readbackPath = "$SkillId/$relative"; bytes = $bytes; byteLength = [long]$bytes.Length; sha256 = Get-Sha256Bytes $bytes })
    }
    if ($actualPaths.Count -ne $expectedPaths.Count) { throw 'Local loader installed file set differs from the upload artifact.' }
    foreach ($expectedPath in $expectedPaths) {
        if (-not $actualPaths.Contains($expectedPath)) { throw "Local loader omitted an uploaded path: $expectedPath" }
    }
    if ($files.Count -eq 0 -or @($files | Where-Object { $_.path -ceq 'SKILL.md' }).Count -ne 1) { throw 'Local loader readback must contain exactly one SKILL.md.' }
    return @(Sort-FilesByOrdinalPath -Files $files.ToArray() -PathProperty 'path')
}

function Remove-OwnedStage {
    param([string] $StagePath, [string] $OutputParent, [string] $OutputLeaf)
    if (-not (Test-Path -LiteralPath $StagePath -PathType Container)) { return }
    $parent = [System.IO.Path]::GetFullPath($OutputParent).TrimEnd([char[]]@('\', '/'))
    $stage = [System.IO.Path]::GetFullPath($StagePath)
    $prefix = $parent + [System.IO.Path]::DirectorySeparatorChar
    if (-not $stage.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or -not ([System.IO.Path]::GetFileName($stage)).StartsWith(".$OutputLeaf.", [System.StringComparison]::Ordinal)) {
        throw 'Refusing to remove a staging path outside this invocation.'
    }
    [System.IO.Directory]::Delete($stage, $true)
}

function Write-JsonFile {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [object] $Value)
    $json = ($Value | ConvertTo-Json -Depth 40) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
}

$selectionFullPath = [System.IO.Path]::GetFullPath($SelectionPath)
$contractFullPath = [System.IO.Path]::GetFullPath($ProjectionContractPath)
$centralFullPath = [System.IO.Path]::GetFullPath($CentralRepositoryPath)
$archiveFullPath = [System.IO.Path]::GetFullPath($SourceArchivePath)
if (-not (Test-Path -LiteralPath $selectionFullPath -PathType Leaf)) { throw 'Group selection file is missing.' }
if (-not (Test-Path -LiteralPath $contractFullPath -PathType Leaf)) { throw 'Local projection contract file is missing.' }
if (-not (Test-Path -LiteralPath $centralFullPath -PathType Container)) { throw 'Central repository path is missing.' }
if (-not (Test-Path -LiteralPath $archiveFullPath -PathType Leaf)) { throw 'Pinned source codeload archive is missing.' }

$selection = Read-JsonBytes -Bytes ([System.IO.File]::ReadAllBytes($selectionFullPath)) -Context 'Group selection'
$contract = Read-JsonBytes -Bytes ([System.IO.File]::ReadAllBytes($contractFullPath)) -Context 'Local projection contract'
Assert-Properties -Document $selection -Allowed @('schemaVersion','consumerId','source','allowlistedSkills','authority','packageOwnership') -Context 'Group selection'
Assert-Properties -Document $contract -Allowed @('schemaVersion','host','skillIds','historyAuthority','sourceAuthority','upload','projection','loader','readback') -Context 'Local projection contract'
Assert-RequiredProperties -Document $selection -Required @('schemaVersion','consumerId','source','allowlistedSkills','authority','packageOwnership') -Context 'Group selection'
Assert-RequiredProperties -Document $contract -Required @('schemaVersion','host','skillIds','historyAuthority','sourceAuthority','upload','projection','loader','readback') -Context 'Local projection contract'
if ([int]$selection.schemaVersion -ne 1 -or [int]$contract.schemaVersion -ne 1) { throw 'Unsupported group selection or projection contract schema; expected schemaVersion 1.' }
if ([string]$selection.consumerId -cne 'chatgpt-web-general' -or [string]$contract.host -cne 'chatgpt-web-work') { throw 'Group selection or local projection contract targets a different consumer or host.' }
if ([string]$contract.historyAuthority -cne 'git-commit-and-central-lock' -or [string]$contract.sourceAuthority -cne 'central-lock-only') { throw 'Unsupported history or source authority in local projection contract.' }

$requiredContractFields = @(
    [pscustomobject]@{ document = $contract.upload; allowed = @('root','inventoryPathBasis'); required = @('root','inventoryPathBasis'); name = 'Contract upload' },
    [pscustomobject]@{ document = $contract.projection; allowed = @('rootPattern','inventoryPathBasis'); required = @('rootPattern','inventoryPathBasis'); name = 'Contract projection' },
    [pscustomobject]@{ document = $contract.loader; allowed = @('kind','existingOutput'); required = @('kind','existingOutput'); name = 'Contract loader' },
    [pscustomobject]@{ document = $contract.readback; allowed = @('rootPattern','inventoryPathBasis','source'); required = @('rootPattern','inventoryPathBasis','source'); name = 'Contract readback' }
)
foreach ($item in $requiredContractFields) {
    if ($item.document -isnot [System.Collections.IDictionary]) { throw "$($item.name) must be an object." }
    Assert-Properties -Document $item.document -Allowed $item.allowed -Context $item.name
    Assert-RequiredProperties -Document $item.document -Required $item.required -Context $item.name
}
if ([string]$contract.upload.root -cne '' -or [string]$contract.upload.inventoryPathBasis -cne 'skill-relative-path' -or
    [string]$contract.projection.rootPattern -cne '<skill-id>' -or [string]$contract.projection.inventoryPathBasis -cne 'skill-relative-path' -or
    [string]$contract.loader.kind -cne 'local-filesystem-roundtrip' -or [string]$contract.loader.existingOutput -cne 'refuse' -or
    [string]$contract.readback.rootPattern -cne '<skill-id>' -or [string]$contract.readback.inventoryPathBasis -cne 'skill-relative-path' -or
    [string]$contract.readback.source -cne 'installed-filesystem') {
    throw 'Local projection contract does not match the supported General local package and readback semantics.'
}

$expectedSkillIds = @('plan-production-change','verify-data-access-performance','investigate-datadog-logs','manage-notion-ai-memory')
$selectionSkillIds = @($selection.allowlistedSkills | ForEach-Object { [string]$_ })
$contractSkillIds = @($contract.skillIds | ForEach-Object { [string]$_ })
if ($selectionSkillIds.Count -ne 4 -or $contractSkillIds.Count -ne 4) { throw 'General group selection and contract must each contain exactly four Skills.' }
foreach ($skillId in $selectionSkillIds + $contractSkillIds) { Assert-StableSkillId -Value $skillId -Context 'Allowlisted Skill ID' }
$expectedSkillIdsSorted = [string[]]@($expectedSkillIds | Sort-Object -CaseSensitive)
if ((@($selectionSkillIds | Sort-Object -CaseSensitive) -join '|') -cne ($expectedSkillIdsSorted -join '|')) { throw 'Group selection does not match the fixed General Skill allowlist.' }
if ((@($contractSkillIds | Sort-Object -CaseSensitive) -join '|') -cne ($expectedSkillIdsSorted -join '|')) { throw 'Local projection contract does not match the fixed General Skill allowlist.' }
if (@($selectionSkillIds | Select-Object -Unique).Count -ne 4 -or @($contractSkillIds | Select-Object -Unique).Count -ne 4) { throw 'Group selection or projection contract contains duplicate Skill IDs.' }

foreach ($field in @(
    [pscustomobject]@{ document = $selection.source; required = @('id','repository'); allowed = @('id','repository'); context = 'Group source' },
    [pscustomobject]@{ document = $selection.authority; required = @('repository','commit','catalogPath','sourcePinsPath','lockPath'); allowed = @('repository','commit','catalogPath','sourcePinsPath','lockPath'); context = 'Group authority' },
    [pscustomobject]@{ document = $selection.packageOwnership; required = @('sourcePathPattern','consumerMayCopySkillPackage','sourceRevisionResolution'); allowed = @('sourcePathPattern','consumerMayCopySkillPackage','sourceRevisionResolution'); context = 'Package ownership' }
)) {
    if ($field.document -isnot [System.Collections.IDictionary]) { throw "$($field.context) must be an object." }
    Assert-Properties -Document $field.document -Allowed $field.allowed -Context $field.context
    Assert-RequiredProperties -Document $field.document -Required $field.required -Context $field.context
}
if ([string]$selection.source.id -cne 'general' -or
    [string]$selection.packageOwnership.sourcePathPattern -cne 'skills/<skill-id>' -or
    [bool]$selection.packageOwnership.consumerMayCopySkillPackage -or
    [string]$selection.packageOwnership.sourceRevisionResolution -cne 'central-lock-only') {
    throw 'Group selection source or package ownership contract is unsupported.'
}
Assert-FullCommit -Value $selection.authority.commit -Context 'Selected central authority commit'
foreach ($path in @($selection.authority.catalogPath, $selection.authority.sourcePinsPath, $selection.authority.lockPath)) {
    Assert-SafePortablePath -Value ([string]$path) -Context 'Central authority path'
}
if ([string]$selection.authority.catalogPath -cne 'catalog/skills-catalog.json' -or
    [string]$selection.authority.sourcePinsPath -cne 'catalog/skills-catalog.sources.json' -or
    [string]$selection.authority.lockPath -cne 'catalog/skills-catalog-lock.json') {
    throw 'Group selection central authority paths are unsupported.'
}

$selectionCentralUrl = Normalize-GitHubRepositoryUrl -Value $selection.authority.repository -Context 'Selected central authority repository'
$origin = Invoke-GitText -RepositoryPath $centralFullPath -Arguments @('remote', 'get-url', 'origin')
$originUrl = Normalize-GitHubRepositoryUrl -Value $origin -Context 'Central repository origin' -AllowGitSsh
if ($originUrl.normalized -cne $selectionCentralUrl.normalized) { throw 'The central repository origin does not match the selected authority.' }
$null = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('cat-file', '-e', "$($selection.authority.commit)^{commit}")
$catalogBytes = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('show', "$($selection.authority.commit):$($selection.authority.catalogPath)")
$pinsBytes = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('show', "$($selection.authority.commit):$($selection.authority.sourcePinsPath)")
$lockBytes = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('show', "$($selection.authority.commit):$($selection.authority.lockPath)")
$catalog = Read-JsonBytes -Bytes $catalogBytes -Context 'Central Catalog'
$pins = Read-JsonBytes -Bytes $pinsBytes -Context 'Central source pins'
$lock = Read-JsonBytes -Bytes $lockBytes -Context 'Central Lock'
Assert-RequiredProperties -Document $catalog -Required @('schemaVersion','catalogId','sources','skills') -Context 'Central Catalog'
Assert-RequiredProperties -Document $pins -Required @('schemaVersion','catalogId','sources') -Context 'Central source pins'
Assert-RequiredProperties -Document $lock -Required @('schemaVersion','catalogId','catalogSha256','sources','skills') -Context 'Central Lock'
if ([int]$catalog.schemaVersion -ne 2 -or [int]$lock.schemaVersion -ne 2) { throw 'Unsupported central Catalog or Lock schema; expected schemaVersion 2.' }
if ([int]$pins.schemaVersion -ne 1) { throw 'Unsupported central source pins schema; expected schemaVersion 1.' }
if ([string]$catalog.catalogId -cne [string]$lock.catalogId -or [string]$catalog.catalogId -cne [string]$pins.catalogId) { throw 'Central Catalog, source pins, and Lock catalogId values differ.' }
Assert-Sha256 -Value $lock.catalogSha256 -Context 'Central Lock catalogSha256'
$actualCatalogHash = Get-Sha256Bytes $catalogBytes
if ($actualCatalogHash -cne [string]$lock.catalogSha256) { throw "Central Catalog raw hash does not match the Lock (expected $($lock.catalogSha256), actual $actualCatalogHash)." }
Assert-UniqueIds -Records @($catalog.sources) -Context 'Central Catalog sources'
Assert-UniqueIds -Records @($catalog.skills) -Context 'Central Catalog Skills'
Assert-UniqueIds -Records @($pins.sources) -Context 'Central source pins'
Assert-UniqueIds -Records @($lock.sources) -Context 'Central Lock sources'
Assert-UniqueIds -Records @($lock.skills) -Context 'Central Lock Skills'

$sourceId = [string]$selection.source.id
$catalogSource = Get-UniqueRecord -Records @($catalog.sources) -Id $sourceId -Context 'Central Catalog source'
$sourcePin = Get-UniqueRecord -Records @($pins.sources) -Id $sourceId -Context 'Central source pin'
$sourceLock = Get-UniqueRecord -Records @($lock.sources) -Id $sourceId -Context 'Central Lock source'
if ([string]$catalogSource.repository -cne [string]$selection.source.repository -or [string]$sourceLock.repository -cne [string]$catalogSource.repository) { throw 'Selected source repository does not match central Catalog and Lock.' }
$sourceUrl = Normalize-GitHubRepositoryUrl -Value $catalogSource.repository -Context 'Selected source repository'
if ((Normalize-GitHubRepositoryUrl -Value $sourceLock.repository -Context 'Central Lock source repository').normalized -cne $sourceUrl.normalized) { throw 'Central Lock resolved a different source repository.' }
Assert-FullCommit -Value $sourcePin.resolvedCommit -Context 'Central source pin'
Assert-FullCommit -Value $sourceLock.resolvedCommit -Context 'Central Lock source'
if ([string]$sourcePin.resolvedCommit -cne [string]$sourceLock.resolvedCommit -or [string]$sourcePin.resolvedVersion -cne [string]$sourceLock.resolvedVersion) { throw 'Central source pin and Lock revision values differ.' }
if ([string]::IsNullOrWhiteSpace([string]$sourceLock.resolvedVersion)) { throw 'Central Lock source resolvedVersion is required.' }
Assert-Sha256 -Value $sourceLock.archiveSha256 -Context 'Central Lock source archive hash'

$skillDetails = [System.Collections.Generic.List[object]]::new()
foreach ($skillId in $expectedSkillIds) {
    $catalogSkill = Get-UniqueRecord -Records @($catalog.skills) -Id $skillId -Context 'Central Catalog Skill'
    $lockSkill = Get-UniqueRecord -Records @($lock.skills) -Id $skillId -Context 'Central Lock Skill'
    if ([string]$catalogSkill.source.sourceId -cne $sourceId -or [string]$lockSkill.sourceId -cne $sourceId) { throw "Selected Skill '$skillId' resolves to a different source ID." }
    $catalogPath = Get-OptionalMapValue -Map $catalogSkill.source -Name 'sourcePath'
    if (-not $catalogPath) { $catalogPath = Get-OptionalMapValue -Map $catalogSkill.source -Name 'path' }
    $catalogTarget = Get-OptionalMapValue -Map $catalogSkill.source -Name 'targetPath'
    if ([string]$catalogPath -and [string]$catalogPath -cne [string]$lockSkill.sourcePath) { throw "Selected Skill '$skillId' source paths differ between Catalog and Lock." }
    if ([string]$catalogTarget -and [string]$catalogTarget -cne [string]$lockSkill.targetPath) { throw "Selected Skill '$skillId' target paths differ between Catalog and Lock." }
    $sourcePath = [string]$lockSkill.sourcePath
    Assert-SafePortablePath -Value $sourcePath -Context 'Central Lock Skill source path'
    if ($sourcePath -cne "skills/$skillId" -or [string]$lockSkill.targetPath -cne ".agents/skills/$skillId") { throw "Selected Skill '$skillId' does not use the canonical source and consumer paths." }
    Assert-Sha256 -Value $lockSkill.contentSha256 -Context "Central Lock Skill '$skillId' content hash"
    $dependencies = @($catalogSkill.dependencies)
    if ($dependencies.Count -gt 0) { throw "Selected Skill '$skillId' has dependencies outside this fixed General group contract." }
    $skillDetails.Add([pscustomobject]@{ id = $skillId; sourcePath = $sourcePath; contentSha256 = [string]$lockSkill.contentSha256 })
}

$outputFullPath = [System.IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $outputFullPath) { throw 'Output directory already exists; refusing to overwrite existing or private data.' }
$outputParent = Split-Path -Parent $outputFullPath
$outputLeaf = Split-Path -Leaf $outputFullPath
if ([string]::IsNullOrWhiteSpace($outputParent) -or [string]::IsNullOrWhiteSpace($outputLeaf)) { throw 'Output directory must have a parent and a final directory name.' }
$null = New-Item -ItemType Directory -Path $outputParent -Force
$stagePath = Join-Path $outputParent (".$outputLeaf." + [guid]::NewGuid().ToString('N') + '.partial')
$null = New-Item -ItemType Directory -Path $stagePath

try {
    $archiveHash = Get-Sha256File -Path $archiveFullPath
    if ($archiveHash -cne [string]$sourceLock.archiveSha256) { throw 'Pinned source archive hash does not match the central Lock.' }
    $sourceCommit = [string]$sourceLock.resolvedCommit
    $sourceUrlParts = Normalize-GitHubRepositoryUrl -Value $sourceLock.repository -Context 'Central Lock source repository'
    $archiveUrl = "https://codeload.github.com/$($sourceUrlParts.owner)/$($sourceUrlParts.name)/zip/$sourceCommit"
    $sourceFilesBySkill = Get-CodeloadSkillFiles -ArchivePath $archiveFullPath -RepositoryName $sourceUrlParts.name -Commit $sourceCommit -SkillIds $expectedSkillIds

    $allProjectionInventory = [System.Collections.Generic.List[object]]::new()
    $allReadbackInventory = [System.Collections.Generic.List[object]]::new()
    $selectedSkillManifests = [System.Collections.Generic.List[object]]::new()
    $outputSkillSummaries = [System.Collections.Generic.List[object]]::new()
    $centralAuthorityRecord = [ordered]@{
        repository = [string]$selection.authority.repository
        commit = [string]$selection.authority.commit
        catalogId = [string]$catalog.catalogId
        catalogSha256 = Get-Sha256Bytes $catalogBytes
        sourcePinsSha256 = Get-Sha256Bytes $pinsBytes
        lockSha256 = Get-Sha256Bytes $lockBytes
    }
    foreach ($skill in $skillDetails) {
        $skillId = [string]$skill.id
        $sourceFiles = @($sourceFilesBySkill[$skillId])
        $sourceInventory = @($sourceFiles | ForEach-Object { [ordered]@{ path = [string]$_.repositoryPath; bytes = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
        $sourceContentHash = Get-InventoryHash -Files $sourceInventory -PathProperty 'path'
        if ($sourceContentHash -cne [string]$skill.contentSha256) { throw "Pinned source content hash for '$skillId' does not match the central Lock." }

        $skillOutputPath = Join-Path $stagePath $skillId
        $null = New-Item -ItemType Directory -Path $skillOutputPath
        $uploadFiles = @($sourceFiles | ForEach-Object { [pscustomobject]@{ path = [string]$_.path; bytes = [byte[]]$_.bytes; byteLength = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
        $uploadPath = Join-Path $skillOutputPath 'upload.zip'
        Write-DeterministicZip -Path $uploadPath -Files $uploadFiles -PathProperty 'path'

        $projectionInventory = @($sourceFiles | ForEach-Object { [ordered]@{ path = "$skillId/$($_.path)"; bytes = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
        $projectionHash = Get-InventoryHash -Files $projectionInventory -PathProperty 'path'
        $installRoot = Join-Path $stagePath ('.loader-' + $skillId)
        $readbackFiles = @(Invoke-LocalLoaderReadback -UploadPath $uploadPath -InstallRoot $installRoot -SkillId $skillId)
        $sourceByPath = @{}
        foreach ($file in $sourceFiles) { $sourceByPath[[string]$file.path] = $file }
        if ($readbackFiles.Count -ne $sourceFiles.Count) { throw "Local loader readback for '$skillId' has a different file count from the source." }
        foreach ($file in $readbackFiles) {
            $sourceFile = $sourceByPath[[string]$file.path]
            if ($null -eq $sourceFile -or [long]$file.byteLength -ne [long]$sourceFile.byteLength -or [string]$file.sha256 -cne [string]$sourceFile.sha256) {
                throw "Local loader readback content for '$skillId' differs from the source package: $($file.path)"
            }
        }
        $readbackInventory = @($readbackFiles | ForEach-Object { [ordered]@{ path = [string]$_.readbackPath; bytes = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
        $readbackHash = Get-InventoryHash -Files $readbackInventory -PathProperty 'path'
        if ($projectionHash -cne $readbackHash) { throw "Projection and local loader readback inventory hashes differ for '$skillId'." }
        $readbackPath = Join-Path $skillOutputPath 'readback.zip'
        $readbackZipFiles = @($readbackFiles | ForEach-Object { [pscustomobject]@{ path = [string]$_.readbackPath; bytes = [byte[]]$_.bytes; byteLength = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
        Write-DeterministicZip -Path $readbackPath -Files $readbackZipFiles -PathProperty 'path'
        [System.IO.Directory]::Delete($installRoot, $true)

        $manifest = [ordered]@{
            schemaVersion = 1
            consumerId = [string]$selection.consumerId
            skillId = $skillId
            centralAuthority = $centralAuthorityRecord
            source = [ordered]@{
                id = $sourceId
                repository = [string]$sourceLock.repository
                commit = $sourceCommit
                version = [string]$sourceLock.resolvedVersion
                path = [string]$skill.sourcePath
                archiveUrl = $archiveUrl
                archiveSha256 = $archiveHash
                contentSha256 = $sourceContentHash
                inventory = $sourceInventory
            }
            projection = [ordered]@{
                contractPath = 'catalog/local-projection-contract.json'
                contractSha256 = Get-Sha256File -Path $contractFullPath
                host = [string]$contract.host
                root = $skillId
                uploadRoot = [string]$contract.upload.root
                inventorySha256 = $projectionHash
                sourceContentSha256 = $sourceContentHash
                inventory = $projectionInventory
                uploadArtifact = "$skillId/upload.zip"
                uploadArtifactSha256 = Get-Sha256File -Path $uploadPath
            }
            loaderReadback = [ordered]@{
                kind = [string]$contract.loader.kind
                status = 'passed'
                readbackRoot = "$skillId/"
                inventorySha256 = $readbackHash
                inventory = $readbackInventory
                artifact = "$skillId/readback.zip"
                artifactSha256 = Get-Sha256File -Path $readbackPath
                source = [string]$contract.readback.source
            }
            liveWebUploadExportVerified = $false
            outputPolicy = [ordered]@{ existingDirectory = 'refused'; failure = 'no-final-output'; successfulInstallRoot = 'temporary-and-removed' }
        }
        $manifestPath = Join-Path $skillOutputPath 'package-manifest.json'
        Write-JsonFile -Path $manifestPath -Value $manifest
        $selectedSkillManifests.Add($manifest)
        $outputSkillSummaries.Add([ordered]@{
            skillId = $skillId
            sourceCommit = $sourceCommit
            sourceContentSha256 = $sourceContentHash
            uploadArtifact = "$skillId/upload.zip"
            uploadArtifactSha256 = Get-Sha256File -Path $uploadPath
            projectionInventorySha256 = $projectionHash
            readbackArtifact = "$skillId/readback.zip"
            readbackArtifactSha256 = Get-Sha256File -Path $readbackPath
            readbackInventorySha256 = $readbackHash
            manifest = "$skillId/package-manifest.json"
        })
        foreach ($entry in $projectionInventory) { $allProjectionInventory.Add($entry) }
        foreach ($entry in $readbackInventory) { $allReadbackInventory.Add($entry) }
    }

    $groupProjectionHash = Get-InventoryHash -Files @($allProjectionInventory.ToArray()) -PathProperty 'path'
    $groupReadbackHash = Get-InventoryHash -Files @($allReadbackInventory.ToArray()) -PathProperty 'path'
    if ($groupProjectionHash -cne $groupReadbackHash) { throw 'Group projection and local filesystem readback inventories differ.' }
    $groupManifest = [ordered]@{
        schemaVersion = 1
        consumerId = [string]$selection.consumerId
        host = [string]$contract.host
        allowlistedSkills = $expectedSkillIds
        centralAuthority = $centralAuthorityRecord
        source = [ordered]@{
            id = $sourceId
            repository = [string]$sourceLock.repository
            commit = $sourceCommit
            version = [string]$sourceLock.resolvedVersion
            archiveUrl = $archiveUrl
            archiveSha256 = $archiveHash
        }
        projection = [ordered]@{
            contractPath = 'catalog/local-projection-contract.json'
            contractSha256 = Get-Sha256File -Path $contractFullPath
            rootPattern = [string]$contract.projection.rootPattern
            inventorySha256 = $groupProjectionHash
            inventory = @($allProjectionInventory.ToArray())
        }
        loaderReadback = [ordered]@{
            kind = [string]$contract.loader.kind
            status = 'passed'
            rootPattern = [string]$contract.readback.rootPattern
            source = [string]$contract.readback.source
            inventorySha256 = $groupReadbackHash
            inventory = @($allReadbackInventory.ToArray())
        }
        selectedSkills = @($outputSkillSummaries.ToArray())
        liveWebUploadExportVerified = $false
        outputPolicy = [ordered]@{ existingDirectory = 'refused'; failure = 'no-final-output'; successfulInstallRoot = 'temporary-and-removed' }
    }
    Write-JsonFile -Path (Join-Path $stagePath 'group-manifest.json') -Value $groupManifest
    if (Test-Path -LiteralPath $outputFullPath) { throw 'Output directory appeared during packaging; refusing to overwrite it.' }
    [System.IO.Directory]::Move($stagePath, $outputFullPath)
    Write-Output (($groupManifest | ConvertTo-Json -Depth 40) + [Environment]::NewLine)
}
finally {
    Remove-OwnedStage -StagePath $stagePath -OutputParent $outputParent -OutputLeaf $outputLeaf
}
