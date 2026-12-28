# Testing

The language provides only what a library can't: finding tests, reaching private code, leaving tests out of normal builds, showing an expression with its values, and surviving a panic.

## Tests

```silver
test "adding one increases the value" {
    val before = 1
    expect(increment(before) == 2)
}

test "doubling zero is zero" => expect(double(0) == 0)
```

`test` declarations appear only at the top level. A test's name is a string with no holes, and no two tests in a module share one. Its body is checked as the body of a function returning `Unit`, and nothing can call it.

## Where tests live

A test can sit inline next to the code it documents, or in a companion file. The companion of `name.ag` is the file `name.test.ag` beside it; a directory of that name isn't one. It is a module of its own that has the privileges of `name.ag`, and it's loaded only when testing.

Code under test is the code that ships. There's no conditional compilation for tests. So the module's own code means the same thing whether it's tested or built, and nothing the companion adds can change that.

- The companion sees the module's declarations as the module does, private ones included, unqualified or qualified.
- A declaration in the companion with the name of one of the module's is a duplicate, as is a test with the name of one of the module's tests. This covers functions too, whatever their parameters, so a test calling one of the module's functions calls what the module's code would.
- The companion has its own imports and helpers, and doesn't see the module's imports.
- Neither the module's code nor its importers see what the companion declares or imports. No import can name a companion, and `silver build` and running a program never read it. So the companion's public declarations may name the module's private ones, which [visibility](modules.md#visibility) forbids elsewhere, since nothing outside the companion sees them.
- A conformance the companion declares is [seen](interfaces.md#who-sees-a-conformance) by the companion and not by the module, so a fake range for a test can't change what the module's code means.

```silver
// shape.ag
private def double(x: Int): Int => x * 2
def area(side: Int): Int => side * side

// shape.test.ag
import geometry.fixtures             // the companion's own import: shape.ag doesn't see it

def square(): Int => fixtureSide()   // a helper only the companion sees
def area(side: Float): Float => side * side   // error: `area` is shape.ag's

test "double is private, and still reachable here" => expect(double(square()) == 8)
```

## assert and expect

| Form | On failure | Available |
| --- | --- | --- |
| `assert(c)`, `assert(c, "message")` | panics | everywhere, never stripped |
| `expect(c)`, `expect(c, "message")` | records the failure and continues | [test code](#test-code) only |

### Test code

Test code is a test's body and every function of a companion file, with the lambdas and nested `def`s in them. So a helper the tests of `shape.ag` share can use `expect`, [`panics`](#panics) and [`fails`](#fails) when it's written in `shape.test.ag`, and not in `shape.ag`, which ships:

```silver
// shape.test.ag
def expectArea(text: String, area: Int): Unit ! BadShape => expect(parseShape(text)?.area == area)

test "squares and rectangles" {
    expectArea("square 3", 9)?
    expectArea("rectangle 2 5", 10)?
}
```

An `expect` that fails in a helper is recorded for the test that called it, at the helper's line, and both carry on. A constant's value isn't test code.

### What a failure shows

Each word has one meaning wherever it appears. A later panic in a test just ends that test, and the report shows both.

Both take apart a comparison at the top of the expression and report the source text, location, and left and right values. Each operand is evaluated once and formatted as `print` would. A library can't do this, since it would receive only a `false`.

```silver
val scores = [3, 4]
assert(scores[0] == scores[1], "scores differ")
```

```
panic: main.ag(2,1): Assertion failed: scores differ
    condition: scores[0] == scores[1]
    left: 3
    right: 4
```

Without a message, the condition takes its place on the first line. A comparison is `==`, `!=`, `<`, `<=`, `>` or `>=`; any other condition, such as `a && b`, is shown without values. The message is evaluated only when the condition is false. `assert` can't be used as a function value, since it has to see the condition it's given.

Postfix `?` in a test stops the test and reports that the value was `None`, or the error it found, as in `` `parse("1x")` failed with BadDigit(1), so the test stopped ``. In a lambda or nested `def` inside a test, `?` returns from that function as it does anywhere else, and so it does in a companion's helper, which has to say that it can fail: only a test's own body stops the test.

```silver
test "first element" {
    val value = lookup(key)?
    expect(value.size > 0)
}
```

## panics

`panics(work)` runs `work`, a function taking nothing, and gives a `String?`: the message of the panic that ended it, or `None` if it returned. Whatever `work` returns is dropped. Like `expect`, it's available only in [test code](#test-code).

```silver
test "pow panics as arithmetic does" {
    expect(panics(() => pow(2, 63)) == "Integer overflow")
    expect(panics(() => pow(2, 10)) == None)
}
```

The message is the panic's own, without `panic: ` or where it happened, so a test doesn't depend on a line number. A failed `assert` gives every line it would print: `Assertion failed: ...`, then the condition and values.

It's an ordinary value, so `expect` reports a wrong or missing panic as it reports anything else:

```
powers.ag(2,5): Expectation failed: panics(() => pow(2, 3)) == "Integer overflow"
    left: None
    right: Some(Integer overflow)
```

- Every panic is caught, including recursion too deep for the stack. A crash is still a crash.
- The test carries on afterwards, and a later panic outside `panics` ends it as usual.
- A `panics` inside `work` catches only its own panic.
- `work` is a lambda like any other: it can read a `mutable val` but not change it, `?` in it returns from it, and `expect` in it records a failure.
- A `Ref` that was in the middle of an `update` when the panic happened stays that way, so using it afterwards panics with `Ref is being updated`.

## fails

`fails(work)` runs `work`, a function taking nothing, and gives the [error](errors.md) it fails with as an option, or `None` if it doesn't fail. What `work` returns is dropped. Like `expect` and `panics`, it's available only in [test code](#test-code).

```silver
test "parse says what's wrong, and where" {
    expect(parse("[1]")? == [1])
    expect(fails(() => parse("[1")?) == JsonError("missing closing ]", 1, 3))
}
```

- The `?` is the lambda's, so it ends the work with the error, which `fails` gives. With no `fails` around it, the test's own `?` stops the test and reports the error, so what should succeed is written `parse(text)?`.
- Work that can't fail gives `None`. Work that can fail in several ways gives any of them, so `fails(work) == Worse` compares a `(Bad | Worse)?`.
- A panic in `work` isn't an error, and ends the test as it does anywhere. `panics` catches that.
- Outside test code, [`catch`](errors.md#handling-it-catch) handles an error.

## Running tests

`silver test <path>` runs the tests under that path, and not those of imported modules. With no path, `silver test` runs the tests of the [package it's started in](../silver.md#commands) and of what its `silver.toml` names. `main` is neither required nor run, so a library tests the same way as a program. `silver build` type-checks inline tests without including them.

In a project, a directory is tested with what its `silver.toml` names, and nothing it doesn't:

- The packages the file describes, and those it lists with a `silver.toml` of their own in folders under it, are tested unless their entry says `test = false`.
- A package it lists outside its directory is tested only when its entry says `test = true`, and then without what that package's own file lists.
- A folder under it with a `silver.toml` the file doesn't name is another project, and is left out. So is every project under a directory that's in none.
- Naming a directory tests it, whatever an entry says about it.

All of it is one run, with one report and one summary, or one JSON document. [The `silver` tool](../silver.md#commands) has the details.

Each test is isolated, so a panic ends only that test. A crash that can't be caught is reported as one. In a test standard input is at its end, so `read()` returns `Ok(None)`, and what's written to standard output is captured, by `stdout.writeBytes` as by `print`.

Output shows every failure of the run with its values in one pass. Passing tests are quiet, captured output appears only for failures, a summary comes last, and the exit code is meaningful. `--format json` serves tools.

```
FAIL "first element" at lookup.ag(12,6)
    lookup.ag(14,5): Expectation failed: value.size > 0
        left: 0
        right: 0
    panic: lookup.ag(15,5): Index is out of range
    Output:
        looking up a
3 passed, 1 failed
```

Each failed test lists its failures in the order they happened, so a panic, or `?` finding `None` or an error, comes last. The exit status is 0 only when every test ran and passed.

The interpreter is the default: `-b llvm` compiles the tests, and `-b both` runs them both ways and fails a test the two backends disagree on. Output is compared as text, so a test that prints a [native type](native.md#native-types)'s handle, or fails an `expect` with one on either side, is reported as a disagreement, since the address differs between the two; an `opString` for the type gives it a printed form that doesn't.

### Choosing tests

`--filter text` runs only the tests whose name contains `text`, matched case-sensitively. Given more than once, it runs the tests that match any of them:

```
silver test --filter "area of" shapes/              # "area of one", "area of two", not "Area of three"
silver test --filter one --filter companion shape.ag
```

- It matches the test's name alone, not its file. With a directory, it applies to every file under it, and with a file, to that file's tests and its companion's together.
- Every file is still loaded and checked, so a file with errors is reported whether or not any of its tests would have been chosen. A file none of whose tests is chosen isn't compiled.
- The summary counts the tests left out: `1 passed, 1 failed, 2 filtered out`.
- A filter that chooses no test at all is a failure, `No tests match the filter` with exit status 1, so a misspelt name can't pass unnoticed.
- An empty filter is a mistake rather than a way to choose every test.

### Reporting for tools

`--format json` writes one JSON document to standard output and nothing else, for editors and CI. `--format text` is the default. The exit status is the same either way. A mistake on the command line is still reported on standard error, with nothing on standard output.

```
{
  "version": 1,
  "backend": "interpreter",
  "files": [
    { "file": "lookup.ag", "problem": null, "diagnostics": [] }
  ],
  "tests": [
    {
      "name": "first element",
      "file": "lookup.ag",
      "line": 12,
      "column": 6,
      "status": "panicked",
      "failures": [
        {
          "kind": "expectation",
          "file": "lookup.ag",
          "line": 14,
          "column": 5,
          "text": "Expectation failed: value.size > 0\n    left: 0\n    right: 0",
          "message": null,
          "source": "value.size > 0",
          "left": "0",
          "right": "0"
        },
        {
          "kind": "panic",
          "file": "lookup.ag",
          "line": 15,
          "column": 5,
          "text": "Index is out of range",
          "message": null,
          "source": null,
          "left": null,
          "right": null
        }
      ],
      "output": "looking up a\n"
    }
  ],
  "summary": {
    "tests": 4, "passed": 3, "failed": 0, "panicked": 1,
    "filteredOut": 0, "filesNotRun": 0, "succeeded": false
  }
}
```

(Written here with some objects on one line; the real document puts each member on a line of its own.)

- `version` is 1. It changes when the shape changes in a way a tool would have to know about; a new member can be added without changing it.
- `backend` is `interpreter`, `llvm` or `both`.
- `files` has every file the run looked at. `problem` says why its tests didn't run, or is null, and `diagnostics` holds what loading and checking it reported, as text.
- `tests` has every test that ran, passing ones included, in the order they ran. `status` is `passed`, `failed`, or `panicked` when a panic or a crash ended the test. `output` is what it printed, even when it passed.
- Each failure has the same members, null where they don't apply. `kind` is `expectation`, `stopped` (`?` found `None` or an error), `panic`, `crash` or `disagreement`. `file`, `line` and `column` say where it happened; a panic in the runtime itself has none. `text` is what the text report shows after the location. `message` is the message given to `expect` or `assert`, `source` the condition as written (for `stopped`, the operand of `?`), and `left` and `right` the two sides of a failed comparison, formatted as `print` would show them. A failed `assert` is a `panic` with `source`, `left` and `right` filled in.
- With `-b both`, a test the backends agree on is reported once, as either would report it. A test they disagree on is `failed` with a single failure of kind `disagreement`, which has `interpreter` and `llvm` members, each holding that backend's `status`, `failures` and `output`; the test's own `output` is then null.
- `summary` counts the tests by status, the tests no filter chose, and the files whose tests didn't run. `succeeded` is true exactly when the exit status is 0.

## Library hooks

- `silver test --runner some.library.run` hands the tests to a library runner
- A caller's location, available as a default argument
- `report(Failure(...))` records a failure from any function and continues

Matchers, fixtures, property testing, snapshots and reporters belong in libraries.

## Open questions

- `test group "name" { ... }` and a `name.test/` directory, for larger suites
- Whether a companion of a module of `lang` may import outside `lang`, as to use `std.random` in its tests
- The syntax of the caller-location default argument
- The cap on failures recorded per test

## Current implementation

- `assert`, `test`, `expect` and `silver test` are available on both backends. `silver test -b llvm` compiles the tests, and `-b both` runs them both ways and fails a test the two backends disagree on. `-O` with either optimizes the compiled tests.
- A directory's tests are those of every `.ag` file under it, each loaded as a program of its own. In a project, a file with a `module` line is loaded as a module of its package, and one without uses what the package it's under uses, and that package too when it's a library, as a [script](../silver.md#scripts) run on its own does. Every file uses `std`, the prelude's package. What a project's `silver.toml` names, tested in one run, is in [Current implementation](../silver.md#current-implementation) of the `silver` tool.
- `panics` is available on both backends. Its work can't be a function that returns `Never`, such as `() => panic("x")`, because a type parameter doesn't take `Never` yet; `(): Unit => panic("x")` works. The same goes for `fails`, which is plain Silver in `lang.testing`.
- Companion files are available on both backends. `silver test` loads only the companion of the file it runs, beside it, and its tests run after the file's own. A directory's companions run with their modules, and naming a companion runs its module.
- A companion can't have a `module` line, a `native library` (it has its module's), a `forward import`, a `def main` or a `conform` declaration (`AG0008`), and a module in the program only because a companion imports it can't declare a conformance (`AG0009`). A companion's function named like one of its module's is `AG0051`. Running or building a companion, or testing one with no module beside it, is `AG0007`, and a companion that can't be read as text is `AG0010`.
- A companion of a module of `lang` is in `lang` too: it imports nothing outside `lang` (`AG0006`) and doesn't see the prelude.
- `--filter` and `--format json` are available on every backend, `-b both` included.
- The JSON report's `message`, `source`, `left` and `right` are read back from the text of the failure, so a formatted value containing a line that starts with four spaces and `right: ` or `left: ` can be split in the wrong place. `text` is always exact.
- The library hooks aren't available yet.
