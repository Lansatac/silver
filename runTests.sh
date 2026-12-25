#!/usr/bin/env bash
# Runs every package's tests, then the root's. Extra arguments go to each package's test command.
# Conformance runs each compiled program optimized as well; SILVER_CONFORMANCE_UNOPTIMIZED=1 skips that.
# SILVER_CONFORMANCE_CASES="glob,glob" limits conformance to the cases whose name (or directory/name) matches.
# Then the standard library's tests run (stdlib/tests/run.sh), unless SILVER_STDLIB_STAGE=no, and the
# compiler written in Silver's (compiler/tests/run.sh), unless SILVER_COMPILER_STAGE=no, and the example
# programs (examples/run.sh), unless SILVER_EXAMPLES_STAGE=no.
# Packages are named relative to this directory (`:sema`, not `silver:sema`): dub can resolve a
# qualified name to another checkout of the package, such as a git worktree.
#
# Builds and tests with redub (github.com/MrcSnm/redub), 1.38.3 or later, which generates the
# dub_test_root that silver.testrunner needs and leaves dub.selections.json's entries alone:
# $SILVER_REDUB, else `redub` on the PATH (the dev container builds the version its Dockerfile pins
# into its image), else ~/redub/build/redub. Without one, dub does the same work more slowly.
# $SILVER_REDUB_PARALLEL is passed to redub as --parallel (auto, full, leaves or no): each dmd that
# compiles against sema takes gigabytes, and several at once can need more memory than a machine has.
cd "$(dirname "$0")" || exit 1

packages=(:errorcodes :ast :syntax :loader :sema :core :interpreter :codegen :testing :conformance :frontend)
failed=()

if [ -n "$SILVER_REDUB" ]; then
    redub="$SILVER_REDUB"
elif command -v redub > /dev/null; then
    redub="$(command -v redub)"
else
    redub="$HOME/redub/build/redub"
fi
options=()
if [ -x "$redub" ]; then
    tool=("$redub")
    [ -n "$SILVER_REDUB_PARALLEL" ] && options=("--parallel=$SILVER_REDUB_PARALLEL")
else
    echo "note: redub wasn't found, so dub builds and tests. See the comment at the top of $0."
    tool=(dub)
fi

# The front end's end-to-end tests run the built silver and silverc.
echo "=== build"
"${tool[@]}" build "${options[@]}" || failed+=(build)

for package in "${packages[@]}" root; do
    echo "=== $package"
    if [ "$package" = root ]; then
        "${tool[@]}" test "${options[@]}" "$@" || failed+=("$package")
    else
        "${tool[@]}" test "$package" "${options[@]}" "$@" || failed+=("$package")
    fi
done

# The standard library's tests are its own, apart from the compiler's: no package above loads std.
if [ "$SILVER_STDLIB_STAGE" != no ]; then
    echo "=== stdlib"
    ./stdlib/tests/run.sh || failed+=(stdlib)
fi

# So are the compiler written in Silver's, which holds its parser to the D one.
if [ "$SILVER_COMPILER_STAGE" != no ]; then
    echo "=== compiler"
    ./compiler/tests/run.sh || failed+=(compiler)
fi

# And the programs the site shows, held to the output it shows with them.
if [ "$SILVER_EXAMPLES_STAGE" != no ]; then
    echo "=== examples"
    ./examples/run.sh || failed+=(examples)
fi

stages=""
[ "$SILVER_STDLIB_STAGE" != no ] && stages=" the standard library"
[ "$SILVER_COMPILER_STAGE" != no ] && stages="${stages:+$stages and} the compiler in Silver"
[ "$SILVER_EXAMPLES_STAGE" != no ] && stages="${stages:+$stages and} the examples"
echo
if [ ${#failed[@]} -eq 0 ]; then
    echo "All $(( ${#packages[@]} + 1 )) packages passed${stages:+, and$stages}."
else
    echo "Failed: ${failed[*]}"
    exit 1
fi
