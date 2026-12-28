# Errors

A function that can't do its job has three ways to say so, and each has one use.

| | Means | Written | What it does |
| --- | --- | --- | --- |
| Absence | There's no value, for the one obvious reason | `T?` | A value. See [Options](options.md). |
| Error | The operation failed, and the caller may want to know why | `T ! E` | Ends the call with the reason. The caller says there and then what happens to it. |
| Panic | The program is wrong | `panic`, `assert`, overflow, a bad index | Stops the program. See [Control flow](control-flow.md#panics). |

## Functions that can fail

`T ! E` after a function's parameters says that it gives a `T`, or fails with an error of type `E`:

```silver
type ParseError = Empty | BadDigit(at: Int) | TooLarge

def parseInt(text: String): Int ! ParseError
def save(config: Config): Unit ! IoError
val handler: (String) -> Int ! ParseError = parseInt
```

`E` is any type. `!` binds looser than `?` and tighter than `->`, so a function returning `String? ! IoError` gives an optional string or fails, and `(String) -> Int ! ParseError` is the type of a function that can fail.

What such a call gives is a `T`. The error is never held: there's no value that's either a `T` or an `E`, so nothing has the type `T ! E`, and it's written only as the whole of what a `def`, an interface's function, a lambda or a function type returns. As the type of a parameter, a field, a variable, an element, an option or a type argument, or inside another `T ! E`, it's an error. An alias can name a function type that fails, as `alias Parser = (String) -> Int ! ParseError`, and not a `T ! E` alone.

So [every call that can fail](#using-a-call-that-can-fail) says what happens to its error where it's made.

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
- A list is written only after `!`. It's also what the errors of a lambda come to when they have different types and [meet](#where-errors-meet).

### Widening

An error fits where another error type is expected when each of its types is there. Taking a single type as a list of one, every type on the left must be

- one of the types on the right, or
- a member of a declared sum that is one of the types on the right.

```silver
type Missing(key: String)
type ConfigError = :Missing | :ParseError

def a(): Int ! Negative | Overflow => b()?                // b(): Int ! Negative
def c(): Int ! Negative | Overflow | Missing => a()?
def d(): Int ! ConfigError => parseInt("1")?              // ParseError is a member of the sum
def e(): Int ! ParseError | Missing => fail Empty         // as Empty is of ParseError
```

A declared sum is one type, so it doesn't fit a list of its own members: a `ParseError` can't be passed on by a function that returns `Int ! Empty | BadDigit | TooLarge`.

This is what lets one function report the failures of everything it calls. It happens at [`?`](#passing-it-on-) and [`fail`](#failing-fail), and where a function is given as one that can fail in more ways.

### Where errors meet

A lambda whose return type is inferred, or a function that leaves its result type out, can fail in each way a `?` or a `fail` in it does, and its errors list them all. When one error already fits the other, as a member fits its sum, the result is the one it fits, so no route to an error is listed twice:

```silver
def count(ok: Bool): Int ! Oops => ...
def half(x: Int): Int ! Odd => ...
def parsed(text: String): Int ! Input => ...        // type Input = :Empty | :Odd

val either = (c: Bool) => if c => count(c)? else half(3)?     // (Bool) -> Int ! Oops | Odd
val twice = (ok: Bool) => half(count(ok)?)?                   // (Bool) -> Int ! Oops | Odd
val read = (text: String) => half(parsed(text)?)?             // (String) -> Int ! Input
```

The values share a type apart from the errors, as [several things that share one](types.md#a-shared-type) do. So a `None` among them makes the value an option, and the errors are the function's still: `n => if n < 0 => fail "neg" else if n == 0 => None else n` is an `(Int) -> Int? ! String`. A declared sum is never made up: only lists are.

### Never as an error

`Never` as the error means "can't fail". A function returning `T ! Never` returns a `T`: `() -> Int ! Never` and `() -> Int` are one type with two spellings, and a list drops a `Never`, so `Int ! Never | Overflow` is `Int ! Overflow`.

So a function written for work that can fail takes work that can't, and then can't fail itself:

```silver
def twice<T, E>(work: () -> T ! E): T ! E {
    _ = work()?
    work()?
}

def create<T, E>(path: String, work: (File) -> T ! E): T ! E | WriteFailed

val n = twice(() => 5)                          // E is Never, so there's nothing to handle
val m = twice(() => parseInt(text)?)?           // fails with ParseError
create("a.txt", file => 5)!                     // fails with WriteFailed
```

- An error type that nothing in a call decides is `Never`, as [inference](generics.md#an-error-type-nothing-decides) says.
- Inside a generic function, a call of a `work: () -> T ! E` can fail whatever `E` turns out to be, so its error is handled there as usual. With `E = Never` it never does.
- Where a person can see that the call can't fail, handling its error is a mistake, as it is after any other: `twice(() => 5)?` is "needs an option or a call that can fail, got `Int`".

## Values and errors

```silver
def described(n: Int): String ! String => if n < 0 => fail "below zero" else "zero or more"
```

- A plain value is always the success, and [`fail`](#failing-fail) is the only way to fail, so every place a function fails is visible. A success and an error can have the same type, as above, and a plain value that's one of the errors and could also be the success is the success: with `type H2 = :Oops | :Int`, a function returning `H2 ! Oops` that gives an `Oops(1)` succeeds with it.
- A `fail` that's left out is only reported where the error can't be the success, as it can't in nearly every function: in one that returns `Int ! Oops`, a plain `Oops(1)` is a type mismatch.
- The value is checked against `T` as it would be in a function returning a `T`, so a literal adapts to it and a value promotes into it.

## Failing: `fail`

`fail e` leaves the enclosing function or lambda with the error `e`. `e` is checked against the errors the function returns, which it has to [fit](#widening) as an error that `?` passes on does. Like `return`, it is an expression of type [`Never`](types.md#never) that can stand [wherever a value is expected](control-flow.md#jumps-are-expressions):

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
- A lambda whose return type is inferred can fail with what its `fail`s say: `n => if n < 0 => fail Negative else n` is an `(Int) -> Int ! Negative`.
- A function whose result type has no error can't `fail`, and neither can a test, which stops with `panic`.
- One that only fails says nothing of its value, so its result type has to be written: `() => fail Bad` is an error where nothing else says what it gives.

## Using a call that can fail

Every call that can fail says what happens to the error, where it's written: `?` passes it on, `catch` handles it, `!` stops the program, `??` replaces it, and `_ = save(config)` says it's dropped on purpose. With none of these the call is an error, whether its value is kept, passed, returned, printed, compared, matched or dropped:

```silver
val n = parseInt(text)                 // error: nothing here is done about the error
print(parseInt(text)?)                 // passes it on
def port(): Int ! ParseError => parseInt("80")       // error: also as what a function returns
def port(): Int ! ParseError => parseInt("80")?
```

- A mark goes on the call itself. An `if`, a `match` or a block holds calls and isn't one, so each call in it has its own: `if c => load(1)? else load(2)?`. Parentheses around the call change nothing.
- An operator whose [function](functions.md#operator-functions) can fail is a call, as `(a + b)?` is. `x += y`, `xs[i] = v` and `x&.f()` for `x = x.f()` have nowhere to write a mark, so with functions that can fail they're written out: `x = (x + y)?`.

### Passing it on: `?`

`f(x)?` is the value of `f(x)`. If the call fails, the enclosing function or lambda fails with the same error, which its own errors have to [take](#widening).

```silver
def port(path: String): Int ! IoError | ParseError {
    val text = readFile(path)?          // String ! IoError
    val number = parseInt(text)?        // Int ! ParseError
    number
}
```

`?` never crosses between options and errors, since a reason would be invented or lost. Each direction is written out with `??`:

```silver
val raw = lookup(key) ?? fail Missing(key)          // an option, in a function that can fail
val number = parseInt(raw) ?? return None           // an error, in a function returning an option
```

`??` drops the error it replaces, so `parse(raw) ?? fail Invalid(raw)` is also how one error is exchanged for another.

A lambda's return type is inferred from its `?`s and its value, so `line => parseInt(line)? * 2` is a `(String) -> Int ! ParseError`. Its `?`s on different error types are [listed together](#where-errors-meet).

`f(x)?.g()` is `(f(x)?).g()`, and `f(x)?.field` likewise: the error is passed on, and what follows is on the value. So `readFile(path)?.parse()?` passes on either function's error. When `f` gives an option, `(f(x)?)?.g()` passes on the error and then looks [inside the option](options.md#through-a-value-).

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

`f(x)!` is the value of `f(x)`. If the call fails, the program panics at that line, showing the call and the error.

```silver
val port = parseInt("80a0")!
```

```
panic: server.ag(12,16): `parseInt("80a0")` failed: BadDigit(2)
```

It's how a caller says that a failure here would be a bug in their own code. So a function can fail with a reason without burdening the callers who know it can't happen, and they're stopped at their own line when they're wrong.

`!` also works on an option, where it's the payload or a panic. It follows its operand on the same line.

### What's expected of the operand

Where a type `X` is expected of `x!`, `x?` or `x catch { ... }`, `x` is typed toward an `X`, when it's a call that can fail, or an `X?`. After `?`, the errors the call can fail with are those the function can. The value lands where it's expected as a plain call's does, so one that becomes an option or a member of a sum there is typed toward what it is in it. This only binds type arguments, as an expected type does elsewhere; it never chooses between overloads, and `x` isn't converted to it. For an option it reaches through `if`, `match` and a block's value, and through another `!` or `?`:

```silver
def mk<T>(): T ! Oops => ...
val n: Int = mk()!                                        // mk<Int>
val o: Int? = maybe()!!                                   // maybe<Int??>, for maybe<T>(): T?
def none<T>(): T => ...
val y: Int = none()!                                      // none<Int?>, since `none` can't fail
def last(): Int ! Oops => mk()?                           // mk<Int>
def list<T>(): [T] ! Oops => ...
def maybeLast(): [Int]? ! Oops => list()?                 // list<Int>, and the value becomes an option
def other(): Int ! Odd => mk() catch { _ => fail Odd }    // mk<Int>
```

### Giving another value: `??` and `if val`

These drop the error:

- `f(x) ?? b` is the value, or else `b`, with the result types `??` has on an option. So `parseInt(text) ?? None` is an `Int?`. A `b` that can fail says what happens to its own error: `load(1) ?? load(2)?`.
- `if val n = parseInt(text)` binds the value. What's bound is what the call gives, so on a `String? ! IoError` it's the `String?`.

`while val` doesn't take a call that can fail, since the loop would end on an error without a word. Say what happens to the error first: `while val line = read()? { ... }`, or `while val line = read() ?? None { ... }` for a loop that an error ends too.

### Work that can fail

A function takes work that can fail when its parameter says so, as `work: () -> T ! E` does. Given to one that takes a plain `() -> T`, a function or lambda that can fail is an error, since nothing there would do anything about it:

```silver
val numbers = lines.map(line => parseInt(line)?)               // error: `map` takes work that can't fail
val numbers = lines.mapAll(line => parseInt(line)?)?           // fails with the first error
val numbers = lines.map(line => parseInt(line) ?? 0)           // or handle it inside
```

The [ranges](../stdlib/range.md) that run their work later, as `map` and `filter` do, take none that can fail, since there'd be no call left to fail. `mapAll` runs it there and then, and a `for` can use `?` in its body.

Through an option, `o?.f()` is an error when `f` can fail, since the error would be inside the option. Take the value out first, as in `if val x = o => x.f()?`.

### In a test

`?` in a test's body stops the test and reports the error, as it reports `None`. A test checks an error with [`fails`](testing.md#fails), as in `expect(fails(() => parseInt("12a")?) == BadDigit(2))`.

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

A function returns only the members it can produce, so a `catch` on its call lists only those, and stays complete as `IoError` grows. `?` widens them into `IoError`, or into any list that holds them. A function that takes the whole of `IoError` sees it grow, so a `match` on it wants a `_` arm.

```silver
def read(): String? ! NotUtf8 | InputFailed

val line = read() catch {
    NotUtf8 => { print("that line wasn't text"); Some("") }
    InputFailed(reason) => fail InputFailed(reason)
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

An error `main` fails with is printed to standard error as `error: ` and the value, and the program exits with status 1. A panic exits with status 101, so a script can tell a program that reported a failure from one that's broken. [Programs](programs.md#exit-status) has the rest of what decides a program's status.

```
error: Missing(port)
```

## Open questions

- Whether a function should be able to name a list of errors it receives, as a helper that describes a `Negative | Overflow` would. A list is written only after `!` today. A helper that takes a declared sum with both as members can be [passed the list](user-types.md#promotion-into-a-sum), so it's only without such a sum that there's nothing to write.
- Whether other maths written for speed counts as arithmetic under the standard library's rule, as `pow` on integers does.
- A record of where an error was passed on by `?`, printed when it reaches `main` or a `!`.

Two proposals build on this: [checked operations](../proposals/checked-operations.md), a form of the built-in operations that yields an option where they'd panic, and [recovering from a panic](../proposals/recover.md).

## Current implementation

The implementation matches this description, except that refusing a written list that names a type beside a sum holding it (and leaving it out of a list that type arguments make) is provisional, pending a decision: the alternative is leaving the member out of a written list too, as of a list made by substitution. A call in a [constant](bindings.md#current-implementation) is `AG0059` with a `!` or a `??` as without one, since no function can be called there yet.
