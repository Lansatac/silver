# Programs

A program starts at `main` and reaches the world outside it through its arguments, its exit status, standard input, output and error, the environment and files.

## main

A program's entry module defines `main`. It takes no parameters or the program's arguments, and returns `Unit`, or `Unit ! E` for any `E`:

```silver
def main(): Unit
def main(args: [String]): Unit
def main(args: [String]): Unit ! IoError | UsageError
```

`main` is an ordinary function otherwise, so the parameter can have any name. A module defines one `main`, and `private def main` is an error.

## Arguments

```silver
type UsageError(message: String)

def main(args: [String]): Unit ! UsageError | IoError {
    val path = first(args) ?? fail UsageError("expected a file")
    print(readFile(path)?)
}
```

```
silver count.ag notes.txt --lines
```

- `args` is what follows the file on the command line, in order: here `["notes.txt", "--lines"]`. A compiled program gets what follows its own name.
- The program's own name isn't among them. It would be the script's path when interpreted and the executable's when compiled.
- Nothing else reads the arguments. A function that needs them is passed them, so it can be called with any array, in a test as well.
- Silver doesn't interpret them. What's an option and what's a file is the program's to say, so an option written after the file is the program's too: `silver run prog.ag -b llvm` gives it `["-b", "llvm"]`, and runs it interpreted.
- The first `--` after the file is dropped, as it is after a package's directory or where the file would be, so `silver run tool.ag -- x`, `silver run tool -- x` and `silver run -- x` all give `["x"]`. Only that first one is: `silver run tool.ag -- -- x` gives `["--", "x"]`, and `silver run tool.ag a -- b` gives `["a", "--", "b"]`. See [The `silver` tool](../silver.md#commands).
- Every `String` is UTF-8, so an argument that isn't stops the program before `main`, as an error returned from `main` would. The message shows it, with each byte that isn't part of UTF-8 written `\xHH`:

```
error: argument 2 isn't UTF-8: caf\xE9.txt
```

A program whose `main` takes no parameters can still be given arguments, and ignores them, without a word.

## Exit status

| The program | Status |
| --- | --- |
| Returns from `main` | 0 |
| Returns an error from `main`, or can't write its output | 1 |
| [Panics](control-flow.md#panics) | 101 |
| Calls `exit(n)` | `n` |

So a script can tell a program that reported a failure from one that's broken.

An error returned from `main` is printed to standard error as `error: ` and the value:

```
error: Missing(port)
```

[`exit(status)`](../stdlib/process.md), in `std.process`, is for a program whose status means something more, as a search that found nothing.

## Standard streams

`print` and `write` write to standard output: `print` ends the line, and `write` doesn't. [`read()`](strings.md#input) reads a line of standard input. These short forms name no stream. The forms that name one take it first, so each can be called on it:

```silver
print("three lines")                     // to standard output
stdout.print("three lines")?             // the same, giving back a failure
stderr.print("warning: {path} is empty")!
val header = stdin.read()?
```

`stdin`, `stdout` and `stderr` are values every module sees. Standard error is for what's meant for the person running the program and not for whatever reads its output, and has no short form. `stdout` and `stderr` are the two values of one type, `StandardStream`, so a program can choose between them as it runs. `stdin` has a type of its own, `StandardInput`, and anywhere else to write is [a `Writer`](#streams-of-your-own) of its own type:

```silver
val sink = if quiet => stderr else stdout
sink.print("{count} files")?
```

### Reading and writing

| Over any stream to read | Gives |
| --- | --- |
| `read(source)` | The next line without its `\n` or `\r\n`, or `None` at the end: `String? ! E \| NotUtf8` |
| `readAll(source)` | The rest as text: `String ! E \| NotUtf8` |
| `readLineBytes(source)` | The next line as bytes, or `None` at the end: `[UInt8]? ! E` |
| `readBytes(source, count)` | `count` bytes, or fewer only at the end of the input: `[UInt8] ! E` |
| `readAllBytes(source)` | The rest as bytes: `[UInt8] ! E` |

| Over any stream to write | Writes, giving `Unit ! E` |
| --- | --- |
| `print(sink, value)` | The value as `print(value)` shows it, and the end of a line |
| `print(sink)` | An empty line, where `sink` is a `StandardStream` |
| `write(sink, value)` | The value alone |
| `writeBytes(sink, data)` | The bytes of a `[UInt8]` |
| `flush(sink)` | What's been held back so far |

`E` is what the stream fails with: `InputFailed` for `stdin`, and `WriteFailed` for `stdout` and `stderr`, with `standard output` or `standard error` as its path. All are members of [`IoError`](errors.md#ioerror).

- `print()`, `stdout.print()` and `stderr.print()` print an empty line. For [a stream of the program's own](#streams-of-your-own) that's `sink.print("")`, since `sink.print()` is `print(sink)`, which prints the stream itself as a value to standard output. So does `print(value)` in generic code, whatever stream `value` turns out to be.
- Bytes go out and come in as they are, on every system. The end of a line is written as `\n`, on Windows too, by `print(value)` as by the rest.
- Lines and counted bytes can be read from one stream in any order. Each goes on from where the last one stopped.
- `readBytes` with a count of 0 or less reads nothing.
- `read` consumes a line that isn't UTF-8, so the next read goes on after it.
- Output is held back and written a block at a time where that's faster, as to a pipe or a file. `flush` writes it now, which a program whose reader is waiting for an answer needs. It's written when the program ends in any case, by a panic too.
- Writing to standard error writes out what standard output holds first, so the two come out in the order they were written.
- Reading standard input does the same when standard output is a terminal, so a prompt shows before the program waits for its answer. When it isn't one, a read leaves the output held back.

This serves messages that each start with a line giving their length, from any stream to any other:

```silver
def answer<R: Reader<E>, W: Writer<F>, E, F>(source: R, sink: W): Unit ! E | F | NotUtf8 {
    while val length = source.read()? {
        val body = source.readBytes(parseInt(length) ?? 0)?
        sink.writeBytes(body)?
        sink.flush()?
    }
}

def main(): Unit ! IoError => answer(stdin, stdout)
```

### When a write fails

Naming a stream is choosing where the output goes, so those forms give back a failure, a closed pipe included. Since output is held back, a failure can be an earlier write's, given back by a later one or by `flush`. What was held back is lost once a failure is given back, and the program can go on.

`print(value)` and `write(value)` are `Unit`. When standard output can't be written, there is nothing left for them to do, so they end the program:

- A closed pipe, as in `silver run words | head -2`, ends it with status 1 and no message. The reader has what it asked for.
- Any other failure, such as a full disk, ends it with `error: couldn't write output: ` and the system's message, and status 1.

What's still held back when the program ends is written as `print(value)` would write it, so a failure then ends it the same way.

`_ = stderr.print(x)` ignores a failure, and `stderr.print(x)!` makes it a panic.

### Streams of your own

A type is a stream when it conforms to `Reader<E>` or `Writer<E>`, with an `E` of its own that says how it fails, or [`Never`](errors.md#never-as-an-error) when it can't:

```silver
interface Reader<E> {
    def readBytes(source: Self, count: Int): [UInt8] ! E
    def readLineBytes(source: Self): [UInt8]? ! E
}

interface Writer<E> {
    def writeBytes(sink: Self, data: [UInt8]): Unit ! E
    def flush(sink: Self): Unit ! E
}
```

The other functions come with the conformance. One that keeps what it's given is enough to test a function that writes:

```silver
type Sink(data: Ref<[UInt8]>)

def writeBytes(sink: Sink, data: [UInt8]): Unit => sink.data.update(held => held ~ data)
def flush(sink: Sink): Unit {}

conform Sink: Writer<Never>
```

Its functions return plain values, and so does what's called on it: `sink.print("a")` is a `Unit`, with nothing to pass on.

A stream over any other can add its own failures to those of the one it holds. Given `Zip`'s two functions:

```silver
type Zip<R>(inner: R)
type ZipError<E> = BadZip(at: Int) | Inner(cause: E)

conform<R, E> Zip<R>: Reader<ZipError<E>> when R: Reader<E>
```

## The environment

`environment(name)`, in [`std.process`](../stdlib/process.md), reads an environment variable. The environment is read where it's needed, unlike the arguments, which are a parameter of `main`: a program reads a variable rarely and by its name, where it reads its arguments as a whole.

## Open questions

- Whether an error type can choose the status its program exits with, in place of `exit`.
- A status wider than a byte on Windows, where it's 32 bits and a program may want to exit with an `HRESULT`. `exit` stays the form that means the same everywhere, and a Windows module would have its own, taking a `UInt32`.
- Arguments and environment values that aren't UTF-8, for a program that must handle any file name.
- A way to get the program's own name, for a usage message or a tool that does different things under different names.
- A pattern such as `*.txt` arrives unexpanded on Windows, where nothing expands it, and as the files it names elsewhere, where the shell does. To settle when directories are designed.
- Reading whatever has arrived without waiting for a count, for a program that reacts to part of its input.
- Files held open as streams: see [`std.file`](../stdlib/file.md#open-questions).
- Whether each test starts in an empty directory of its own. A `test` that writes a file today writes it into the directory `silver test` was run from, and two tests using one name see each other's file.

## Current implementation

[main](#main), [Arguments](#arguments) and [Standard streams](#standard-streams) are built, on both backends:

- `main` takes no parameters or one of type `[String]`, written directly or through an alias. Two parameters, a `mutable` one, or one of another type is `AG0027`.
- `silver` and `silverc` give the program what follows the file, options included, with the first `--` dropped by the rule above.
- An argument that isn't UTF-8 ends the program whether `main` takes the arguments or not. On Windows the arguments are read as UTF-16, so only an unpaired surrogate does, and the message shows it as `\u{D800}`. `silverc` and a compiled program check once the program is compiled. On Windows, where such an argument can't be passed on, `silver run` checks before it calls the compiler, so there that message comes before any about the program's source.
- A word starting `--DRT-`, which a D program's runtime would take as its own option, is the program's like any other, for `silver`, `silverc` and a compiled program.
- The streams, `Reader`, `Writer` and their functions are in `lang.io`. Each standard stream is the C library's own, whose buffer is the only one, so a [native](native.md) that uses it keeps its place among what the program reads and writes. How much output is held back is the C library's choice: a block to a pipe or a file, a line to a terminal on Linux, and nothing to a console on Windows, where standard error isn't held back anywhere.
- `print` and `write` are overloaded, so as a value either needs a function type to choose by, as in `val f: (Int) -> Unit = print`.
- In a [test](testing.md), standard input is at its end, what's written to standard output is kept with the test, and standard error is the run's own.
- Interpreted, `read(source)` and `readAll(source)` check that text is UTF-8 in Silver, so on megabytes of input they take seconds where `read()` doesn't.

[Exit status](#exit-status)'s `exit` and [The environment](#the-environment) are built, as [`std.process`](../stdlib/process.md#current-implementation) says.

A failed write by `print(value)` or `write(value)` ends the program as described above, on both backends:

- A compiled program ignores SIGPIPE, so a write to a closed pipe fails with EPIPE rather than the system killing it with a signal. On Windows the C library reports it as EPIPE or EINVAL, and both count as closed. Elsewhere the failure's `strerror` is the message, so its words are the system's.
- Output is buffered, so a failure can come at a later `print`, at the end of `main`, or in `exit`, which each end the program the same way. A panic's report and an error from `main` write out what's buffered too, but ignore a failure of that: they end the program with their own status and message. A `test` run compiled has its output carried to `silver test` as records, and a failure writing those is ignored; interpreted, a test's output is kept, not written.
- `silverc` ignores SIGPIPE too, and what it writes itself (a test report) to a closed pipe ends it with status 1 and no message. Ending this way skips C's exit flush, since the buffer holds what couldn't be written.

The exit statuses, and an error from `main`, are as described.
