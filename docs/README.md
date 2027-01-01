# The Silver language

[![Tests](https://github.com/Lansatac/silver/actions/workflows/test.yml/badge.svg?branch=master)](https://github.com/Lansatac/silver/actions/workflows/test.yml?query=branch%3Amaster)

Silver is a statically typed language with a functional feel: values are immutable by default, absence is explicit, and blocks and `if` are expressions.

These documents describe the language as designed. Where the implementation doesn't match the design yet, the end of each file has a **Current implementation** section. Silver can be run by an interpreter or compiled to a native program, and both are meant to behave identically.

## Running and building

- `silver <file>` runs a program with the interpreter, and `silver -b llvm <file>` compiles it and runs the result. A single file needs no project: with no `silver.toml` at or above it, it uses the standard library and nothing else.
- A project is a directory with a `silver.toml`, which names its [package](language/modules.md#packages) and says what it uses: see [The `silver` tool](silver.md#projects). In one, `silver run` with no file runs the program of the package it's started in, and `silver run <directory>` the program of the package there. A file in a project is run by naming it, and sees what its package describes.
- `silver build`, with a file or without, compiles the same program to an executable, which `-o` names. With `--emit-llvm` it writes the LLVM IR instead.
- `silver test <path>` runs the tests in a file or a directory, and `silver test` with no path those of the package it's started in and of what its `silver.toml` names, inside its directory by default and outside it when an entry opts in: see [Testing](language/testing.md#running-tests).
- Options go before the file. What follows the file is the program's [arguments](language/programs.md#arguments), so `silver prog.ag -b llvm` gives the program `-b` and `llvm`. With no file, or with a package's directory, they follow `--`, as `silver run -- notes.txt`; a first `--` after a file is dropped too.

`silver` is a front end. It finds the project, reads its `silver.toml` and those of the packages it uses, and calls the compiler, `silverc`, with the same command and options, adding each package as options of the compiler's own: see [Modules](language/modules.md#current-implementation). The options, such as `-b`, `-o` and `-O`, are `silverc`'s, and `silverc --help` lists them. The standard library is the package `std`, which every package and file uses without listing it, as the prelude's package.

Silver is designed to be compiled a package at a time. A package compiles to its signatures, the bodies of its generic and inlinable functions, and object code. A package that uses it instantiates those generics itself and is rebuilt when the package changes. There is no stable binary interface: a compiled package can't be swapped without rebuilding what uses it. Today every program is still compiled whole.

`-O`, or `--optimize`, optimizes a compiled program: with `silver build`, and with `-b llvm` when running, and with `-b llvm` or `-b both` when testing. It is meant to change how fast the program runs and how deep it can recurse, and nothing else. Every check stays: overflow, bounds, and the rest of what [panics](language/control-flow.md#panics). So a program that doesn't run out of stack either way prints, panics and fails as it does without `-O`. One known gap: optimized code can keep only a pointer computed from an array's, which points outside the array, while the program allocates, and the memory manager's collector, which finds memory only through pointers into it, may then free the array. The compiler keeps the array's own pointer alive in the shapes known to do this, but nothing guarantees it in every case, so a program may rarely misbehave with `-O` and not without it. That is a defect, not a feature of `-O`. How deep a program can recurse isn't specified, and optimizing can turn a recursion into a loop, which needs no stack: a program that panics with `Stack overflow` may then finish, never stop, or reach a different panic first, as [Panics](language/control-flow.md#panics) shows. `-O2` is another spelling of `-O`, and `-O0` is the default, no optimization; there are no other levels. With `--emit-llvm`, `-O` writes the IR as optimized. The interpreter has nothing to optimize, so `-O` without `build` or `-b llvm` is an error. Options are case-sensitive: `-o` names the output and `-O` optimizes.

## Contents

| Document | Covers | Status |
| --- | --- | --- |
| [Syntax](language/syntax.md) | Comments, names, literals, newlines, operator precedence | Implemented |
| [Types](language/types.md) | Built-in types, promotion, what decides an expression's type, equality, ordering, printing | Implemented |
| [Numbers](language/numbers.md) | Numeric types, literals, operators, overflow, conversions | Implemented |
| [Bindings](language/bindings.md) | `val`, `mutable val`, discards, shadowing, constants | Partial: a constant can't call a function, or be an array or a dictionary |
| [Compile-time evaluation](language/compile-time.md) | What runs while compiling, what can't, failures, cycles, what a constant can be | Not built |
| [Functions](language/functions.md) | Declarations, lambdas, mutable parameters, method-call syntax, overloading, operator functions | Partial: no type functions |
| [Control flow](language/control-flow.md) | Blocks, `if`, `while`, `for`, jumps, panics | Implemented |
| [Options](language/options.md) | `T?`, `Some`, `None` and their operators | Implemented |
| [Errors](language/errors.md) | `T ! E`, `fail`, `?`, `catch` and `!` on errors, what panics, `main` | Implemented |
| [Arrays](language/arrays.md) | Arrays, slices, concatenation, `a..b` as an `Interval` | Implemented; element assignment still copies in [some cases](language/arrays.md#current-implementation) where nothing else holds the array |
| [Ranges](language/ranges.md) | `Range`, `Iterable`, sources of your own, what `for` steps | Implemented |
| [Dictionaries](language/dictionaries.md) | `[K: V]`, lookup and update, insertion order, keys | Implemented |
| [Strings](language/strings.md) | Text, interpolation, characters, validity, input | Implemented |
| [Tuples](language/tuples.md) | Tuple values and destructuring | Implemented |
| [User types](language/user-types.md) | Markers, products, sums and their shared fields, aliases, `with`, `match`, `is` | Implemented |
| [Generics](language/generics.md) | Type parameters on functions and types, inference | Implemented |
| [Interfaces](language/interfaces.md) | Interfaces, declared conformance, bounds, `if type`, interface names as parameter and result types | Partial: every module sees every conformance; no interface types as values |
| [Shared references](language/refs.md) | `Ref<T>`, the one value that's shared when copied | Implemented |
| [Modules](language/modules.md) | Files, imports, forwarding, visibility, packages | Partial: ownership shared by the packages of one project isn't enforced yet, and there are no renamed imports; the build can't name another prelude |
| [Native functions](language/native.md) | Calling C functions, native types, libraries, intrinsics | Partial: only x86-64's conventions are built |
| [Programs](language/programs.md) | `main`, arguments, exit status, the standard streams and streams of your own | Implemented |
| [Testing](language/testing.md) | `test`, `assert`, `expect`, `panics`, `fails`, the test runner | Partial: no library hooks |
| [The `silver` tool](silver.md) | Its commands, `silver.toml`, finding a project, scripts | Partial: remote packages from git and `silver.lock`, but no `silver update`, `--locked`, `--offline` or registry; a script in no project can't say it needs a package |

## Standard library

The modules of `std` are described in `stdlib/`, one file to a module, in the same form: what it does, then **Open questions** and **Current implementation**. `std.ref`, `std.hash` and `std.of` only forward what the language declares in `lang`, so they're described with it: [`Ref`](language/refs.md), [`hash`](language/functions.md#equality-and-hashing) and [`Of`](language/interfaces.md#a-type-only-in-the-result). `std.internal` is what the compiler's own tests look at, such as how many element assignments copied their array; a program shouldn't depend on it.

| Document | Covers | Status |
| --- | --- | --- |
| [std.string](stdlib/string.md) | Asking about, cutting and parsing strings | Implemented |
| [std.regex](stdlib/regex.md) | Patterns: finding, cutting at and replacing matches, in time linear in the text | Partial: `(?i)` folds only ASCII letters |
| [std.char](stdlib/char.md) | Questions about characters, ASCII case | Implemented |
| [std.range](stdlib/range.md) | Adapters, sources, `Sized` and `Indexed`, `Seq`, consumers, ordering, grouping | Partial: `sum` isn't built |
| [std.math](stdlib/math.md) | Signs, integer division, powers, roots, logarithms, angles, rounding, on every number type | Implemented |
| [std.bits](stdlib/bits.md) | Counting an integer's bits | Implemented |
| [std.random](stdlib/random.md) | Generators behind an `Rng` interface, SplitMix64 and xoshiro256++ | Partial: one generator, SplitMix64, and no interface |
| [std.time](stdlib/time.md) | Dates, times, moments, durations, offsets, clocks, parsing and printing | Implemented, without named time zones |
| [std.set](stdlib/set.md) | Unordered sets: membership, union, intersection, difference | Implemented, with the order fixed rather than varied from run to run |
| [std.file](stdlib/file.md) | Reading and writing a file whole | Implemented |
| [std.json](stdlib/json.md) | Parsing, finding things in and writing JSON | Implemented, without decoding into your own types |
| [std.toml](stdlib/toml.md) | Reading TOML 1.1, with its dates and times as std.time's | Implemented, without writing |
| [std.process](stdlib/process.md) | `exit` and the environment | Implemented |
| [std.c](stdlib/c.md) | C's integer and floating-point types, and strings, for native declarations | Implemented |

## Not designed yet

These areas are expected but have no settled design, so the documents mention them only where they affect another feature:

- Values as generic parameters, and the rest of what follows [compile-time evaluation](language/compile-time.md#open-questions)
- Files held open, and directories
- Running several things at once: the [actors proposal](proposals/actors.md) has the direction
