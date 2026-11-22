[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$EngineRoot,
    [string]$StarterRoot,
    [ValidateRange(1,32)][int]$MaxParallelActions=2,
    [switch]$Package, [switch]$Preflight,
    [switch]$LegacyCL502094
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SyncModSource.ps1')
$source = Join-Path $PSScriptRoot '../Mods/FactoryFPV'
$pluginMetadata=Get-Content -LiteralPath (Join-Path $source 'FactoryFPV.uplugin') -Raw | ConvertFrom-Json
$baseline=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'build-baseline.json') -Raw | ConvertFrom-Json
$expectedChangelist=[uint32]0
$engineFloor=[uint32]0
$smlPin=[string]$baseline.SmlVersion
if (![uint32]::TryParse([string]$baseline.GameChangelist,[ref]$expectedChangelist) -or
    $expectedChangelist -eq 0 -or ![uint32]::TryParse([string]$baseline.MinEngineBuild,[ref]$engineFloor) -or
    $engineFloor -eq 0 -or $smlPin -cnotmatch '\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\z') {
    throw 'Invalid concrete build baseline.'
}
if ($LegacyCL502094) { throw 'Use the retained beta.2 checkout for legacy CL502094 builds.' }
$smlParsed=[version]$smlPin; $smlRuntime=">=$smlPin <$($smlParsed.Major).$($smlParsed.Minor+1).0"
if ($pluginMetadata.GameVersion -cne ">=$expectedChangelist") {
    throw "The runtime game minimum must match the tested build baseline CL$expectedChangelist."
}
if (!$StarterRoot) {
    $namedStarter=Join-Path $PSScriptRoot "../.deps/SatisfactoryModLoader-CL$expectedChangelist"
    $StarterRoot=if (Test-Path -LiteralPath $namedStarter -PathType Container) { $namedStarter } else { Join-Path $PSScriptRoot '../.deps/SatisfactoryModLoader' }
}
$engine = (Resolve-Path -LiteralPath $EngineRoot).Path
$starter = (Resolve-Path -LiteralPath $StarterRoot).Path
$project = Join-Path $starter 'FactoryGame.uproject'
$batches = Join-Path $engine 'Engine/Build/BatchFiles'
$build = Join-Path $batches 'Build.bat'
$uat = Join-Path $batches 'RunUAT.bat'
$engineVersionPath=Join-Path $engine 'Engine/Build/Build.version'
$smlDescriptorPath=Join-Path $starter 'Mods/SML/SML.uplugin'
$starterChangelistPath=Join-Path $starter 'Source/FactoryGame/currentVersion.txt'
if (!(Test-Path -LiteralPath $project -PathType Leaf) -or !(Test-Path -LiteralPath $build -PathType Leaf) -or
    !(Test-Path -LiteralPath $engineVersionPath -PathType Leaf) -or !(Test-Path -LiteralPath $smlDescriptorPath -PathType Leaf) -or
    !(Test-Path -LiteralPath $starterChangelistPath -PathType Leaf) -or
    ($Package -and !(Test-Path -LiteralPath $uat -PathType Leaf))) {
    throw 'Use the Satisfactory starter project and the installed Unreal 5.6.1-CSS engine root.'
}
$projectMetadata=Get-Content -LiteralPath $project -Raw | ConvertFrom-Json
$engineMetadata=Get-Content -LiteralPath $engineVersionPath -Raw | ConvertFrom-Json
$smlMetadata=Get-Content -LiteralPath $smlDescriptorPath -Raw | ConvertFrom-Json
$starterChangelist=(Get-Content -LiteralPath $starterChangelistPath -Raw).Trim()
if ($starterChangelist -cne [string]$expectedChangelist) {
    throw "Toolchain mismatch. Factory FPV requires starter headers for CL$expectedChangelist. This starter reports CL$starterChangelist."
}
if ($projectMetadata.EngineAssociation -ne '5.6.1-CSS' -or
    $engineMetadata.MajorVersion -ne 5 -or $engineMetadata.MinorVersion -ne 6 -or $engineMetadata.PatchVersion -ne 1 -or
    $engineMetadata.Changelist -lt $engineFloor -or $engineMetadata.BranchName -notlike '*5.6.1-CSS*' -or
    !@($projectMetadata.Modules | Where-Object { $_.Name -eq 'FactoryGame' -and $_.Type -eq 'Runtime' }).Count -or
    !@($projectMetadata.Modules | Where-Object { $_.Name -eq 'FactoryEditor' }).Count) {
    throw "Toolchain mismatch. Use the Satisfactory starter with UE 5.6.1-CSS build $engineFloor or newer."
}
$requiredSml=@($pluginMetadata.Plugins | Where-Object { $_.Name -ceq 'SML' })
if ($requiredSml.Count -ne 1 -or $requiredSml[0].Enabled -isnot [bool] -or !$requiredSml[0].Enabled -or $requiredSml[0].Optional -eq $true -or
    $requiredSml[0].SemVersion -isnot [string] -or $requiredSml[0].SemVersion -cne $smlRuntime) {
    throw "FactoryFPV.uplugin must require the tested SML minor series with runtime range $smlRuntime."
}
if ($smlMetadata.SemVersion -cne $smlPin -or $smlMetadata.VersionName -cne $smlPin) {
    throw "Toolchain mismatch. Build against SML $smlPin. The starter reports $($smlMetadata.SemVersion)."
}

if ($Preflight) {
    [pscustomobject]@{BuildChangelist=$expectedChangelist;BuildSml=$smlPin;EngineBuild=$engineMetadata.Changelist;RuntimeGame=$pluginMetadata.GameVersion;RuntimeSml=$requiredSml[0].SemVersion}
    return
}

# Build the pinned permissive dependency before mirroring its ignored library.
& (Join-Path $PSScriptRoot 'build-minhook.ps1')

# Mirror authoritative files, retaining the starter plugin's generated caches.
# Synchronization refuses outside-workspace or linked targets before mutation.
$stagedPlugin=Join-Path $starter 'Mods/FactoryFPV'
$sync=Sync-ModSource -SourcePath $source -DestinationPath $stagedPlugin
Write-Output "FactoryFPV source sync: $($sync.Copied) copied, $($sync.Unchanged) unchanged, $($sync.RemovedFiles) stale files removed."
$previousPSModulePath=$env:PSModulePath
try {
    # UBT launches Windows PowerShell 5 for SDK hooks. A PS7 host can otherwise
    # make that child import incompatible PS7 modules ahead of its own modules.
    $windowsModules=Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/Modules'
    $env:PSModulePath=$windowsModules+';'+$previousPSModulePath
    & $build FactoryEditor Win64 Development "-Project=$project" -WaitMutex '-Compiler=VisualStudio2022' "-MaxParallelActions=$MaxParallelActions"
    if ($LASTEXITCODE -ne 0) { throw "FactoryEditor build failed ($LASTEXITCODE)." }

    if ($Package) {
        $packageArgs = @(
            "-ScriptsForProject=$project", 'PackagePlugin', "-Project=$project", '-DLCName=FactoryFPV',
            '-Target=FactoryGameSteam', '-platform=Win64', '-clientconfig=Shipping', '-build',
            '-nocompileeditor', '-installed', '-utf8output', "-UbtArgs=-MaxParallelActions=$MaxParallelActions -Compiler=VisualStudio2022 -DisableAdaptiveUnity"
        )
        & $uat @packageArgs
        if ($LASTEXITCODE -ne 0) { throw "Alpakit packaging failed ($LASTEXITCODE)." }
        Get-ChildItem -LiteralPath (Join-Path $starter 'Saved/ArchivedPlugins/FactoryFPV') -Filter '*.zip'
    }
} finally {
    $env:PSModulePath=$previousPSModulePath
}
