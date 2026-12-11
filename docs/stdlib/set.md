# std.set

A set holds values with no repeats and no order. Like a dictionary it's a value: changing one never changes a copy of it, and a `mutable val` is how a set is changed.

```silver
import std.set

val primes = set([2, 3, 5, 7])
val odds = set([1, 3, 5, 7, 9])

primes.contains(4)            // false
primes & odds                 // the set of 3, 5 and 7
primes | odds                 // 1, 2, 3, 5, 7 and 9
primes - odds                 // just 2

mutable val seen = set<String>()
for word in words {
    if !seen.contains(word) {
        printl(word)
    }
    seen&.add(word)
}
```

## Making a set

- `set<T>(): Set<T>` is an empty set. Where nothing says what `T` is, write it: `set<String>()`.
- `set(items)` makes a set of the elements of any [range or `Iterable`](../language/ranges.md#iterable), dropping repeats: `set([3, 1, 3])` has two elements.

There's no literal for a set.

## Asking

- `contains(s, x): Bool`
- `length(s): Int` is the number of elements.
- `isEmpty(s): Bool`
- `isSubsetOf(a, b): Bool` is whether every element of `a` is in `b`. `isSupersetOf(a, b)` is `isSubsetOf(b, a)`.
- `overlaps(a, b): Bool` is whether they have an element in common.
- `a == b` is whether they have the same elements.

## Changing

Each change has two forms: one that returns a new set and leaves its arguments alone, and one that changes a set in place, called on a `mutable val` or a mutable parameter (see [a mutable receiver](../language/functions.md#a-mutable-receiver)).

| | Returns a new set | Changes `s` |
| --- | --- | --- |
| Add an element | `adding(s, x)` | `s&.add(x)` |
| Remove an element | `removing(s, x)` | `s&.remove(x)` |
| Union | `union(a, b)`, `a \| b` | `s&.unionWith(b)` |
| Intersection | `intersection(a, b)`, `a & b` | `s&.intersectWith(b)` |
| Difference | `except(a, b)`, `a - b` | `s&.exceptWith(b)` |
| Symmetric difference | `symmetricExcept(a, b)`, `a ^ b` | `s&.symmetricExceptWith(b)` |

- Every operation has a name for each form, by the [standard library's rule](../language/functions.md#overloading): the verb changes the set (`add`, `remove`, `unionWith`), and the name of what comes out returns a new one (`adding`, `removing`, `union`). So `s&.add(x)` changes a `mutable val`, and on a `val` is the error changing one is, while `s.adding(x)` returns a new set whether or not `s` is mutable.
- Adding an element that's there already, or removing one that isn't, leaves the set as it was.
- The second argument of the operations on two sets is a set. To add the elements of a range, make it a set first: `s&.unionWith(set(words))`.

```silver
mutable val tags = set(["red", "blue"])
tags&.add("green")
tags&.remove("red")
val warm = tags & set(["red", "orange", "green"])      // green
tags&.exceptWith(warm)                                 // blue
```

## Order

A set has no order. Stepping through one with `for` or the functions over ranges, and printing one, goes through its elements in an order that is not specified: it can differ from one version of Silver to another and between the interpreter and a compiled program. A program that needs an order sorts:

```silver
for name in names.sorted() {
    printl(name)
}
```

## Elements

Any type can be an element, as any type can be a dictionary's key. Elements are compared by `==` and the type's `opHash` (see [equality and hashing](../language/functions.md#equality-and-hashing)), so two values are the same element exactly when they're equal.

- `0.0` and `-0.0` are one element.
- When both sets of a union or an intersection hold an element, as `0.0` in one and `-0.0` in the other, which of the two the result keeps isn't specified.
- An element has to be equal to itself. Adding `NaN`, or a value with a `NaN` inside it, panics.

## Looping and printing

A set is an `Iterable` whose range is of its elements, so `for x in s` and `s.map(...)`, `s.filter(...)` and the rest of [std.range](range.md) work on it. `set(s.filter(...))` makes a set from the result.

A set prints its elements in brackets in the order it steps through them, as `[blue, green]`, and an empty set prints as `[]`.

## Cost

Asking whether a set contains a value, adding one and removing one take time that grows with the logarithm of the set's size, with a base large enough that it's a few steps for any set that fits in memory. A changed set shares most of its contents with the set it came from. Stepping through a set takes time in proportion to its size, and so do union, intersection and difference.

## Open questions

- The order changing from run to run, so that no program can come to depend on it.
- A literal, and `{T}` or other sugar for the type, which would move the set into `lang`.
- Operations on two sets taking any range as their second argument, as C#'s do.
- Proper subset and superset.
- A set kept sorted by its elements' `Ord`.

## Current implementation

- Everything above is built, in plain Silver in `stdlib/std/set.ag`, on a hash trie of its own that holds the elements alone. Its node types are in `std.internal.set`, public only because a public type's fields have to be.
- The order isn't varied from run to run yet: elements are hashed with `hash`, as a dictionary's keys are, so a program's sets step in the same order each time it runs, though nothing promises which.
- The operations on two sets, and `isSubsetOf`, `isSupersetOf` and `overlaps`, walk both sets' tries together, keeping or dropping whole parts that only one set has anything in, and hash no element again. A result that is its first argument unchanged, as `a | b` when `b` is a subset of `a`, is that set.
- `set(items)` adds the elements one at a time; there's no bulk build as `dictionary(pairs)` has.
