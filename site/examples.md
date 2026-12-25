# Examples

These programs come from Silver's own tests, which run them with the interpreter and compiled, and compare what they print with what's shown here. They're written to cover a feature, so they go into corners that a program of yours might not.

## Values and copies

Assigning to a field changes one binding and nothing else.

<!-- program: conformance/tests/types-value-semantics.ag -->

`with` makes a copy with some fields changed. See [User types](/docs/language/user-types.md).

<!-- program: conformance/tests/with-expressions.ag -->

## Values that might be missing

`if val` runs a branch when an option holds a value, and names the value there. See [Options](/docs/language/options.md).

<!-- program: conformance/tests/option-if-val.ag -->

## Errors

A function's return type says how it can fail. `fail` returns an error, `?` passes one on, and `??` replaces one. See [Errors](/docs/language/errors.md).

<!-- program: conformance/tests/errors-fail.ag -->

## Loops and tuples

A `for` takes each element apart as it goes. See [Control flow](/docs/language/control-flow.md) and [Tuples](/docs/language/tuples.md).

<!-- program: conformance/tests/for-tuple-patterns.ag -->

## Interfaces

A parameter whose type is an interface takes any type that conforms to it. See [Interfaces](/docs/language/interfaces.md).

<!-- program: conformance/tests/interfaces-as-types.ag -->

## Functions called as methods

`x.f(y)` means `f(x, y)`, for any function in sight. See [Functions](/docs/language/functions.md). The tests import `lang.math`, the part of the library that the compiler knows. A program of yours imports [`std.math`](/docs/stdlib/math.md).

<!-- program: conformance/tests/ufcs.ag -->

## Shared state

Copies of a `Ref` are one cell. A program of yours imports it from `std.ref`. See [Shared references](/docs/language/refs.md).

<!-- program: conformance/tests/refs-sharing.ag -->

## Reading input

`read()` gives a line, the end of the input, or an error. The second line of this input isn't text on purpose. See [Programs](/docs/language/programs.md).

<!-- program: conformance/tests/read-lines.ag -->

## Calling C

A `native` declaration names a C function. See [Native functions](/docs/language/native.md).

<!-- program: conformance/tests/native-math.ag -->

## The standard library

These are some of the standard library's own tests. Each `expect` holds, so it shows what a call gives. `silver test` runs tests like these: see [Testing](/docs/language/testing.md).

### Ranges

<!-- tests: stdlib/std/range.test.ag
test "sort and sortBy
type Person(
test "groupBy gathers
test "indexOf by value
-->

More in [std.range](/docs/stdlib/range.md).

### Strings

<!-- tests: stdlib/std/string.test.ag
test "splitOnce cuts
test "split gives the pieces
test "trimming removes
-->

More in [std.string](/docs/stdlib/string.md).

### JSON

<!-- tests: stdlib/std/json.test.ag
test "indexing chains
test "typed accessors"
test "errors give the line
-->

More in [std.json](/docs/stdlib/json.md).

### Dates

<!-- tests: stdlib/std/time.test.ag
test "the calendar's questions"
test "add days, months and years"
-->

More in [std.time](/docs/stdlib/time.md).

### Regular expressions

<!-- tests: stdlib/std/regex.test.ag
def re(
test "the module's first example"
-->

More in [std.regex](/docs/stdlib/regex.md).
