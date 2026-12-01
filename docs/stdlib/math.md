# std.math

Functions of numbers: signs, integer division, powers, roots, logarithms, angles and rounding. Each has one name across the number types it makes sense for, and a call picks the version by its arguments' types.

```silver
import std.math

abs(-3)                 // 3
abs(-2.5)               // 2.5
mod(-7, 3)              // 2, where -7 % 3 is -1
pow(3, 4)               // 81, an Int
pow(2.0, 0.5)           // 1.4142135623730951
sqrt(2)                 // 1.4142135623730951, a Float
atan2(1.0, -1.0)        // 2.356194490192345, three quarters of pi
round(-2.5)             // -3.0
isNan(0.0 / 0.0)        // true
```

`min`, `max` and `clamp` aren't here: they work on anything ordered, so they're in the prelude with [ordering](../language/types.md#smallest-and-largest). Counting and shifting bits is [`std.bits`](bits.md).

## Constants

`pi`, `tau` (2 pi), `e`, `infinity` and `nan`, all `Float`s. A `Float32` takes one through a conversion: `Float32(pi)`.

## Signs

| | Types | |
| --- | --- | --- |
| `abs(x)` | signed integers, floats | `x` without its sign |
| `sign(x)` | signed integers, floats | -1, 0 or 1, in `x`'s type |
| `copySign(magnitude, sign)` | floats | `magnitude` with the sign of `sign` |

- `abs` of the most negative integer of a type has no positive counterpart, and panics with `Integer overflow`, as `-x` does.
- On a float, `abs` and `copySign` only change the sign bit, so `abs(-0.0)` is `0.0` and `abs(nan)` is NaN. `sign` keeps the sign of a zero, `sign(-0.0)` being `-0.0`, and is NaN for NaN.
- A NaN's sign isn't specified, as in IEEE 754 and C: arithmetic can give a NaN either sign, and optimizing can change which, so `0.0 / 0.0` may be a different NaN interpreted, compiled and optimized. So `copySign(x, y)` with a NaN `y` is `x` or `-x`, and the NaN that `abs`, `sign` or `copySign` gives for a NaN may have either sign. Each is still NaN where it's said to be. `nan` is one constant, so it's the same NaN on every backend of one platform, but its sign isn't specified either.

## Integer division

| | Types | |
| --- | --- | --- |
| `floorDiv(a, n)` | integers | `a / n` rounded down rather than toward zero |
| `mod(a, n)` | integers | What's left after `floorDiv`: 0, or the sign of `n` |
| `gcd(a, b)` | integers | The greatest common divisor, never negative; `gcd(0, 0)` is 0 |

`/` and `%` truncate toward zero, as in C, so `-7 / 2` is `-3` and `-7 % 3` is `-1`. `floorDiv` and `mod` round down instead, as Python's `//` and `%` do: `floorDiv(-7, 2)` is `-4` and `mod(-7, 3)` is `2`, so `mod(i - 1, n)` steps back around a ring of `n`. The two agree with `/` and `%` when both operands are non-negative.

```silver
val previous = mod(index - 1, length(players))
```

They're arithmetic, so they panic as `/` and `%` do: by zero, and on overflow (`floorDiv` of a type's most negative value by -1, and `gcd` whose answer is that value's magnitude).

## Powers, roots and logarithms

| | Types | |
| --- | --- | --- |
| `pow(base, exponent)` | integers, floats | `base` to the power `exponent` |
| `sqrt`, `cbrt` | floats | Square and cube roots |
| `hypot(x, y)` | floats | `sqrt(x * x + y * y)`, without overflowing on the way |
| `exp`, `exp2` | floats | e and 2 to the power `x` |
| `log`, `log2`, `log10` | floats | Logarithms: natural, base 2 and base 10 |
| `fma(a, b, c)` | floats | `a * b + c`, rounded once |

- On integers, `pow` is arithmetic: it panics as `*` does on overflow, and with `Negative exponent` for an exponent below 0, since the answer wouldn't be an integer. `pow(0, 0)` is 1.
- On floats it follows C's `pow`: `pow(2.0, -1.0)` is 0.5, and `pow(-8.0, 1.0 / 3)` is NaN, where `cbrt(-8.0)` is -2.

## Angles

All in radians: `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2(y, x)`, `sinh`, `cosh` and `tanh`, on floats. `atan2(y, x)` is the angle from the positive x axis to the point `(x, y)`, from -pi to pi.

## Rounding

`floor`, `ceil`, `round` and `trunc` give the whole number below, above, nearest and toward zero, in the float type they were given, which `Int(...)` converts. `round` takes a value halfway between two whole numbers away from zero, so `round(2.5)` is `3.0` and `round(-2.5)` is `-3.0`. Each keeps the sign of a zero, so `ceil(-0.5)` is `-0.0`.

## Classifying floats

`isNan(x)`, `isInfinite(x)` and `isFinite(x)`. `isFinite` is false for NaN and both infinities.

## Floats

- Every float function has a `Float` and a `Float32` version, which computes in single precision. An integer or float literal argument by itself is a `Float`: `sqrt(2)` is a `Float`, `sqrt(h)` a `Float32` for `h: Float32`.
- They follow IEEE 754 and C's library: `sqrt(-1.0)` is NaN, `log(0.0)` is negative infinity, and a NaN argument gives NaN. They never panic.
- `abs`, `copySign`, `sqrt`, `fma` and the rounding functions are exact: IEEE defines their result to the bit. The rest are as accurate as the platform's C library, and both backends call that same library, so a program gives the same answers interpreted and compiled on one machine.

## Open questions

- `roundEven`, rounding halfway to even.
- A type's limits and a float's epsilon (`Int.max`, `Float.epsilon`), which belong with [numeric interfaces](../language/numbers.md#open-questions) and type functions.
- Checked, wrapping and saturating forms of `abs` and `pow`, as Rust has.
- `isqrt`, `lcm`, `asinh`, `acosh`, `atanh`, `log1p`, `expm1`.
- Whether the constants adapt to a `Float32` where one is expected, as a literal does.
- Whether other maths written for speed counts as arithmetic, and panics, as `pow` on integers does: see [Errors](../language/errors.md#open-questions).

## Current implementation

- Everything above is built. The integer functions have one overload per type, written out the same way in `stdlib/std/math.ag`, until numeric interfaces can say them once; a call with only literals picks `Int` or `Float`, so `pow(2, 10)` is an `Int` and `pow(2.0, 10)` a `Float`. `gcd` works on negatives, so it panics only when its answer doesn't fit.
- `abs` and `copySign` on floats, `sqrt`, `fma`, `floor`, `ceil`, `trunc` and `round` are intrinsics in `lang.math`, which `std.math` forwards, as `min` and `max` on floats are in `lang.ord`. Compiled, each is LLVM's intrinsic of the name (`llvm.fabs`, `llvm.round`, ...) at `f64` or `f32`; interpreted, C's function of the name. The other float functions are C's own, `sinf` and the like for `Float32`, called directly when compiled and found in the same C library when interpreted. `sign`, `isNan`, `isInfinite` and `isFinite` are Silver.
- The `Float32` `hypot` computes as a `Float` and rounds the result, since Windows' C library has no `hypotf`.
