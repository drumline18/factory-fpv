<#
.SYNOPSIS
Exercise package-verifier failure boundaries using ZIP fixtures under build/.
.DESCRIPTION
Reads a retained candidate and creates disposable ZIP fixtures without extracting
or installing them. The original archive, test game and saves remain untouched.
#>
[CmdletBinding()]
param([string]$Archive)
$ErrorActionPreference='Stop'
$workspace=(Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (!$Archive) { $Archive=Join-Path $workspace '.deps/SatisfactoryModLoader/Saved/ArchivedPlugins/FactoryFPV/FactoryFPV-Windows.zip' }
$archivePath=(Resolve-Path -LiteralPath $Archive).Path
$verify=Join-Path $PSScriptRoot 'verify-package.ps1'
$baseline=& $verify -Archive $archivePath -PassThru -WarningAction SilentlyContinue
if ($baseline.FileCount -lt 13 -or $baseline.ArchiveSha256 -ne (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash) {
    throw 'Valid archive did not yield the expected file inventory and SHA256.'
}
$fixtureRoot=Join-Path $workspace ('build/package-verifier-tests/'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixtureRoot -Force | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
$script:verificationChecks=1
function Expect-Rejection([string]$Name,[scriptblock]$Action,[string]$Message) {
    $failure=$null
    try { & $Action | Out-Null } catch { $failure=$_.Exception.Message }
    if (!$failure -or $failure -notmatch $Message) { throw "$Name was not rejected as expected: $failure" }
    $script:verificationChecks++
}
function Expect-Acceptance([string]$Name,[scriptblock]$Action) {
    try { & $Action | Out-Null } catch { throw "$Name was unexpectedly rejected: $($_.Exception.Message)" }
    $script:verificationChecks++
}
function Read-FixtureSourceText([string]$Name) {
    $sourceZip=[IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        $reader=[IO.StreamReader]::new($sourceZip.GetEntry($Name).Open())
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $sourceZip.Dispose() }
}
function New-ZipFixture([string]$Name,[string[]]$Remove=@(),[string]$Extra,[hashtable]$Replace=@{},[int]$ExternalAttributes=0) {
    $target=Join-Path $fixtureRoot "$Name.zip"
    $sourceZip=[IO.Compression.ZipFile]::OpenRead($archivePath)
    $targetZip=[IO.Compression.ZipFile]::Open($target,[IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($entry in $sourceZip.Entries) {
            # Symbols are optional; keeping them out makes fixtures small.
            if ($entry.FullName -in $Remove -or $entry.FullName.EndsWith('.pdb')) { continue }
            $added=$targetZip.CreateEntry($entry.FullName,[IO.Compression.CompressionLevel]::Fastest)
            $entryOutput=$added.Open()
            try {
                if ($Replace.ContainsKey($entry.FullName)) {
                    $bytes=[byte[]]$Replace[$entry.FullName]
                    $entryOutput.Write($bytes,0,$bytes.Length)
                } else {
                    $entryInput=$entry.Open()
                    try { $entryInput.CopyTo($entryOutput) } finally { $entryInput.Dispose() }
                }
            } finally { $entryOutput.Dispose() }
        }
        if ($Extra) {
            $added=$targetZip.CreateEntry($Extra)
            $added.ExternalAttributes=$ExternalAttributes
            $entryOutput=$added.Open()
            try { $entryOutput.WriteByte(1) } finally { $entryOutput.Dispose() }
        }
    } finally { $targetZip.Dispose();$sourceZip.Dispose() }
    return $target
}
Expect-Rejection 'Wrong version' { & $verify -Archive $archivePath -ExpectedVersion '999.0.0' -WarningAction SilentlyContinue } 'Version mismatch'
Expect-Rejection 'Wrong checksum' { & $verify -Archive $archivePath -ExpectedSha256 ('0'*64) -WarningAction SilentlyContinue } 'SHA256 mismatch'
$fixture=New-ZipFixture -Name 'missing-content' -Remove 'Content/Paks/Windows/FactoryFPVFactoryGame-Windows.ucas'
Expect-Rejection 'Missing content container' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Missing required package file'
$fixture=New-ZipFixture -Name 'case-collision' -Extra 'factoryfpv.uplugin'
Expect-Rejection 'Windows case collision' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'case-colliding'
$fixture=New-ZipFixture -Name 'traversal' -Extra '../escape.txt'
Expect-Rejection 'Parent traversal' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Unsafe ZIP path'
$fixture=New-ZipFixture -Name 'absolute' -Extra 'C:/escape.txt'
Expect-Rejection 'Absolute drive path' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Unsafe ZIP path'
$fixture=New-ZipFixture -Name 'alternate-stream' -Extra 'README.txt:hidden'
Expect-Rejection 'NTFS alternate stream' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Unsafe ZIP path'
$fixture=New-ZipFixture -Name 'symlink' -Extra 'link.txt' -ExternalAttributes (-1610612736)
Expect-Rejection 'Unix symlink' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Link entry'
$fixture=New-ZipFixture -Name 'editor-dll' -Extra 'Binaries/Win64/UnrealEditor-FactoryFPV.dll'
Expect-Rejection 'Editor DLL payload' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Editor DLL'
$fixture=New-ZipFixture -Name 'invalid-font' -Replace @{'Content/Fonts/VT323-Regular.ttf'=[byte[]](1,2,3,4)}
Expect-Rejection 'Invalid font payload' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'not a TrueType/OpenType'
$badMap=[Text.Encoding]::UTF8.GetBytes('{"BuildId":"SML","Modules":{"FactoryFPV":"UnrealEditor-FactoryFPV.dll"}}')
$fixture=New-ZipFixture -Name 'wrong-module-map' -Replace @{'Binaries/Win64/FactoryGameSteam-Win64-Shipping.modules'=$badMap}
Expect-Rejection 'Wrong module map' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'Shipping .modules mapping'
$fixture=New-ZipFixture -Name 'wrong-machine' -Replace @{'Binaries/Win64/FactoryGameSteam-FactoryFPV-Win64-Shipping.dll'=[byte[]](1,2,3,4)}
Expect-Rejection 'Invalid PE payload' { & $verify -Archive $fixture -WarningAction SilentlyContinue } 'DOS/PE header'
Expect-Rejection 'Report outside build directory' { & $verify -Archive $archivePath -ReportPath (Join-Path $workspace 'verifier-test-must-not-write.json') -WarningAction SilentlyContinue } 'inside this workspace build directory'
if ($baseline.MinHookNoticesVerified) {
    Expect-Acceptance 'Complete new MinHook package under strict verification' { & $verify -Archive $archivePath -Strict }
    $fixture=New-ZipFixture -Name 'missing-minhook-license' -Remove 'MinHook-LICENSE.txt'
    Expect-Rejection 'Missing MinHook license' { & $verify -Archive $fixture } 'Missing required package file: MinHook-LICENSE'
    $fixture=New-ZipFixture -Name 'missing-minhook-source' -Remove 'MinHook-SOURCE.txt'
    Expect-Rejection 'Missing MinHook provenance' { & $verify -Archive $fixture } 'Missing required package file: MinHook-SOURCE'
    $minHookLicense=Read-FixtureSourceText 'MinHook-LICENSE.txt'
    $withoutPermission=$minHookLicense.Replace('Redistribution and use in source and binary forms, with or without','')
    $fixture=New-ZipFixture -Name 'minhook-no-permission' -Replace @{'MinHook-LICENSE.txt'=[Text.Encoding]::UTF8.GetBytes($withoutPermission)}
    Expect-Rejection 'MinHook copyright/HDE markers without permission clauses' { & $verify -Archive $fixture } 'complete reviewed BSD license'
    $withoutHde64=$minHookLicense.Substring(0,$minHookLicense.IndexOf('Hacker Disassembler Engine 64 C'))
    $fixture=New-ZipFixture -Name 'minhook-no-hde64' -Replace @{'MinHook-LICENSE.txt'=[Text.Encoding]::UTF8.GetBytes($withoutHde64)}
    Expect-Rejection 'MinHook BSD license without the complete HDE notice' { & $verify -Archive $fixture } 'complete reviewed BSD license'
    $minHookSource=Read-FixtureSourceText 'MinHook-SOURCE.txt'
    $wrongCommit=$minHookSource.Replace('c3fcafdc10146beb5919319d0683e44e3c30d537',('0'*40))
    $fixture=New-ZipFixture -Name 'minhook-wrong-commit' -Replace @{'MinHook-SOURCE.txt'=[Text.Encoding]::UTF8.GetBytes($wrongCommit)}
    Expect-Rejection 'Wrong pinned MinHook commit' { & $verify -Archive $fixture } 'exact pinned commit'
    $wrongUpstream=$minHookSource.Replace('https://github.com/TsudaKageyu/minhook','https://example.invalid/minhook')
    $fixture=New-ZipFixture -Name 'minhook-wrong-upstream' -Replace @{'MinHook-SOURCE.txt'=[Text.Encoding]::UTF8.GetBytes($wrongUpstream)}
    Expect-Rejection 'Wrong MinHook upstream source' { & $verify -Archive $fixture } 'reviewed upstream URL'
    $headerHash='62DFF05E63155C6BF8135C36A0D79DEDBDCAAEDE9DA26FE38DAF0BEA34323E38'
    $wrongSourceHash=$minHookSource.Replace($headerHash,('0'*64))
    $fixture=New-ZipFixture -Name 'minhook-wrong-source-hash' -Replace @{'MinHook-SOURCE.txt'=[Text.Encoding]::UTF8.GetBytes($wrongSourceHash)}
    Expect-Rejection 'Incorrect pinned MinHook header hash' { & $verify -Archive $fixture } 'pinned source SHA256 inventory'
    $missingSourceHash=$minHookSource -replace ('(?m)^'+$headerHash+'[^\r\n]*\r?\n'),' '
    $fixture=New-ZipFixture -Name 'minhook-incomplete-source-hashes' -Replace @{'MinHook-SOURCE.txt'=[Text.Encoding]::UTF8.GetBytes($missingSourceHash)}
    Expect-Rejection 'Incomplete pinned MinHook source inventory' { & $verify -Archive $fixture } 'complete pinned source SHA256 inventory'
    $withoutAttribution=(Read-FixtureSourceText 'THIRD_PARTY_NOTICES.txt') -replace '(?i)\bMinHook\b','OtherHook'
    $fixture=New-ZipFixture -Name 'minhook-no-attribution' -Replace @{'THIRD_PARTY_NOTICES.txt'=[Text.Encoding]::UTF8.GetBytes($withoutAttribution)}
    Expect-Rejection 'Missing MinHook attribution pointer' { & $verify -Archive $fixture } 'MinHook attribution is missing'

    # Build a structural historical fixture from the same verified binary and
    # assets. This checks verifier policy, not old-version gameplay compatibility.
    $historicalDescriptor=Read-FixtureSourceText 'FactoryFPV.uplugin' | ConvertFrom-Json
    $historicalDescriptor.Version=23
    $historicalDescriptor.VersionName='0.3.0-alpha.12'
    $historicalDescriptor.SemVersion='0.3.0-alpha.12'
    $historicalReadme=(Read-FixtureSourceText 'README.txt') -replace '^[^\r\n]+','Factory FPV 0.3.0-alpha.12'
    $historicalReplacement=@{
        'FactoryFPV.uplugin'=[Text.Encoding]::UTF8.GetBytes(($historicalDescriptor | ConvertTo-Json -Depth 8))
        'README.txt'=[Text.Encoding]::UTF8.GetBytes($historicalReadme)
    }
    $fixture=New-ZipFixture -Name 'historical-no-minhook-notices' -Remove @('MinHook-LICENSE.txt','MinHook-SOURCE.txt') -Replace $historicalReplacement
    Expect-Acceptance 'Historical alpha.12 package does not require newer MinHook notices' { & $verify -Archive $fixture -Strict }
    $historicalDescriptor.Version=24
    $historicalReplacement['FactoryFPV.uplugin']=[Text.Encoding]::UTF8.GetBytes(($historicalDescriptor | ConvertTo-Json -Depth 8))
    $fixture=New-ZipFixture -Name 'minhook-versioncode-threshold' -Remove 'MinHook-LICENSE.txt' -Replace $historicalReplacement
    Expect-Rejection 'Version code 24 independently requires MinHook notices' { & $verify -Archive $fixture } 'Missing required package file: MinHook-LICENSE'
    $historicalDescriptor.Version=23
    $historicalDescriptor.VersionName='0.3.0-alpha.13'
    $historicalDescriptor.SemVersion='0.3.0-alpha.13'
    $historicalReplacement['FactoryFPV.uplugin']=[Text.Encoding]::UTF8.GetBytes(($historicalDescriptor | ConvertTo-Json -Depth 8))
    $historicalReplacement['README.txt']=[Text.Encoding]::UTF8.GetBytes($historicalReadme.Replace('0.3.0-alpha.12','0.3.0-alpha.13'))
    $fixture=New-ZipFixture -Name 'minhook-semver-threshold' -Remove 'MinHook-LICENSE.txt' -Replace $historicalReplacement
    Expect-Rejection 'Alpha.13 semver independently requires MinHook notices' { & $verify -Archive $fixture } 'Missing required package file: MinHook-LICENSE'

    $descriptorFixtureText=Read-FixtureSourceText 'FactoryFPV.uplugin'
    function New-CompatibilityFixture([string]$Name,[scriptblock]$Edit={}) {
        $metadata=$descriptorFixtureText | ConvertFrom-Json
        $metadata.Version=67
        $metadata.GameVersion='513885.0.0'
        $dependency=@($metadata.Plugins | Where-Object Name -eq 'SML')[0]
        $dependency.Enabled=$true
        $dependency.SemVersion='3.12.0'
        & $Edit $metadata $dependency
        $replacement=@{'FactoryFPV.uplugin'=[Text.Encoding]::UTF8.GetBytes(($metadata | ConvertTo-Json -Depth 8))}
        if ($metadata.SemVersion -ceq '0.3.0-beta.3') {
            $replacement['README.txt']=[Text.Encoding]::UTF8.GetBytes((Read-FixtureSourceText 'README.txt').Replace('0.3.0-beta.2','0.3.0-beta.3'))
        }
        New-ZipFixture -Name $Name -Replace $replacement
    }
    $range=New-CompatibilityFixture -Name 'current-runtime-ranges' -Edit {
        param($metadata,$dependency)
        $metadata.Version=86
        $metadata.VersionName=$metadata.SemVersion='0.3.0-beta.3'
        $metadata.GameVersion='>=520140'
        $dependency.SemVersion='>=3.12.1 <3.13.0'
    }
    Expect-Acceptance 'Current Windows candidate accepts documented range syntax' {
        & $verify -Archive $range -Strict -ExpectedGameVersion '>=520140' -ExpectedSmlVersion '>=3.12.1 <3.13.0'
    }
    $unbounded=New-CompatibilityFixture -Name 'current-unbounded-loader' -Edit {
        param($metadata,$dependency)
        $metadata.Version=86
        $metadata.GameVersion='>=520140'
        $dependency.SemVersion='>=3.12.1'
    }
    Expect-Rejection 'Candidate rejects an unbounded loader range' { & $verify -Archive $unbounded -Strict } 'bounded stable SML patch range'
    $exact=New-CompatibilityFixture -Name 'exact-compatibility'
    Expect-Acceptance 'Exact compatible version metadata and report' {
        $result=& $verify -Archive $exact -Strict -ExpectedGameVersion '513885.0.0' -ExpectedSmlVersion '3.12.0' -PassThru
        if ($result.GameVersion -cne '513885.0.0' -or $result.SmlVersion -cne '3.12.0') { throw 'The report lost an exact version value.' }
    }
    Expect-Rejection 'Wrong expected SML version' { & $verify -Archive $exact -ExpectedSmlVersion '3.12.1' } 'SML version mismatch'
    $fixture=New-CompatibilityFixture -Name 'historical-version-ranges' -Edit {
        param($metadata,$dependency)
        $metadata.Version=66
        $metadata.GameVersion='>=513885'
        $dependency.SemVersion='>=3.12.0 <3.13.0'
    }
    Expect-Acceptance 'Code 66 retains historical version range support' {
        & $verify -Archive $fixture -Strict -ExpectedGameVersion '>=513885' -ExpectedSmlVersion '>=3.12.0 <3.13.0'
    }
    $fixture=New-CompatibilityFixture -Name 'game-version-range' -Edit { param($metadata) $metadata.GameVersion='>=513885' }
    Expect-Rejection 'Game version ranges are refused from code 67' { & $verify -Archive $fixture -Strict } 'exact GameVersion changelist'
    $fixture=New-CompatibilityFixture -Name 'game-version-partial' -Edit { param($metadata) $metadata.GameVersion='513885' }
    Expect-Rejection 'A bare changelist is not the complete game version' { & $verify -Archive $fixture -Strict } 'exact GameVersion changelist'
    $fixture=New-CompatibilityFixture -Name 'game-version-overflow' -Edit { param($metadata) $metadata.GameVersion='2147483648.0.0' }
    Expect-Rejection 'Out-of-range changelist' { & $verify -Archive $fixture -Strict } 'exact GameVersion changelist'
    $fixture=New-CompatibilityFixture -Name 'sml-version-range' -Edit { param($metadata,$dependency) $dependency.SemVersion='>=3.12.0 <3.13.0' }
    Expect-Rejection 'SML dependency ranges are refused from code 67' { & $verify -Archive $fixture -Strict } 'exact stable SML version'
    $fixture=New-CompatibilityFixture -Name 'sml-version-preview' -Edit { param($metadata,$dependency) $dependency.SemVersion='3.12.0-rc.1' }
    Expect-Rejection 'SML prereleases are not stable dependency versions' { & $verify -Archive $fixture -Strict } 'exact stable SML version'
    $fixture=New-CompatibilityFixture -Name 'sml-version-overflow' -Edit { param($metadata,$dependency) $dependency.SemVersion='3.12.4294967296' }
    Expect-Rejection 'Out-of-range SML version component' { & $verify -Archive $fixture -Strict } 'native Windows version parser'
    $fixture=New-CompatibilityFixture -Name 'optional-sml' -Edit {
        param($metadata,$dependency)
        $dependency | Add-Member -NotePropertyName Optional -NotePropertyValue $true -Force
    }
    Expect-Rejection 'Optional SML dependency' { & $verify -Archive $fixture -Strict } 'single enabled nonoptional SML dependency'
    $fixture=New-CompatibilityFixture -Name 'disabled-sml' -Edit { param($metadata,$dependency) $dependency.Enabled=$false }
    Expect-Rejection 'Disabled SML dependency' { & $verify -Archive $fixture -Strict } 'enabled versioned SML dependency'
    $fixture=New-CompatibilityFixture -Name 'duplicate-sml' -Edit {
        param($metadata)
        $metadata.Plugins+=@([pscustomobject]@{Name='SML';Enabled=$false;SemVersion='3.13.0'})
    }
    Expect-Rejection 'Duplicate SML reference even when disabled' { & $verify -Archive $fixture -Strict } 'single enabled nonoptional SML dependency'
}
Write-Output "$script:verificationChecks package verification checks passed. ZIP fixtures retained in $fixtureRoot"
