#Requires -Version 7.2
# Generic private-checkout builder. The caller keeps ALL output in private runner
# logs and publishes only OutputDirectory after this script succeeds.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SourceRoot,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][ValidatePattern('\Av[0-9]+\.[0-9]+\.[0-9]+-[A-Za-z0-9][A-Za-z0-9.-]{0,60}\z')][string]$VersionTag,
    # A primary package remains private until its caller verifies the matching
    # companion run. Never package a companion-only test selection.
    [ValidateSet('full', 'primary')][string]$TestShard = 'full'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or -not $env:RUNNER_TEMP) {
    throw 'Use an explicitly invoked Windows GitHub Actions runner.'
}

function Ordinary([string]$Path, [bool]$Directory = $false) {
    $full = [IO.Path]::GetFullPath($Path)
    $attributes = [IO.File]::GetAttributes($full)
    if ((($attributes -band [IO.FileAttributes]::Directory) -ne 0) -ne $Directory) { throw 'Unexpected input file type.' }
    $node = $full
    while ($node) {
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked input paths are not supported.'
        }
        $node = Split-Path -Parent $node
        if ($node) { $attributes = [IO.File]::GetAttributes($node) }
    }
    return $full
}

function NewDirectory([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $ancestor = $full
    while (-not (Test-Path -LiteralPath $ancestor)) { $ancestor = Split-Path -Parent $ancestor }
    $null = Ordinary $ancestor $true
    $null = [IO.Directory]::CreateDirectory($full)
    return (Ordinary $full $true)
}

function Relative([string]$Base, [string]$Path) {
    $value = [IO.Path]::GetRelativePath($Base, $Path).Replace('\', '/')
    if ($value -match '(^/|\\|:|(^|/)\.\.?(/|$))') { throw 'A file escaped its input directory.' }
    return $value
}

function Hash([string]$Path) {
    return (Get-FileHash -LiteralPath (Ordinary $Path) -Algorithm SHA256).Hash.ToLowerInvariant()
}

function CMakePath([string]$Path) {
    # CMake writes compiler paths into generated .cmake files. Backslashes in
    # Windows runner paths (for example D:\a\_temp) become invalid \a escapes.
    # Inputs have already been validated by Ordinary; only normalize separators.
    return $Path.Replace('\', '/')
}

function NewText([string]$Path, [string]$Value) {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Value)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function CopyVerified([string]$From, [string]$To) {
    $before = Hash $From
    $null = NewDirectory (Split-Path -Parent $To)
    [IO.File]::Copy((Ordinary $From), $To, $false)
    if ((Hash $From) -cne $before -or (Hash $To) -cne $before) { throw 'A deployment input changed.' }
}

function CopyLegalTree([string]$From, [string]$To) {
    $base = Ordinary $From $true
    $files = @(Get-ChildItem -LiteralPath $base -Recurse -File -Force)
    if (-not $files.Count -or $files.Count -gt 20000) { throw 'Unexpected legal-material inventory.' }
    foreach ($item in Get-ChildItem -LiteralPath $base -Recurse -Force) {
        $null = Ordinary $item.FullName $item.PSIsContainer
    }
    foreach ($file in $files) { CopyVerified $file.FullName (Join-Path $To (Relative $base $file.FullName)) }
}

$source = Ordinary $SourceRoot $true
$native = Ordinary (Join-Path $source 'qt-native') $true
$output = [IO.Path]::GetFullPath($OutputDirectory)
if ($output -ieq $source -or $output.StartsWith($source + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Release output must be outside the private checkout.'
}
if ((Test-Path -LiteralPath $output) -and @(Get-ChildItem -LiteralPath (Ordinary $output $true) -Force).Count) {
    throw 'Release output must be a fresh empty directory.'
}
$null = NewDirectory $output
$stage = NewDirectory (Join-Path (Ordinary $env:RUNNER_TEMP $true) ('windows-release-' + [guid]::NewGuid().ToString('N')))
$logs = NewDirectory (Join-Path $env:RUNNER_TEMP 'private-build-logs/windows-stages')
$payload = NewDirectory (Join-Path $stage 'payload')
$legal = NewDirectory (Join-Path $stage 'legal-materials')
$scripts = Ordinary (Join-Path $native 'scripts') $true
$pwsh = Ordinary (Join-Path $PSHOME 'pwsh.exe')

# Each process has its own logs outside both payload and public output. Never
# stream compiler/test messages or these files to public workflow logs.
function RunProgram([string]$Program, [string[]]$Arguments, [string]$Label,
                    [int]$Minutes = 30, [hashtable]$ExtraEnvironment = @{}) {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = Ordinary $Program
    $psi.WorkingDirectory = $native
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $psi.ArgumentList.Add($argument) }
    foreach ($name in @('SOURCE_REPOSITORY', 'SOURCE_READ_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN')) {
        $null = $psi.Environment.Remove($name)
    }
    foreach ($name in $ExtraEnvironment.Keys) { $psi.Environment[$name] = [string]$ExtraEnvironment[$name] }
    $stdout = [IO.File]::Open((Join-Path $logs ($Label + '.stdout.log')), [IO.FileMode]::CreateNew)
    $stderr = [IO.File]::Open((Join-Path $logs ($Label + '.stderr.log')), [IO.FileMode]::CreateNew)
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw 'Could not start a release build step.' }
        $outTask = $process.StandardOutput.BaseStream.CopyToAsync($stdout)
        $errTask = $process.StandardError.BaseStream.CopyToAsync($stderr)
        if (-not $process.WaitForExit($Minutes * 60000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw 'A release build step timed out.'
        }
        $null = $outTask.GetAwaiter().GetResult()
        $null = $errTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw 'A release build step failed; private logs are retained on the runner.' }
    } finally { $stdout.Dispose(); $stderr.Dispose(); $process.Dispose() }
}

foreach ($script in @('ci-bootstrap.ps1', 'ci-build-test.ps1', 'fetch-qt-license-sources.ps1')) {
    $null = Ordinary (Join-Path $scripts $script)
}
$sourceCommit = (& git -C $source rev-parse --verify HEAD)
if ($LASTEXITCODE -ne 0 -or $sourceCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Could not identify the private source revision.' }
$python = Ordinary (Get-Command python -CommandType Application -ErrorAction Stop).Source
$cacheVerifier = Ordinary (Join-Path $PSScriptRoot 'verify-cache-inputs.py')
# Use the publisher's version policy rather than silently changing old tags.
$bundleFlag = Join-Path $stage 'windows-bundle-required.txt'
RunProgram $python @('-c', 'import sys; from pathlib import Path; sys.path.insert(0,sys.argv[1]); from release_support import windows_bundle_required; Path(sys.argv[3]).write_text("yes" if windows_bundle_required(sys.argv[2]) else "no", encoding="ascii")', $PSScriptRoot, $VersionTag, $bundleFlag) 'bundle-version-policy' 1
$bundlePolicy = [IO.File]::ReadAllText((Ordinary $bundleFlag))
if ($bundlePolicy -cnotin @('yes', 'no')) { throw 'Invalid Windows bundle policy.' }
$bundleRequired = $bundlePolicy -ceq 'yes'
RunProgram $pwsh @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path $scripts 'ci-bootstrap.ps1'), '-Run') 'bootstrap'
RunProgram $python @($cacheVerifier, '--kind', 'windows-archives', '--source-root', $source, '--cache-root', (Join-Path $env:RUNNER_TEMP 'mcl-ci-archives')) 'verify-toolchain-cache'
if ($env:GITHUB_OUTPUT) { [IO.File]::AppendAllText($env:GITHUB_OUTPUT, "toolchain_verified=true`n", [Text.UTF8Encoding]::new($false)) }
# Acquire and validate legal inputs before the long build/test gate. A later
# application failure can still retain these verified public download bytes.
RunProgram $pwsh @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path $scripts 'fetch-qt-license-sources.ps1'), '-Run') 'qt-legal-materials'
RunProgram $python @($cacheVerifier, '--kind', 'qt-source-archives', '--source-root', $source) 'verify-source-cache'
if ($env:GITHUB_OUTPUT) { [IO.File]::AppendAllText($env:GITHUB_OUTPUT, "legal_archives_verified=true`n", [Text.UTF8Encoding]::new($false)) }
$testArguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path $scripts 'ci-build-test.ps1'), '-Run', '-Mode', 'dynamic')
# Omitting the new parameter in full mode keeps generic use with older source
# tags compatible. The sharded prerelease workflow checks support beforehand.
if ($TestShard -ceq 'primary') { $testArguments += @('-TestShard', 'primary') }
# The release identity the update check compares with the public releases,
# derived exactly like the Linux builds and the Windows companion
# (release_identity.py). A source whose driver predates the parameter is
# built without one, as before.
$identityFile = Join-Path $env:RUNNER_TEMP 'mcl-release-identity.txt'
RunProgram $python @('-c', 'import sys; from pathlib import Path; sys.path.insert(0,sys.argv[1]); from release_identity import release_identity; Path(sys.argv[3]).write_text(release_identity(sys.argv[2]), encoding="ascii")', $PSScriptRoot, $VersionTag, $identityFile) 'release-identity' 1
$releaseIdentity = [IO.File]::ReadAllText($identityFile).Trim()
$tokens = $null; $parseErrors = $null
$driverAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'ci-build-test.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'The source build driver does not parse.' }
$driverParameters = @($driverAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
if ($releaseIdentity -and $driverParameters -ccontains 'ReleaseIdentity') { $testArguments += @('-ReleaseIdentity', $releaseIdentity) }
RunProgram $pwsh $testArguments 'build-and-local-tests' 100 @{ GITHUB_SHA = $sourceCommit }

$qt = Ordinary (Join-Path $native '.tools/Qt/6.8.3/mingw_64') $true
$mingw = Ordinary (Join-Path $native '.tools/Qt/Tools/mingw1310_64') $true
$qtSources = Ordinary (Join-Path $native '.tools/Qt/6.8.3/Src') $true
$exe = Ordinary (Join-Path $native 'build-ci/mclauncher-qt.exe')
$windeployqt = Ordinary (Join-Path $qt 'bin/windeployqt.exe')
$toolPath = (Join-Path $qt 'bin') + ';' + (Join-Path $mingw 'bin') + ";$env:SystemRoot\System32;$env:SystemRoot"
$buildCache = [IO.File]::ReadAllText((Ordinary (Join-Path $native 'build-ci/CMakeCache.txt')))
if ($buildCache -notmatch '(?m)^CMAKE_BUILD_TYPE:STRING=Release\s*$' -or
    $buildCache -notmatch '(?m)^MCL_STATIC_RELEASE:BOOL=OFF\s*$') { throw 'Expected a dynamic Release application.' }
CopyVerified $exe (Join-Path $payload 'mclauncher-qt.exe')
RunProgram (Join-Path $mingw 'bin/strip.exe') @('--strip-debug', (Join-Path $payload 'mclauncher-qt.exe')) 'strip-application' 5 @{ PATH = $toolPath }
RunProgram $windeployqt @('--release', '--compiler-runtime', '--qmldir', (Ordinary (Join-Path $native 'src/ui') $true), '--dir', $payload, (Join-Path $payload 'mclauncher-qt.exe')) 'deploy-runtime' 10 @{ PATH = $toolPath }
foreach ($dll in @('libgcc_s_seh-1.dll', 'libstdc++-6.dll', 'libwinpthread-1.dll')) {
    $expected = Ordinary (Join-Path $mingw ('bin/' + $dll))
    $target = Join-Path $payload $dll
    if (Test-Path -LiteralPath $target) {
        if ((Hash $target) -cne (Hash $expected)) { throw 'Unexpected compiler runtime version.' }
    } else { CopyVerified $expected $target }
}
foreach ($required in @('mclauncher-qt.exe', 'Qt6Core.dll', 'Qt6Gui.dll', 'Qt6Network.dll', 'Qt6Qml.dll', 'Qt6Quick.dll', 'platforms/qwindows.dll', 'imageformats/qwebp.dll')) {
    $null = Ordinary (Join-Path $payload $required)
}
# windeployqt copies whole SDK module trees. The application fixes the Basic
# style and never loads Qt's own translations or QML debugging, so the other
# styles and these files can never be loaded. Nothing
# that stays links against anything removed here.
$UnusedRuntimeEntries = @(
    'qml/QtQuick/Controls/FluentWinUI3', 'qml/QtQuick/Controls/Fusion', 'qml/QtQuick/Controls/Imagine',
    'qml/QtQuick/Controls/Material', 'qml/QtQuick/Controls/Universal', 'qml/QtQuick/Controls/Windows',
    'qml/QtQuick/Controls/designer', 'qml/QtQuick/NativeStyle',
    'qml/QtQuick/Dialogs/quickimpl/qml/+Fusion', 'qml/QtQuick/Dialogs/quickimpl/qml/+Imagine',
    'qml/QtQuick/Dialogs/quickimpl/qml/+Material', 'qml/QtQuick/Dialogs/quickimpl/qml/+Universal',
    'qml/QtQuick/LocalStorage', 'qml/QtQuick/Particles', 'qml/QtQuick/VectorImage', 'qml/QtQml/XmlListModel',
    'Qt6QuickControls2FluentWinUI3StyleImpl.dll', 'Qt6QuickControls2Fusion.dll', 'Qt6QuickControls2FusionStyleImpl.dll',
    'Qt6QuickControls2Imagine.dll', 'Qt6QuickControls2ImagineStyleImpl.dll', 'Qt6QuickControls2Material.dll',
    'Qt6QuickControls2MaterialStyleImpl.dll', 'Qt6QuickControls2Universal.dll', 'Qt6QuickControls2UniversalStyleImpl.dll',
    'Qt6QuickControls2WindowsStyleImpl.dll',
    'translations', 'qmltooling'
)
function RemoveUnusedRuntime([string]$RuntimeDirectory) {
    $runtimeRoot = Ordinary $RuntimeDirectory $true
    foreach ($entry in $UnusedRuntimeEntries) {
        $path = Join-Path $runtimeRoot $entry
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $directory = (Get-Item -LiteralPath $path -Force).PSIsContainer
        $null = Ordinary $path $directory
        if ($directory) {
            foreach ($item in Get-ChildItem -LiteralPath $path -Recurse -Force) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'A linked runtime entry cannot be removed safely.' }
            }
            Remove-Item -LiteralPath $path -Recurse -Force
        } else {
            [IO.File]::Delete($path)
        }
    }
    foreach ($required in @('qml/QtQuick/Controls/Basic/qmldir', 'qml/QtQuick/Controls/impl/qmldir', 'Qt6QuickControls2Basic.dll',
                            'Qt6QuickControls2BasicStyleImpl.dll', 'qml/QtQuick/Dialogs/qmldir')) {
        $null = Ordinary (Join-Path $runtimeRoot $required)
    }
}
RemoveUnusedRuntime $payload

# Only Qt's public SDK may supply loose QML/JS modules. Application resources
# stay inside the binary; a relative application import must not become an
# unintended loose source file in the distributable.
function AssertPublicQmlFiles([string]$RuntimeDirectory, [string]$QtDirectory) {
    $runtimeRoot = Ordinary $RuntimeDirectory $true
    $sdkQmlRoot = Ordinary (Join-Path $QtDirectory 'qml') $true
    $qmlExtensions = @('.qml', '.js', '.mjs', '.qmltypes', '.metainfo')
    foreach ($file in Get-ChildItem -LiteralPath $runtimeRoot -Recurse -File) {
        if ($file.Name -cne 'qmldir' -and $file.Extension.ToLowerInvariant() -notin $qmlExtensions) { continue }
        $relative = Relative $runtimeRoot $file.FullName
        if (-not $relative.StartsWith('qml/', [StringComparison]::Ordinal)) {
            throw 'A loose QML/JS file is outside the public Qt module directory.'
        }
        # Verify only deployed modules, at their exact public SDK paths. The
        # complete unused SDK tree is neither hashed nor admitted by content.
        $sdkFile = Join-Path $sdkQmlRoot $relative.Substring(4)
        if ((Hash $file.FullName) -cne (Hash $sdkFile)) {
            throw 'A loose QML/JS file did not originate from its public Qt SDK path.'
        }
    }
}
AssertPublicQmlFiles $payload $qt

# The source acquisition script extracts only public Qt legal material from
# locked official archives; no application source or build evidence is copied.
foreach ($module in @('qtbase', 'qtdeclarative', 'qtsvg', 'qtimageformats')) {
    $moduleRoot = Ordinary (Join-Path $qtSources $module) $true
    $versionFile = Ordinary (Join-Path $moduleRoot '.cmake.conf')
    if ([IO.File]::ReadAllText($versionFile) -notmatch 'set\(QT_REPO_MODULE_VERSION\s+"6\.8\.3"\)') {
        throw 'Unexpected Qt legal-material version.'
    }
    CopyLegalTree (Join-Path $moduleRoot 'LICENSES') (Join-Path $legal ('licenses/Qt/' + $module + '/LICENSES'))
    $thirdParty = Join-Path $moduleRoot 'src/3rdparty'
    if (Test-Path -LiteralPath $thirdParty) {
        CopyLegalTree $thirdParty (Join-Path $legal ('licenses/Qt/' + $module + '/third-party'))
    }
}
foreach ($name in @('LGPL-3.0-only.txt', 'GPL-3.0-only.txt')) {
    if ([IO.File]::ReadAllText((Ordinary (Join-Path $legal ('licenses/Qt/qtbase/LICENSES/' + $name)))).Length -lt 5000) {
        throw 'Incomplete Qt license text.'
    }
}
foreach ($group in @('gcc', 'mingw-w64', 'winpthreads')) {
    CopyLegalTree (Join-Path $mingw ('licenses/' + $group)) (Join-Path $legal ('licenses/MinGW/' + $group))
}
foreach ($pair in @(
    @('third_party/miniz/LICENSE', 'licenses/miniz/LICENSE.txt'),
    @('third_party/koring/LICENSE', 'licenses/koring/LICENSE'),
    @('third_party/koring/README.md', 'licenses/koring/README.md'),
    @('third_party/fonts/roboto/OFL.txt', 'licenses/fonts/roboto/OFL.txt'),
    @('third_party/fonts/roboto/README.md', 'licenses/fonts/roboto/README.md'),
    @('third_party/fonts/material-symbols/LICENSE', 'licenses/fonts/material-symbols/LICENSE'),
    @('third_party/fonts/material-symbols/README.md', 'licenses/fonts/material-symbols/README.md')
)) { CopyVerified (Join-Path $native $pair[0]) (Join-Path $legal $pair[1]) }

$notice = @"
Little Craft Launcher $VersionTag - Windows x64 pre-release

Extract this entire archive to a writable directory and run mclauncher-qt.exe.
Keep the runtime DLLs and plugin/QML directories alongside the executable.
This pre-release is unsigned. It includes no Java runtime, game files, accounts,
tokens, saves, application data, private build logs, or application source tree.

Qt 6.8.3 is dynamically linked. The Qt DLLs/plugins are replaceable: keep a
backup, obtain or build compatible Qt 6.8.3 MinGW x64 libraries with the same
modules/ABI, and replace the corresponding DLLs/plugins in this extracted
directory while the launcher is closed. No signature check prevents replacing
these Qt components. Qt legal texts and third-party notices are in licenses/.
Unmodified upstream Qt source is available at:
https://download.qt.io/archive/qt/6.8/6.8.3/submodules/
https://download.qt.io/archive/qt/6.8/6.8.3/
The separate SUPPORTING_MATERIALS.zip contains these legal notices and dynamic
Qt replacement instructions; it contains no application source or relink objects.

This runtime package does not grant an open-source license to the application.
Microsoft login requires a project-authorized Client ID; this build retains the
source revision's existing configuration. See the pre-release page for its status.
The packaged GUI startup/close check does not verify Minecraft or live login.
"@
if ($bundleRequired) {
    $notice = $notice.Replace(
        'Extract this entire archive to a writable directory and run mclauncher-qt.exe.',
        "The downloaded ZIP contains one mclauncher-qt.exe with its runtime embedded.`nExtract that EXE and run it; the full runtime is prepared in a per-user cache.`nThis does not change signing or SmartScreen reputation.`n`nFor compatible Qt library replacement or direct access to these materials, run:`n  mclauncher-qt.exe --extract-runtime <fresh-directory>`nKeep the extracted runtime DLLs and plugin/QML directories together, replace`ncompatible Qt libraries while closed, then run the extracted inner EXE directly.")
}
# Compact packing is test-only until all publication verifiers have the pinned decoder.
$compactBundle = $bundleRequired -and $env:LCL_TEST_COMPACT_BUNDLE -ceq '1'
if ($compactBundle) {
    $zstdLicenseDir = NewDirectory (Join-Path $legal 'licenses/zstd')
    CopyVerified (Join-Path $PSScriptRoot 'licenses/zstd-1.5.7-BSD.txt') (Join-Path $zstdLicenseDir 'LICENSE.txt')
    $notice += "`nThe standalone bootstrap includes Zstandard 1.5.7 under the BSD license; see licenses/zstd/LICENSE.txt.`n"
}
NewText (Join-Path $legal 'README.txt') $notice
CopyLegalTree $legal $payload
[IO.Compression.ZipFile]::CreateFromDirectory($legal, (Join-Path $payload 'SUPPORTING_MATERIALS.zip'), [IO.Compression.CompressionLevel]::Optimal, $false)

function Inventory([string]$Directory) {
    $result = [Collections.Generic.List[object]]::new()
    $items = @(Get-ChildItem -LiteralPath $Directory -Recurse -Force)
    if ($items.Count -gt 50000) { throw 'Deployment inventory is unexpectedly large.' }
    foreach ($item in $items) {
        $null = Ordinary $item.FullName $item.PSIsContainer
        $relative = Relative $Directory $item.FullName
        if ($relative -match '(^|/)(\.git|\.github|build[^/]*|Testing|CMakeFiles|mclauncher-data|\.minecraft|saves|versions|libraries|natives|private-logs)(/|$)' -or
            $relative -match '(^|/)(secrets?|state|accounts?|credentials?|tokens?)([._-]|/|$)' -or
            $relative -match '(?i)\.(pem|key|pfx|p12|enc|sqlite|db|log|jar|7z)$') {
            throw 'A forbidden source, state, credential or build artifact entered the runtime stage.'
        }
        if ($item.PSIsContainer) { continue }
        if (-not $relative.StartsWith('licenses/', [StringComparison]::Ordinal)) {
            $extension = $item.Extension.ToLowerInvariant()
            if ($item.Name -cne 'qmldir' -and $extension -notin @('.exe', '.dll', '.qml', '.js', '.mjs', '.qmltypes', '.metainfo', '.qm', '.rcc', '.conf', '.json', '.txt', '.zip', '.png', '.svg', '.jpg', '.jpeg', '.webp', '.gif', '.ttf', '.otf', '.qsb', '.qmlc', '.jsc')) {
                throw 'Unexpected file type in the runtime stage.'
            }
            if (($extension -eq '.exe' -and $relative -cne 'mclauncher-qt.exe') -or
                ($extension -eq '.zip' -and $relative -cne 'SUPPORTING_MATERIALS.zip')) {
                throw 'Unexpected executable or nested archive in the runtime stage.'
            }
        }
        $result.Add([ordered]@{ path = $relative; size = $item.Length; sha256 = (Hash $item.FullName) })
    }
    return @($result | Sort-Object path)
}
function WriteRuntimeMetadata([string]$Directory, [string]$Tag) {
    $records = @(Inventory $Directory)
    $manifest = Join-Path $Directory 'runtime-manifest.json'
    NewText $manifest ([ordered]@{
        schema = 1; version = $Tag; platform = 'windows-x64'; qt = '6.8.3'; linkage = 'dynamic'
        files = $records
    } | ConvertTo-Json -Depth 6)
    # Only the newly created manifest changed. Add its verified record rather
    # than rehashing every DLL, QML module and license just to write the sums.
    $records += [ordered]@{ path = 'runtime-manifest.json'; size = (Get-Item -LiteralPath (Ordinary $manifest)).Length; sha256 = (Hash $manifest) }
    $records = @($records | Sort-Object path)
    NewText (Join-Path $Directory 'SHA256SUMS.txt') (($records | ForEach-Object { $_.sha256 + '  ' + $_.path }) -join "`n")
    # Retain the complete post-metadata inventory before compression, followed
    # by fresh-extraction identity checks before and after the GUI smoke test.
    $complete = @(Inventory $Directory)
    $covered = @($complete | Where-Object { $_.path -cne 'SHA256SUMS.txt' })
    if ($covered.Count -ne $records.Count) { throw 'Runtime files changed while writing metadata.' }
    $expected = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($record in $records) { $expected.Add($record.path, $record) }
    foreach ($record in $covered) {
        if (-not $expected.ContainsKey($record.path) -or $record.size -ne $expected[$record.path].size -or
            $record.sha256 -cne $expected[$record.path].sha256) { throw 'Runtime metadata no longer matches its files.' }
    }
    return $complete
}
$records = @(WriteRuntimeMetadata $payload $VersionTag)
$archiveName = 'LittleCraftLauncher-' + $VersionTag + '-windows-x64.zip'
$archivePath = Join-Path $stage $archiveName
[IO.Compression.ZipFile]::CreateFromDirectory($payload, $archivePath, [IO.Compression.CompressionLevel]::Optimal, $false)

# Validate a fresh extraction of the actual distributable. All runtime state and
# diagnostics are outside that extraction; the SDK is absent from the child PATH.
$extracted = Join-Path $stage 'fresh-extraction'
[IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $extracted)
function VerifyExtraction {
    $actual = @(Inventory $extracted)
    if ($actual.Count -ne $records.Count) { throw 'Archive extraction inventory differs.' }
    for ($index = 0; $index -lt $records.Count; $index++) {
        if ($actual[$index].path -cne $records[$index].path -or $actual[$index].size -ne $records[$index].size -or
            $actual[$index].sha256 -cne $records[$index].sha256) { throw 'Archive extraction identity differs.' }
    }
}
VerifyExtraction
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PackagedGuiWindow {
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
}
'@
$dataRoot = Join-Path $stage 'smoke-data'
$psi = [Diagnostics.ProcessStartInfo]::new()
$psi.FileName = Join-Path $extracted 'mclauncher-qt.exe'
$psi.WorkingDirectory = $extracted
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
$psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
$psi.ArgumentList.Add('--data-root')
$psi.ArgumentList.Add($dataRoot)
foreach ($name in @($psi.Environment.Keys | Where-Object { $_ -match '^(QT|QML|MCL|MCLAUNCHER)' -or $_ -in @('SOURCE_REPOSITORY', 'SOURCE_READ_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN') })) {
    $null = $psi.Environment.Remove($name)
}
$psi.Environment['PATH'] = "$env:SystemRoot\System32;$env:SystemRoot"
$psi.Environment['QT_QPA_PLATFORM'] = 'windows'
$psi.Environment['QT_QUICK_BACKEND'] = 'software'
$psi.Environment['QML_DISABLE_DISK_CACHE'] = '1'
$process = [Diagnostics.Process]::new()
$process.StartInfo = $psi
$stdoutTask = $null
$stderrTask = $null
$started = $false
try {
    if (-not $process.Start()) { throw 'The packaged application could not start.' }
    $started = $true
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $window = [IntPtr]::Zero
    while ($watch.Elapsed.TotalSeconds -lt 30 -and -not $process.HasExited) {
        $process.Refresh()
        if ($process.MainWindowHandle -ne [IntPtr]::Zero -and $process.MainWindowTitle -like '*Little Craft Launcher*' -and
            [PackagedGuiWindow]::IsWindowVisible($process.MainWindowHandle)) {
            $window = $process.MainWindowHandle
            break
        }
        $null = $process.WaitForExit(100)
    }
    if ($window -eq [IntPtr]::Zero -or $process.WaitForExit(1500)) { throw 'The packaged GUI did not remain visible.' }
    [uint32]$owner = 0
    $null = [PackagedGuiWindow]::GetWindowThreadProcessId($window, [ref]$owner)
    if ($owner -ne $process.Id) { throw 'GUI window ownership differs.' }
    $modules = @($process.Modules)
    $runtimes = @($modules | Where-Object { $_.ModuleName -match '^(Qt6.*|libgcc_s_seh-1|libstdc\+\+-6|libwinpthread-1|qwindows)\.dll$' })
    foreach ($module in $runtimes) {
        if (-not ([IO.Path]::GetFullPath($module.FileName)).StartsWith($extracted + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The packaged GUI used a runtime outside its extraction.'
        }
    }
    foreach ($required in @('Qt6Core.dll', 'Qt6Gui.dll', 'Qt6Qml.dll', 'Qt6Quick.dll', 'qwindows.dll')) {
        if (-not @($runtimes | Where-Object ModuleName -eq $required).Count) { throw 'A required packaged runtime was not observed.' }
    }
    if (-not [PackagedGuiWindow]::PostMessage($window, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) -or
        -not $process.WaitForExit(15000) -or $process.ExitCode -ne 0) { throw 'The packaged GUI did not close normally.' }
    $state = [IO.File]::ReadAllText((Ordinary (Join-Path $dataRoot 'state.json'))) | ConvertFrom-Json
    if (@($state.accounts).Count -ne 0 -or @($state.instances).Count -ne 0) { throw 'Unexpected accounts or instances in the isolated smoke data.' }
    VerifyExtraction
} finally {
    if ($started -and -not $process.HasExited) { $process.Kill($true); $process.WaitForExit() }
    if ($null -ne $stdoutTask) { NewText (Join-Path $logs 'packaged-gui.stdout.log') $stdoutTask.GetAwaiter().GetResult() }
    if ($null -ne $stderrTask) { NewText (Join-Path $logs 'packaged-gui.stderr.log') $stderrTask.GetAwaiter().GetResult() }
    $process.Dispose()
}

$finalArchive = $archivePath
if ($bundleRequired) {
    # Preserve the verified dynamic Qt deployment above as the complete embedded
    # payload, including legal materials, inventory and checksums. Build only the
    # small standalone bootstrap with the existing pinned native toolchain.
    $bundleTools = Ordinary (Join-Path $PSScriptRoot 'windows_bundle_format.py')
    $bundleSmoke = Ordinary (Join-Path $PSScriptRoot 'smoke-windows-bundle.ps1')
    $bundleSource = Ordinary (Join-Path $native 'windows-bundle') $true
    $bundleIndex = Join-Path $stage 'windows-bundle.index'
    $embeddedPayload = $archivePath
    if ($compactBundle) {
        $embeddedPayload = Join-Path $stage 'windows-runtime.zst'
        RunProgram $python @($bundleTools, 'compact-payload', '--payload', $archivePath, '--tag', $VersionTag, '--output', $embeddedPayload) 'bundle-compression' 5
    }
    RunProgram $python @($bundleTools, 'create-index', '--payload', $embeddedPayload, '--tag', $VersionTag, '--output', $bundleIndex) 'bundle-index' 5
    $null = Ordinary $bundleIndex
    $cmake = Ordinary (Join-Path $native '.tools/Qt/Tools/CMake_64/bin/cmake.exe')
    $ninja = Ordinary (Join-Path $native '.tools/Qt/Tools/Ninja/ninja.exe')
    $bundleBuild = Join-Path $stage 'bundle-build'
    $configure = @('-S', $bundleSource, '-B', $bundleBuild, '-G', 'Ninja',
        "-DCMAKE_MAKE_PROGRAM=$(CMakePath $ninja)", "-DCMAKE_C_COMPILER=$(CMakePath (Ordinary (Join-Path $mingw 'bin/gcc.exe')))",
        "-DCMAKE_CXX_COMPILER=$(CMakePath (Ordinary (Join-Path $mingw 'bin/g++.exe')))",
        "-DCMAKE_RC_COMPILER=$(CMakePath (Ordinary (Join-Path $mingw 'bin/windres.exe')))",
        '-DCMAKE_BUILD_TYPE=Release', '-DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF',
        '-DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF', "-DMCL_BUNDLE_PAYLOAD=$(CMakePath $embeddedPayload)",
        "-DMCL_BUNDLE_INDEX=$(CMakePath $bundleIndex)", "-DMCL_BUNDLE_RELEASE_TAG=$VersionTag")
    RunProgram $cmake $configure 'bundle-configure' 5 @{ PATH = $toolPath }
    RunProgram $cmake @('--build', $bundleBuild, '--parallel', '2') 'bundle-build' 10 @{ PATH = $toolPath }
    RunProgram (Ordinary (Join-Path $native '.tools/Qt/Tools/CMake_64/bin/ctest.exe')) @('--test-dir', $bundleBuild, '--output-on-failure', '-C', 'Release') 'bundle-native-tests' 2 @{ PATH = $toolPath }
    $outerExe = Ordinary (Join-Path $bundleBuild 'mclauncher-qt.exe')
    RunProgram $python @($bundleTools, 'inspect', '--exe', $outerExe, '--tag', $VersionTag) 'bundle-pe-validation' 5
    $oneFile = NewDirectory (Join-Path $stage 'single-executable')
    CopyVerified $outerExe (Join-Path $oneFile 'mclauncher-qt.exe')
    $finalArchive = Join-Path $stage 'single-executable.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($oneFile, $finalArchive, [IO.Compression.CompressionLevel]::Optimal, $false)
    RunProgram $python @($bundleTools, 'inspect-zip', '--archive', $finalArchive, '--tag', $VersionTag) 'bundle-final-zip-validation' 5
    # Exercise the actual final ZIP extraction with only the outer executable.
    $bundleExtracted = Join-Path $stage 'single-executable-extraction'
    [IO.Compression.ZipFile]::ExtractToDirectory($finalArchive, $bundleExtracted)
    if (@(Get-ChildItem -LiteralPath $bundleExtracted -Recurse -Force).Count -ne 1) { throw 'The single-executable ZIP contains extra files.' }
    RunProgram $pwsh @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $bundleSmoke,
        '-Executable', (Ordinary (Join-Path $bundleExtracted 'mclauncher-qt.exe')),
        '-PayloadDirectory', $payload, '-PayloadSha256', (Hash $embeddedPayload),
        '-StageDirectory', $stage, '-LogDirectory', $logs) 'bundle-independent-smoke' 15
    VerifyExtraction
}
CopyVerified $finalArchive (Join-Path $output $archiveName)
if (@(Get-ChildItem -LiteralPath $output -Force).Count -ne 1) { throw 'Release output contains an unexpected file.' }
Write-Output 'Windows runtime archive verified: complete local tests and isolated packaged GUI startup/normal close passed.'
