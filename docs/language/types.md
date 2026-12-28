# Types

Silver is statically typed. Types trail what they describe (`name: Type`), and type names are capitalized.

| Type | Values |
| --- | --- |
| `Bool` | `true`, `false` |
| `Int8` to `Int64`, `UInt8` to `UInt64`, `Float32`, `Float` | see [Numbers](numbers.md) |
| `String`, `Char` | see [Strings](strings.md) |
| `Unit` | `()`, the only value |
| `Never` | none; the type of an expression that doesn't finish |
| `T?` | see [Options](options.md) |
| `T ! E` | see [Errors](errors.md) |
| `[T]` | see [Arrays](arrays.md) |
| `(A, B)` | see [Tuples](tuples.md) |
| `(A, B) -> C` | see [Functions](functions.md) |
| declared types | see [User types](user-types.md) |

`()` as a type is another spelling of `Unit`.

## Never

`return`, `break`, `continue` and `panic(...)` have type `Never`. `Never` is assignable to every type, so a branch that ends in one needs no common type with the others. Each is an expression, so it can stand wherever a value is expected:

```silver
val size = if isValid => compute() else return None
val (first, rest) = items.next() ?? return []
```

As the error of an error union it means that there isn't one: an `Int ! Never` can't fail, and is an `Int`. See [Errors](errors.md#never-as-an-error).

## Promotion

Values do not convert implicitly, with a small number of exceptions called *promotions*. Each happens where a known type is expected, and a value promotes through every option and error-union layer the expected type has, so `val a: (Int?)? = 1` is `Some(Some(1))` and `val b: Int? ! Oops = 1` is `Ok(Some(1))`:

- `T` promotes to `T?`.
- `T` promotes to `T ! E`, and an error union widens to one whose errors include its own.
- A member of a sum type promotes to the sum, and so does a [list of errors](errors.md#a-list-of-errors) that are each a member of it.

Expected types flow through assignments, arguments, returns, `if` arms, block values, constructor fields and collection elements. A number literal adapts to its expected type in the same way (see [Numbers](numbers.md)).

### What fits

A value *fits* where a type is expected when it has that type, or when promotions make it one, through as many layers as that takes, outermost last:

```silver
type Box(value: Int)
type Held = :Box | :String

val n = 3
val a: Int? = n
val b: (Int?)? = 1         // two layers
val c: Held? = Box(7)      // into the sum, then the option
val d: UInt8? = 1          // the literal takes UInt8, then the option
```

This one relation is what checking, [inference](generics.md#inference) and [overload choice](functions.md#overloading) all ask.

A value whose type could reach the expected type by two different routes doesn't fit, and is an error. The one case is a value that's one of an error union's errors and could also become its success, as an `Oops` against `H2 ! Oops` with `type H2 = :Oops | :Int`; it's written `Ok(...)` or `Error(...)` (see [Errors](errors.md#values)). A list of errors has two routes when any one of them does.

Containers do not promote their contents once they are values. A *literal* checks each element against the expected element type, so `val xs: [Int?] = [1, None]` works, but a value of type `[Int]` is not a `[Int?]`. An empty `[]` and `None` have [no type of their own](#a-type-of-its-own) that a binding can take, so they need an expected type.

A conversion is implicit only if it works for every value, keeps the value's meaning, and can't fail at runtime. Anything else is written out, as in `UInt8(x)`. There are no user-defined implicit conversions.

## A type of its own

Three things decide the type of every expression: whether a value [fits](#what-fits) where a type is expected, whether the expression has a type of its own, and the [type several things share](#a-shared-type). No form has rules beyond these.

Some expressions have a type of their own. They are what they are wherever they're written, and are typed once:

- a name, a field, and `x with (...)` on a value that has one;
- a string, character or boolean literal, `()`, string interpolation, and a marker of a sum that isn't generic;
- a call of a function that isn't generic, a call of a generic function whose result names none of its type parameters, as `length(xs)`, and a conversion, as `UInt8(x)`.

Everything else takes its type from where it goes:

- a number literal, `None`, `[]`, `[:]`, a bare `Error(e)`, and a marker that a generic sum owns;
- a lambda, and the name of a generic or overloaded function;
- every form and every call of a generic function whose result names a type parameter: parentheses, a block, an `if`, `match` or `catch`, an array, dictionary or tuple literal, a range literal, arithmetic, `Some(...)` and `Ok(...)`, `??`, and a call such as `id(n)`;
- `x!`, `x?` and `x?.f()`, when `x` does.

With nothing expected, such an expression is what its parts make it by the shared type below: `[1, 2]` is an `[Int]`, `Some(1)` an `Int?`, `[n, None]` an `[Int?]`. One with nothing to make it anything is an error that asks for the type to be written: `None`, `[]`, `[None]`, `(1, None)`, `Box([])`, and a lambda without its parameter types, as in `val x = None`.

A form that can't finish is a `Never`. One that builds a value of its parts, as an array, a dictionary, a tuple, a range, `Some`, `Ok` and `Error` do, can't finish when any part can't, since it's never built: `(1, panic("no"))` is a `Never`, and its parts run in order as far as the one that doesn't finish. One that's one of its parts, as an `if`, a `match`, a `catch` and a block are, can't finish when none of them can.

A call can't finish when an argument it's given can't, since it's never made, and so neither can an operator, which is [typed as one](#forms-are-calls): `f(1, panic("no"))` is a `Never` whatever `f` returns, and so are `[n, return 4].count()`, `(return 4) + 1` and `Some(return 4) ?? 3`. Its receiver and arguments run in order as far as that one. The others are still checked against their parameters, where one that can't finish fits any type, so `add("one", return 1)` is an error when `add` takes an `Int`. A type parameter that only such arguments reach is a `Never`, which meets any bound, since nothing is called. A lambda is held to that as to any other type, so with `fold<T, A>(xs: [T], initial: A, combine: (A, T) -> A): A`, `fold([1], todo(), (a, x) => x)` is an error, its lambda returning an `Int` where a `Never` is expected, and writing the parameter's type, `(a: Int, x) => x`, makes `A` an `Int`. More than one overload fitting it equally well is no error either, as `ov(todo())` with `todo(): Never` and overloads `ov(Int)` and `ov(String)`, unless they'd type another argument differently, as a lambda that writes no parameter types. Anything else the call needs is still decided by the arguments that finish, so a type parameter nothing gives is an error, as `U` in `load(todo()).map(x => x * 2)`. The right of `??`, `&&` and `||` and the arguments of `x?.f(y)` run only when the left says to, so `o ?? return 0` is a value.

The same holds for anything that uses the value of a part that always runs: it can't finish when that part can't. That's the object of a field read, with `.` or `?.`, a `with`'s object and new values, the operand of `!`, `?` and `catch`, an index's object and index (a slice's bounds), what an interpolated string holds, a value taken apart by `val (a, b) = ...`, an assignment's indices and value, an `if`'s or `while`'s condition, a `match`'s subject and what a `for` loops over. So `Box(todo()).value`, `opt(todo())!`, `xs[return 4]`, `if todo() => 1 else 2` and `match todo() { ... }` are all `Never`s, and their parts run in order as far as the one that doesn't finish. Checking stops at a value that never arrives: nothing is looked up on it, so `(return 1).foo` is a `Never` too, whatever `foo` is, and `val (a, b) = todo()` binds `a` and `b` as `Never`s. That reaches through names, so with `load(s: String): Config`, `val cfg = load(todo())` makes `cfg` a `Never`, and `cfg.prot` isn't reported until `load` is given a value.

An overloaded function's call is [chosen by its own arguments](functions.md#overloading), never by the call it's an argument of, and is then one kind or the other by the function chosen.

### Where a type is expected

An expression with a type of its own is accepted where that type [fits](#what-fits).

One without has the expected type passed into it, and its parts are checked against that type's parts. If that fails, and the expression has a type with nothing expected that fits, it's accepted as that. So an expected type never refuses an expression that would fit by itself, but for one holding a lambda that writes no parameter types, which refuses none its parameters take (see [A shared type](#a-shared-type)):

```silver
type W = :Int | :String

val v: UInt8 = id(id(1))                               // each id is an id<UInt8>, and the 1 a UInt8
val t: Table<String, Int> = Table(Branch(0, []), 0)    // the [] is a [Node<String, Int>]
val r: Int ! String = id(Error("x"))
val x: W = n + 1                                       // an Int, then made a W
val a: (Int?)? = first(ints)                           // an Int?, then promoted
```

That makes wrapping harmless: where `val v: X = e` works, so does `val v: X = id(e)`, and so do `(e)` and `{ e }`, with the same value.

### A shared type

One rule decides the type that several things have to share: the elements of an array, the arms of an `if`, the two sides of `??`, the arguments that reach one type parameter `T` of a generic function. The things sharing it are its *parts*.

Candidates for `T` come in three groups, tried in this order:

1. What the parts with a type of their own give.
2. What the expected type gives, when there is one. It's matched against the result, so against `[Int?]` a result of `[T]` gives `Int?`. When the result is only `T`, it gives two: the expected type without its outer option and error-union layers, and then the expected type itself. A result of `T ! E` counts as a `T` there when neither what's expected nor an option in it is an error union, since it fits only when `E` is `Never`.
3. What every part is with nothing expected, and two types made from those. Where a part can't be one of them, that type as an option is offered. Where parts are error unions, the union of their errors is offered, around the success type they share: a part that isn't an error union counts as one with no errors, and a bare `Error(e)` adds its error. The option goes on the success type and the errors outside it.

`T` is the least candidate that every part [accepts](#where-a-type-is-expected), in the first group that has one. It must satisfy `T`'s [bounds](interfaces.md#bounds), and the result must fit what's expected. Least means it fits each of the others that would do, or is one of them without the option that group 3 added: with `n: Int`, `same(n, Error(e))` is an `[Int ! E]` and not an `[Int? ! E]`, though both would do and an `Int ! E` isn't an `Int? ! E`.

```silver
val xs: [Int?] = [n, n]               // group 1's Int would make an [Int], which isn't an [Int?]; group 2 gives Int?
val a: Int? = describe(5)             // group 2: Int, and the result is promoted
val v: Int? = id(None)                // group 2: Int is refused by the None, so Int?
val w: (Int?)? = (None)               // the outer None, as without the parentheses
val q: UInt8? = 1 + 2                 // group 2: UInt8

[small, 1, 2]                         // group 1: UInt8, and the literals take it
[n, Some(n)]                          // group 3: Int?, in either order
[small, Some(1)]                      // group 3: UInt8?
[1, 2.5]                              // group 3: Float, which both can be
[1, 2.5, None]                        // group 3: Float?
[("a", 1), ("b", 2.5)]                // [(String, Float)]
if c => fa() else fb()                // Int ! A | B
if n < 0 => Error("neg") else if n == 0 => None else n     // Int? ! String, whatever order the arms are in

[n, f]                                // error: an Int and a Float
[(1, 2.5), (2.5, 3)]                  // error: no part's type suits both
```

- A part with a type of its own always decides before one without, and a value decides before the type that's expected. So with `describe<T>(x: T): T`, `val a: Int? = describe(n)` passes an `Int` and promotes the result, and `describe(5)` does the same.
- Apart from the option and the merged errors, nothing is made up: `T` is always a type that a part or the expected type gave. Numbers don't widen, so an `Int` and a `Float` share nothing.
- When two candidates would do and neither fits the other, it's an error that says so. The one exception is a number literal between number types, where an integer type comes before `Float` and `Float` before `Float32`, as [for overloads](functions.md#overloading).
- A lambda's body is checked once, when its parameter types are known, and nothing that decides a type looks inside it first. So a lambda without parameter types, or a generic or overloaded function's name, offers no candidate and refuses none: it's checked once `T` is known, and what it returns then has to fit. With `lookup` giving an `Int?`, `val r: Int? = xs.fold(0, (a, x) => lookup(x))` is an error, since the seed makes the accumulator an `Int` before the lambda is looked at; `(a: Int?, x) => lookup(x)` says what it is.
- A part whose type with nothing expected can only come from a lambda's body, as `h2(1, x => x)` does for `h2<T, U>(x: T, f: (T) -> U): (T, U)`, is checked with its lambda for group 3, and the types the lambda was checked with stand. When `T` needs them to be otherwise it's an error that asks for a type to be written, so `eq(h2(1, x => x), (2.5, 2.5))` is one and `eq(h2(1.0, x => x), (2.5, 2.5))` isn't. That way checking takes time in proportion to the program, however deeply lambdas nest. In the groups before, it refuses a type that says nothing of its type parameters and that it doesn't fit once checked: with `first<T>(work: () -> T): T?` and `n: Int`, `first(() => n)` can't be an `Int`, so `first(() => n) == n` compares two `Int?`s.
- Where what's expected is a sum with several members the result could be, each member gives a candidate, and the parts choose. With `type Held = :Box<Int> | :Box<String> | :Box<[Int]>`, `val h: Held = Box([2, 3])` is the `Box<[Int]>`. When more than one would do, the member is chosen as [overloaded functions](functions.md#overloading) taking each would be, so against `:Box<Int> | :Box<UInt8>`, `Box(1)` is the `Box<Int>`.
- A type parameter that a [bound](interfaces.md#bounds) gives, as `T` in `R: Range<T>`, isn't found this way: the conformance of the type chosen for `R` says what it is (see [Inference](generics.md#inference)).
- The order the parts are written in never matters.

### Forms are calls

Each form is typed exactly as a call of the function beside it, so `same(a, b)` for `same<T>(a: T, b: T): [T]` types whenever `[a, b]` does, with the same elements. `number` stands for the built-in number types, `integer` for the integer ones and `signed` for those that can be negative. A parameter marked `!` is *exact*: its argument's type has to be the parameter's type itself, with no promotion, though a literal still adapts.

An operator's row is used when every operand is a built-in number by itself, a literal included. Otherwise the operator calls its [operator function](functions.md#operator-functions), chosen among those in scope by overloading, and the row isn't one of the candidates. So with `opSub(a: V, b: Int8)`, `V(1) - 200` is that function's call alone, and the `200` is reported as out of range for an `Int8`; with `opMul(v: V, k: Float)`, `V(1) * (1 + 2)` passes `3.0`.

| Form | Typed as |
|---|---|
| `[a, b, c]` | `array<T>(a: T, b: T, c: T): [T]` |
| `[k1: v1, k2: v2]` | `dict<K, V>(k1: K, v1: V, k2: K, v2: V): [K: V]` |
| `if c => a else b`, the arms of a `match`, a call and the arms of its `catch`, the `return`s and value of a lambda | `choose<T>(a: T, b: T): T` |
| `(a, b)` | `tuple<A, B>(a: A, b: B): (A, B)` |
| `a..b` | `interval<T: integer>(a: T, b: T): Interval<T>` |
| `(e)`, `{ e }` | `id<T>(x: T): T` |
| `Some(e)`, `Ok(e)` | `some<T>(x: T): T?`, `ok<T, E>(x: T): T ! E` |
| `a + b`, `a - b`, `a * b`, `a / b`, `a % b` | `add<T: number>(a: T, b: T): T` |
| `a +% b`, `a -% b`, `a *% b` | `wrappingAdd<T: integer>(a: T, b: T): T` |
| `a & b`, `a \| b`, `a ^ b` | `and<T: integer>(a: T, b: T): T` |
| `-a`, `~a` | `neg<T: signed>(x: T): T`, `not<T: integer>(x: T): T` |
| `a << n`, `a >> n` | `shl<T: integer, N: integer>(a: T, n: N): T` |
| `a == b`, `a != b` | `eq<T>(a: T, b: T): Bool` |
| `a < b`, `<=`, `>`, `>=` | `lt<T: Ord>(!a: T, !b: T): Bool` |
| `a ~ b` | `concat<T>(a: [T], b: [T]): [T]`, and `(a: String, b: String): String` |
| `a ?? b` | `(!a: T?, b: T): T`, then `(!a: T?, b: T?): T?`, then `(!a: T ! E, b: T): T`, then `(!a: T ! E, b: T?): T?` |

- An `if`, `else if`, `else` chain is one form, whose arms are all the arguments of one `choose`, as a `match`'s are. An `if` written in an arm's braces or parentheses is a form of its own.
- A part that can't finish, because it ends in `return`, `break`, `continue`, `tail`, `fail` or `panic(...)`, isn't an argument, and a block's earlier statements don't count.
- In a lambda whose result is inferred, a `fail e` and an `x?` on an error union each count as a bare `Error`, and an `x?` on an option as a `None`.
- `??` tries its functions in the order written, so `x ?? fail e` is the payload. When none takes the operands, the error says what `b` could have been: with `m: Int?`, `m ?? "x"` is reported as a `String` where an `Int` or an `Int?` is expected, and `fa() ?? fb()` with both `Int ! E` as an `Int ! E` where an `Int` or an `Int?` is.
- `==` and `!=` compare with the type's own equality (its `opEquals`), which is never a candidate beside `eq`. `<` and the other comparisons use the type's conformance to `Ord`.
- `-1` and `-(1)` are literals, read by their value as any literal is; `-n` is `neg`.
- `x!`, `x?` and `x catch { ... }` pass the expected type into `x` with the layer they remove (see [Errors](errors.md#whats-expected-of-the-operand)), and `?.` and `for` have their own rules.
- An exact parameter is why `age < 18` with `age: Int?` is an error and not a comparison with `Some(18)`, and so are `age < (18)` and `n ?? 0` with `n: Int`. `!`, `number`, `integer` and `signed` can't be written in a program.
- `n == None` with `n: Int` types, by the option of group 3, and is always false, so it's an error that says so, with a code of its own: `n` is an `Int`, never `None`. `n != None` is always true and reported the same way, and so is `None == n`. Only a bare `None` on one side does this.

How a generic function's type parameters are found from this is under [Inference](generics.md#inference), how functions of one name are chosen between under [Overloading](functions.md#overloading), and what an expression does before a `.` under [Method-call syntax](functions.md#method-call-syntax).

## Equality and ordering

`==` and `!=` work on any two values of one type. Options, arrays, tuples and declared types are compared structurally. Two `Ref`s are equal when they're the same cell (see [Shared references](refs.md)), two handles of a [native type](native.md#native-types) when they're the same address, and function values are compared as described below.

A type's equality belongs to the type. Its own module can replace the structural one by writing an `opEquals`, with an `opHash` to match, and the printed form by writing an `opString` (see [operator functions](functions.md#operator-functions)). A function in another module can't change what `==` means for it, and generic code comparing a value uses the same equality as everyone else. A comparison with another meaning, such as "equal ignoring case", is an ordinary function, passed where it's needed.

### Function values

Function values are comparable. Two are equal when they come from the same place in the source and hold equal values:

- A `def`, a constructor or a native function used as a value is equal to itself. A generic one is equal to itself with the same type arguments.
- A value made by a lambda or a nested `def` is equal to another made by that same lambda, when everything the two captured is equal.

```silver
def increment(x: Int): Int => x + 1
def adder(n: Int): (Int) -> Int => x => x + n

val f = adder(1)
f == f                              // true
adder(1) == adder(1)                // true: the same lambda, equal captures
adder(1) == adder(2)                // false
increment == increment              // true
increment == (x => increment(x))    // false
```

Two lambdas with the same text are different functions, and a lambda that calls a function isn't that function. So a lambda written in a comparison can't be equal to the other side, and it's an error there: as an operand of `==` or `!=`, or as part of a value an operand builds with a constructor, a tuple, an array, `Some`, `Ok` or `Error`.

```silver
button == Button("OK", () => save())     // error: this lambda is equal to nothing else
```

### Ordering

A type is ordered when it conforms to `Ord`, which asks for one function:

```silver
type Ordering = Less | Equal | Greater

interface Ord {
    def compare(a: Self, b: Self): Ordering
}
```

`<`, `<=`, `>` and `>=` work on two values of one ordered type, and mean what `compare` says: `a < b` is `compare(a, b) == Less`, and `a <= b` is `compare(a, b) != Greater`. `compare` is an ordinary function, called by name wherever the three-way answer is wanted.

```silver
type Card(rank: Int, suit: Suit)

def compare(a: Card, b: Card): Ordering => compare((a.rank, a.suit), (b.rank, b.suit))
conform Card: Ord

Card(3, Club) < Card(5, Club)        // true
compare(Card(3, Club), Card(3, Club)) // Equal

def smaller<T: Ord>(a: T, b: T): T => if a < b => a else b
```

These types are ordered already:

| Type | Order |
| --- | --- |
| The integer types | By value |
| `Float`, `Float32` | By value, with `-0.0` and `0.0` equal and NaN after every other value |
| `Char`, `String` | By code point, a string being compared a character at a time, with a prefix before what it's a prefix of |
| `Bool` | `false` before `true` |
| A tuple, when each element is ordered | Element by element, the first difference deciding |
| `[T]`, when `T` is ordered | Element by element, with a prefix before what it's a prefix of |
| `T?`, when `T` is ordered | `None` before every `Some` |

- Function values, `Ref`s, [native types](native.md#native-types), maps and error unions aren't ordered.
- Both sides are one type, as for `==`: an `Int8` isn't compared with an `Int`. A literal written as `Some(...)`, a tuple or an array takes its type from the other side, so with `x: UInt8?`, `x < Some(2)` compares two `UInt8?`s.
- A value isn't wrapped to meet an option, as it is for `==`. With `age: Int?`, `age < 18` is an error: `None` is before every `Some`, so it would be true for a missing age without saying so. `age < Some(18)` says it, and `age ?? 0 < 18` chooses what a missing one counts as.
- `<` on two `Float`s or two `Float32`s written outside generic code is the machine's comparison, which is false whenever either is NaN. `compare` on them, and `<` on a type parameter that turns out to be a `Float` or a `Float32`, use the total order above, so the two differ only when a NaN is involved.
- `Ord` is an [interface](interfaces.md) like any other, so a module can order a type it didn't declare, and there is one order for a type in the whole program.

### An order from the type's shape

Nothing is ordered without a conformance. A type whose order is the order it's written in asks for it with `derivedCompare`:

```silver
type Rank = Two | Three | Four | Jack | Queen | King | Ace

def compare(a: Rank, b: Rank): Ordering => derivedCompare(a, b)
conform Rank: Ord

Jack < Ace        // true
```

- A sum's members are ordered as they're declared, and two values of one member by its fields. A product is ordered by its fields, the first difference deciding.
- Every field, and every member that's a type of its own, has to be ordered, or the call is an error that names the one that isn't.
- It takes two values of a declared type. A tuple, an array or an option is ordered already, and anything else has no members or fields to go by.
- It's called like a function, so a `compare` can use it for part of its answer and decide the rest itself.

### Smallest and largest

`min(a, b)`, `max(a, b)` and `clamp(x, low, high)` take two or three values of one ordered type, and the prelude has them, so `min("pear", "apple")` is `"apple"` and `x.clamp(0, 10)` keeps `x` between 0 and 10.

```silver
min(3, 7)               // 3
max(Jack, Ace)          // Ace
clamp(15, 0, 10)        // 10
```

- Of two values that compare `Equal`, `min` and `max` give the first, as [`min(range)` and `max(range)`](../stdlib/range.md#ordering) do.
- `clamp` is `low` when `x` is before it, `high` when `x` is after it, and `x` otherwise. A `high` before `low` is a mistake in the program, and panics with `clamp's low is after its high`.
- On two `Float`s or two `Float32`s, written outside generic code, they follow IEEE 754's `minimum` and `maximum`: NaN if either is NaN, and `-0.0` before `0.0`, so `min(nan, 1.0)` and `max(nan, 1.0)` are both NaN. A NaN usually means something already went wrong, and passing it on shows that. `clamp` of NaN is NaN, and a NaN bound panics as a `high` before `low` does. The check of the bounds treats the two zeros as equal (it is `compare`'s order, and `<` on floats), so `clamp(x, 0.0, -0.0)` doesn't panic. Where the floats are a type parameter, as in `min(range)`, they use the total order above, as `<` does.

### Ordering and equality

`==` never calls `compare`: [equality belongs to the type](#equality-and-ordering), and ordering is a conformance. The two should agree, so that `compare(a, b) == Equal` exactly when `a == b`, and nothing checks that they do. `derivedCompare` agrees with structural equality. The one built-in exception is NaN, which `compare` puts equal to itself and `==` doesn't.

## Printing

`print` and `write` take a value of any type, as `print<T>(value: T)`. `print` ends the line and `write` doesn't, and `print()` alone writes an empty line. `String(x)` and string holes format a value in the same way. Every type prints, so generic code prints a value of a type parameter with no bound, and `print` and `write` are function values like any other generic function: `val log: (String) -> Unit = print` makes `log` print a line, where the function type it is expected to be chooses the overload.

| Value | Printed form |
| --- | --- |
| `()` | `()` |
| `"text"` | `text` |
| `1.0`, `0.1 + 0.2`, `1e300` | `1.0`, `0.30000000000000004`, `1e300`: see [Numbers](numbers.md#printing-floats) |
| `Some(1)`, `None` | `Some(1)`, `None` |
| `Ok(1)`, `Error(Empty)` | `Ok(1)`, `Error(Empty)` |
| `[1, 2]`, `["a"]` | `[1, 2]`, `[a]` |
| `(1, "a")` | `(1, a)` |
| a product or member `Point(1, 2)` | `Point(1, 2)` |
| a marker | its name |
| a function value | its name: `increment`, `Point` |
| a handle of a [native type](native.md#native-types) | its type and address: `File(0x1f4a3c02340)` |

A function value prints as the function it comes from, without anything it captured, so `adder(1)` and `adder(2)` print alike:

- A `def`, a constructor or a native function prints its name. An overloaded one prints the same name for each overload.
- A generic instance adds its type arguments, written as they would be in source: `identity<Int>`, `wrap<[String]>`.
- A nested `def` prints its name, and a lambda prints `lambda`.
- A function from another module prints without the module's name, as its types' values do.

## Open questions

- Whether an expected sum offers its number members to an operator's row. With `type M = :Int8 | :Float`, `val a: M = 1` is the `Int8`, but `val c: M = 1 / 2` is an error, since the row's `T: number` is offered the sum whole and isn't a number; it's written `M(1 / 2)` today.

- Whether integers widen implicitly where a type is expected, as `Int8` to `Int` or `UInt8` to `Int16`. These would pass the rule for implicit conversions. `Int` and `UInt` wouldn't convert in either direction, and neither would `Int` to `Float`, which is inexact for large values.
- What branches that are all bare errors share. `if c => Error(Bad) else Error(Worse)` is an error with nothing expected, also as the result of a lambda, since `Error(Worse)` isn't an `Error(Bad)`. Two `fail`s or `return`s in a lambda, as in `{ if c { fail Bad }; fail Worse }`, give the errors `Bad | Worse`, as they do beside a value.
- Whether a bare `Error(e)` is typed as a call, as `Ok(e)` is. `Ok(1)` types where an `(Int ! String)?` is expected, being matched against it through the option, and `Error("x")` doesn't, since it looks for an error union directly. So `if t => Ok(1) else Error("x")` is an error there, where `if t => 1 else Error("x")` works.

## Current implementation

- [A type of its own](#a-type-of-its-own), where a type is expected and the shared type are built as described, for calls of generic functions and for every form, the operators included. `x?.f()` has a type of its own whatever `x` is.
- An operator's own errors are kept where the shared type's report would say less: operands that share no type are "`+` can't combine `Int` and `Float`" at the operator, a number its row doesn't take is reported at that operand, and `<` beside an option says why it doesn't wrap the other side.
- A lambda that writes every parameter's type has a type of its own when its result is written or its body has one, so it isn't asked what it could be where a generic function's type parameters are found or functions of one name are chosen between.
- A lambda's result that doesn't fit a type parameter its parameters take is `AG0163`, unless a value with a type of its own gave the type parameter, in which case `fold(xs, n, (a, x) => "s")` is the usual mismatch inside the body. The error asks for a written type only where the rest of the call would take what the lambda returns, as for `lookup`; `fold(xs, 0, (a, x) => "s")` says only that `String` doesn't fit the `Int` found from the rest of the call, naming the type expected of the call too where that took part.
- An overloaded function's call is checked as one without a type of its own whenever any of the functions taking as many arguments has a result that names a type parameter, whichever is chosen. One chosen with a type of its own is then accepted as that, so what compiles is the same, but a clash with another part is reported at the call rather than at the form naming both: with `ov(x: Int): Int` beside `ov<T>(xs: [T]): T`, `[ov(1), "a"]` is "Type `Int` is not assignable to type `String`" at `ov(1)`.
- Two candidates that would do where neither is less than the other are a type mismatch (`AG0053`) naming both, at the call or the form, but no program has been found that reaches it: `[1]` where `:[Int8] | :[Int16]` is expected is reported as `[Int]` not fitting the sum. When no candidate does, the error is at the part that refuses the one most parts accept: what's expected first, then what a part with a type of its own gives. When they accept two of one kind alike and neither fits the other, it's at the call or the form, naming both.
- A constructor of a member that a sum owns, as `Circle(1.0)` with `type Shape = Circle(radius: Float) | Nothing`, takes its type from where it goes among the parts of a form or the arguments of a generic function: it builds the member where that's expected and the sum otherwise, so `[Circle(1.0)]` is a `[Circle]` where one is expected and a `[Shape]` with nothing expected. Where functions of one name are chosen between it has a type of its own, the sum.
- A tuple is ordered up to eight elements. `lang` writes the conformance once for each length, since no one declaration covers them all.
- `compare` on an integer is written once for each integer type, since a bound can't ask for an integer yet, so an error about a call of it lists them all.
- `derivedCompare` can only be called. It isn't a function value, so `val f = derivedCompare` is an error.
- `Ord`, `Ordering` and its members, `compare` and `derivedCompare` are declared in `lang.ord`, which `lang` forwards, and the compiler finds them there by name.
- `min`, `max` and `clamp` are in `lang.ord`, generic over `Ord` and calling `compare`. The `Float` and `Float32` overloads of `min` and `max` are intrinsics of their own, `llvm.minimum` and `llvm.maximum` compiled and the same rule written in D in the interpreter; their `clamp` checks for a NaN bound first. A call with a float and a literal, as `min(x, 1.0)`, takes the float overload, and `min(range)` in `std.range` is another function of the same name, chosen by its one argument.
