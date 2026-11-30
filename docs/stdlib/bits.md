# std.bits

Functions of an integer's bits.

```silver
import std.bits

countOnes(0b1011)       // 3
```

| | |
| --- | --- |
| `countOnes(value: UInt): Int` | How many bits of `value` are 1 |

A value of another integer type is converted first, as in `countOnes(UInt(byte))`.

## Open questions

- Versions for every integer type, under the same name, so `countOnes(byte)` needs no conversion. A negative value can't be converted to a `UInt`, so today its bits can't be counted.
- `leadingZeros`, `trailingZeros`, `rotateLeft`, `rotateRight`, `byteSwap`, and a float's bits (`toBits`, `fromBits`).

## Current implementation

- Not built as a module: `countOnes` is reached through `std.math`, which forwards `lang.bits`, where it's an intrinsic.
