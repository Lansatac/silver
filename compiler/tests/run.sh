#!/usr/bin/env bash
# Tests the compiler written in Silver: the tests of every package compiler/silver.toml names,
# interpreted and compiled (which have to agree) and compiled optimized, then silver.syntax held to the D parser. For every
# .ag file git has and each of the D parser's own test cases, both parsers' trees are dumped in one
# form, every position included, and have to be the same, as does a rejected file's first error;
# the text written back from silver.syntax's tree has to be the file's; and its error recovery held
# to ending well on each file's prefixes and on it with a token taken out. Then the queries are held
# to the conformance suite's cases, which the conformance tests' executable lists, and to reporting nothing in the standard
# library and the compiler's own packages. $SILVER is the
# front end, else the one a build of this repository ships in out/, and $DMD the D compiler, else dmd.
cd "$(dirname "$0")/../.." || exit 1
root="$(pwd -W 2>/dev/null || pwd)"
silver="${SILVER:-$root/out/silver}"
dmd="${DMD:-dmd}"
work=build/syntax
status=0

(cd compiler && "$silver" test -b both) || status=1
# silver.db's timing test only means something optimized.
(cd compiler && "$silver" test -b llvm -O) || status=1

mkdir -p "$work"
rm -f "$work/d.txt" "$work/silver.txt"
"$dmd" -unittest -i -Ierrorcodes/source -Iast/source -Isyntax/source -of="$work/syntaxdump-d" compiler/tests/syntaxdump.d || exit 1
"$work/syntaxdump-d" files "$work/cases" "$work/files.txt" || exit 1
"$work/syntaxdump-d" dump "$work/files.txt" "$work/d.txt" || exit 1
"$silver" build -O -o "$work/syntaxdump" compiler/tests/syntaxdump || exit 1
"$work/syntaxdump" "$work/files.txt" "$work/silver.txt" || exit 1
"$work/syntaxdump-d" compare "$work/d.txt" "$work/silver.txt" || status=1
# Parsing ends for every prefix of each file and it with any one token taken out.
"$silver" build -O -o "$work/recovery" compiler/tests/recovery || exit 1
"$work/recovery" "$work/files.txt" || status=1
# Every item of a fixed corpus named, and the queries and time a first build and an edit take, for a
# regression to show.
"$silver" build -O -o "$work/itembench" compiler/tests/itembench || exit 1
"$work/itembench" compiler/tests/itembench/corpus.txt || status=1
# The queries held to the conformance suite: nothing wrong with a case the D compiler accepts, and
# its code at its line for one it rejects with an error they report. The conformance tests list the
# cases, since they know how a case's packages are found, so they have to have been built.
conformance=build/silver_conformance-test-unittest
if [ ! -x "$conformance" ]; then
    echo "$conformance isn't built, and it lists the conformance cases: redub test :conformance builds it"
    exit 1
fi
SILVER_CASE_LIST="$root/$work/cases.txt" "$conformance" -i "The cases are listed for the compiler written in Silver" || exit 1
"$silver" build -O -o "$work/check" compiler/tests/check || exit 1
"$work/check" "$work/cases.txt" compiler/tests/check/pending.txt errorcodes/source/silver/errorcodes.d || status=1
# And to valid Silver: nothing wrong with the standard library, its suites or the compiler itself.
"$work/check" corpus "$work/files.txt" compiler/silver.toml || status=1
exit $status
