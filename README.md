# Silver

[![Tests](https://github.com/Lansatac/silver/actions/workflows/test.yml/badge.svg?branch=master)](https://github.com/Lansatac/silver/actions/workflows/test.yml?query=branch%3Amaster)

Silver is a statically typed language with a functional feel. Values are immutable by default, absence and failure are written in a function's type, and data flows through chains of ranges. A program runs the same under Silver's interpreter as it does compiled to a native executable (the executable will almost always be faster, obviously).

```silver
import std.math
import std.string

type Shape = Circle(radius: Float) | Rect(width: Float, height: Float)
type BadInput(text: String)

def number(text: String): Float ! BadInput => parseFloat(text) ?? fail BadInput(text)

def parse(line: String): Shape ! BadInput {
    val words = line.split(" ")
    match (words[0], length(words)) {
        ("circle", 2) => Circle(number(words[1])?)
        ("rect", 3) => Rect(number(words[1])?, number(words[2])?)
        _ => fail BadInput(line)
    }
}

def area(shape: Shape) => match shape {
    Circle(r) => pi * r * r
    Rect(w, h) => w * h
}

def main(): Unit ! BadInput {
    val input = ["circle 1.5", "rect 2 3", "circle 0.5", "rect 1 0.5"]
    mutable val shapes: [Shape] = []
    for line in input { shapes ~= [parse(line)?] }

    val total = shapes.map(area).fold(0.0, (a, b) => a + b)
    val big = shapes.filter(s => area(s) > 1.0).array()
    print("{length(shapes)} shapes, {length(big)} bigger than 1, total area {total}")
    print(big)
}
```

```
$ silver shapes.ag
4 shapes, 2 bigger than 1, total area 14.353981633974485
[Circle(1.5), Rect(2.0, 3.0)]
```

If one of the lines were `"rect 1 x"`, `?` would pass the error up to `main`, and the program would stop with `error: BadInput(x)` and a failing exit status.

## What Silver is like

- **Immutable by default.** A `val` can't change, and neither can anything inside it. Changing something takes `mutable val`, so the places where state changes are easy to find. Arrays, dictionaries and user types are values, so changing one never changes another binding's copy. Sharing state takes a `Ref<T>`, which is the one exception, and its type says so.
- **No null, no exceptions.** A value that might be missing is an option, `T?`. An operation that can fail returns an error union, `T ! E`, where `E` is a type you declare. `?` passes the failure up to the caller, `catch` handles it, `??` substitutes a fallback, and `!` says the failure can't happen (the program panics if it does). A function's type tells you everything that can go wrong.
- **Ranges are first class.** `map`, `filter`, `take`, `zip` and the other adapters are lazy: each item goes through the whole chain before the next one starts, and no intermediate arrays are made. `for` steps through any range, including ones you define yourself.
- **Types are declared in one line.** Products, sums and markers are compared and printed by their structure, and `match` checks that every case is covered. `with` makes a copy with some fields changed.
- **Interfaces are checked at compile time.** An interface is a set of function signatures. Ordinary functions satisfy it, and a `conform` declaration says that a type does, even a type from another package. Generic code bounded by an interface is checked when it's written, not when it's used.
- **Any function can be called as a method. (UFCS)** `shapes.map(area)` means `map(shapes, area)`, so a library can add operations to types it didn't declare.
- **One language, two backends.** The interpreter and the compiled backend, which goes through LLVM, run the same intermediate form.

## Status

Silver is young. The language may still change in ways that break existing programs. Most of what's designed is built, including generics, interfaces, modules and packages, a test runner, and a standard library with strings, math, files, processes, time, JSON and TOML. There are some gaps: tail calls aren't guaranteed, interfaces can't yet be used as types of values, and there's no package registry (git packages are supported). Compile-time evaluation is a goal that isn't started yet. The [documentation index](docs/README.md) gives a status for each area of the language and standard library.

## Getting started

Download the archive for your platform from the [latest release](https://github.com/Lansatac/silver/releases/latest). Unpack it and put the directory on your `PATH`.

- **Windows:** the archive includes the clang and lld-link that compiled programs need.
- **Linux:** it runs on Ubuntu 22.04 or later, or another Linux with glibc 2.35 or later. Compiled programs need clang 16 or later and the C development files, which you install yourself (on Debian or Ubuntu, `clang` and `build-essential`; Ubuntu 22.04's own clang is too old).

Here's a program to try it out with:

```silver
def main() {
    print("Hello, world!")
}
```

```
silver hello.ag              # run it with the interpreter
silver build hello.ag        # compile it
silver test hello.ag         # run the tests the file declares
```

Tests are part of the language:

```silver
test "a rectangle's area is its width times its height" {
    expect(area(parse("rect 2 3")!) == 6.0)
}
```

A program larger than one file is a project. A project is a directory with a `silver.toml` that names its package:

```toml
name = "geometry"
```

Inside a project, `silver run`, `silver build` and `silver test` work on the package you're in. See [The `silver` tool](docs/silver.md) for projects, dependencies and the rest of the commands.

## Documentation

- [The language](docs/README.md): syntax, types, functions, errors, ranges, generics, interfaces, modules and the rest, one document to an area
- [The standard library](docs/README.md#standard-library): one document to a module of `std`
- [The `silver` tool](docs/silver.md): commands, projects, and `silver.toml`

## Contributing

To build the compiler or work on it, see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Silver is released under the [MIT License](LICENSE).
