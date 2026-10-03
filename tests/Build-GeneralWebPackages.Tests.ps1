#requires -Version 7.4

BeforeAll {
    $script:BuilderPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\scripts\build-general-web-packages.ps1'))
    $script:PwshPath = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    Add-Type -AssemblyName System.IO.Compression

    function Get-TestSha256 {
        param([Parameter(Mandatory)] [byte[]] $Bytes)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
    }

    function Get-TestInventoryHash {
        param([Parameter(Mandatory)] [object[]] $Files, [Parameter(Mandatory)] [string] $PathProperty)
        $paths = [string[]]@($Files | ForEach-Object { [string]$_.$PathProperty })
        [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
        $byPath = @{}
        foreach ($file in $Files) { $byPath[[string]$file.$PathProperty] = [string]$file.sha256 }
        $lines = [System.Collections.Generic.List[string]]::new()
        foreach ($path in $paths) { $lines.Add($path + [char]9 + $byPath[$path] + [char]10) }
        return Get-TestSha256 ([System.Text.UTF8Encoding]::new($false).GetBytes([string]::Concat($lines.ToArray())))
    }

    function Write-TestJson {
        param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [object] $Value)
        $json = ($Value | ConvertTo-Json -Depth 30) + [Environment]::NewLine
        [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
    }

    function Invoke-TestGit {
        param([Parameter(Mandatory)] [string] $Repository, [Parameter(Mandatory)] [string[]] $Arguments)
        $git = Get-Command git -CommandType Application | Select-Object -First 1
        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $process.StartInfo.FileName = $git.Source
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        foreach ($argument in @('-c', "safe.directory=$Repository", '-C', $Repository) + $Arguments) {
            $process.StartInfo.ArgumentList.Add([string]$argument)
        }
        if (-not $process.Start()) { throw 'Could not start Git for the fixture.' }
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $stdout = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
        $process.Dispose()
        if ($exitCode -ne 0) { throw "Fixture Git failed: $($stderr.Trim())" }
        return [pscustomobject]@{ stdout = $stdout; stderr = $stderr; exitCode = $exitCode }
    }

    function New-TestZip {
        param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [object[]] $Entries)
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
            try {
                foreach ($item in $Entries) {
                    $entry = $zip.CreateEntry([string]$item.path)
                    if ($item.PSObject.Properties['symlink'] -and $item.symlink) { $entry.ExternalAttributes = -1610612736 }
                    $entryStream = $entry.Open()
                    try {
                        $bytes = [byte[]]$item.bytes
                        $entryStream.Write($bytes, 0, $bytes.Length)
                    }
                    finally { $entryStream.Dispose() }
                }
            }
            finally { $zip.Dispose() }
        }
        finally { $stream.Dispose() }
    }

    function Get-TestZipInventory {
        param([Parameter(Mandatory)] [string] $Path)
        $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
        $result = [System.Collections.Generic.List[object]]::new()
        try {
            foreach ($entry in $zip.Entries) {
                $input = $entry.Open()
                $memory = [System.IO.MemoryStream]::new()
                try { $input.CopyTo($memory); $bytes = $memory.ToArray() }
                finally { $input.Dispose(); $memory.Dispose() }
                $result.Add([pscustomobject]@{ path = [string]$entry.FullName; bytes = [long]$bytes.Length; sha256 = Get-TestSha256 $bytes; content = $bytes })
            }
        }
        finally { $zip.Dispose() }
        return @($result.ToArray() | Sort-Object -Property path -CaseSensitive)
    }

    function New-GeneralFixture {
        param(
            [switch] $StaleContentHash, [switch] $WrongArchiveHash, [switch] $WrongSource,
            [switch] $DuplicateSkillId, [switch] $MissingDependency, [switch] $MissingSelectedSkill,
            [switch] $MissingSkillMarkdown, [switch] $AddSymlink, [switch] $CaseCollidingArchivePath, [switch] $SshCentralOrigin,
            [switch] $WrongCentralOrigin, [switch] $UnknownSchema, [switch] $AddUnicodeOrderingEntries,
            [string[]] $ExtraArchivePaths = @(), [string[]] $DuplicateArchivePaths = @()
        )
        $root = Join-Path $TestDrive ("general-" + [guid]::NewGuid().ToString('N'))
        $central = Join-Path $root 'central'
        $consumer = Join-Path $root 'consumer'
        $catalogDirectory = Join-Path $central 'catalog'
        $null = New-Item -ItemType Directory -Path $catalogDirectory -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $consumer 'catalog') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $consumer 'scripts') -Force

        $sourceId = 'general'
        $sourceRepository = 'https://github.com/example-org/skill-general.git'
        $centralRepository = 'https://github.com/example-org/ai-instructions.git'
        $sourceCommit = '1111111111111111111111111111111111111111'
        $sourceVersion = 'main@11111111'
        $skillIds = @('plan-production-change', 'verify-data-access-performance', 'investigate-datadog-logs', 'manage-notion-ai-memory')
        $repositoryName = 'skill-general'
        $rootPrefix = "$repositoryName-$sourceCommit/"
        $archiveEntries = [System.Collections.Generic.List[object]]::new()
        $archiveEntries.Add([pscustomobject]@{ path = $rootPrefix; bytes = [byte[]]@() })
        $archiveEntries.Add([pscustomobject]@{ path = ($rootPrefix + 'skills/'); bytes = [byte[]]@() })
        $skillRecords = [System.Collections.Generic.List[object]]::new()

        foreach ($skillId in $skillIds) {
            $files = [System.Collections.Generic.List[object]]::new()
            $skillDirectory = $rootPrefix + "skills/$skillId/"
            $archiveEntries.Add([pscustomobject]@{ path = $skillDirectory; bytes = [byte[]]@() })
            $relativeFiles = @(
                [pscustomobject]@{ path = 'SKILL.md'; content = "Fixture Skill $skillId" },
                [pscustomobject]@{ path = 'agents/openai.yaml'; content = "interface: $skillId" },
                [pscustomobject]@{ path = 'assets/icon.svg'; content = "<svg>$skillId</svg>" }
            )
            if ($AddUnicodeOrderingEntries -and $skillId -ceq $skillIds[0]) {
                $relativeFiles += @(
                    [pscustomobject]@{ path = 'assets/zeta.txt'; content = 'ordinal zeta' },
                    [pscustomobject]@{ path = 'assets/äther.txt'; content = 'ordinal a-umlaut' }
                )
            }
            foreach ($file in $relativeFiles) {
                if ($MissingSkillMarkdown -and $skillId -ceq $skillIds[0] -and $file.path -ceq 'SKILL.md') { continue }
                $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes([string]$file.content)
                $archiveEntries.Add([pscustomobject]@{ path = "$skillDirectory$($file.path)"; bytes = $bytes })
                $files.Add([pscustomobject]@{ path = "skills/$skillId/$($file.path)"; bytes = [long]$bytes.Length; sha256 = Get-TestSha256 $bytes })
            }
            $skillRecords.Add([pscustomobject]@{
                id = $skillId
                sourcePath = "skills/$skillId"
                contentSha256 = Get-TestInventoryHash -Files @($files.ToArray()) -PathProperty 'path'
            })
        }

        foreach ($extraPath in $ExtraArchivePaths) {
            $unsafeName = $rootPrefix + 'skills/' + $skillIds[0] + '/' + $extraPath
            $archiveEntries.Add([pscustomobject]@{ path = $unsafeName; bytes = [System.Text.UTF8Encoding]::new($false).GetBytes('unsafe') })
        }
        foreach ($duplicatePath in $DuplicateArchivePaths) {
            $duplicateName = $rootPrefix + 'skills/' + $skillIds[0] + '/' + $duplicatePath
            $match = @($archiveEntries | Where-Object { [string]$_.path -ceq $duplicateName } | Select-Object -First 1)
            if ($match.Count -eq 0) { throw "Fixture duplicate entry not found: $duplicatePath" }
            $archiveEntries.Add([pscustomobject]@{ path = [string]$match[0].path; bytes = [byte[]]$match[0].bytes })
        }
        if ($CaseCollidingArchivePath) {
            $collisionName = $rootPrefix + 'skills/' + $skillIds[0] + '/skill.md'
            $archiveEntries.Add([pscustomobject]@{ path = $collisionName; bytes = [System.Text.Encoding]::UTF8.GetBytes('case collision') })
        }
        if ($AddSymlink) {
            $symlinkName = $rootPrefix + 'skills/' + $skillIds[0] + '/assets/link'
            $archiveEntries.Add([pscustomobject]@{ path = $symlinkName; bytes = [System.Text.Encoding]::UTF8.GetBytes('target'); symlink = $true })
        }

        $archivePath = Join-Path $root 'Skill-General.codeload.zip'
        New-TestZip -Path $archivePath -Entries @($archiveEntries.ToArray())
        $archiveHash = Get-TestSha256 ([System.IO.File]::ReadAllBytes($archivePath))

        $catalogSkills = [System.Collections.Generic.List[object]]::new()
        foreach ($skill in $skillRecords) {
            $catalogSkills.Add([ordered]@{
                id = [string]$skill.id
                source = [ordered]@{ sourceId = $sourceId; sourcePath = [string]$skill.sourcePath; targetPath = ".agents/skills/$($skill.id)" }
                dependencies = @()
            })
        }
        if ($DuplicateSkillId) { $catalogSkills.Add($catalogSkills[0]) }
        if ($MissingDependency) { $catalogSkills[0].dependencies = @([ordered]@{ skillId = 'missing-dependency'; type = 'hard' }) }
        if ($MissingSelectedSkill) { $catalogSkills.RemoveAt($catalogSkills.Count - 1) }

        $catalog = [ordered]@{
            schemaVersion = 2
            catalogId = 'fixture-catalog'
            sources = @([ordered]@{ id = $sourceId; repository = $(if ($WrongSource) { 'https://github.com/example-org/not-general.git' } else { $sourceRepository }) })
            skills = @($catalogSkills.ToArray())
        }
        if ($UnknownSchema) { $catalog.schemaVersion = 99 }
        $catalogPath = Join-Path $catalogDirectory 'skills-catalog.json'
        Write-TestJson -Path $catalogPath -Value $catalog
        $catalogBytes = [System.IO.File]::ReadAllBytes($catalogPath)
        $pins = [ordered]@{
            schemaVersion = 1
            catalogId = 'fixture-catalog'
            sources = @([ordered]@{
                id = $sourceId
                requestedRef = 'main'
                requestedRefType = 'branch'
                resolvedCommit = $sourceCommit
                resolvedVersion = $sourceVersion
            })
        }
        Write-TestJson -Path (Join-Path $catalogDirectory 'skills-catalog.sources.json') -Value $pins

        $lockSkills = [System.Collections.Generic.List[object]]::new()
        foreach ($skill in $skillRecords) {
            $contentHash = [string]$skill.contentSha256
            if ($StaleContentHash -and $skill.id -ceq $skillIds[0]) { $contentHash = '0' * 64 }
            $lockSkills.Add([ordered]@{
                id = [string]$skill.id
                sourceId = $sourceId
                sourcePath = [string]$skill.sourcePath
                targetPath = ".agents/skills/$($skill.id)"
                contentSha256 = $contentHash
            })
        }
        $lockArchiveHash = if ($WrongArchiveHash) { '0' * 64 } else { $archiveHash }
        $lock = [ordered]@{
            schemaVersion = 2
            catalogId = 'fixture-catalog'
            catalogSha256 = Get-TestSha256 $catalogBytes
            sources = @([ordered]@{
                id = $sourceId; repository = $sourceRepository; requestedRef = 'main'; requestedRefType = 'branch'
                resolvedCommit = $sourceCommit; resolvedVersion = $sourceVersion; archiveSha256 = $lockArchiveHash
            })
            skills = @($lockSkills.ToArray())
        }
        Write-TestJson -Path (Join-Path $catalogDirectory 'skills-catalog-lock.json') -Value $lock

        $selection = [ordered]@{
            schemaVersion = 1
            consumerId = 'chatgpt-web-general'
            source = [ordered]@{ id = $sourceId; repository = $sourceRepository }
            allowlistedSkills = $skillIds
            authority = [ordered]@{
                repository = $centralRepository; commit = ''; catalogPath = 'catalog/skills-catalog.json'
                sourcePinsPath = 'catalog/skills-catalog.sources.json'; lockPath = 'catalog/skills-catalog-lock.json'
            }
            packageOwnership = [ordered]@{ sourcePathPattern = 'skills/<skill-id>'; consumerMayCopySkillPackage = $false; sourceRevisionResolution = 'central-lock-only' }
        }
        $contract = [ordered]@{
            schemaVersion = 1
            host = 'chatgpt-web-work'
            skillIds = $skillIds
            historyAuthority = 'git-commit-and-central-lock'
            sourceAuthority = 'central-lock-only'
            upload = [ordered]@{ root = ''; inventoryPathBasis = 'skill-relative-path' }
            projection = [ordered]@{ rootPattern = '<skill-id>'; inventoryPathBasis = 'skill-relative-path' }
            loader = [ordered]@{ kind = 'local-filesystem-roundtrip'; existingOutput = 'refuse' }
            readback = [ordered]@{ rootPattern = '<skill-id>'; inventoryPathBasis = 'skill-relative-path'; source = 'installed-filesystem' }
        }
        Write-TestJson -Path (Join-Path $consumer 'catalog/group-selection.json') -Value $selection
        Write-TestJson -Path (Join-Path $consumer 'catalog/local-projection-contract.json') -Value $contract

        $null = Invoke-TestGit -Repository $central -Arguments @('init', '--quiet')
        $null = Invoke-TestGit -Repository $central -Arguments @('config', 'core.autocrlf', 'false')
        $null = Invoke-TestGit -Repository $central -Arguments @('config', 'user.name', 'General Fixture')
        $null = Invoke-TestGit -Repository $central -Arguments @('config', 'user.email', 'fixture@example.test')
        if ($SshCentralOrigin) {
            $null = Invoke-TestGit -Repository $central -Arguments @('remote', 'add', 'origin', 'git@github.com:example-org/ai-instructions.git')
        }
        elseif ($WrongCentralOrigin) {
            $null = Invoke-TestGit -Repository $central -Arguments @('remote', 'add', 'origin', 'git@github.com:other-org/wrong-repo.git')
        }
        else {
            $null = Invoke-TestGit -Repository $central -Arguments @('remote', 'add', 'origin', $centralRepository)
        }
        $null = Invoke-TestGit -Repository $central -Arguments @('add', 'catalog')
        $null = Invoke-TestGit -Repository $central -Arguments @('commit', '--quiet', '-m', 'fixture central Lock')
        $centralCommit = ([string](Invoke-TestGit -Repository $central -Arguments @('rev-parse', 'HEAD')).stdout).Trim()
        $selection.authority.commit = $centralCommit
        Write-TestJson -Path (Join-Path $consumer 'catalog/group-selection.json') -Value $selection

        return [pscustomobject]@{
            root = $root; consumer = $consumer; central = $central; archive = $archivePath
            centralCommit = $centralCommit; sourceCommit = $sourceCommit; sourceVersion = $sourceVersion
            sourceArchiveHash = $archiveHash; skillIds = $skillIds; skillRecords = @($skillRecords.ToArray())
        }
    }

    function Invoke-GeneralBuilder {
        param([Parameter(Mandatory)] [object] $Fixture, [Parameter(Mandatory)] [string] $OutputDirectory, [string] $CultureName)
        $builderPath = $script:BuilderPath
        if (-not (Test-Path -LiteralPath $script:BuilderPath -PathType Leaf)) {
            return [pscustomobject]@{ exitCode = 127; output = 'Builder entry point is not implemented yet.' }
        }
        $builderPath = Join-Path $Fixture.consumer 'scripts/build-general-web-packages.ps1'
        Copy-Item -LiteralPath $script:BuilderPath -Destination $builderPath -Force
        if ([string]::IsNullOrWhiteSpace($CultureName)) {
            $arguments = @('-NoLogo', '-NoProfile', '-File', $builderPath, '-CentralRepositoryPath', $Fixture.central, '-OutputDirectory', $OutputDirectory, '-SourceArchivePath', $Fixture.archive)
            $output = @(& $script:PwshPath @arguments 2>&1)
        }
        else {
            $quote = { param([string] $Value) "'" + $Value.Replace("'", "''") + "'" }
            $builderLiteral = & $quote $builderPath
            $centralLiteral = & $quote $Fixture.central
            $outputLiteral = & $quote $OutputDirectory
            $archiveLiteral = & $quote $Fixture.archive
            $cultureLiteral = & $quote $CultureName
            $command = "[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($cultureLiteral); [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo($cultureLiteral); & $builderLiteral -CentralRepositoryPath $centralLiteral -OutputDirectory $outputLiteral -SourceArchivePath $archiveLiteral; exit `$LASTEXITCODE"
            $output = @(& $script:PwshPath -NoLogo -NoProfile -Command $command 2>&1)
        }
        return [pscustomobject]@{ exitCode = $LASTEXITCODE; output = ($output -join [Environment]::NewLine) }
    }

    function Get-BuilderFunctionDefinitions {
        param([Parameter(Mandatory)] [string[]] $Names)
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:BuilderPath, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "Builder parse failed: $($parseErrors[0].Message)" }
        $definitions = [System.Collections.Generic.List[string]]::new()
        foreach ($name in $Names) {
            $matches = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
            }, $true))
            if ($matches.Count -ne 1) { throw "Expected one top-level function definition for '$name'." }
            $definitions.Add($matches[0].Extent.Text)
        }
        return [string]::Join([Environment]::NewLine, $definitions.ToArray())
    }
}

Describe 'General Consumer local Web package builder' {
    # Scenario: The exact four-Skill allowlist is backed by one merged central Lock and a matching codeload archive.
    # Purpose: Verify deterministic per-Skill uploads, local filesystem readbacks, and fixed central/source provenance.
    It 'UnitT10_Builds a deterministic four-Skill package group and disk readback' {
        $fixture = New-GeneralFixture
        $firstPath = Join-Path $fixture.root 'output-first'
        $secondPath = Join-Path $fixture.root 'output-second'
        $first = Invoke-GeneralBuilder $fixture $firstPath
        $second = Invoke-GeneralBuilder $fixture $secondPath
        $first.exitCode | Should -Be 0 -Because $first.output
        $second.exitCode | Should -Be 0 -Because $second.output
        $group = Get-Content -Raw -LiteralPath (Join-Path $firstPath 'group-manifest.json') | ConvertFrom-Json
        $group.centralAuthority.commit | Should -Be $fixture.centralCommit
        $group.centralAuthority.catalogId | Should -Be 'fixture-catalog'
        $group.selectedSkills | Should -HaveCount 4
        @($group.selectedSkills | ForEach-Object skillId | Sort-Object -CaseSensitive) | Should -Be @($fixture.skillIds | Sort-Object -CaseSensitive)
        $group.liveWebUploadExportVerified | Should -BeFalse
        $group.loaderReadback.status | Should -Be 'passed'
        $group.loaderReadback.source | Should -Be 'installed-filesystem'
        foreach ($skillId in $fixture.skillIds) {
            $skillRoot = Join-Path $firstPath $skillId
            $manifest = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'package-manifest.json') | ConvertFrom-Json
            $manifest.skillId | Should -Be $skillId
            $manifest.source.commit | Should -Be $fixture.sourceCommit
            $manifest.source.version | Should -Be $fixture.sourceVersion
            $manifest.source.archiveSha256 | Should -Be $fixture.sourceArchiveHash
            $manifest.loaderReadback.status | Should -Be 'passed'
            $manifest.projection.inventorySha256 | Should -Be $manifest.loaderReadback.inventorySha256
            $upload = @(Get-TestZipInventory -Path (Join-Path $skillRoot 'upload.zip'))
            $expectedUploadPaths = @('SKILL.md', 'agents/openai.yaml', 'assets/icon.svg')
            @($upload | ForEach-Object path | Sort-Object -CaseSensitive) | Should -Be @($expectedUploadPaths | Sort-Object -CaseSensitive)
            foreach ($item in $manifest.projection.inventory) {
                $uploadPath = ([string]$item.path).Substring($skillId.Length + 1)
                $entry = @($upload | Where-Object { $_.path -ceq $uploadPath })
                $entry | Should -HaveCount 1
                $entry[0].bytes | Should -Be $item.bytes
                $entry[0].sha256 | Should -Be $item.sha256
            }
            $readback = @(Get-TestZipInventory -Path (Join-Path $skillRoot 'readback.zip'))
            @($readback | ForEach-Object path | Sort-Object -CaseSensitive) | Should -Be @($manifest.loaderReadback.inventory | ForEach-Object path | Sort-Object -CaseSensitive)
            foreach ($item in $manifest.loaderReadback.inventory) {
                $entry = @($readback | Where-Object { $_.path -ceq $item.path })
                $entry | Should -HaveCount 1
                $entry[0].bytes | Should -Be $item.bytes
                $entry[0].sha256 | Should -Be $item.sha256
            }
        }
        foreach ($relative in @('group-manifest.json') + @($fixture.skillIds | ForEach-Object { @("$_/upload.zip", "$_/readback.zip") })) {
            (Get-FileHash -LiteralPath (Join-Path $firstPath $relative) -Algorithm SHA256).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $secondPath $relative) -Algorithm SHA256).Hash
        }
    }

    # Scenario: A pinned package contains Unicode paths whose culture-specific sort positions differ.
    # Purpose: Keep source/readback manifests and package artifacts identical under distinct host cultures.
    It 'UnitT100_Uses ordinal path order for Unicode manifests under en-US and sv-SE' {
        $fixture = New-GeneralFixture -AddUnicodeOrderingEntries
        $enPath = Join-Path $fixture.root 'output-en-US'
        $svPath = Join-Path $fixture.root 'output-sv-SE'
        $en = Invoke-GeneralBuilder -Fixture $fixture -OutputDirectory $enPath -CultureName 'en-US'
        $sv = Invoke-GeneralBuilder -Fixture $fixture -OutputDirectory $svPath -CultureName 'sv-SE'
        $en.exitCode | Should -Be 0 -Because $en.output
        $sv.exitCode | Should -Be 0 -Because $sv.output

        $skillId = [string]$fixture.skillIds[0]
        $enManifestPath = Join-Path $enPath "$skillId/package-manifest.json"
        $svManifestPath = Join-Path $svPath "$skillId/package-manifest.json"
        $enManifest = Get-Content -Raw -LiteralPath $enManifestPath | ConvertFrom-Json
        $svManifest = Get-Content -Raw -LiteralPath $svManifestPath | ConvertFrom-Json
        $expectedRelativePaths = [string[]]@('SKILL.md', 'agents/openai.yaml', 'assets/icon.svg', 'assets/zeta.txt', 'assets/äther.txt')
        [System.Array]::Sort($expectedRelativePaths, [System.StringComparer]::Ordinal)
        $expectedSourcePaths = [string[]]@($expectedRelativePaths | ForEach-Object { "skills/$skillId/$_" })
        $expectedReadbackPaths = [string[]]@($expectedRelativePaths | ForEach-Object { "$skillId/$_" })
        @($enManifest.source.inventory | ForEach-Object path) | Should -Be $expectedSourcePaths
        @($svManifest.source.inventory | ForEach-Object path) | Should -Be $expectedSourcePaths
        @($enManifest.loaderReadback.inventory | ForEach-Object path) | Should -Be $expectedReadbackPaths
        @($svManifest.loaderReadback.inventory | ForEach-Object path) | Should -Be $expectedReadbackPaths

        foreach ($relative in @('group-manifest.json') + @($fixture.skillIds | ForEach-Object { @("$_/package-manifest.json", "$_/upload.zip", "$_/readback.zip") })) {
            (Get-FileHash -LiteralPath (Join-Path $enPath $relative) -Algorithm SHA256).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $svPath $relative) -Algorithm SHA256).Hash
        }
    }

    # Scenario: A codeload archive includes unsafe or Windows-normalized file names under an allowlisted Skill.
    # Purpose: Reject traversal, trailing-dot/space aliases, reserved device names, and forbidden characters before output.
    It 'UnitT20_Rejects traversal and Windows-unsafe source archive paths' {
        foreach ($unsafePath in @('../escape.md', 'foo.', 'foo ', 'AUX.txt', 'bad?.txt')) {
            $fixture = New-GeneralFixture -ExtraArchivePaths @($unsafePath)
            $output = Join-Path $fixture.root 'output'
            $result = Invoke-GeneralBuilder $fixture $output
            $result.exitCode | Should -Not -Be 0 -Because $unsafePath
            $result.output | Should -Match 'unsafe|path'
            Test-Path -LiteralPath $output | Should -BeFalse
        }
    }

    # Scenario: The source archive or one selected package does not match the immutable Lock.
    # Purpose: Fail closed before creating outputs when source archive or per-Skill content hashes are stale.
    It 'UnitT30_Rejects stale archive and content hashes' {
        foreach ($fixture in @((New-GeneralFixture -WrongArchiveHash), (New-GeneralFixture -StaleContentHash))) {
            $output = Join-Path $fixture.root 'output'
            $result = Invoke-GeneralBuilder $fixture $output
            $result.exitCode | Should -Not -Be 0
            $result.output | Should -Match 'archive hash|content hash'
            Test-Path -LiteralPath $output | Should -BeFalse
        }
    }

    # Scenario: Central selection metadata is ambiguous, incomplete, or resolves a Skill dependency that was not selected.
    # Purpose: Prevent guess-based ID resolution and refuse an incomplete allowlisted source package group.
    It 'UnitT40_Rejects duplicate IDs, missing selected Skills, and missing dependencies' {
        foreach ($fixture in @((New-GeneralFixture -DuplicateSkillId), (New-GeneralFixture -MissingSelectedSkill), (New-GeneralFixture -MissingDependency), (New-GeneralFixture -WrongSource))) {
            $output = Join-Path $fixture.root 'output'
            $result = Invoke-GeneralBuilder $fixture $output
            $result.exitCode | Should -Not -Be 0
            $result.output | Should -Match 'duplicate|uniquely|resolve|dependency|selected|repository|source'
            Test-Path -LiteralPath $output | Should -BeFalse
        }
    }

    # Scenario: The group output path already contains user data.
    # Purpose: Preserve existing data and refuse to merge or overwrite an output directory.
    It 'UnitT50_Refuses to overwrite an existing output directory' {
        $fixture = New-GeneralFixture
        $output = Join-Path $fixture.root 'output'
        $null = New-Item -ItemType Directory -Path $output
        $marker = Join-Path $output 'private.txt'
        [System.IO.File]::WriteAllText($marker, 'keep-existing', [System.Text.UTF8Encoding]::new($false))
        $result = Invoke-GeneralBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'existing|overwrite|refus'
        Get-Content -Raw -LiteralPath $marker | Should -Be 'keep-existing'
        @(Get-ChildItem -LiteralPath $output -Force).Name | Should -Be @('private.txt')
    }

    # Scenario: Central origin is in canonical SSH form or points at a different repository.
    # Purpose: Accept the selected HTTPS/SSH identity pair while rejecting another repository.
    It 'UnitT60_Accepts canonical SSH origin and rejects a different origin' {
        $sshFixture = New-GeneralFixture -SshCentralOrigin
        $sshResult = Invoke-GeneralBuilder $sshFixture (Join-Path $sshFixture.root 'output')
        $sshResult.exitCode | Should -Be 0 -Because $sshResult.output
        $wrongFixture = New-GeneralFixture -WrongCentralOrigin
        $wrongOutput = Join-Path $wrongFixture.root 'output'
        $wrongResult = Invoke-GeneralBuilder $wrongFixture $wrongOutput
        $wrongResult.exitCode | Should -Not -Be 0
        $wrongResult.output | Should -Match 'origin|repository|authority'
        Test-Path -LiteralPath $wrongOutput | Should -BeFalse
    }

    # Scenario: A source ZIP repeats paths, carries a symlink, or omits the required Skill entrypoint.
    # Purpose: Stop unsafe or incomplete extraction and preserve the no-final-output failure behavior.
    It 'UnitT70_Rejects duplicate, symlink, and incomplete source archive entries' {
        $cases = @(
            [pscustomobject]@{ fixture = New-GeneralFixture -DuplicateArchivePaths @('SKILL.md'); expected = 'duplicate|case-colliding' },
            [pscustomobject]@{ fixture = New-GeneralFixture -CaseCollidingArchivePath; expected = 'duplicate|case-colliding' },
            [pscustomobject]@{ fixture = New-GeneralFixture -AddSymlink; expected = 'symbolic link|symlink' },
            [pscustomobject]@{ fixture = New-GeneralFixture -MissingSkillMarkdown; expected = 'SKILL.md' }
        )
        foreach ($case in $cases) {
            $output = Join-Path $case.fixture.root 'output'
            $result = Invoke-GeneralBuilder $case.fixture $output
            $result.exitCode | Should -Not -Be 0
            $result.output | Should -Match $case.expected
            Test-Path -LiteralPath $output | Should -BeFalse
        }
    }

    # Scenario: The central Catalog or projection contract uses an unknown schema or unsupported property.
    # Purpose: Fail closed on central or local contract data that this consumer has not implemented.
    It 'UnitT80_Rejects unknown central and local contract schemas' {
        $unknownFixture = New-GeneralFixture -UnknownSchema
        $unknownOutput = Join-Path $unknownFixture.root 'output'
        $unknownResult = Invoke-GeneralBuilder $unknownFixture $unknownOutput
        $unknownResult.exitCode | Should -Not -Be 0
        $unknownResult.output | Should -Match 'schema'
        Test-Path -LiteralPath $unknownOutput | Should -BeFalse
        $contractFixture = New-GeneralFixture
        $contractPath = Join-Path $contractFixture.consumer 'catalog/local-projection-contract.json'
        $contract = Get-Content -Raw -LiteralPath $contractPath | ConvertFrom-Json -AsHashtable
        $contract.unsupported = $true
        Write-TestJson -Path $contractPath -Value $contract
        $contractOutput = Join-Path $contractFixture.root 'contract-output'
        $contractResult = Invoke-GeneralBuilder $contractFixture $contractOutput
        $contractResult.exitCode | Should -Not -Be 0
        $contractResult.output | Should -Match 'unsupported|property|contract'
        Test-Path -LiteralPath $contractOutput | Should -BeFalse
    }

    # Scenario: An installed file changes after ZIP extraction and before local loader inventory is captured.
    # Purpose: Prove that readback hashes, bytes, and the ZIP are derived from the installed filesystem.
    It 'UnitT90_Uses installed file bytes for readback inventory and ZIP' {
        Test-Path -LiteralPath $script:BuilderPath -PathType Leaf | Should -BeTrue
        $definitions = Get-BuilderFunctionDefinitions -Names @(
            'Get-Sha256Bytes', 'Assert-SafePortablePath', 'Read-ZipEntryBytes',
            'Read-InstalledFileBytes', 'Sort-FilesByOrdinalPath', 'Invoke-LocalLoaderReadback', 'Write-DeterministicZip'
        )
        . ([scriptblock]::Create($definitions))
        $uploadPath = Join-Path $TestDrive ("general-upload-" + [guid]::NewGuid().ToString('N') + '.zip')
        $installRoot = Join-Path $TestDrive ("general-install-" + [guid]::NewGuid().ToString('N'))
        $entries = @(
            [pscustomobject]@{ path = 'SKILL.md'; bytes = [System.Text.Encoding]::UTF8.GetBytes('Original Skill bytes') },
            [pscustomobject]@{ path = 'agents/openai.yaml'; bytes = [System.Text.Encoding]::UTF8.GetBytes('Original interface bytes') }
        )
        New-TestZip -Path $uploadPath -Entries $entries
        Mock Read-InstalledFileBytes {
            param([string] $Path)
            if ([System.IO.Path]::GetFileName($Path) -ceq 'SKILL.md') {
                [System.IO.File]::WriteAllText($Path, 'Changed on installed filesystem', [System.Text.UTF8Encoding]::new($false))
            }
            return ,[System.IO.File]::ReadAllBytes($Path)
        }
        $readback = @(Invoke-LocalLoaderReadback -UploadPath $uploadPath -InstallRoot $installRoot -SkillId 'plan-production-change')
        $diskFiles = @(Get-ChildItem -LiteralPath $installRoot -File -Recurse)
        $diskPaths = @($diskFiles | ForEach-Object { [System.IO.Path]::GetRelativePath($installRoot, $_.FullName).Replace('\', '/') } | Sort-Object -CaseSensitive)
        $readbackPaths = @($readback | ForEach-Object path | Sort-Object -CaseSensitive)
        $readbackPaths | Should -Be $diskPaths
        $readback.Count | Should -Be $diskFiles.Count
        foreach ($diskFile in $diskFiles) {
            $relative = [System.IO.Path]::GetRelativePath($installRoot, $diskFile.FullName).Replace('\', '/')
            $item = @($readback | Where-Object { $_.path -ceq $relative })
            $item | Should -HaveCount 1
            $bytes = [System.IO.File]::ReadAllBytes($diskFile.FullName)
            $item[0].byteLength | Should -Be $bytes.Length
            $item[0].sha256 | Should -Be (Get-TestSha256 $bytes)
            [Convert]::ToBase64String([byte[]]$item[0].bytes) | Should -Be ([Convert]::ToBase64String($bytes))
        }
        $skill = @($readback | Where-Object { $_.path -ceq 'SKILL.md' })[0]
        [System.Text.Encoding]::UTF8.GetString([byte[]]$skill.bytes) | Should -Be 'Changed on installed filesystem'
        Should -Invoke Read-InstalledFileBytes -Times 2 -Exactly
        $readbackZipPath = Join-Path $TestDrive ("general-readback-" + [guid]::NewGuid().ToString('N') + '.zip')
        $zipFiles = @($readback | ForEach-Object {
            [pscustomobject]@{ path = [string]$_.readbackPath; bytes = [byte[]]$_.bytes; byteLength = [long]$_.byteLength; sha256 = [string]$_.sha256 }
        })
        Write-DeterministicZip -Path $readbackZipPath -Files $zipFiles -PathProperty 'path'
        $zipInventory = @(Get-TestZipInventory -Path $readbackZipPath)
        @($zipInventory | ForEach-Object path | Sort-Object -CaseSensitive) |
            Should -Be @($readback | ForEach-Object readbackPath | Sort-Object -CaseSensitive)
        foreach ($item in $readback) {
            $zipItem = @($zipInventory | Where-Object { $_.path -ceq $item.readbackPath })
            $zipItem | Should -HaveCount 1
            $zipItem[0].bytes | Should -Be $item.byteLength
            $zipItem[0].sha256 | Should -Be $item.sha256
        }
    }
}
