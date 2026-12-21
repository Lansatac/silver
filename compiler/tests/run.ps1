# Tests the compiler written in Silver: the tests of every package compiler\silver.toml names,
# interpreted and compiled (which have to agree), then silver.syntax held to the D parser. For every
# .ag file git has and each of the D parser's own test cases, both parsers' trees are dumped in one
# form, every position included, and have to be the same, as does a rejected file's first error;
# the text written back from silver.syntax's tree has to be the file's; and its error recovery held
# to ending well on each file's prefixes and on it with a token taken out. Then the queries are held
# to the conformance suite's cases, which the conformance tests' executable lists, and to reporting
# nothing in the standard library and the compiler's own packages. $env:SILVER is the
# front end, else the one a build of this repository ships in out\, and $env:DMD the D compiler, else dmd.
# A command that can't be started stops the script, which then fails.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$silver = if ($env:SILVER) { $env:SILVER } else { Join-Path $root 'out\silver.exe' }
$dmd = if ($env:DMD) { $env:DMD } else { 'dmd' }
$work = 'build\syntax'
$status = 0
Push-Location $root
try
{
    Push-Location compiler
    & $silver test -b both
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    # silver.db's timing test only means something optimized.
    & $silver test -b llvm -O
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    Pop-Location

    New-Item -ItemType Directory -Force $work | Out-Null
    Remove-Item -Force "$work\d.txt", "$work\silver.txt" -ErrorAction SilentlyContinue
    & $dmd -unittest -i -Ierrorcodes/source -Iast/source -Isyntax/source "-of=$work\syntaxdump-d.exe" compiler/tests/syntaxdump.d
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\syntaxdump-d.exe" files "$work\cases" "$work\files.txt"
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\syntaxdump-d.exe" dump "$work\files.txt" "$work\d.txt"
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & $silver build -O -o "$work\syntaxdump.exe" compiler/tests/syntaxdump
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\syntaxdump.exe" "$work\files.txt" "$work\silver.txt"
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\syntaxdump-d.exe" compare "$work\d.txt" "$work\silver.txt"
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    # Parsing ends for every prefix of each file and it with any one token taken out.
    & $silver build -O -o "$work\recovery.exe" compiler/tests/recovery
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\recovery.exe" "$work\files.txt"
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    # Every item of a fixed corpus named, and the queries and time a first build and an edit take, for
    # a regression to show.
    & $silver build -O -o "$work\itembench.exe" compiler/tests/itembench
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\itembench.exe" compiler\tests\itembench\corpus.txt
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    # The queries held to the conformance suite: nothing wrong with a case the D compiler accepts, and
    # its code at its line for one it rejects with an error they report. The conformance tests list the
    # cases, since they know how a case's packages are found, so they have to have been built.
    $conformance = 'build\silver_conformance-test-unittest.exe'
    if (-not (Test-Path $conformance))
    {
        Write-Host "$conformance isn't built, and it lists the conformance cases: redub test :conformance builds it"
        exit 1
    }
    $env:SILVER_CASE_LIST = Join-Path $root "$work\cases.txt"
    & $conformance -i 'The cases are listed for the compiler written in Silver'
    $listed = $LASTEXITCODE
    Remove-Item Env:SILVER_CASE_LIST
    if ($listed -ne 0) { exit 1 }
    & $silver build -O -o "$work\check.exe" compiler/tests/check
    if ($LASTEXITCODE -ne 0) { exit 1 }
    & "$work\check.exe" "$work\cases.txt" compiler/tests/check/pending.txt errorcodes/source/silver/errorcodes.d
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    # And to valid Silver: nothing wrong with the standard library, its suites or the compiler itself.
    & "$work\check.exe" corpus "$work\files.txt" compiler/silver.toml
    if ($LASTEXITCODE -ne 0) { $status = 1 }
}
finally
{
    Pop-Location
}
exit $status
