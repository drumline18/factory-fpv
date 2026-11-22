<#
.SYNOPSIS
Validate a Factory FPV Shipping ZIP without extracting or installing it.
.DESCRIPTION
Checks ZIP paths, metadata, runtime module mapping, AMD64 DLL, cooked containers,
font and license payloads. Hashes the archive and every file. This cannot verify
the assets inside IoStore containers or establish gameplay/art-license acceptance.
Use -SmrWindows for an Alpakit combined archive with one Windows target, and
-SmrReference to match the listing's descriptor spelling exactly.
No files are written unless ReportPath explicitly requests JSON under build/.
.EXAMPLE
.\tools\verify-package.ps1 -Archive build/releases/FactoryFPV-0.3.0-alpha.3-Windows.zip -ExpectedVersion 0.3.0-alpha.3
.EXAMPLE
.\tools\verify-package.ps1 -Archive <zip> -PassThru | ConvertTo-Json -Depth 6
#>
[CmdletBinding()]
param(
    [string]$Archive,
    [string]$ExpectedVersion,
    [ValidateRange(0,2147483647)][int]$ExpectedVersionCode=0,
    [string]$ExpectedGameVersion,
    [string]$ChecksumManifest,
    [ValidatePattern('^$|^[A-Fa-f0-9]{64}$')][string]$ExpectedSha256,
    [ValidateRange(1,16384)][int]$MaxEntries=4096,
    [ValidateRange(1,8192)][int]$MaxUncompressedMiB=1024,
    [string]$ReportPath,
    [switch]$Strict,
    [switch]$PassThru,
    [string]$ExpectedSmlVersion,
    [switch]$SmrWindows,
    [ValidateSet('FactoryFPV','factoryFPV',IgnoreCase=$false)]
    [string]$SmrReference='FactoryFPV'
)
$ErrorActionPreference='Stop'
$workspace=(Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (!$Archive) { $Archive=Join-Path $workspace '.deps/SatisfactoryModLoader/Saved/ArchivedPlugins/FactoryFPV/FactoryFPV-Windows.zip' }
$archivePath=(Resolve-Path -LiteralPath $Archive).Path
if (!(Test-Path -LiteralPath $archivePath -PathType Leaf)) { throw 'Archive must be a ZIP file.' }
if (!$ChecksumManifest) {
    $siblingManifest=Join-Path ([IO.Path]::GetDirectoryName($archivePath)) 'SHA256SUMS.txt'
    if (Test-Path -LiteralPath $siblingManifest -PathType Leaf) { $ChecksumManifest=$siblingManifest }
}
Add-Type -AssemblyName System.IO.Compression,System.IO.Compression.FileSystem

function Get-StreamSha256([IO.Stream]$Stream) {
    $hasher=[Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hasher.ComputeHash($Stream)).Replace('-','') }
    finally { $hasher.Dispose() }
}
function Read-EntryText([IO.Compression.ZipArchiveEntry]$Entry) {
    if ($Entry.Length -gt 2MB) { throw "Text payload is unexpectedly large: $($Entry.FullName)" }
    $reader=[IO.StreamReader]::new($Entry.Open())
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

$warnings=[Collections.Generic.List[string]]::new()
$files=[Collections.Generic.List[object]]::new()
$entries=[Collections.Generic.Dictionary[string,IO.Compression.ZipArchiveEntry]]::new([StringComparer]::OrdinalIgnoreCase)
$seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$archiveStream=[IO.File]::Open($archivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
try {
    # One read-locked stream ensures the archive hash and inspected entries
    # describe the same artifact even if a packaging process is running.
    $archiveHash=Get-StreamSha256 $archiveStream
    $archiveStream.Position=0
    $zip=[IO.Compression.ZipArchive]::new($archiveStream,[IO.Compression.ZipArchiveMode]::Read,$true)
    try {
        if ($zip.Entries.Count -gt $MaxEntries) { throw "ZIP exceeds the $MaxEntries entry limit." }
        [long]$uncompressedBytes=0
        foreach ($entry in $zip.Entries) {
            $name=$entry.FullName.Replace('\','/')
            if (!$name -or $name.StartsWith('/') -or $name -match '[\x00-\x1f\x7f:<>"|?*]') { throw "Unsafe ZIP path: $name" }
            $path=$name.TrimEnd('/')
            foreach ($segment in $path.Split('/')) {
                if (!$segment -or $segment -eq '.' -or $segment -eq '..' -or $segment -match '[. ]$' -or
                    $segment -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') { throw "Unsafe ZIP path: $name" }
            }
            if (!$seen.Add($path)) { throw "Duplicate or case-colliding ZIP path: $name" }
            if ((($entry.ExternalAttributes -shr 16) -band 0xF000) -eq 0xA000 -or
                ($entry.ExternalAttributes -band [int][IO.FileAttributes]::ReparsePoint)) { throw "Link entry is not permitted: $name" }
            if ($path -match '(^|/)(Source|Intermediate|Saved|SaveGames|\.git|\.deps)(/|$)' -or
                $path -match '(^|/)(GameUserSettings\.ini|[^/]+\.sav)$') { throw "Development/user data is not permitted in a release ZIP: $name" }
            if ($path -match '(?i)(UnrealEditor|UE4Editor|FactoryEditor)[^/]*\.dll$' -or
                $path -match '(?i)/Editor/.*\.dll$') { throw "Editor DLL is not permitted in a Shipping ZIP: $name" }
            $uncompressedBytes+=$entry.Length
            if ($uncompressedBytes -gt ([long]$MaxUncompressedMiB*1MB)) { throw "ZIP exceeds the $MaxUncompressedMiB MiB uncompressed limit." }
            if ($SmrWindows) {
                if (!$path.StartsWith('Windows/',[StringComparison]::Ordinal)) { throw "Expected a Windows-only SMR upload: $name" }
                $path=$path.Substring('Windows/'.Length)
            }
            if ($name.EndsWith('/')) { continue }
            if ($entry.Length -le 0) { throw "Empty packaged file: $name" }
            $entries.Add($path,$entry)
        }
        $descriptorName=if ($SmrWindows) { "$SmrReference.uplugin" } else { 'FactoryFPV.uplugin' }
        if (!$entries.ContainsKey($descriptorName)) { throw "Missing required package file: $descriptorName" }
        if ($SmrWindows -and $entries[$descriptorName].FullName -cne "Windows/$descriptorName") {
            throw "SMR requires the exact descriptor path Windows/$descriptorName."
        }
        $descriptor=Read-EntryText $entries[$descriptorName] | ConvertFrom-Json
        if ($descriptor.FileVersion -ne 3 -or (!$SmrWindows -and $descriptor.Version -lt 1) -or
            !$descriptor.VersionName -or !$descriptor.SemVersion -or $descriptor.VersionName -ne $descriptor.SemVersion -or
            !$descriptor.GameVersion -or $descriptor.CanContainContent -ne $true) { throw 'Invalid FactoryFPV.uplugin release metadata.' }
        $semver=[regex]::Match([string]$descriptor.SemVersion,'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$')
        if (!$semver.Success) { throw 'SemVersion is not a semantic version.' }
        if ($SmrWindows -and (($descriptor.Version -isnot [int] -and $descriptor.Version -isnot [long]) -or
            [string]$descriptor.Version -cne $semver.Groups[1].Value -or
            $descriptor.GameFeature -isnot [bool] -or $descriptor.GameFeature)) {
            throw 'SMR Windows metadata requires Version equal to the SemVersion major and GameFeature set to false.'
        }
        if ($ExpectedVersion -and $descriptor.VersionName -ne $ExpectedVersion) { throw "Version mismatch: expected $ExpectedVersion, found $($descriptor.VersionName)." }
        if ($PSBoundParameters.ContainsKey('ExpectedVersionCode') -and $descriptor.Version -ne $ExpectedVersionCode) { throw "Version code mismatch: expected $ExpectedVersionCode, found $($descriptor.Version)." }
        if ($ExpectedGameVersion -and $descriptor.GameVersion -ne $ExpectedGameVersion) { throw "Game version mismatch: expected $ExpectedGameVersion, found $($descriptor.GameVersion)." }
        $runtimeModules=@($descriptor.Modules | Where-Object { $_.Name -eq 'FactoryFPV' -and $_.Type -eq 'Runtime' -and $_.LoadingPhase -eq 'Default' })
        if ($runtimeModules.Count -ne 1) { throw 'Descriptor must declare one FactoryFPV Runtime module loading at Default.' }
        $sml=@($descriptor.Plugins | Where-Object { $_.Name -eq 'SML' -and $_.Enabled -eq $true -and $_.SemVersion })
        if ($sml.Count -ne 1) { throw 'Descriptor must declare an enabled versioned SML dependency.' }
        if ($SmrWindows -or [long]$descriptor.Version -ge 67) {
            $usesRange=$descriptor.SemVersion -ceq '0.3.0-beta.3' -or $descriptor.Version -ge 86; $gamePattern=if ($usesRange) { '\A>=([1-9][0-9]*)\z' } else { '\A([1-9][0-9]*)\.0\.0\z' }; [int]$changelist=0
            if ($descriptor.GameVersion -isnot [string] -or $descriptor.GameVersion -cnotmatch $gamePattern -or
                ![int]::TryParse($Matches[1],[ref]$changelist)) {
                if ($usesRange) { throw 'This release requires a GameVersion minimum in >=CL form.' }; throw 'This release requires one exact GameVersion changelist in CL.0.0 form.'
            }
            $smlReferences=@($descriptor.Plugins | Where-Object { $_.Name -eq 'SML' })
            $optionalFlag=$sml[0].PSObject.Properties['Optional']
            if ($smlReferences.Count -ne 1 -or $sml[0].Name -isnot [string] -or $sml[0].Enabled -isnot [bool] -or
                ($optionalFlag -and ($optionalFlag.Value -isnot [bool] -or $optionalFlag.Value))) {
                throw 'This release requires a single enabled nonoptional SML dependency.'
            }
            $smlVersion=$sml[0].SemVersion
            $stable='(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'
            $smlPattern=if ($usesRange) { '\A>=('+$stable+') <('+$stable+')\z' } else { '\A'+$stable+'\z' }
            if ($smlVersion -isnot [string] -or $smlVersion -cnotmatch $smlPattern) {
                if ($usesRange) { throw 'This release requires a bounded stable SML patch range using explicit >= and < comparators.' }
                throw 'This release requires an exact stable SML version in X.Y.Z form.'
            }
            if ($usesRange) {
                $lower=$null; $upper=$null
                if (![version]::TryParse($Matches[1],[ref]$lower) -or ![version]::TryParse($Matches[2],[ref]$upper) -or
                    $lower.Major -ne $upper.Major -or [long]$lower.Minor + 1 -ne $upper.Minor -or $upper.Build -ne 0) {
                    throw 'This release requires a bounded stable SML patch range ending before the next minor.'
                }
            } else {
                [uint32]$versionPart=0
                foreach ($part in $smlVersion.Split('.')) {
                    if (![uint32]::TryParse($part,[ref]$versionPart)) { throw 'Exact stable SML version parts must fit the native Windows version parser.' }
                }
            }
        }
        if ($ExpectedSmlVersion -and $sml[0].SemVersion -cne $ExpectedSmlVersion) { throw "SML version mismatch: expected $ExpectedSmlVersion, found $($sml[0].SemVersion)." }
        $shippingDll='Binaries/Win64/FactoryGameSteam-FactoryFPV-Win64-Shipping.dll'
        $required=@(
            'README.txt','THIRD_PARTY_NOTICES.txt','PilotArt-SOURCE.txt',
            $shippingDll,'Binaries/Win64/FactoryGameSteam-Win64-Shipping.modules',
            'Content/Fonts/VT323-Regular.ttf','Content/Fonts/OFL.txt','Content/Fonts/SOURCE.txt',
            'Content/Paks/Windows/FactoryFPVFactoryGame-Windows.pak',
            'Content/Paks/Windows/FactoryFPVFactoryGame-Windows.ucas',
            'Content/Paks/Windows/FactoryFPVFactoryGame-Windows.utoc'
        )
        foreach ($requiredFile in $required) {
            if (!$entries.ContainsKey($requiredFile)) { throw "Missing required package file: $requiredFile" }
        }
        if (!$entries.ContainsKey('LICENSE.txt')) {
            if ($SmrWindows -or $descriptor.Version -ge 15) { throw 'Missing required package file: LICENSE.txt' }
            $warnings.Add('Historical package lacks the project code LICENSE.txt.')
        } elseif ((Read-EntryText $entries['LICENSE.txt']) -notmatch 'MIT License') { throw 'Project LICENSE.txt does not identify the MIT license.' }
        $thirdPartyNotices=Read-EntryText $entries['THIRD_PARTY_NOTICES.txt']
        if ($thirdPartyNotices -notmatch 'invilso') { throw 'Flight-model attribution is missing from THIRD_PARTY_NOTICES.txt.' }
        $requiresMinHook=$SmrWindows -or $descriptor.Version -ge 24
        if ($descriptor.SemVersion -match '^0\.3\.0-alpha\.(\d+)(?:\+.*)?$') {
            [long]$alphaNumber=0
            if (![long]::TryParse($Matches[1],[ref]$alphaNumber) -or $alphaNumber -ge 13) { $requiresMinHook=$true }
        }
        if ($requiresMinHook) {
            foreach ($name in @('MinHook-LICENSE.txt','MinHook-SOURCE.txt')) {
                if (!$entries.ContainsKey($name)) { throw "Missing required package file: $name" }
            }
            # Match the complete canonical upstream license, rather than merely
            # accepting a copyright heading with permissions/HDE terms removed.
            $minHookLicense=$entries['MinHook-LICENSE.txt']
            $licenseStream=$minHookLicense.Open()
            try { $licenseHash=Get-StreamSha256 $licenseStream } finally { $licenseStream.Dispose() }
            if ($minHookLicense.Length -ne 4365 -or $licenseHash -cne 'D5C2224982B0B95A16B098A561335FA93F3EAF4D0AA964B7843EDB986DF78DC8') {
                throw 'MinHook-LICENSE.txt must reproduce the complete reviewed BSD license, including its permission clauses and both HDE notices.'
            }
            $minHookSource=Read-EntryText $entries['MinHook-SOURCE.txt']
            if ($minHookSource -notmatch '(?m)^Upstream: https://github\.com/TsudaKageyu/minhook\r?$' -or
                $minHookSource -notmatch '(?m)^Tag: v1\.3\.4\r?$' -or
                $minHookSource -notmatch '(?m)^Commit: c3fcafdc10146beb5919319d0683e44e3c30d537\r?$') {
                throw 'MinHook-SOURCE.txt must identify the reviewed upstream URL, v1.3.4 tag and exact pinned commit.'
            }
            $expectedMinHookSources=@{
                'LICENSE.txt'='4365 D5C2224982B0B95A16B098A561335FA93F3EAF4D0AA964B7843EDB986DF78DC8'
                'include/MinHook.h'='7530 62DFF05E63155C6BF8135C36A0D79DEDBDCAAEDE9DA26FE38DAF0BEA34323E38'
                'src/buffer.c'='9814 0AB484D7870C3A8E7A3A1EE61E2070072CF445ED85B619D4C4207FED34356D99'
                'src/buffer.h'='1820 9769702BD625249E59A19EDE05C84365FCC7707E1FA0E5DF08DF42227CEE13E3'
                'src/hook.c'='26626 EDCCE4C81985D7DD5B73FEAE96D6498C8F749B1BCA4C3D2D9926EA9A17A84755'
                'src/trampoline.c'='10718 F13A169F803FF5A8E45C58CE668B4377A9878C0FC4452369B8A1325065186B2B'
                'src/trampoline.h'='3759 53ED9934492320617A27BFD952FFE7F5B7A4A1D09963D4512447082FE7B727B4'
                'src/hde/hde64.c'='9507 824EAFA315322E6DA105A7CE4EC1FC0E0ADEEE0106D32152FBB0B59E709BD15C'
                'src/hde/hde64.h'='2602 E99AA4997BDA14B534C614C3D8CB78A72C4ACA91A1212C8B03EC605D1D75E36E'
                'src/hde/pstdint.h'='1662 604D1CDF45C5A95BC9CF1BBF39CA05EF83013541101D34971C5CD7577E3D5247'
                'src/hde/table64.h'='3577 B774446D2F110CE954FB0A710F4693C5562DDBD8D56FE84106F2EE80DB8B50A2'
            }
            $sourceInventory=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
            foreach ($row in [regex]::Matches($minHookSource,'(?m)^([A-Fa-f0-9]{64})[ \t]+([0-9]+)[ \t]+([^\r\n]+)\r?$')) {
                $relative=$row.Groups[3].Value.Trim()
                if ($sourceInventory.ContainsKey($relative)) { throw 'MinHook-SOURCE.txt duplicates a pinned source inventory entry.' }
                $sourceInventory.Add($relative,$row.Groups[2].Value+' '+$row.Groups[1].Value.ToUpperInvariant())
            }
            if ($sourceInventory.Count -ne $expectedMinHookSources.Count) { throw 'MinHook-SOURCE.txt must include the complete pinned source SHA256 inventory.' }
            foreach ($relative in $expectedMinHookSources.Keys) {
                if (!$sourceInventory.ContainsKey($relative) -or $sourceInventory[$relative] -cne $expectedMinHookSources[$relative]) {
                    throw "MinHook-SOURCE.txt differs from the pinned source SHA256 inventory: $relative"
                }
            }
            if ($thirdPartyNotices -notmatch '\bMinHook\b') { throw 'MinHook attribution is missing from THIRD_PARTY_NOTICES.txt.' }
        }
        if ((Read-EntryText $entries['Content/Fonts/OFL.txt']) -notmatch 'SIL OPEN FONT LICENSE') { throw 'The bundled font license is not the SIL OFL.' }
        $readme=Read-EntryText $entries['README.txt']
        if (($readme -split '\r?\n',2)[0] -notmatch [regex]::Escape([string]$descriptor.VersionName)) {
            $warnings.Add("README.txt first line does not identify package version $($descriptor.VersionName).")
        }
        $moduleMap=Read-EntryText $entries['Binaries/Win64/FactoryGameSteam-Win64-Shipping.modules'] | ConvertFrom-Json
        if ($moduleMap.BuildId -ne 'SML' -or $moduleMap.Modules.FactoryFPV -ne [IO.Path]::GetFileName($shippingDll)) {
            throw 'Shipping .modules mapping does not match the FactoryFPV DLL and SML build ID.'
        }
        $reader=[IO.BinaryReader]::new($entries[$shippingDll].Open())
        try {
            $dos=$reader.ReadBytes(64)
            if ($dos.Length -ne 64 -or $dos[0] -ne 0x4D -or $dos[1] -ne 0x5A) { throw 'Shipping DLL has no valid DOS/PE header.' }
            $peOffset=[BitConverter]::ToInt32($dos,60)
            if ($peOffset -lt 64 -or $peOffset -gt 1MB -or $peOffset -gt $entries[$shippingDll].Length-26) { throw 'Shipping DLL PE offset is invalid.' }
            [void]$reader.ReadBytes($peOffset-64)
            if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) { throw 'Shipping DLL must be a PE AMD64 binary.' }
            [void]$reader.ReadBytes(16)
            if (!(($reader.ReadUInt16()) -band 0x2000) -or $reader.ReadUInt16() -ne 0x20B) { throw 'Shipping binary must be a 64-bit DLL.' }
        } finally { $reader.Dispose() }
        $reader=[IO.BinaryReader]::new($entries['Content/Fonts/VT323-Regular.ttf'].Open())
        try {
            $fontHeader=$reader.ReadBytes(4)
            if ($fontHeader.Length -ne 4 -or [BitConverter]::ToString($fontHeader) -notin @('00-01-00-00','4F-54-54-4F')) { throw 'VT323-Regular.ttf is not a TrueType/OpenType font.' }
        } finally { $reader.Dispose() }
        foreach ($name in @($entries.Keys | Sort-Object)) {
            $entryStream=$entries[$name].Open()
            try { $hash=Get-StreamSha256 $entryStream } finally { $entryStream.Dispose() }
            $files.Add([pscustomobject]@{Path=$name;Bytes=$entries[$name].Length;Sha256=$hash})
        }
    } finally { $zip.Dispose() }
} finally { $archiveStream.Dispose() }

$checksumVerified=$false
if ($ExpectedSha256) {
    if ($archiveHash -ne $ExpectedSha256) { throw "Archive SHA256 mismatch: expected $ExpectedSha256, found $archiveHash." }
    $checksumVerified=$true
}
if ($ChecksumManifest) {
    $manifestPath=(Resolve-Path -LiteralPath $ChecksumManifest).Path
    $archiveName=[IO.Path]::GetFileName($archivePath)
    $matchesForArchive=@(foreach ($line in Get-Content -LiteralPath $manifestPath) {
        if (!$line.Trim() -or $line.TrimStart().StartsWith('#')) { continue }
        if ($line -notmatch '^([A-Fa-f0-9]{64})[ \t]+\*?(.+)$') { throw "Invalid SHA256 manifest line: $line" }
        if ($Matches[2].Trim().Equals($archiveName,[StringComparison]::OrdinalIgnoreCase)) { $Matches[1] }
    })
    if ($matchesForArchive.Count -ne 1) { throw "Checksum manifest must contain exactly one entry for $archiveName." }
    if ($matchesForArchive[0] -ne $archiveHash) { throw "Archive SHA256 mismatch against $manifestPath." }
    $checksumVerified=$true
}
foreach ($warning in $warnings) { Write-Warning $warning }
if ($Strict -and $warnings.Count) { throw "Strict verification failed with $($warnings.Count) warning(s)." }
$result=[pscustomobject]@{
    SchemaVersion=1;Archive=$archivePath;ArchiveSha256=$archiveHash;ChecksumVerified=$checksumVerified
    VersionName=$descriptor.VersionName;VersionCode=$descriptor.Version;GameVersion=$descriptor.GameVersion
    SmlVersion=$sml[0].SemVersion;FileCount=$files.Count;UncompressedBytes=$uncompressedBytes;MinHookNoticesVerified=$requiresMinHook
    Warnings=@($warnings.ToArray());Files=@($files.ToArray())
    Scope='ZIP structure and payload hashes; IoStore asset contents and gameplay are not verified.'
}
if ($ReportPath) {
    $buildRoot=[IO.Path]::GetFullPath((Join-Path $workspace 'build'))
    $reportTarget=if ([IO.Path]::IsPathRooted($ReportPath)) { [IO.Path]::GetFullPath($ReportPath) } else { [IO.Path]::GetFullPath((Join-Path $workspace $ReportPath)) }
    if (!$reportTarget.StartsWith($buildRoot+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetExtension($reportTarget) -ine '.json') { throw 'ReportPath must be a JSON file inside this workspace build directory.' }
    $reportParent=[IO.Path]::GetDirectoryName($reportTarget)
    for ($ancestor=$reportTarget;$ancestor -and $ancestor.Length -ge $buildRoot.Length;$ancestor=[IO.Path]::GetDirectoryName($ancestor)) {
        if ((Test-Path -LiteralPath $ancestor) -and ((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'ReportPath must not traverse a filesystem link.' }
    }
    New-Item -ItemType Directory -Path $reportParent -Force | Out-Null
    [IO.File]::WriteAllText($reportTarget,($result | ConvertTo-Json -Depth 6),[Text.UTF8Encoding]::new($false))
}
if ($PassThru) { $result } else {
    Write-Output "Verified Factory FPV $($result.VersionName): $($result.FileCount) files, $($result.UncompressedBytes) uncompressed bytes."
    Write-Output "SHA256 $archiveHash"
    Write-Output "External checksum verified: $checksumVerified. IoStore asset contents/gameplay require separate checks."
}
