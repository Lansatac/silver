# Errors

A function that can't do its job has three ways to say so, and each has one use.

| | Means | Written | What it does |
| --- | --- | --- | --- |
| Absence | There's no value, for the one obvious reason | `T?` | A value. See [Options](options.md). |
| Error | The operation failed, and the caller may want to know why | `T ! E` | A value that carries the reason. It can't be used as a `T` or dropped without saying so. |
| Panic | The program is wrong | `panic`, `assert`, overflow, a bad index | Stops the program. See [Control flow](control-flow.md#panics). |

## Error unions

`T ! E` is an *error union*: either a `T`, or an error of type `E`.

```silver
type ParseError = Empty | BadDigit(at: Int) | TooLarge

def parseInt(text: String): Int ! ParseError
def save(config: Config): Unit ! IoError
val handler: (String) -> Int ! ParseError = parseInt
```

`E` is any type. `!` binds looser than `?` and tighter than `->`, so `String? ! IoError` is an optional string or an error, and `(String) -> Int ! ParseError` is a function that returns an error union. A type carries at most one `!`, and a nested one takes parentheses, as in `(Int ! A) ! B`. That stays the two layers it's written as: nothing collapses, except that an error that's [`Never`](#never-as-an-error) is no error.

### A list of errors

The error side can list several types, separated by `|`:

```silver
type Negative
type Overflow

def factorial(n: Int): Int ! Negative | Overflow
```

- Each name is a type that's already declared. A list never declares one, so a misspelt name is an error.
- A type can't be listed twice, and the order doesn't matter: `Int ! Negative | Overflow` and `Int ! Overflow | Negative` are the same type.
- A list can't name a type and a declared sum that holds it as a member: `Int ! ParseError | Empty` is an error, since `Empty` is listed already as a member of `ParseError`. A list that [type arguments](generics.md) or [meeting errors](#where-errors-meet) make can come out that way, and there the member is left out, so a generic `Int ! E | F` with `E = ParseError` and `F = Empty` is `Int ! ParseError`.
- A list is written only after `!`. It's also what an error union gets where errors of different types [meet](#where-errors-meet).

### Widening

An error fits where another error type is expected when each of its types is there. Taking a single type as a list of one, every type on the left must be

- one of the types on the right, or
- a member of a declared sum that is one of the types on the right.

```silver
type Missing(key: String)
type ConfigError = :Missing | :ParseError

Int ! Negative                      // fits Int ! Negative | Overflow
Int ! Negative | Overflow           // fits Int ! Negative | Overflow | Missing
Int ! ParseError                    // fits Int ! ConfigError, as a member of the sum
Int ! Empty                         // fits Int ! ParseError | Missing, as a member of ParseError
```

A declared sum is one type, so it doesn't fit a list of its own members: `Int ! ParseError` doesn't fit `Int ! Empty | BadDigit | TooLarge`.

This is what lets one function report the failures of everything it calls. It happens wherever an error union is checked against another, most often at [`?`](#passing-it-on-).

### Where errors meet

Where error unions with different errors come together, the result lists them all: the branches of an `if` or `match`, the `?`s and values of a lambda whose return type is inferred, and [`?.`](#the-option-operators) through something that can fail. When one error already fits the other, as a member fits its sum, the result is the one it fits, so no route to an error is listed twice:

```silver
def count(ok: Bool): Int ! Oops => ...
def half(x: Int): Int ! Odd => ...
def parsed(text: String): Int ! Input => ...        // type Input = :Empty | :Odd

val either = if c => count(c) else half(3)      // Int ! Oops | Odd
val halved = count(true)?.half()                // Int ! Oops | Odd
val twice = (ok: Bool) => half(count(ok)?)?     // (Bool) -> Int ! Oops | Odd
val read = parsed(text)?.half()                 // Int ! Input
```

This is part of [the type several things share](types.md#a-shared-type), so it's the same for an array's elements and the arguments that reach one type parameter. Values that already have types and differ don't meet, even when one would promote to the other: `Int ! Oops` and `Int? ! Odd` are an error, as `Int ! Oops` and `String ! Odd` are. A bare `Error(e)` meets any of them, and so does a value that can't fail, which counts as failing with nothing. A `None` among them makes the success type an option, inside the errors, whatever order they come in: `if n < 0 => Error("neg") else if n == 0 => None else n` is an `Int? ! String`. A declared sum is still never made up: only lists are.

### Never as an error

`Never` as the error means "can't fail". A `T ! Never` is a `T`, one type with two spellings, and a list drops a `Never`, so `Int ! Never | Overflow` is `Int ! Overflow`.

So a function written for work that can fail takes work that can't, and gives back a plain value:

```silver
def twice<T, E>(work: () -> T ! E): T ! E {
    _ = work()?
    work()
}

def create<T, E>(path: String, work: (File) -> T ! E): T ! E | WriteFailed

twice(() => 5)                         // an Int: E is Never
twice(() => parseInt(text))            // an Int ! ParseError
create("a.txt", file => 5)             // an Int ! WriteFailed
```

- An error type that nothing in a call decides is `Never`, as [inference](generics.md#an-error-type-nothing-decides) says.
- Inside a generic function an `x: T ! E` is an error union whatever `E` turns out to be, so `x?`, `x!`, `Ok(x)`, `match` and the rest are written there as usual. With `E = Never` every value is the `Ok` one.
- Where a person can see that the value can't fail, those are errors as they are on any plain value: with `n: Int ! Never`, `n?` is "needs an option or an error union, got `Int`", and an `Int ! Never` is returned as `5`, not `Ok(5)`.
- It's the type that says so, so a `T ! Never` prints, compares and [conforms](interfaces.md#one-conformance-for-a-type-and-an-interface) as a `T`: `print(twice(() => 5))` is `5`, not `Ok(5)`.

## Values

```silver
val good: Int ! ParseError = 42
val alsoGood: Int ! ParseError = Ok(42)
val bad: Int ! ParseError = Error(BadDigit(2))
```

- `T` promotes to `T ! E`, as it does to `T?`: through every layer, where a type is expected, with a literal adapting to `T` first.
- `Ok(x)` and `Error(e)` are reserved names, like `Some` and `None`. Each needs a type from context, so `val x = Error(Empty)` is an error.
- `Error(e)` checks `e` against the error side, so a type in a list, or a member of a sum, is accepted.
- An error is always written with `Error` or [`fail`](#failing-fail). An `E` doesn't promote into `T ! E`, so every place a function fails is visible.
- A plain value is always the success. [`fail`](#failing-fail) is the only way to fail, with `Error(e)` as the same error written as a value, so a plain value that's one of the errors and could also be the success is the success: an `Oops(1)` where an `H2 ! Oops` is expected, with `type H2 = :Oops | :Int`, succeeds with it. So a success and an error can have the same type:

  ```silver
  def described(n: Int): String ! String => if n < 0 => fail "below zero" else "zero or more"
  ```

  A `fail` that's left out is only reported where the error can't be the success, as it can't in nearly every function: in one that returns `Int ! Oops`, a plain `Oops(1)` is a type mismatch.
- An error union prints as `Ok(42)` or `Error(BadDigit(2))`, and compares structurally with `==`. When one side of `==` is an error union, the other is checked against it, so `parseInt("7") == 7` and `parseInt("x") == Error(BadDigit(0))` both work.

## Failing: `fail`

`fail e` leaves the enclosing function or lambda with the error `e`. It is `return Error(e)`, so `e` is checked against the errors the function returns, which it has to [fit](#widening) as an error that `?` passes on does, and like `return` it is an expression of type [`Never`](types.md#never) that can stand [wherever a value is expected](control-flow.md#jumps-are-expressions):

```silver
def half(n: Int): Int ! Negative => if n < 0 => fail Negative else n / 2

def checked(n: Int): Int ! Negative | Overflow {
    if n > 100 { fail Overflow }
    half(n)?
}

val number = parseInt(text) ?? fail JsonError("invalid number", line, column)
```

- `fail` always takes an error, which takes the rest of the expression, as `return`'s value does: `x ?? fail a ?? b` fails with `a ?? b`.
- The error is evaluated only when the function fails.
- In a lambda whose return type is inferred, `fail e` makes it an error union, as `Error(e)` does: `n => if n < 0 => fail Negative else n` is an `(Int) -> Int ! Negative`.
- A function that doesn't return an error union can't `fail`, and neither can a test, which stops with `panic`.

`Error(e)` is the error as a value, for a binding, an argument or a comparison. `fail e` is for leaving with it.

## Using an error union

An error union can't be used where a `T` is wanted, and can't be left unused. Every use says what happens to the error: `?` passes it on, `catch` handles it, `!` stops the program, `??` replaces it, and `_ = save(config)` says it's dropped on purpose.

### Passing it on: `?`

`x?` is the value of `x`. If `x` is an error, the enclosing function or lambda returns it. The enclosing function must return an error union that the error [fits](#widening).

```silver
def port(path: String): Int ! IoError | ParseError {
    val text = readFile(path)?          // String ! IoError
    val number = parseInt(text)?        // Int ! ParseError
    number
}
```

`?` never crosses between options and error unions, since a reason would be invented or lost. Each direction is written out with `??`:

```silver
val raw = lookup(key) ?? fail Missing(key)          // an option, in a function returning an error union
val number = parseInt(raw) ?? return None           // an error union, in a function returning an option
```

`??` drops the error it replaces, so `parse(raw) ?? fail Invalid(raw)` is also how one error is exchanged for another.

A lambda's return type is inferred from its `?`s and its value, so `line => parseInt(line)? * 2` is a `(String) -> Int ! ParseError`. Its `?`s on different error types are [listed together](#where-errors-meet).

### Handling it: `catch`

`f(x) catch { ... }` is the value of `f(x)`. If the call fails, the arms take the error, and the one that matches gives the value instead, or leaves:

```silver
val table = parseTable(text) catch {
    Clash(message, at) => fail TomlError(message, at)
}

for path in paths {
    val source = readFile(path) catch {
        e => {
            print("skipped: {e}")
            continue
        }
    }
    print(source.length())
}

val port = parseInt(setting) catch { _ => 8080 }
```

- The arms are a [`match`](user-types.md#match)'s, with patterns on the error itself, and have to cover every error the call can fail with. A name takes the error as it is, so with `f(x): Int ! Bad | Worse`, the `e` in `e => ...` is a `Bad | Worse`, which can be printed, compared, matched and given to `fail`. Where a declared sum that has each of them as a member is expected, it [becomes one](user-types.md#promotion-into-a-sum), so with `type Input = :Bad | :Worse` it can be passed to an `explain(e: Input)`.
- It takes the call right before it, as `?` and `!` do. `total + parseInt(s) catch { ... }` handles `parseInt`'s error, `x ?? load() catch { ... }` handles `load`'s, and `load() catch { ... } ?? x` uses `x` where `load` gives `None`.
- It can start a line, since no statement starts with it.
- The call's value and the arms' values [share a type](types.md#a-shared-type), as the arms of a `match` do. The call is typed first, so what an arm gives never says what the call's type arguments are, though [what's expected](#whats-expected-of-the-operand) does.
- What isn't used has to be `()` in each of them, so `save(config) catch { e => print(e) }` is a statement when `save` gives a `Unit`.
- After anything that can't fail it's an error, and so it is after an option, which `??` is for.
- In a lambda whose return type is inferred, the errors that are caught aren't among those it returns, and what an arm fails with is: `n => f(n) catch { Bad(_) => 0; Worse => fail Odd }` is an `(Int) -> Int ! Odd`.

### Asserting it worked: `!`

`x!` is the value of `x`. If `x` is an error, the program panics at that line, showing the expression and the error.

```silver
val port = parseInt("8080")!
```

```
panic: server.ag(12,16): `parseInt(setting)` failed: BadDigit(2)
```

It's how a caller says that a failure here would be a bug in their own code. So a function can return an error without burdening the callers who know it can't happen, and they're stopped at their own line when they're wrong.

`!` also works on an option, where it's the payload or a panic. It follows its operand on the same line.

### What's expected of the operand

Where a type `X` is expected of `x!`, `x?` or `x catch { ... }`, `x` is typed toward `X ! E`, or `X?` for `?` in a function returning an option. For `?`, `E` is the error the function returns. For `!` and `catch` any error will do, so `E` isn't known, and for `!` `x` may be an option as well. Where what's expected is itself a `T ! E`, as it is of the last expression of a function that can fail, `X` is its `T`, since the value is what's promoted. The value lands where it's expected as a plain call's does, so one that becomes an option or a member of a sum there is typed toward what it is in it. This only binds type arguments, as an expected type does elsewhere; it never chooses between overloads, and `x` isn't converted to it. It reaches through `if`, `match` and a block's value, and through another `!` or `?`:

```silver
def mk<T>(): T ! Oops => ...
val n: Int = mk()!                                        // mk<Int>
val o: Int? = maybe()!!                                   // maybe<Int?>, an Int??
def none<T>(): T => ...
val y: Int = none()!                                      // error: T could be Int? or Int ! E
val z: Int = none()?                                      // none<Int ! Oops>, in a function returning Int ! Oops
def last(): Int ! Oops => mk()?                           // mk<Int>
def list<T>(): [T] ! Oops => ...
def maybeLast(): [Int]? ! Oops => list()?                 // list<Int>, and the value becomes an option
def other(): Int ! Odd => mk() catch { _ => fail Odd }    // mk<Int>
```

### The option operators

These work on an error union as they do on an option, and drop the error:

- `a ?? b` is the value, or else `b`, with the result types `??` has on an option. So `parseInt(text) ?? None` is an `Int?`.
- `if val n = parseInt(text)` binds the value. `if parseInt(text) is Error(reason)` binds the error, with [`is`](user-types.md#is).
- `a?.b` and `a?.f(...)` with `a: T ! E` are a `U ! E` when the field or call gives a `U`, and a `U` with `E` and `F` [listed together](#where-errors-meet) when it gives a `U ! F`, so `readFile(path)?.parse()?` passes on either function's error.


`while val` doesn't take an error union, since the loop would end on an error without a word. Unwrap the error first: `while val line = read()? { ... }`. A `while` that tests with [`is`](user-types.md#is) is accepted, as in `while read() is Ok(Some(line)) { ... }`: there `Ok` is the word, and says that an error ends the loop.

### match

`match` takes `Ok(p)` and `Error(p)`, and is exhaustive over both sides:

```silver
match factorial(n) {
    Ok(value) => print(value)
    Error(Negative) => print("not defined below zero")
    Error(Overflow) => print("too large for an Int")
}
```

A type added to a function's errors is a compile error at every `match` that has to handle it.

A pattern inside `Error(...)` can name a member of a declared sum that the list names, as widening does. With `Int ! ParseError | Missing`, `Error(Empty)` matches, and the arms cover `ParseError` once they cover each of its members, or take it whole with `Error(e: ParseError)`:

```silver
match port(path) {
    Ok(number) => listen(number)
    Error(Empty) => print("the setting is empty")
    Error(BadDigit(at)) => print("not a digit at {at}")
    Error(TooLarge) => print("too large")
    Error(Missing(key)) => print("no {key}")
}
```

### In a test

`?` in a test's body stops the test and reports the error, as it reports `None`. An error is a value, so a test checks one with `expect(parseInt("12a") == Error(BadDigit(2)))`.

## Which to use

- **An error** is for a failure the caller couldn't have ruled out first: a file that isn't there, text that isn't a number, input that's out of range.
- **An option** is for absence with one obvious reason, such as a missing key or the end of input.
- **A panic** is for a bug. The built-in operations panic: arithmetic, indexing and slicing, and conversions. They're written constantly, almost always where they can't fail, and an error from each would bury the code.

Checking data that arrives unchecked isn't one of them. A function that builds a value [only when a condition holds](user-types.md#checking-a-condition) returns an error.

A function that changes a `mutable` parameter and then returns an error has still returned, so the change is written back.

### The standard library doesn't panic

A function in the standard library that can't do its job returns an option or an error. The caller chooses, with `!`, whether a failure is a bug.

```silver
import std.json

val a = parse(configText)!               // the caller knows it's valid
val b = parse(request.body)?             // the caller doesn't, and passes it on
val c = parse(cached) ?? Null            // or chooses a value
```

The exceptions are the operations the language itself defines as panicking. An arithmetic operator inside a library function behaves as it does anywhere, and so do the functions that are those operations by another name: `at`, `opIndex` and `opIndexAssign` in `lang`, and in `std.math` `abs`, `floorDiv`, `mod`, `gcd` and `pow` on integers, which are negation, division and exponentiation without a symbol. `clamp` panics when its bounds are the wrong way round, a mistake in the program rather than a failure to do its job. Using a `Ref` from inside its own `update` is a misuse of the cell, and panics too. `panic` and `assert` are there to panic.

### IoError

`lang`'s `IoError` is what can go wrong between the program and the outside world:

```silver
type IoError = NotUtf8 | NotFound(path: String) | ReadFailed(path: String, reason: String)
    | WriteFailed(path: String, reason: String) | InputFailed(reason: String)
```

- `NotUtf8` is input that isn't UTF-8. It carries nothing, as `decode` returns a bare `None`.
- `NotFound` is a [file](../stdlib/file.md) that isn't there.
- `ReadFailed` and `WriteFailed` are any other failure to read or write a file, with its path as the program gave it and the system's words for what went wrong. `WriteFailed` is also a failure to write a [standard stream](programs.md#standard-streams) that's named, whose path is `standard output` or `standard error`. `InputFailed` is a failure to read standard input, which has no path.
- A reason is the system's text in the system's language, for showing to a person, and carries no error number, since those differ between systems. A program mustn't compare it with anything: a kind of failure that programs want to tell apart becomes a member of its own, as `NotFound` is.

Each member prints as a message, so an `IoError` that reaches `main` reads as a sentence after `error: `. It prints the same however it's held: on its own, as `IoError`, or in a narrower list such as `readFile`'s, and in `print`, `String(e)` and a string hole alike.

| Value | Prints as |
| --- | --- |
| `NotUtf8` | `the text isn't UTF-8` |
| `NotFound("a.txt")` | `a.txt wasn't found` |
| `ReadFailed("a.txt", reason)` | `couldn't read a.txt: ` and the reason |
| `WriteFailed("a.txt", reason)` | `couldn't write a.txt: ` and the reason |
| `WriteFailed("standard output", reason)` | `couldn't write standard output: ` and the reason |
| `InputFailed(reason)` | `couldn't read input: ` and the reason |

```silver
def main(): Unit ! IoError {
    print(readFile("settings.conf")?)
}
```

```
error: settings.conf wasn't found
```

A function returns only the members it can produce, so a `match` on its result lists only those, and stays complete as `IoError` grows. `?` widens them into `IoError`, or into any list that holds them. A function that takes the whole of `IoError` sees it grow, so its `match` wants a `_` arm.

```silver
def read(): String? ! NotUtf8 | InputFailed

match read() {
    Ok(Some(line)) => print(line)
    Ok(None) => print("the end")
    Error(NotUtf8) => print("that line wasn't text")
    Error(InputFailed(reason)) => print("can't read input: {reason}")
}
```

## main

`main` returns `Unit`, or `Unit ! E` for any `E`.

```silver
def main(): Unit ! IoError | ParseError {
    val number = port("app.conf")?
    listen(number)
}
```

An error returned from `main` is printed to standard error as `error: ` and the value, and the program exits with status 1. A panic exits with status 101, so a script can tell a program that reported a failure from one that's broken. [Programs](programs.md#exit-status) has the rest of what decides a program's status.

```
error: Missing(port)
```

## Open questions

- Whether a function should be able to name a list of errors it receives, as a helper that describes a `Negative | Overflow` would. A list is written only after `!` today. A helper that takes a declared sum with both as members can be [passed the list](user-types.md#promotion-into-a-sum), so it's only without such a sum that there's nothing to write.
- Whether other maths written for speed counts as arithmetic under the standard library's rule, as `pow` on integers does.
- A record of where an error was passed on by `?`, printed when it reaches `main` or a `!`.

Two proposals build on this: [checked operations](../proposals/checked-operations.md), a form of the built-in operations that yields an option where they'd panic, and [recovering from a panic](../proposals/recover.md).

## Current implementation

The implementation matches this description, except:

- Refusing a written list that names a type beside a sum holding it (and leaving it out of a list that type arguments make) is provisional, pending a decision: the alternative is leaving the member out of a written list too, as of a list made by substitution.
- `Ok` and `Error` can't be passed as function values, as `Some` can't.
