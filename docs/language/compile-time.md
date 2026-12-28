# Compile-time evaluation

Some values are worked out while the program is compiled. The compiler runs the same code the program would, under the same rules, and keeps the result.

```silver
def sieve(below: Int): [Int] {
    mutable val primes: [Int] = []
    for n in 2..below {
        if !primes.any(p => n % p == 0) {
            primes ~= [n]
        }
    }
    primes
}

val primes: [Int] = sieve(100)
val keywords: [String: Int] = ["def": 1, "val": 2]
val widest: Int = primes[length(primes) - 1]
```

A program that uses `primes` never runs `sieve`: the array is part of the compiled program.

## Where it happens

A value is worked out at compile time where the language needs one then:

- the initializer of a [top-level constant](bindings.md#top-level-constants);
- the values a marker gives its sum's [shared fields](user-types.md#shared-fields).

Nowhere else. A function's body runs when the program does, so `val y: UInt8 = 200 + 100` inside a function compiles and panics when it runs, while the same line at the top level is a compile error. Every constant of every module the program loads is evaluated, used or not.

## What can run

Anything that could run in the program: any expression, and a call of any function, with nothing written on the function to allow it. That includes generic functions, lambdas, loops, `mutable val`s, `match`, `is`, operator functions, and a [`Ref`](refs.md) made and used along the way.

```silver
type Point(x: Int, y: Int)

val origin: Point = Point(0, 0)
val atOrigin: Bool = origin == Point(0, 0)
val label: String = "from {origin}"
val small: Int = if widest > 50 => 1 else 2
```

A function can't ask whether it's being run at compile time, and behaves the same either way.

## What can't

The result has to depend only on the program's source, so evaluation can't reach outside it. Reaching one of these is a compile error:

- reading or writing: `print`, `read`, a file, the environment, the clock;
- `exit`;
- a [native function](native.md), other than the C library's mathematical functions, such as `sin` and `pow`, which give an answer that depends only on their arguments.

```silver
val home: String = environment("HOME") ?? "."     // error: `environment` can't run at compile time
```

The error is reported at the constant, with the calls that led from it to what couldn't run.

## The same value the program would get

Evaluation follows the rules of the system the program is compiled for, not the one the compiler runs on. An `Int` has that system's range, and [`CLong`](../stdlib/c.md) its width. Arithmetic overflows, an index is checked and a `Float` rounds exactly as they would in the running program.

## Failures

What would panic in the program is a compile error at the constant, with the panic's message and the calls that led to it:

```silver
def pick(xs: [Int], i: Int): Int => xs[i]

val fourth: Int = pick([1, 2, 3], 3)
```

```
example.ag(3,19): Error AG0061: Index is out of range
    in `pick` at example.ag(1,40)
```

A constant is a value, so a call in one that [can fail](errors.md) says what happens to its error as any other does: `??` or `catch` gives a value in its place, and `!` on a call that fails at compile time is the panic it is at run time. `?` has no function to leave.

Evaluation that runs too long, or whose calls go too deep, is also an error at the constant. The limits are generous, and count what the evaluation does rather than time, so the same program compiles or doesn't on every machine.

## Cycles

Constants and functions can refer to each other in any order. A constant whose value is needed while that same value is being worked out is a cycle, and an error that lists the way round:

```silver
val a: Int = next(1)
def next(n: Int): Int => n + a        // error: `a` needs its own value
```

Only what the evaluation reaches counts, as at run time. `val on: Bool = false && on` is `false`, since `&&` never looks at its right side, and a function that names a constant in a branch not taken doesn't need it.

## What a constant can be

A constant's type can be any type whose values can't change and don't belong to the running program:

- `Bool`, the number types, `Char`, `String` and `Unit`;
- a product, a marker, a sum, a tuple and an option;
- an array and a dictionary;
- an instance of a generic type, and a [native type with fields](native.md);

when every type inside it can be a constant's too. A type that is or holds a function, a `Ref` or a native type with no fields can't be a constant's.

## One value

A constant is one value, built once. Every use is that value, and using it costs what using a local would: nothing is built again.

It's still a value like any other. Copying it into a `mutable val` and changing the copy leaves the constant alone:

```silver
mutable val mine = primes
mine[0] = 1
mine ~= [101]
print(primes[0])      // 2
```

The first write to such a copy copies the array, as a write to any array something else holds does.

## Open questions

- A form that evaluates an expression at compile time inside a function's body.
- A constant that is or holds a function.
- Raising the limits, for a program that needs more: a setting for the project, or something written at the constant.
- Bringing a file's contents into the program at compile time.
- Printing, or reporting an error of the program's own, from code running at compile time.
- [Value parameters](generics.md#open-questions), as in `def pow<n: Int>(x: Float)`, and forms of `if`, `for` and `match` settled at compile time.
- Whether [`try`](../proposals/checked-operations.md) on a constant expression is evaluated at compile time.
- Whether the numeric native functions give exactly the target's answers when the compiler runs on another system.

## Current implementation

None of this is built yet. A constant today is what [Bindings](bindings.md#current-implementation) describes: literals, operators on the built-in scalar types, constructors and other constants, of a type with no array or dictionary in it.
