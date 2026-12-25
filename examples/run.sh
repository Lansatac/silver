#!/usr/bin/env bash
# Runs the example programs, which the site shows with their output: each with the interpreter, compiled and
# compiled optimized, given its .stdin when it has one, and holds what it prints to its .expected. Then runs
# the tests they declare. $SILVER is the front end, else the one a build of this repository ships in out/.
cd "$(dirname "$0")/.." || exit 1
silver="${SILVER:-out/silver}"
work=$(mktemp -d) || exit 1
status=0
for program in examples/*.ag examples/library/*.ag; do
    input="${program%.ag}.stdin"
    [ -e "$input" ] || input=/dev/null
    for options in "" "-b llvm" "-b llvm -O"; do
        # shellcheck disable=SC2086 # the options are words
        if "$silver" run $options "$program" < "$input" > "$work/output" && diff -u "${program%.ag}.expected" "$work/output"; then
            echo "ok: $program${options:+ $options}"
        else
            echo "FAILED: $program${options:+ $options}"
            status=1
        fi
    done
done
"$silver" test -b both examples || status=1
rm -f "$work/output"
rmdir "$work"
exit $status
