# std.range

Lazy adapters over any [range](../language/ranges.md) or [`Iterable`](../language/ranges.md#iterable), sources, consumers that turn a chain back into data, and ordering. The prelude forwards it, so its functions need no import.

```silver
val big = [1, 2, 3].map(x => x * 2).filter(x => x > 2).array()    // [4, 6]
```

The examples use `Countdown` from [Ranges](../language/ranges.md#the-protocol), a range of its own counting down to 1.

## Adapters

An adapter holds its source and does nothing until it's stepped. Each item goes through the whole chain before the next one starts, and no array is made between the steps.

```silver
def noisy(x: Int): Int {
    write("<{x}>")
    x * 10
}

val chain = [1, 2, 3, 4, 5].map(noisy).filter(x => x > 20)    // prints nothing
chain.first()     // prints <1><2><3>, gives Some(30)
chain.array()     // prints <1> to <5> again, gives [30, 40, 50]
```

| Function | Gives | Keeps `length` and indexing |
| --- | --- | --- |
| `map(source, transform)` | A `Mapped<R, T, U>` of `transform` applied to each item | Yes |
| `take(source, n)` | A `Taken<R>` of the first `n` items, or all of them when there are fewer | Yes |
| `drop(source, n)` | A `Dropped<R>` of the items after the first `n` | Yes |
| `zip(left, right)` | A `Zipped<A, B>` of pairs, an item from each, until either ends | When both sides have them |
| `enumerate(source)` | An `Enumerated<R>` of each item with its position, as `(Int, T)`, from 0 | Yes |
| `step(source, by)` | A `Stepped<R>` of every `by`th item, starting with the first | Yes |
| `reverse(source)` | A `Reversed<R>` of the items from the last to the first, over a source that [steps from the back](#stepping-from-the-back) | Yes |
| `filter(source, keep)` | A `Filtered<R, T>` of the items for which `keep` is true | No |
| `takeWhile(source, keep)` | A `TakenWhile<R, T>` of the items before the first for which `keep` is false | No |
| `dropWhile(source, skip)` | A `DroppedWhile<R, T>` from the first item for which `skip` is false | No |
| `flatMap(source, transform)` | A `FlatMapped<R, T, S>` of the items of each range `transform` gives, one after another | No |
| `append(front, back)` | An `Appended<A, B>` of the items of `front`, then those of `back` | No |

```silver
val xs = [10, 20, 30, 40]

xs.map(x => x + 1)[2]                       // 31, and the function runs for that item only
xs.drop(1).take(2).array()                  // [20, 30]
for (i, x) in xs.enumerate() { ... }        // (0, 10), (1, 20), ...
xs.zip("ab").array()                        // [(10, a), (20, b)]
(0..10).step(3).array()                     // [0, 3, 6, 9]
[[1], [], [2, 3]].flatMap(x => x).array()   // [1, 2, 3]
```

- An adapter's result is its own named type, which a `val` infers. It holds the range its source's `iterate` gave, and is a range since that is, as `conform<R, T, U> Mapped<R, T, U>: Range<U> when R: Range<T>` says, and it has a `length` and an `opIndex` when the last column says so, by conformances of the same kind.
- Indexing an adapter outside its own length panics, even where its source has an item there: `xs.take(2)[3]` and `xs.drop(1)[-1]` are both out of range.
- `take` and `drop` with a negative count take or drop nothing. `step` with a step below 1 panics.
- `drop` and `dropWhile` step past the items they skip when they're first stepped, not when they're built.
- Consuming a chain again runs its functions again. `array()` is how a result is kept.
- An adapter is never turned into an array because one is expected: `val ys: [Int] = xs.map(f)` is a type error, and the message says to add `.array()`.
- A function passed to an adapter runs where the chain is consumed, so that's where it panics or has its effect. One that can fail is for [`mapAll`](#work-that-can-fail) or a `for`, which run it at once.
- A chain built in one module can be stepped in any other, since its conformance is a fact about its type.

## Length and indexing

Two interfaces in `std.range` say that a range can do more than step:

```silver
interface Sized {
    def length(value: Self): Int
}

interface Indexed<T>: Sized {
    def opIndex(value: Self, index: Int): T
}
```

Arrays and intervals are both. A string isn't, since its `length` counts bytes and it steps by `Char`. A type of your own that conforms to them can be passed to anything that asks for them:

```silver
type Row(cells: [Int])
def length(r: Row): Int => length(r.cells)
def opIndex(r: Row, i: Int): Int => r.cells[i]
conform Row: Sized & Indexed<Int>
```

A consumer that can do better with a length or with indexing asks with [`if type`](../language/interfaces.md#asking-whether-a-type-conforms), so `count` doesn't step a sized range. The real type decides, so that holds inside a generic function too:

```silver
def busy<R: Range<Int>>(r: R): Int => r.map(x => x * 2).count()

busy([1, 2, 3])         // 3, from the array's length, and the lambda doesn't run
busy(Countdown(5))      // 5, by stepping
```

## Sources

| Function | Gives |
| --- | --- |
| `a..b` | An `Interval`, which is sized and indexed |
| `byIndex(value)` | A `ByIndex<R>` over a value with a `length` and an `opIndex`, which is sized and indexed too |
| `unfold(state, produce)` | An `Unfolded<S, T>` of the items `produce` gives from each state, until it gives `None` |
| `repeat(value)` | A `Repeated<T>` of `value`, again and again |

```silver
Row([7, 8, 9]).byIndex().map(x => x + 1).array()                // [8, 9, 10]
unfold(1, n => if n > 100 => None else (n, n * 2)).array()     // [1, 2, 4, 8, 16, 32, 64]
repeat("a").take(3).array()                                     // [a, a, a]
```

- `byIndex` is how a type that's `Indexed` but isn't a `Range` is looped over or passed to an adapter: `for cell in row.byIndex()`. To have `for cell in row` and `row.map(...)` work on it directly, the type says so:

  ```silver
  def iterate(row: Row): ByIndex<Row> => byIndex(row)
  conform Row: Iterable<ByIndex<Row>>
  ```
- `repeat`, and an `unfold` whose `produce` never gives `None`, never end. `array()` or `count()` on one never finishes, and nothing in its type says so, so it's used with something that stops, such as `take` or `takeWhile`.

## The erased form

`Seq<T>` is a range whose type says only what its items are, and `seq()` makes one from any range:

```silver
val picked = if wantEven => xs.filter(isEven).seq() else xs.map(double).seq()

type Game(deck: Seq<Card>)

mutable val built = Countdown(0).seq()
for i in 1..4 { built = built.append([i]).seq() }
```

It's for where one type has to stand for many: two branches that build different chains, a field, an element of an array, a chain built up in a loop, and a recursive function whose result would otherwise contain its own type. It also hides how a range is built. It steps by calling a closure, which costs a call and an allocation for each item, and it has no `length` or indexing. Each `seq()` over a `Seq` adds a layer that every later step goes through, so a chain built up by a loop of `n` rounds costs `n` calls for each item.

## Consumers

| Function | Gives |
| --- | --- |
| `array(range)` | Its items, as an array |
| `first(range)` | Its first item, or `None` when it's empty |
| `last(range)` | Its last item, or `None` when it's empty |
| `rest(range)` | The range after its first item, or the range itself when it's empty |
| `mapAll(range, transform)` | What `transform` gives for each item, as an array |
| `fold(range, initial, combine)` | `combine` applied to the result so far and each item in turn, from `initial` |
| `count(range)` | How many items it has |
| `isEmpty(range)` | Whether it has no items |
| `any(range, test)` | Whether `test` is true for some item |
| `all(range, test)` | Whether `test` is true for every item |
| `first(range, test)` | The first item for which `test` is true, or `None` |
| `last(range, test)` | The last item for which `test` is true, or `None` |
| `count(range, test)` | How many items `test` is true for |
| `indexOf(range, value)` | The position of the first item `==` to `value`, or `None` |
| `indexOf(range, test)` | The position of the first item for which `test` is true, or `None` |
| `contains(range, value)` | Whether some item is `==` to `value` |
| `splitAt(range, n)` | Its first `n` items as an array, and the range after them |

```silver
[1, 2, 3, 4].fold(0, (a, b) => a + b)     // 10
"héllo".count()                           // 5
[1, 2, 3].rest()                          // [2, 3]
[1, 2, 3].first(x => x > 1)               // Some(2)
[1, 2, 3].indexOf(x => x > 1)             // Some(1)
Countdown(5).splitAt(2)                   // ([5, 4], Countdown(3))
```

- `count` and `isEmpty` take a `Sized` range's length. `last` indexes an `Indexed` range, and takes one step [from the back](#stepping-from-the-back) of a `Backward` one. Any other range is stepped. `last(range, test)` indexes an `Indexed` range from the end and steps a `Backward` one from the back, stopping at the first match; any other range is walked to the end.
- `sum(range)`, the total of a range of numbers, waits for a bound that says a type is a number. Until then it's `fold(0, (a, b) => a + b)`.
- `first` (with or without a test), `rest`, `isEmpty`, `any`, `all`, `indexOf`, `contains` and `splitAt` stop as soon as they know the answer. The others step to the end.
- `splitAt` gives back the range after the items it took, so a range that keeps its state, such as a deck, can be consumed in parts.

### Work that can fail

A consumer runs its function at once, so the function can [fail](../language/errors.md), and the consumer then fails with its error. The first error ends it:

```silver
val numbers = lines.mapAll(line => parseInt(line)?)?       // [Int], or the first line's error that isn't one
val total = lines.fold(0, (sum, line) => sum + parseInt(line)?)?
val sorted = lines.sortBy(line => parseInt(line)?) catch { _ => lines }

[1, 2, 3].mapAll(x => x * 2)                               // [2, 4, 6]: with work that can't fail, nor can it
```

- That's `mapAll`, `fold`, `any`, `all`, `first`, `last`, `count` and `indexOf` with a test, `sortBy` and `groupBy`. `mapAll(f)` is `map(f).array()` for work that can fail.
- Nothing runs after the first error, so no later item is looked at.
- `last(range, test)` looks at the items from the end where it can, as above, so where `test` fails for more than one item, which error it gives depends on the range: an array's last, and a `takeWhile`'s first.

## Ordering

Over a range of an [`Ord`](../language/interfaces.md) type:

| Function | Gives |
| --- | --- |
| `min(range)` | Its smallest item, or `None` when it's empty |
| `max(range)` | Its largest item, or `None` when it's empty |
| `sort(range)` | Its items in order, as an array |
| `sortBy(range, key)` | Its items in the order of what `key` gives for each, as an array; the key is the `Ord` one |

```silver
type Person(name: String, age: Int)
val people = [Person("Ann", 30), Person("Bob", 25), Person("Cy", 30)]

[5, 3, 9].min()                                     // Some(3)
[5, 3, 9].sort()                                    // [3, 5, 9]
people.sortBy(p => p.age)                           // Bob, Ann, Cy
people.sortBy(p => (Descending(p.age), p.name))     // Ann, Cy, Bob
[5, 3, 9].sortBy(x => Descending(x))                // [9, 5, 3]
mutable val xs = [5, 3, 9]
xs&.sort()                                          // xs is [3, 5, 9]
```

- The sort is stable: items that compare equal, or whose keys do, keep the order they had. `min` and `max` give the first of several equal items.
- `sortBy` calls `key` once for each item, not at each comparison.
- `Descending<T>` holds a value and orders the other way round. It's an `Ord` when `T` is, so it can be a whole key or part of a tuple key.
- Sorting needs every item first, so it gives an array, as `array()` does. `xs&.sort()` is `xs = xs.sort()`. `xs&.reverse()` is an error, since `reverse` gives a lazy `Reversed` and not an array.

## Grouping

| Function | Gives |
| --- | --- |
| `groupBy(range, key)` | A dictionary from each key `key` gives to the items it gives it for, as an array |
| `group(range)` | From a range of `(K, V)` pairs, a dictionary from each key to all of its values, as an array |

```silver
type Person(name: String, age: Int)
val people = [Person("Ann", 30), Person("Bob", 25), Person("Cy", 30)]

people.groupBy(p => p.age)                      // [30: [Ann, Cy], 25: [Bob]]
people.map(p => (p.age, p.name)).group()        // [30: ["Ann", "Cy"], 25: ["Bob"]]
[(1, "a"), (2, "b"), (1, "c")].group()          // [1: [a, c], 2: [b]]
people.groupBy(p => p.age)[40] ?? []            // []
```

- Every item with the same key is in one group, wherever it comes in the range, not only neighbours with the same key.
- The items in a group keep the order they had in the range. Which order the groups come in is the dictionary's, and isn't promised.
- `group` is `dictionary`'s companion: `dictionary(pairs)` keeps the last value for each key, `group(pairs)` keeps all of them.
- A key can be any type, as any type can be a dictionary's key: two keys are one key when they're `==`. To group by another equality, give the key a type whose `==` is that one.
- `groupBy` calls `key` once for each item. Both step the whole range, and both take time in proportion to its length.

## Stepping from the back

A range that can give its last item as well as its first is a `Backward`:

```silver
interface Backward<T> {
    def nextBack(range: Self): (T, Self)?
}

nextBack([10, 20, 30])        // Some((30, [10, 20]))
[1, 2, 3].reverse().array()   // [3, 2, 1]
"abc".reverse().array()       // [c, b, a]
```

- `nextBack` gives the last item and the range without it. Arrays, strings and intervals have one, and an adapter has one when it can give it from its source's: `map` and `filter` do, and so does `reverse`, whose `next` is its source's `nextBack` and whose `nextBack` is its source's `next`. `take`, `drop`, `enumerate` and `zip` need a length as well. `takeWhile` and `dropWhile` don't have one.
- `reverse()` asks for a `Backward<T>`, so it takes a filtered array or a string. Its result keeps `length` and indexing when its source has them: `xs.reverse()[0]` is the last item of `xs`.
- `last` asks whether its range is a `Backward<T>`, and steps from the end when it is and can't be indexed.
- A range can be stepped from both ends in turn, each step giving the range that's left.
- A function runs for the items that are stepped, from the back: `xs.map(f).reverse().take(2)` calls `f` for the last two items of `xs`.
- `take` from the back first steps over the source's items past the ones it takes, and `zip` over the longer side's items past the shorter side's end. That's one step for each of them, the first time.
- A type of your own is a `Backward` by having a `nextBack` and saying so:

  ```silver
  type Deck(cards: [Int])
  def next(d: Deck): (Int, Deck)? { ... }
  def nextBack(d: Deck): (Int, Deck)? {
      val (card, before) = nextBack(d.cards)?
      (card, Deck(before))
  }
  conform Deck: Range<Int> & Backward<Int>

  Deck([7, 8, 9]).reverse().array()     // [9, 8, 7]
  ```
- A string steps back by `Char`, as it steps forward. A `Char` isn't always what a reader sees as one character, so reversing a string with combining marks moves them to the wrong letter. Grapheme clusters are left to libraries.

## What the prelude brings

The prelude forwards `std.range`'s functions and the types a program writes: `Sized`, `Indexed`, `Backward`, `Seq`, `Descending` and `ByIndex`. The adapter types such as `Mapped` and `Taken` are inferred, so they come only with `import std.range`, and a module of your own is free to use those names. A library that declares its own `Seq` or `Sized` is ambiguous beside the prelude's, as between any two imports that bring every name, and [listing the name or qualifying it](../language/modules.md#which-declaration-a-name-means) settles it.

## Open questions

- What printing a chain shows. Today it's the adapter, as in `Mapped([1, 2, 3, 4], lambda)`. Printing the items would use up a single-pass source.
- Collecting a chain over a `String` back into a `String`.
- An adapter that remembers the steps it has taken, so that a single-pass source can be stepped more than once.
- Chunks (`chunkBy` for runs of neighbours with the same key), windows and `cycle`, left out of the first version.
- Counting and folding per group (`countBy`, `foldBy`), left out of the first version of grouping.
- A `nextBack` for `step`, `append`, `flatMap` and `byIndex`, each of which could have one.

## Current implementation

- Everything above is built, in plain Silver in `stdlib/std/range.ag`, except as listed here. The `nextBack` of arrays and strings is in `lang`, beside their `next`, and an interval's is too.
- A type that's `Indexed` isn't an `Iterable` for that: it declares one, as above, or is stepped with `byIndex`.
- `array` steps every range. Sizing its result first needs a way to make an array with room for a known number of items, which there isn't yet.
- Not built yet, as designed above: `sum`. `sort` and `sortBy` are a merge sort written in Silver. `group` and `groupBy` number each key as they first see it and append each value to that number's array, so no group is copied as it grows.
- An adapter's type can be built with its constructor by a module that imports it, which skips what `take` and `step` check: `Stepped(xs, 0, 0)` divides by zero when asked for its length.
- A panic in an adapter, such as indexing a `Taken` past its length, is reported at the line in `std.range` that panics, not at the caller's index.
- `byIndex()` on a type that isn't `Indexed` reports the missing `Sized` as well.
