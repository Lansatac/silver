# Proposal: literals that build other types

**Status: proposed.** Nothing here is decided or implemented. It builds on [a type of its own](../language/types.md#a-type-of-its-own), [tuples](../language/tuples.md), [user types](../language/user-types.md) and [type functions](../language/functions.md#type-functions), and the last of those isn't built.

## Summary

A literal takes its type from where it goes. Today a number literal can become any number type, and a tuple, array or dictionary literal passes the expected type into its parts. This proposal lets three literals become types other than their own:

```silver
type Point(x: Int, y: Int)

val p: Point = (1, 2)                          // a tuple literal as a product
val path: [Point] = [(0, 0), (1, 2), (3, 4)]
val s: Set<UInt8> = [1, 2, 3]                  // an array literal as a collection
val m: SortedMap<String, Int> = ["b": 2, "a": 1]   // a dictionary literal as a collection
```

and takes a product apart as it's built:

```silver
val Point(x, y) = p
val (x, y) = p
for (x, y) in path { ... }
```

Only a literal does any of this. A value never converts, as now:

```silver
val t = (1, 2)
val q: Point = t                 // error: a `(Int, Int)` where a `Point` is expected
val xs = [1, 2, 3]
val u: Set<Int> = xs             // error: write `set(xs)`
```

## Motivation

A product inside something else names its type once for each value, though the place already says what it is:

```silver
val path: [Point] = [Point(0, 0), Point(1, 2), Point(3, 4)]
val diagonal = Line(Point(0, 0), Point(10, 10))
```

A product can be taken apart only by a `match` with one arm, so a loop or a lambda over products reads each field by name or nests a `match`:

```silver
val Point(x, y) = p              // error: expected a name
val (x, y) = p                   // error: this pattern takes apart a tuple, but the value is `Point`
val sum = match p { Point(x, y) => x + y }
```

A set is made by a function that takes any range, and nothing [runs back through a bound](../language/types.md#a-shared-type), so the type expected of the set never reaches the elements. The same holds for `dictionary(pairs)`:

```silver
val s: Set<Int> = [1, 2, 3]                                  // error: an `[Int]` where a `Set<Int>` is expected
val u: Set<UInt8> = set([1, 2, 3])                           // error: a `Set<Int>` where a `Set<UInt8>` is expected
val e: [String: UInt8] = dictionary([("a", 1), ("b", 2)])    // error, for the same reason
mutable val seen = set<String>()                             // the type is written in the call
```

## The design

### A tuple literal as a product

Where a product with two or more fields is expected, a tuple literal with as many parts builds it. Each part is checked against its field, as a constructor's argument is, so `(1, 2)` against `Point` means `Point(1, 2)`.

- It's a [promotion](../language/types.md#promotion), as any literal taking a type other than its default is. So with `norm(p: Point)` and `norm(t: (Int, Int))`, `norm((1, 2))` calls the second, and with `f(p: Point)` and `f(s: Size)`, `f((1, 2))` is an error that names both.
- With nothing expected the literal is a tuple, as now.
- It promotes on through options, error unions and sums as a constructor's value does: `val p: Point? = (1, 2)`. Against a sum, each product member it could build is a candidate, chosen as [overloaded functions](../language/functions.md#overloading) taking each would be.
- Parts nest: `val l: Line = ((0, 0), (10, 10))`.
- A product with one field isn't built this way, since `(5.0)` is grouping. A marker isn't either, since `()` is `Unit`.
- It is construction, so whatever limits a type's constructor limits this too.

### Taking a product apart

A `val`, a `for` and a pattern parameter take the patterns that can't fail. Today those are names, `_` and tuples of them. This adds two:

- `Point(x, y)`, the pattern a `match` arm has. The type has to be the value's own, and a product: `val Circle(r) = shape` on a sum is an error, since it can fail, and says to use `match` or `is`.
- `(x, y)` on a product with two or more fields, which names the fields in order as it names a tuple's parts. A `match` arm and `is` take it as well, so `p is (0, 0)` asks whether a point is the origin.

Both nest, and take `_` and a type on a part. A tuple of targets assigns from a product in the same way: `(a, b) = p`.

### An array literal as a collection

Two interfaces in `lang` say that a type can be built from a literal's elements:

```silver
interface FromArray<T> {
    def Self.fromArray(items: [T]): Self
}

interface FromPairs<K, V> {
    def Self.fromPairs(pairs: [(K, V)]): Self
}
```

```silver
def Set<T>.fromArray(items: [T]): Set<T> => set(items)
conform<T> Set<T>: FromArray<T>
```

Where a type that isn't an array is expected and it conforms to `FromArray<E>`, an array literal checks each element against `E` and is `X.fromArray([...])`. A dictionary literal does the same against `FromPairs<K, V>`, with its entries as pairs in the order written.

```silver
val s: Set<UInt8> = [1, 2, 3]               // each element a UInt8
mutable val seen: Set<String> = []
tags&.union(["red", "orange"])              // the parameter is a Set<String>
val warm = tags & ["red", "orange"]         // opAnd's second parameter is a Set<String>
```

- It's a promotion, so with `f(xs: [Int])` and `f(s: Set<Int>)`, `f([1, 2])` calls the first.
- With nothing expected the literal is an array or a dictionary, as now. `val s = [1, 2, 3]` is an `[Int]`, and `set([1, 2, 3])` is still how a set is made without writing its type.
- A type has [one conformance](../language/interfaces.md#one-conformance-for-a-type-and-an-interface) to each interface, so the expected type alone says what the elements are.
- `FromPairs` takes pairs and not a dictionary, so a type that keeps repeated keys or its own order sees what was written.
- The interfaces are for a collection of any length. `fromArray` can't fail, so a type that needs exactly three elements shouldn't conform.
- `Set` stays in `std`: only the interfaces are the language's.

## Alternatives considered

- **Converting values**, so that `val q: Point = t` works for a tuple `t` and `val u: Set<Int> = xs` for an array. It breaks the rule that [values don't convert](../language/types.md#promotion). A tuple value would carry a `Point` into a `Size`, which is what nominal types are for stopping, and an array value would hide a pass over it and an allocation behind an annotation, which was already rejected for ranges and arrays.
- **An operator function**, `def opFromArray(items: [T]): Set<T>`. Operator functions are chosen by their arguments, and every `opFromArray` takes an array, so this one would be chosen by its result, which [overload choice](../language/functions.md#overloading) never does. A type function behind an interface is how a function for [a type only in the result](../language/interfaces.md#a-type-only-in-the-result) is already found.
- **A spelling for "the expected type's constructor"**, as Swift's `.init(1, 2)` and C#'s `new(1, 2)`. It says that something is being built, and works for one field. It's new syntax for what a tuple literal already looks like.
- **Only `Point(x, y)` as a pattern**, without `(x, y)` on a product. It keeps the name in view and adds one way to take a product apart rather than two. `(x, y)` is proposed because it mirrors the literal; without the literal it has less reason.
- **A literal for sets alone**, as `{1, 2, 3}`. `{` starts a block, and it serves one type.

## Open questions

- **Whether the tuple literal is worth what it hides.** A constructor's name is a check: `resize(window, (800, 600))` compiles whether the parameter is a `Size` or a `Point`. A lone binding gains nothing, since `val p = Point(1, 2)` is shorter, so the gain is in nested positions only. Taking products apart and the collection literals stand without it.
- **One-field products.** They're left out of both the literal and the tuple pattern, which is an irregularity someone will meet.
- **A generic parameter with nothing else to decide it.** With `count<T>(s: Set<T>): Int`, `count([1, 2])` has no part that gives `T`: the literal by itself is an `[Int]`, which isn't a `Set<T>`. Either it's an error that asks for `count<Int>(...)`, or the conformance is read backwards to find `T` from the elements, which nothing else does.
- **Before type functions are built**, the interfaces could take an `Of<Self>`, as [`FromText` does today](../language/interfaces.md#current-implementation), or wait.
- **Cost.** The literal builds an array and the collection is then built from it. A collection of constants could later be built while compiling.
- **`[K: V]` itself.** Whether the built-in dictionary's literal becomes the `FromPairs` conformance of `Dictionary<K, V>`, or stays the compiler's own.
- **Other literals.** A string literal as a `Regex` or a path would follow the same pattern, and can fail, which these can't.
- **Field order.** Both patterns and the literal make a product's field order part of what its users depend on. The constructor and `match` already do.
