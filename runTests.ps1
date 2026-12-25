# Runs every package's tests, then the root's. Extra arguments go to each package's test command.
# Conformance runs each compiled program optimized as well; SILVER_CONFORMANCE_UNOPTIMIZED=1 skips that.
# $env:SILVER_CONFORMANCE_CASES = "glob,glob" limits conformance to the cases whose name (or directory/name) matches.
# Then the standard library's tests run (stdlib\tests\run.ps1), unless $env:SILVER_STDLIB_STAGE = "no", and
# the compiler written in Silver's (compiler\tests\run.ps1), unless $env:SILVER_COMPILER_STAGE = "no", and
# the example programs (examples\run.ps1), unless $env:SILVER_EXAMPLES_STAGE = "no".
# Packages are named relative to this directory (`:sema`, not `silver:sema`): dub can resolve a
# qualified name to another checkout of the package, such as a git worktree.
#
# Builds and tests with redub (github.com/MrcSnm/redub), 1.38.3 or later, which generates the
# dub_test_root that silver.testrunner needs and leaves dub.selections.json's entries alone:
# $env:SILVER_REDUB, else ~\redub\build\redub.exe, else `redub` on the PATH (the dev container builds
# the version its Dockerfile pins into its image). Without one, dub does the same work more slowly.
# $env:SILVER_REDUB_PARALLEL is passed to redub as --parallel (auto, full, leaves or no): each dmd that
# compiles against sema takes gigabytes, and several at once can need more memory than a machine has.
$packages = ':errorcodes', ':ast', ':syntax', ':loader', ':sema', ':core', ':interpreter', ':codegen', ':testing', ':conformance', ':frontend', 'root'
$failed = @()

$own = Join-Path $HOME 'redub\build\redub.exe'
$onPath = Get-Command redub -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$tool = if ($env:SILVER_REDUB) { $env:SILVER_REDUB }
    elseif (Test-Path $own -PathType Leaf) { $own }
    elseif ($onPath) { $onPath.Source }
    else { $null }
if (-not $tool -or -not (Test-Path $tool -PathType Leaf))
{
    Write-Host "note: redub wasn't found, so dub builds and tests. See the comment at the top of $PSCommandPath."
    $tool = 'dub'
}
$options = @()
if ($tool -ne 'dub' -and $env:SILVER_REDUB_PARALLEL) { $options = @("--parallel=$env:SILVER_REDUB_PARALLEL") }

Push-Location $PSScriptRoot
try
{
    # The front end's end-to-end tests run the built silver and silverc.
    Write-Host "=== build"
    & $tool build @options
    if ($LASTEXITCODE -ne 0) { $failed += 'build' }
    foreach ($package in $packages)
    {
        Write-Host "=== $package"
        if ($package -eq 'root') { & $tool test @options @args } else { & $tool test $package @options @args }
        if ($LASTEXITCODE -ne 0) { $failed += $package }
    }
    # The standard library's tests are its own, apart from the compiler's: no package above loads std.
    if ($env:SILVER_STDLIB_STAGE -ne 'no')
    {
        Write-Host "=== stdlib"
        & (Join-Path $PSScriptRoot 'stdlib\tests\run.ps1')
        if ($LASTEXITCODE -ne 0) { $failed += 'stdlib' }
    }
    # So are the compiler written in Silver's, which holds its parser to the D one.
    if ($env:SILVER_COMPILER_STAGE -ne 'no')
    {
        Write-Host "=== compiler"
        & (Join-Path $PSScriptRoot 'compiler\tests\run.ps1')
        if ($LASTEXITCODE -ne 0) { $failed += 'compiler' }
    }
    # And the programs the site shows, held to the output it shows with them.
    if ($env:SILVER_EXAMPLES_STAGE -ne 'no')
    {
        Write-Host "=== examples"
        & (Join-Path $PSScriptRoot 'examples\run.ps1')
        if ($LASTEXITCODE -ne 0) { $failed += 'examples' }
    }
}
finally
{
    Pop-Location
}

$stages = @()
if ($env:SILVER_STDLIB_STAGE -ne 'no') { $stages += 'the standard library' }
if ($env:SILVER_COMPILER_STAGE -ne 'no') { $stages += 'the compiler in Silver' }
if ($env:SILVER_EXAMPLES_STAGE -ne 'no') { $stages += 'the examples' }
Write-Host
if ($failed.Count -eq 0)
{
    Write-Host "All $($packages.Count) packages passed$(if ($stages.Count -gt 0) { ', and ' + ($stages -join ' and ') })."
}
else
{
    Write-Host "Failed: $($failed -join ', ')"
    exit 1
}
