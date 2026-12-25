# Runs the example programs, which the site shows with their output: each with the interpreter, compiled and
# compiled optimized, given its .stdin when it has one, and holds what it prints to its .expected. Then runs
# the tests they declare. $env:SILVER is the front end, else the one a build of this repository ships in out\.
$ErrorActionPreference = 'Stop'
$status = 0
$work = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
New-Item -ItemType Directory $work | Out-Null
$output = Join-Path $work 'output'
$empty = Join-Path $work 'empty'
New-Item -ItemType File $empty | Out-Null
Push-Location (Join-Path $PSScriptRoot '..')
try
{
    $silver = if ($env:SILVER) { $env:SILVER } else { Join-Path $PWD 'out\silver.exe' }
    foreach ($program in Get-ChildItem examples\*.ag, examples\library\*.ag)
    {
        $path = Resolve-Path -Relative $program.FullName
        $stdin = [IO.Path]::ChangeExtension($program.FullName, '.stdin')
        if (-not (Test-Path $stdin)) { $stdin = $empty }
        $expected = [IO.File]::ReadAllText([IO.Path]::ChangeExtension($program.FullName, '.expected'))
        foreach ($options in @(), @('-b', 'llvm'), @('-b', 'llvm', '-O'))
        {
            $name = (@($path) + $options) -join ' '
            # Redirected to a file, so the bytes compared are the ones the program wrote.
            $run = Start-Process $silver (@('run') + $options + $path) -NoNewWindow -Wait -PassThru `
                -RedirectStandardInput $stdin -RedirectStandardOutput $output
            $got = [IO.File]::ReadAllText($output)
            if ($run.ExitCode -eq 0 -and $got -ceq $expected) { Write-Host "ok: $name" }
            else
            {
                Write-Host "FAILED: $name, exit status $($run.ExitCode), printed:"
                Write-Host $got
                $status = 1
            }
        }
    }
    & $silver test -b both examples
    if ($LASTEXITCODE -ne 0) { $status = 1 }
}
finally
{
    Pop-Location
    Remove-Item -Recurse $work
}
exit $status
