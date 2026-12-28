# User types

`type` declares a nominal type in one of three shapes. `alias` gives an existing type a second name.

```silver
type Unknown                                      // marker
type Point(x: Int, y: Int)                        // product
type Shape = Circle(radius: Float) | Square(side: Float) | Nothing   // sum
alias Meters = Float
```

`type` always introduces a new type. `alias` never does. A `type` may refer to itself, as in `type Tree(value: Int, children: [Tree])` or `type List(head: Int, rest: List?)`, as long as a value can be built: `type A(a: A)` is an error, because nothing could end it. An `alias` can't refer to itself.

An alias can name any type and is interchangeable with it everywhere, including in `match` patterns and the members of a sum. An alias of a product or marker constructs it, so `IntBox(1)` after `alias IntBox = Box<Int>` builds a `Box<Int>`, and an alias of a numeric type or `String` converts to it, so `Meters(1)` means `Float(1)`. An alias of any other type isn't a value. Aliases are declared at the top level, and can be `private`.

## Products

A product is constructed by calling its name, and its fields are read with `.`:

```silver
val p = Point(1, 2)
val x = p.x
```

A declaration with an empty field list, `type T()`, is an error: write `type T`.

A constructor can be used as a function value, and its return type is the product itself even when a sum owns it. Products are compared and printed structurally: `Point(1, 2)`.

### Copying with changes

`value with (field = new)` is a copy with fields replaced. It means `{ mutable val t = value; t.field = new; t }`.

```silver
val moved = point with (x = 3)
val adjusted = line with (start.x = 9, end.y = 1)
val chained = point with (x = 1) with (y = 2)
```

The result has the original's type. Each value is checked against its field, so literals adapt and options promote. There must be at least one update, and two updates can't overlap. `with` can't be used on tuples or on a sum value.

### Checking a condition

A type's fields are all public, so a product by itself promises nothing about them. A condition on the fields is checked by an ordinary function that builds the value and returns an [error](errors.md) when it doesn't hold:

```silver
type OutOfRange(value: Int)
type Percent(value: Int)

def percent(value: Int): Percent ! OutOfRange =>
    if 0 <= value && value <= 100 => Percent(value) else Error(OutOfRange(value))

val volume = percent(number)?                    // pass the error on
val capped = percent(number) ?? Percent(100)     // or choose a value
val half = percent(50)!                          // or say it can't fail
```

Nothing yet stops other code from writing `Percent(150)` or assigning `p.value`. Keeping construction to the type's own module, with the fields still readable, is an [open question](#open-questions).

## Sums

Every member of a sum is a type.

- `Name(fields)` declares a product right there.
- A bare `Name` declares a marker.
- `Name(values)` declares a marker that gives a sum's [shared fields](#shared-fields) their values.
- `:Type` refers to a type that already exists: one declared elsewhere in this module, an imported one such as `:geometry.Point`, or any other type, such as `:Int?` or `:[String]`.

```silver
type Color = Red | Green | Blue
type Point = :Point2D | :Point3D                 // over existing types
type Reading = :Int | :geometry.Point | Missing  // Missing is declared here
```

So a sum's declaration says on its own which members it owns. Declaring or removing a type elsewhere in the module, or adding one to an imported module, never changes what a member means.

A bare name declares, so it's an error if the module already declares that name, and a member that isn't a plain name, such as `Int` or `geometry.Point` without the `:`, is an error too. A marker a sum declares is the module's own, so like any declaration it takes precedence over an import of the same name.

A sum is nominal. Two sums with the same members are different types.

A member can't be `Never` or the sum itself, and can't be listed twice. Different instances of one generic are different members: `type Held = :Box<Int> | :Box<String>` is allowed. A bare name can only declare a marker in one sum of a module. To share a marker between sums, declare it on its own with `type Name` and write `:Name` in each.

A sum's name isn't a value, so only its members can be constructed.

### Owned and referenced members

A member is *owned* if the sum declares it (inline fields or a bare marker name), and *referenced* if it is written with `:`.

A constructor of an owned member has the sum's type, and a constructor of a referenced member has its own type:

```silver
val s = Circle(1.0)       // Shape
val cs = [Red, Green]     // [Color]
val p = Point2D(1, 2)     // Point2D
```

Where a type is expected, a constructor checked against its member type produces the member, and checked against the sum it promotes:

```silver
val c: Circle = Circle(1.0)
```

Common types: a member and its sum join to the sum. Otherwise a sum is never invented, so `if c => Point2D(1, 2) else Point3D(1, 2, 3)` needs an annotation.

### Promotion into a sum

Promotion into a sum takes a member to the sum, and then on through any option or error-union layers around it, as other promotions do. Under an error union that lists the member as an error, it isn't promoted, and has to be written as `Ok(...)` or `Error(...)` (see [Errors](errors.md#values)). A number literal adapts to one of the sum's number members, the one that overloaded functions taking each would be chosen by, as it's [an integer first](numbers.md#literals) and fits by its value. A `1` against `Int8 | String` adapts to `Int8`, against `Int8 | Float` to `Int8`, against `Int8 | Int` to `Int`, and against `Float32 | Float` to `Float`; a `300` against `Int8 | Float` is the `Float`. Against `Int8 | Int16` it's an error, since neither is the default, and against `Int? | String` it's also an error that says to write `Some(1)`, since only a member is promoted into its sum.

A [list of errors](errors.md#a-list-of-errors), which is what a `catch` that names its error [holds](errors.md#handling-it-catch), promotes as a member does when each error in it is a member of the sum:

```silver
type Input = :Bad | :Worse

def load(n: Int): Int ! Bad | Worse => ...
def explain(e: Input): String => ...

load(0) catch { e => explain(e) }       // e is a Bad | Worse, which becomes an Input
```

It goes one level deep: an error that's a member of a member doesn't count. And it's the value that's promoted, so a `(Bad | Worse)?` isn't an `Input?`, as a `Circle?` isn't a `Shape?`.

### Shared fields

A sum can state fields that every member provides, written after its name. A marker of such a sum gives a value for each, in the fields' order, which makes a sum of markers an enum whose members carry data, and a product member provides them by having them:

```silver
type Planet(mass: Float, radius: Float) =
    Mercury(3.3e23, 2.44e6) | Earth(5.97e24, 6.37e6)

type Suit(letter: String)    = Clubs("C") | Diamonds("D") | Hearts("H") | Spades("S")
type KeyboardKey(code: CInt) = KeyRight(262) | KeyLeft(263) | KeyDown(264)

val p: Planet = Earth
p.mass                 // 5.97e24
Mercury.radius         // 2.44e6
KeyRight.code          // 262
```

A shared field is read with `.` from a value of the sum, whichever member it is, and from a value of a marker's own type, as `val e: Earth = Earth` then `e.mass`.

#### Markers

- Each value is a constant of its field's type, checked as a [top-level constant](bindings.md#top-level-constants)'s initializer is, so it can name constants, read another marker's shared field, as `Mid(Low.n + 1)`, and use operators, and a literal adapts to the field. A shared field can have any type a constant can.
- Every marker gives every shared field. There are no defaults, and values are given by position.
- The member is still a marker. It's constructed and matched by its bare name, and two values of it are equal. Equality and printing are a sum's: by member, and `Earth` prints as `Earth`. Two markers can give the same values.
- The values belong to the member, not to a value of it, so nothing assigns a shared field, and `with` doesn't change one.
- A shared field of a marker, as `Mercury.radius`, can be used in a constant.

#### Product members

A product member, declared inline or referenced with `:`, provides the shared fields with its own fields of those names and types:

```silver
type Asteroid(mass: Float, radius: Float, composition: String)
val ceres: Asteroid = Asteroid(9.4e20, 4.7e5, "rock")

type Planet(mass: Float, radius: Float) =
    Earth(5.97e24, 6.37e6) | Mars(6.42e23, 3.39e6) | :Asteroid
    | Comet(tail: Float, radius: Float, mass: Float)
    | Ceres(ceres.mass, ceres.radius)

def density(p: Planet): Float => p.mass / volume(p.radius)

density(Earth)                               // the marker's values
density(Asteroid(9.4e20, 4.7e5, "rock"))     // the value's own fields
```

- The sum's field list never adds a field to a member: it only checks that each product member has them. An inline product member declares them itself, in any order and beside fields of its own.
- A member's own field is the shared field's type exactly, with no promotion between them: a `Float32` or a `Float?` field doesn't provide a `Float`.
- A member's other fields are reached by matching it, as in any sum.
- A shared field can't be assigned through a value of the sum, even when the member is a product whose own field it is. On a value of the member's own type it's an ordinary field, assigned as any field is.
- One product can be a member of several sums with shared fields, providing each its own.
- A generic product's instance is a member like any product, as `:Rock<Float>` with `type Rock<T>(mass: T, radius: Float)`.

#### Rules

A member's parentheses hold values when what's first in them isn't a name followed by a colon, and `name: Type` declarations in a product member otherwise. In a sum with shared fields, `Name()` gives no values.

A sum with shared fields has at least one, and their names differ. Every member is a marker written with its values or a product with the fields; anything else is an error where the sum is declared: a bare marker, a marker type referenced with `:`, another sum, and a member that isn't a declared product, as `:Int?` or `:(Float, Float)`. Values on a marker of a sum with no shared fields are an error too. It can't be generic yet, and a shared field can't hold its own sum or one of its members yet, as `type Step(next: Step?) = Last(None) | First(Some(Last))`.

### Using sum values

A sum value has no fields of its own: only a sum with [shared fields](#shared-fields) has fields to read, and none can be assigned. A `mutable val` holding a sum value can be rebound. Sums compare and print structurally.

## match

`match` is an expression. Each arm is `Pattern => Expression`, with arms separated by newlines, and the first arm whose pattern matches runs. An arm can be a jump: `_ => return None`.

```silver
val area = match shape {
    Circle(radius) => 3.14 * radius * radius
    Square(side) => side * side
    Nothing => 0.0
}
```

The patterns are:

| Pattern | Matches |
| --- | --- |
| `Member(p, q)` | a member, with nested positional patterns |
| `Member`, `Type` | a member, or any value of the type, whatever it holds |
| `name: Type` | a member by type, bound to `name` |
| `name` | anything, bound to `name` |
| `_` | anything |
| a literal | that value |
| `Some(p)`, `None` | options |
| `Ok(p)`, `Error(p)` | error unions; see [Errors](errors.md#match) |
| `(p, q)` | a tuple, with nested patterns |
| `p \| q` | what either alternative matches |

A match must be exhaustive, and the error names what's missing, including through nested patterns and tuples. `Bool` is exhausted by `true` and `false`, while integer and string literals need a `_`. An unreachable arm is an error.

Bindings are immutable and in scope only in their arm.

A type's name alone matches any value of that type, so `Circle` is `Circle(_)` and `Int` is `_: Int`, for an arm that needs nothing from the value. `Some`, `Ok` and `Error` work the same way. The type can be a member of the value's type or the whole of it: `Shape` on a `Shape`, `Int` on an `Int`, and `Box` or `Box<Int>` on a `Box<Int>` match every value, so `f(1) catch { Odd => 0 }` handles the only error of an `f` that returns an `Int ! Odd`.

```silver
val round = match shape {
    Circle => true
    Square | Nothing => false
}
```

### Patterns on an option

On a `T?`, a pattern for a `T` is read as if it were written inside `Some`, as `==` takes a `T` beside a `T?`. That holds for a literal, a member or constructor pattern, and a binding with a type, alone or as alternatives, and at any depth of a pattern:

```silver
def describe(up: Trace?): String => match up {
    Damaged | Vertical => "open"       // Some(Damaged | Vertical)
    Wire(n) => "a wire of {n}"         // Some(Wire(n))
    t: Trace => "closed: {t}"          // Some(t)
    None => "nothing there"
}

if count is 0 { ... }                  // count: Int?, as `count is Some(0)`
```

Such a pattern covers what it would inside `Some`, so the match above still needs its `None` arm, and `Some(Damaged)` after an arm for `Damaged` is an unreachable arm. The name of the type it holds is `Some(_)`: `up is Trace` is whether there's a value. Through an option of an option the pattern is inside both `Some`s.

A name without a type and `_` match the whole option, as they do any value, and a tuple pattern isn't read inside `Some`. Only an option does this: a member of a sum that is itself a member of another is matched through the outer sum's own member, and a success value through `Ok`.

### Alternatives

`p | q` matches a value that any of its alternatives matches, trying them left to right, so one arm can serve several patterns:

```silver
def parseSuit(text: String): Suit? => match text {
    "h" | "♥" => Heart
    "d" | "♦" => Diamond
    "s" | "♠" => Spade
    "c" | "♣" => Club
    _ => None
}
```

Alternatives can be written wherever a pattern can, and `|` binds loosest: in `Some(1 | 2)` they're inside the `Some`, and `(Heart | Diamond, _)` is a tuple whose first element is either. A line can end or begin with `|`, so a long list wraps. After a type, a `|` belongs to the type, as in `r: Int ! NotFound | Denied`.

An alternative binds no names, and using one is an error: write `_` for a part that isn't needed, as in `Circle(_) | Square(_)` or `_: Int | _: Float`. A name the arm needs is bound outside the alternatives, as `Some(n)` isn't in `(Some(n), Heart | Diamond)`, or read from the value, which a sum's [shared fields](#shared-fields) allow for every member.

Alternatives count towards a match being exhaustive, so `Heart | Diamond` and `Spade | Club` cover a `Suit` in two arms. An alternative that can never match, because earlier arms or earlier alternatives cover it, is an error like an unreachable arm, reported at that alternative: `1 | 1`, `_ | 1`, or `Heart | Spade` after an arm for `Heart`.

A member pattern of a [generic](generics.md) type can write its type arguments, as construction does, and then matches only that instance. Without them it takes the instance from the value, as `Box(v)` on a `Box<Int>` binds an `Int`. Written ones are how a sum over two instances of one type is taken apart:

```silver
type Held = :Box<Int> | :Box<String>

val text = match held {
    Box<Int>(n) => String(n)
    Box<String>(s) => s
}
```

An instance the value can't be is an error, as `Box<String>(s)` on a `Box<Int>` is. So is a pattern without type arguments on a value that can be more than one instance, as `Box(n)` on a `Held` is, nested or not: write which, as in `Box<Int>(n)`, or use an alias of it. An alias of an instance is used without type arguments, as `IntBox(n)`, and `Some`, `None`, `Ok` and `Error` take none either: the value's type gives them.

A pattern compares by structure: a member pattern looks at the value's fields, and never calls the type's `opEquals`. So for a type whose `opEquals` treats `Fraction(1, 2)` and `Fraction(2, 4)` as equal, `f == Fraction(1, 2)` can be true where the pattern `Fraction(1, 2)` doesn't match `f`. To branch on the type's own equality, compare with `==`.

## is

`value is Pattern` is a `Bool`: whether the value matches the pattern. It takes any pattern a `match` arm does, and needn't be exhaustive.

```silver
val sign = kind is Plus | Minus
val missing = found is None
if shape is Circle { print("round") }
```

It binds as tightly as `==`, and like `==` it doesn't chain. What follows `is` is the pattern, as far as a pattern runs: it ends at what can't continue one, such as `&&`, `||`, `=>`, `{`, `)`, `,` or `]`, so a `|` after `is` separates alternatives, and `a | b is P` tests `a | b`. A prefix `!` binds tighter, so `!shape is Circle` is `(!shape) is Circle`, an error unless `shape` is a `Bool`, which says to write `!(shape is Circle)`. A pattern has no grouping parentheses: `(` starts a tuple pattern, so `o is (Some(1) | Some(2))` is an error, and `o is Some(1) | Some(2)` is how it's written. `is` can't be used in a [top-level constant](bindings.md#top-level-constants).

In the condition of an `if` or a `while`, the pattern can bind names. They are in scope in the rest of the condition and in the branch or body, and not in an `else`:

```silver
val r = if shape is Circle(radius) => radius else 0.0

if value is n: Int {
    print(n + 1)
}

while pending(queue) is Some(job) {
    run(job)
}
```

Conditions joined by `&&` run left to right and stop at the first that fails, so each can use the names bound before it:

```silver
if shape is Circle(radius) && radius > 1.0 {
    print("a big circle of {radius}")
}

if token is Word(text) && lookup(text) is Some(entry) && entry.arity == 2 {
    apply(entry)
}
```

Names pass only through `&&`. An `is` that binds a name is allowed only as an operand of the `&&` chain at the top of an `if` or `while` condition, `else if` included; parentheses around part of the chain don't change that. Anywhere else it is an error, because it could be skipped or its names would have nowhere to go: under `||` or `!`, in an argument, as an operand of another operator, in a lambda's body, in the value of an `if val` or `while val`, and outside a condition. Write `_` for the parts instead, or use a `match`:

```silver
val big = shape is Circle(r) && r > 1.0       // error: `r` is bound outside a condition
if !(shape is Circle(r)) { ... }              // error: `r` is bound under `!`
if check(opt is Some(x)) && x > 0 { ... }     // error: `x` is bound in an argument
if val y = Some(opt is Some(x)) { ... }       // error: the value of an `if val` isn't a condition
if !(shape is Circle) { ... }                 // fine
if shape is Circle || shape is Square { ... } // fine, and so is `shape is Circle | Square`
```

An `if` or `while` inside any of those has a condition of its own, so `if val y = (if opt is Some(x) => lookup(x) else None) { ... }` is fine, with `x` in scope in the inner `if`'s true branch.

A pattern that can't fail, as in `shape is _`, `shape is s` or `shape is Circle | Square`, is an error, like an unreachable arm: there is nothing to test. So is the name of the value's own type, as in `n is Int` for an `Int` or `e is Earth` for an `Earth`, though `o is Some(Int)` for an `Int?` tests whether there's a value. That holds when the pattern binds names in a chain too: `if pair is (a, b) && a < b` is an error, and `val (a, b) = pair` before the `if`, a field, or a `match` names the parts. A pattern the value can never match is an error too.

On an option, [a pattern for what it holds](#patterns-on-an-option) tests for a value as well, so `found is Circle` is `found is Some(Circle)`.

An option or error union is more often unwrapped with [`if val`](control-flow.md#if), which binds the present value without naming `Some` or `Ok`.

## Open questions

- Guards on match arms. A guard will apply to its whole arm, every alternative included; whether a guard that fails after one alternative matched goes on to try the next is part of this question.
- Names bound in alternatives, allowed when every alternative binds the same names at the same types, as in `Circle(r) | Sphere(r) => r`
- A spelling for "isn't", such as `shape is not Circle`, in place of `!(shape is Circle)`. Kotlin's `!is` isn't open to Silver: `x !is P` parses as `(x!) is P`, since a postfix `!` asserts an option.
- Narrowing the tested value itself, so that after `if shape is Circle` the branch can read `shape.radius` with no second name. It would apply to an immutable name. It isn't free: narrowing that changes the name's type changes what it means elsewhere in the branch, so with `def f(s: Shape)` and `def f(c: Circle)`, `f(shape)` there would call the second once `shape` is narrowed, and `val t = shape` would make a `Circle`.
- Whether `if val name = option` takes `&&` conditions after it, as `is` does
- The rest of [the shared fields proposal](../proposals/shared-fields.md): what an enum has beyond data, the way back from a value to a member, crossing to C, flags, and a member backed by a whole value
- Named constants as patterns, as in `match p { origin => ... }`, and whether one compares with `==`, since it's a whole value rather than a structure
- Named patterns, alongside named arguments
- A one-member sum over an existing type, such as `type Id = :Int`, is a nominal wrapper with implicit injection. It may be rejected if it proves a footgun.
- Construction that's private to a type's module, with its fields still readable and matchable everywhere, so a function such as `percent` above is the only way to a value. `with` and assignment would be the module's too. See [Modules](modules.md#open-questions) for hiding the fields as well.

## Current implementation

[`is`](#is) is built as described, in `if`, `else if` and `while` conditions and as a `Bool` anywhere else, and `if val` takes only a name. A name bound where it isn't allowed is `AG0052`, reported at the name; a pattern that can't fail is `AG0106`, which suggests the `val` for one a `val` takes when it binds names; `!value is P` on a value that isn't a `Bool` is one `AG0053` that says where the `!` applies; `is` in a top-level constant is `AG0059`; and `if val x = a && b` is a syntax error that points at `is`. A type's name alone is a pattern, as designed: the parser reads a bare `Some`, `Ok` or `Error` as `Some(_)` and so on, and sema takes any other bare name as `_: Type`.

[A pattern for what an option holds](#patterns-on-an-option) is built as described: sema records how many options such a pattern is read inside, and lowering tests each for a value before the rest of the pattern, so neither backend has anything of its own for it. A pattern that fits neither the option nor what it holds is reported against what it holds, as ``AG0067: `Trace` can't be a `Left` `` for a `Trace?`.

[Alternatives](#alternatives) in patterns are built, in `match` and `is`, as described. A name in an alternative is `AG0105`, and a redundant alternative is `AG0073` at that alternative, or once at the arm when all of its alternatives are covered. The rest matches this description. A marker stays a tag and holds none of its values: sema evaluates each marker's values once, and a read of a shared field on a value of the sum calls one function per sum and field that chooses by member, giving a marker's value built as a [constant](bindings.md#current-implementation)'s use is, or reading a product member's own field. Neither backend has anything of its own for it.
