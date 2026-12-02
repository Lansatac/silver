#!/usr/bin/env bash
# Runs the standard library's tests: std's own, beside its modules, and the suites here, interpreted
# and compiled (which have to agree), then compiled optimized. $SILVERC is the compiler, else the one
# a build of this repository ships in out/. They run through out/stdlib, where the compiler declares
# the package std, since its modules have to be where it says.
cd "$(dirname "$0")/../.." || exit 1
silverc="${SILVERC:-out/silverc}"
status=0
"$silverc" test -b both --also stdlib/tests out/stdlib/std || status=1
"$silverc" test -b llvm -O --also stdlib/tests out/stdlib/std || status=1
exit $status
