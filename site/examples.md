# Examples

Small programs, each with what it prints. They're in the repository's [`examples`](https://github.com/Lansatac/silver/tree/master/examples) directory, and Silver's tests run every one with the interpreter and compiled, and hold it to the output shown here.

## Count the words of a text

`read()?` gives a line, or `None` at the end, or passes a failure on to `main`. The words go through a chain of [ranges](/docs/stdlib/range.md) and into a [dictionary](/docs/language/dictionaries.md).

<!-- program: examples/words.ag -->

## Read JSON into your own types

`??` replaces what's missing, with a value or by failing with an [error](/docs/language/errors.md) that says what it was. `main` decides that a bad order is reported and skipped. See [std.json](/docs/stdlib/json.md).

<!-- program: examples/orders.ag -->

## Work out arithmetic

An expression is a [sum type](/docs/language/user-types.md#sums) that holds itself, so walking it is one `match`. The two ways to fail are in the function types, and the program declares a [test](/docs/language/testing.md) that `silver test` runs.

<!-- program: examples/calculator.ag -->

## Write an interface

An [interface](/docs/language/interfaces.md) is a set of functions, and a `conform` declaration says that a type has them. Here `String` and `Int` do, and so does an array of anything that does.

<!-- program: examples/html.ag -->

## Make a range that never ends

A type with a `next` can be a [range](/docs/language/ranges.md), and then `for` and all of [std.range](/docs/stdlib/range.md) work on it.

<!-- program: examples/fibonacci.ag -->

## Step back to an earlier version

Values don't share changes, so keeping an old one takes no copying. See [Bindings](/docs/language/bindings.md) and [Options](/docs/language/options.md).

<!-- program: examples/undo.ag -->

## Remember answers

When something does have to be shared, a [`Ref`](/docs/language/refs.md) says so in its type. This one is captured by a [lambda](/docs/language/functions.md#lambdas).

<!-- program: examples/remember.ag -->

## Find a way through a maze

Loops and `mutable val` are there when an algorithm wants them. See [Control flow](/docs/language/control-flow.md) and [std.set](/docs/stdlib/set.md).

<!-- program: examples/maze.ag -->

## Play the Game of Life

The live cells are a [set](/docs/stdlib/set.md) of [tuples](/docs/language/tuples.md), so the board has no edges.

<!-- program: examples/life.ag -->

## Print a calendar

A program's [arguments](/docs/language/programs.md#arguments) are a parameter of `main`. See [std.time](/docs/stdlib/time.md).

<!-- program: examples/calendar.ag -->

## Call C

See [Native functions](/docs/language/native.md) and [std.c](/docs/stdlib/c.md).

<!-- program: examples/native.ag -->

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
