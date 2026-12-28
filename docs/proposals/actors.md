# Proposal: actors

**Status: decided in outline, and nothing is built.** What's decided: an actor is a state and a handler; a function type can be marked `sendable`, and where the mark is dropped; a panic in an actor ends the program unless a watcher was named when it started; `ask` gives an error when no answer can come; messages already sent are handled after `main` returns; and any function can make an inbox and wait on it, a handler included; and [a constructor used as a function](#constructors-as-functions) returns the sum that owns it. The [open questions](#open-questions) aren't decided, and names can still change. It builds on [shared references](../language/refs.md) and [functions](../language/functions.md), and would replace the proposal for [recovering from a panic](recover.md).

## Summary

An actor is a state and a function that handles messages, one at a time. Other code holds its `Address` and sends it messages. Only values that can't change cross between actors, and the compiler checks it.

```silver
import std.actor

type Counter = Add(n: Int) | Total(reply: Address<Int>)

def count(mutable total: Int, message: Counter): Unit => match message {
    Add(n) => { total += n }
    Total(reply) => reply.send(total)
}

val counter = spawn(0, count)                             // Address<Counter>
counter.send(Add(1))                                      // returns at once
val total = counter.ask(Total)!                           // waits for the answer
```

Actors run at the same time as each other and as `main`. There's no new keyword for them: they're a library, `std.actor`, over a few operations the compiler knows. The language gains the interface `Sendable` and the `sendable` mark on a function type.

## Motivation

A Silver program runs on one thread, so it can use one processor and can't do anything while it waits.

Silver is close to safe for threads already. Values are immutable or copied, a lambda copies what it captures, and there are no mutable globals. Two things can be shared and still change: a `Ref`, and what a native handle points to. If neither can cross from one thread to another, a program has no data races, with no locks for its author to forget.

State that several parts of a program use still has to live somewhere. An actor holds it, and since it handles one message at a time, its handler is written as if nothing else were running.

## Actors

```silver
def spawn<S: Sendable, M: Sendable>(state: S, handle: sendable (mutable S, M) -> Unit): Address<M>
def send<M: Sendable>(to: Address<M>, message: M): Unit
```

`spawn` starts an actor with a first state and gives its address. The actor calls `handle` once for each message. What the handler leaves in its `mutable` parameter is the state the next message finds.

- **One message at a time.** A handler finishes before the actor's next message starts, so nothing sees a state that's half changed.
- **`send` doesn't wait**, and doesn't say whether the message was handled. A message to an actor that has ended is dropped.
- **Order.** Messages sent by one actor to another are handled in the order they were sent. Between different senders the order isn't specified.
- **A mailbox has no size limit.** A program that sends faster than an actor handles keeps using more memory. `ask` holds a sender back, since it waits.
- **The handler is an ordinary function**, so it's tested without an actor:

  ```silver
  test "adding" {
      mutable val total = 0
      count(&total, Add(5))
      expect(total == 5)
  }
  ```

An `Address<M>` is a value. It can be stored, compared and sent in a message. Two are equal when they lead to the same actor in the same way. It prints as `Address`, without a number that would differ from run to run.

An address can't be a [constant](../language/bindings.md#top-level-constants), so no actor can be reached by name from anywhere. A function can send only to the addresses it was given, holds or made.

### An actor that knows its own address

`spawnWith` takes a function that makes the first state, given the new actor's address. It runs in the new actor, before any message is handled.

```silver
def spawnWith<S, M: Sendable>(start: sendable (Address<M>) -> S, handle: sendable (mutable S, M) -> Unit): Address<M>
```

The state it makes never crosses, so here `S` needn't be `Sendable`. This is how an actor comes to hold a `Ref` or a native handle of its own.

## Getting an answer

```silver
def ask<M: Sendable, R: Sendable>(to: Address<M>, make: (Address<R>) -> M): R ! Panic
```

`ask` makes an address for the answer, sends the message `make` builds with it, and waits. The first answer counts, and later ones are dropped. It gives an error when no answer can come: the actor has [panicked](#when-an-actor-panics), or [nothing is left that could answer](#when-the-program-ends). `!` says that would be a bug here too, and `?` passes it on. A module that owns an actor usually wraps this, so its callers see plain functions:

```silver
type Store = Put(key: String, value: Int) | Get(key: String, reply: Address<Int?>)

def store(mutable all: [String: Int], message: Store): Unit => match message {
    Put(key, value) => { all[key] = value }
    Get(key, reply) => reply.send(all[key])
}

def get(store: Address<Store>, key: String): Int? ! Panic =>
    store.ask((reply: Address<Int?>) => Get(key, reply))
```

The lambda's parameter needs its type, because nothing else in the call says what `R` is. A message whose only field is the reply address needs no lambda, as in `counter.ask(Total)`, once [constructors as functions](#constructors-as-functions) return the sum.

An answer that can be a failure of its own is a sum that says so, since a message is a value and a `T ! E` [isn't one](../language/errors.md#functions-that-can-fail). The actor's own failure stays apart from it, as the error of `ask`. What such a reply should be is an [open question](#open-questions).

### Asking from a handler

A handler can `ask`. Until the answer comes, its actor handles nothing else. If two actors ask each other, neither can answer. Waiting also [costs more](#what-waiting-costs) than a message does.

The other way is for the answer to arrive as a message. `adapt` makes an address that wraps what it's sent in a message of the actor's own:

```silver
def adapt<M: Sendable, T: Sendable>(to: Address<M>, wrap: sendable (T) -> M): Address<T>
```

```silver
type Page = Show(key: String) | Found(value: Int?)
type PageState(me: Address<Page>, store: Address<Store>)

def page(mutable s: PageState, message: Page): Unit => match message {
    Show(key) => s.store.send(Get(key, s.me.adapt((value: Int?) => Found(value))))
    Found(value) => print(value)
}

def openPage(all: Address<Store>): Address<Page> => spawnWith(me => PageState(me, all), page)
```

### An inbox

`main` isn't an actor and has no handler. Code that has to receive messages in the middle of a function makes an `Inbox`:

```silver
def inbox<M: Sendable>(): Inbox<M>
def address<M>(from: Inbox<M>): Address<M>
def receive<M>(from: Inbox<M>): M       // waits
def poll<M>(from: Inbox<M>): M?         // doesn't wait
```

A program with a loop of its own, such as a game, polls one each time round:

```silver
def main() {
    val progress = inbox<Loaded>()
    startLoading(progress.address())
    while !windowShouldClose() {
        while val step = progress.poll() { draw(step) }
        endFrame()
    }
}
```

An inbox changes as messages come and go, so it's held to the rules a `Ref` is:

- **It can't cross.** It isn't `Sendable`: its address can be sent, and the inbox stays with the actor that made it, or with `main`.
- **It can't be a constant.** An inbox at module level would be a mutable global. As it is, only a function that made one or was given one can receive from it.
- **A copy is the same inbox.** Two functions that hold it take messages from one queue, and each message goes to whichever receives first.

Any function can make one, a handler included. A handler that waits in `receive` holds up its actor's other messages, as `ask` does, and its message type doesn't show it. `ask` and `adapt` are the usual ways for a handler to get an answer.

### What waiting costs

An actor between messages is only its state and its mailbox. One whose handler is waiting, in `ask` or `receive`, also needs a stack to come back to, so it holds a thread until the answer comes. Roughly, from small programs that do the same things without Silver:

| | Cost |
| --- | --- |
| Queueing a message and handling it, on one thread | 40 ns |
| A question to another thread, and its answer | 1 µs |
| Starting a thread, when none is spare | 25 µs |
| Memory for each handler that's waiting | 40 KB |

Actors that never wait pay none of the last three. A hundred handlers waiting at once take about 4 MB, and ten thousand about 400 MB. So `ask` is the plain choice in `main` and in an actor there are few of, and `adapt` is the one for an actor there are thousands of: its answer is one more message, and nothing waits.

These are costs of the implementation and not of the language. Smaller stacks would lower them with no change to a program.

## What can cross

A type is `Sendable` when its values can't change once made. The compiler works this out from what the type holds:

| Type | Sendable |
| --- | --- |
| `Bool`, numbers, `Char`, `String`, `Unit` | Yes |
| A product, sum, tuple, option, array or dictionary | When everything in it is |
| An `Address` | Yes |
| A function type marked `sendable` | Yes |
| A plain function type | No |
| A `Ref` or an `Inbox` | No |
| A native type with no fields | No, unless its module says so |

Apart from addresses, `sendable` functions and those native types, it's the rule for [what a constant can be](../language/compile-time.md#what-a-constant-can-be).

`Sendable` is written as a bound, and asked about with `if type`, like any interface. Unlike any other, it isn't declared with `conform`: a wrong claim would break the guarantee everything here rests on. The exception is a native type, about which the compiler knows nothing. Its own module can write `conform Texture: Sendable`, which is unchecked, as a native declaration is.

An error says what's in the way: "`Job` can't be sent: its field `run` is a function that may hold a `Ref`. Write its type as `sendable () -> Int`."

### Functions

A function's type doesn't show what it captured:

```silver
def bumper(): () -> Int {
    val n = Ref(0)
    () => { n.update(x => x + 1); n.get() }
}

type Job(run: () -> Int)      // could hold bumper()'s Ref
```

So a function type can say that everything captured is `Sendable`:

```silver
type Job(run: sendable () -> Int)

val step = 2
val job = Job(() => step * 21)      // fine: it captures an Int
Job(bumper())                       // error: bumper returns a plain () -> Int
```

- **The mark is written only in types**, never on a lambda or a `def`. A lambda or a nested `def` has it when all its captures are `Sendable`. A top-level `def`, a constructor and a native function capture nothing, so they always have it.
- **A `sendable` function is accepted wherever a plain one is.** It's one more [promotion](../language/types.md#promotion), so it reaches through options, and not into an array that already exists.
- **It says nothing about what the function does.** A `sendable` function can make a `Ref` and use it.
- **A signature keeps it only where it's written.** `def adder(n: Int): sendable (Int) -> Int` promises it. A result type that's left out is the plain type, so an edit inside a function's body can't take the mark away from its callers.
- **A place that can change takes the plain type** unless its type is written. That covers a `mutable val`, and a type argument or an element type worked out from a function:

  ```silver
  val f = () => 1                 // sendable () -> Int
  mutable val g = () => 1         // () -> Int, so g = bumper() is allowed later
  val cell = Ref(() => 1)         // Ref<() -> Int>, so cell.set(bumper()) is too
  ```

  So a program that sends no functions never meets the mark. To send what such a place holds, write its type, as in `mutable val g: sendable () -> Int = () => 1`.

The range adapters, such as `Mapped`, and `Seq` hold plain functions, so an unfinished chain can't be sent. Call `.array()` first.

A message can itself be a function, which gives an actor that holds a value and runs what it's sent:

```silver
def apply(mutable n: Int, change: sendable (mutable Int) -> Unit): Unit => change(&n)

val total = spawn(0, apply)
total.send((mutable n) => { n += 1 })
```

## When an actor panics

By default a panic in an actor ends the program, with the message and status 101, as it does today. A bug isn't lost because it happened in the background.

An actor that's being watched ends alone. Its watcher is an address given when it's started:

```silver
type Panic(message: String, location: String)

def spawn<S: Sendable, M: Sendable>(state: S, handle: sendable (mutable S, M) -> Unit, watcher: Address<Panic>): Address<M>
```

`spawnWith` has the same form. When the actor panics:

- Its state and the messages waiting for it are dropped, and the watcher is sent the `Panic`.
- Anyone waiting on it in `ask` gets the `Panic` as the error, and so does anyone who asks it later.
- Actors it started carry on.
- If the watcher has itself ended, the panic ends the program.
- Running out of memory always ends the program.

The watcher is given at the start so that no panic can come before it. A watcher that starts a replacement:

```silver
type Pool = Run(job: Job) | Died(bug: Panic)
type PoolState(me: Address<Pool>, worker: Address<Job>)

def hire(me: Address<Pool>): Address<Job> => spawn(0, work, me.adapt((bug: Panic) => Died(bug)))

def pool(mutable s: PoolState, message: Pool): Unit => match message {
    Run(job) => s.worker.send(job)
    Died(bug) => {
        _ = stderr.print("worker restarted: {bug.message}")
        s.worker = hire(s.me)
    }
}

def startPool(): Address<Pool> => spawnWith(me => PoolState(me, hire(me)), pool)
```

The replacement has a new address, so the others talk to the pool and not to the worker. Jobs the old worker hadn't reached are lost.

### In place of `recover`

`recover` needs a rule for a `Ref` that a panic left half changed. An actor needs none: nothing outside it can hold its `Ref`s, and they go when it does. A function in `std.actor` gives the same service:

```silver
type Outcome<T> = Worked(value: T) | Broke(bug: Panic)

def attempt<T: Sendable>(work: sendable () -> T): T ! Panic {
    val answer = inbox<Outcome<T>>()
    val worker = spawn(0, (mutable _: Int, reply: Address<Outcome<T>>) => reply.send(Worked(work())),
        answer.address().adapt((p: Panic) => Broke(p)))
    worker.send(answer.address())
    match answer.receive() {
        Worked(value) => value
        Broke(bug) => fail bug
    }
}
```

```silver
while val line = read()? {
    val output = attempt(() => run(line)) catch {
        bug => "internal error at {bug.location}: {bug.message}"
    }
    print(output)
}
```

What it can't do is run work that uses the caller's `Ref`s, which `recover` was meant to allow.

## When the program ends

The program ends when `main` has returned, no handler is running and no message can be handled. So a message sent just before `main` returns is still handled, and an actor that keeps sending itself messages keeps the program running. Messages left in an inbox don't. `exit`, an error returned from `main` and an unwatched panic end it at once.

When nothing can run and something is still waiting in `ask` or `receive`, it would wait for ever. An `ask` then gives an error, `Panic("Nothing is left that can answer", ...)` with its own location. `receive` has no error to give, so it panics with the same message. Where several are waiting it happens to `main` first, and otherwise to whichever has waited longest, and the program goes on from there. This catches a handler that forgot to reply, but only once everything else is idle. Two actors stuck on each other in a program that's otherwise busy aren't noticed.

Waiting for input counts as running, since what arrives can start more work.

## Printing, natives and tests

- `print` from several actors never mixes two lines. Which comes first isn't specified.
- `main` stays on one thread throughout. Other actors can move between threads from one message to the next, so a library that must always be called from the same thread, as most graphics libraries must, is used from `main`.
- A native function can be called from several actors at once, and nothing checks that its library allows that.
- A test ends as a program does, once its actors have nothing left to do. An unwatched panic in one of them fails the test.
- `silver test` runs actors one at a time in an order that's the same on every run, so a test that passes keeps passing. That also means it doesn't look for mistakes that depend on order.
- An actor can't be started while a constant is being evaluated.

## Constructors as functions

`counter.ask(Total)` is an error today:

```
Type `(Address<Int>) -> Total` is not assignable to type `(Address<Int>) -> Counter`
```

A constructor of a member that a sum [owns](../language/user-types.md#owned-and-referenced-members) gives the sum when it's called, and the member when it's used as a function. So two ways of writing one thing differ:

```silver
type Shape = Circle(radius: Float) | Square(side: Float)

xs.map(r => Circle(r)).array()      // [Shape]
xs.map(Circle).array()              // [Circle] today
```

As a function, an owned member's constructor will always return the sum. `Circle` is a `(Float) -> Shape`, both lines give a `[Shape]`, and `ask` finds `R` from `Total` itself.

- **A function that returns the member is written out**: `val f: (Float) -> Circle = r => Circle(r)`.
- **Calling a constructor doesn't change.** `val c: Circle = Circle(1.0)` still builds the member, since the type is asked for there.
- **A referenced member's constructor doesn't change either.** With `type Pet = :Dog | :Cat`, `Dog` is a `(String) -> Dog`, because `Dog` is a type apart from `Pet`. So a message that's a referenced member still needs a lambda in `ask`.
- **A generic sum needs all its parameters found**, as it does in a call. With `type Either<A, B> = Left(a: A) | Right(b: B)`, `xs.map(Left<Int>)` works today and will be an error, since nothing says what `B` is.

This is useful without actors and can be built apart from them.

## Alternatives considered

- **Receiving in the middle of a function**, as in Erlang: an actor is a function that loops over `receive`. It reads better for a conversation with several steps. Each actor then needs a stack for as long as it lives, where a handler's actor is only its state between messages, and the handler couldn't be tested as a plain function. `Inbox` covers the places that need it.
- **An `actor` declaration** whose functions are its messages, as in Swift and Pony: `counter.total()` in place of a message with a reply address. It's shorter, but adds a kind of declaration, and messages stop being values that can be stored, printed, forwarded and matched.
- **Functions that never cross.** `spawn` would need a rule of its own for its handler, and nobody could write a function that wraps `spawn`.
- **Checking functions as they're sent**, with a panic for a captured `Ref`. It needs no new type, and turns a mistake the compiler could find into one that a test has to.
- **Working out every mark**, a parameter's included, from the function's body. An edit to the body could then break callers, and a field has no body to work it out from.
- **Copying a `Ref` when it's sent.** The two cells would drift apart without a word, when being one cell is what a `Ref` is for.
- **Dropping the mark nowhere**, so that `Ref(() => 1)` accepts only `sendable` functions. It's one rule fewer, and gives errors about `sendable` in programs that have no actors.
- **An `ask` that panics when the actor it asks has**, as the caller of a function that panics does. `ask` would be shorter to use, and nothing in its type would say that the other actor can fail.
- **Keeping `recover` beside `attempt`**, for work that uses the caller's `Ref`s. It would be two ways to do nearly the same thing, and the half-changed `Ref` would still need a rule.
- **Ending the program when `main` returns**, as in Go. Whether a message just sent is handled would depend on timing.
- **An inbox only for `main`**, or one that panics when a handler receives from it. Either keeps handlers from waiting on a second mailbox. Tests and `attempt` need an inbox too, and would each have to be a special case.
- **No waiting in a handler at all**, as in Pony. No actor would hold a thread for an answer, and two couldn't be stuck on each other. Every question a handler asks would then be split into two messages, with whatever it was doing kept in its state between them.
- **Handling other messages while a handler waits**, as in Swift. Two actors could ask each other, but a handler's state could change between one line and the next, which handling one message at a time is there to prevent.
- **A constructor that returns the sum only where a function returning the sum is expected**, and the member otherwise. Nothing that compiles today would change, and `xs.map(Circle)` would still differ from `xs.map(r => Circle(r))`.
- **Shared memory with locks.** It's what this is meant to make unnecessary.
- **A panic that always ends only its actor**, as in Erlang. A program with no watcher would carry on without a part of itself, and the first sign would be something else going wrong.

## Building it

In this order:

1. **`Sendable` and the `sendable` mark**, in the checker alone.
2. **Actors, one running at a time**, on both backends. The rules above hold in full, and an actor waiting for input lets the others run. Programs don't get faster.
3. **Watching**, and `attempt`.
4. **Actors in parallel**, in compiled programs. Nothing in the language changes. The interpreter can stay one at a time.

Constructors as functions can be built at any point before the second step.

The fourth step is a change to the runtime, which today assumes one thread: its allocator takes no lock, its collector can miss a pointer that another thread holds in a register, and `~=` can append in place to an array that something else holds. It fits best after compiled programs stop using a collector.

Sending copies nothing. It may have to visit the arrays in a message to mark them as shared, and the first write to one afterwards may copy it, as after any sharing.

## Open questions

- **What a reply carries when the answer is itself a failure.** A `T ! E` can't be in a message, so a `Load` that may not find its file replies with an option, or with a sum of its own that its caller takes apart and turns back into an error, as `attempt` does above. Whether `std.actor` should have one such sum, or an `ask` that takes both reasons, isn't settled.
- **Names**: `Sendable`, `std.actor`, `spawnWith`, `adapt`, `attempt`.
- **Restarting in place**, so an actor keeps its address and its waiting messages.
- **Watching from outside**, for an actor that has to know when one it didn't start has ended, and more than one watcher.
- **Stopping an actor** on purpose. Here one that nobody can reach is simply forgotten, and the rest last until the program ends. An `ask` of one that was stopped would need an error that isn't a `Panic`.
- **Time**: a message sent after a delay, and an `ask` that gives up.
- **Forwarded questions.** If an actor passes a reply address on and the one that receives it panics, the asker isn't told.
- **Limits on a mailbox**, and what a sender does at the limit.
- **Trying other orders in tests**, from a seed that a failure reports, to find mistakes that depend on order.
- **Parallel work on data**, such as a `map` over an array on every processor. It gives the same answer in any order, so it needs no actors, and its function would be `sendable`.
