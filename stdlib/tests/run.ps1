# Runs the standard library's tests: std's own, beside its modules, and the suites here, interpreted
# and compiled (which have to agree), then compiled optimized. $env:SILVERC is the compiler, else the
# one a build of this repository ships in out\. They run through out\stdlib, where the compiler
# declares the package std, since its modules have to be where it says.
$ErrorActionPreference = 'Stop'
$silverc = if ($env:SILVERC) { $env:SILVERC } else { 'out\silverc.exe' }
$status = 0
Push-Location (Join-Path $PSScriptRoot '..\..')
try
{
    & $silverc test -b both --also stdlib\tests out\stdlib\std
    if ($LASTEXITCODE -ne 0) { $status = 1 }
    & $silverc test -b llvm -O --also stdlib\tests out\stdlib\std
    if ($LASTEXITCODE -ne 0) { $status = 1 }
}
finally
{
    Pop-Location
}
exit $status
