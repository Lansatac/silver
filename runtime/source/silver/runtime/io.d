/// `lang.io`'s intrinsics, and `lang.file`'s. Lowering formats what the printing ones are given, so they write a String.
module silver.runtime.io;

import core.exception : OutOfMemoryError;

import silver.runtime.buffer : newString;
import silver.runtime.registers : SavedRegisters, silver_save_registers;
import silver.runtime.outputerror : describeOutputError;
import silver.runtime.panic : outOfMemory, panic;
import silver.runtime.streams : carryBytes, Failure, InputStream, OutputStream;
import silver.runtime.testing : testing, testOutput;

/// The program's streams, over C's own, which natives use: a native's `puts` and `print` come out in the order
/// they were made, and C's library decides the buffering, in blocks to a file or a pipe, by line to a terminal on
/// glibc, and not at all to a character device on Windows. C leaves standard error unbuffered.
private __gshared InputStream standardInput;
private __gshared OutputStream standardOutput;
private __gshared OutputStream standardError;

/// Before anything uses the streams.
void openStreams() nothrow @nogc
{
    import core.stdc.stdio : stderr, stdin, stdout;

    standardInput.file = stdin;
    standardOutput.file = stdout;
    standardError.file = stderr;
    carryBytes(stdin);
    carryBytes(stdout);
    carryBytes(stderr);
}

extern (C) nothrow:

void silver_write(const(char)* data, size_t length) { output(data[0 .. length], false); }
void silver_print(const(char)* data, size_t length) { output(data[0 .. length], true); }
void silver_eprint(const(char)* data, size_t length) { errorOutput(data[0 .. length], false); }
void silver_eprintl(const(char)* data, size_t length) { errorOutput(data[0 .. length], true); }

/// `readLine` in `lang.io`: 0 and the line, 1 at the end of input, 2 for a line that isn't UTF-8 when `text`
/// asks for it (the line is consumed), or 3 and the system's message. The String is copied into a buffer (see
/// `silver.runtime.buffer`), since every String on the heap must be in one.
int silver_readLine(bool text, const(char)** data, size_t* length)
{
    import silver.runtime.streams : LineStatus;
    import std.utf : UTFException, validate;

    enum read = 0, end = 1, notUtf8 = 2;
    SavedRegisters saved = void;
    silver_save_registers(&saved);
    *data = null;
    *length = 0;
    // A test has no input.
    if (testing) return end;
    standardOutput.settleIfTerminal();
    const(ubyte)[] line;
    Failure failure;
    final switch (standardInput.readLine(line, failure))
    {
        case LineStatus.end: return end;
        case LineStatus.outOfMemory: outOfMemory();
        case LineStatus.failed: return failed(failure, data, length);
        case LineStatus.line: break;
    }
    try
    {
        if (text)
        {
            try validate(cast(const(char)[]) line);
            catch (UTFException) return notUtf8;
        }
        newString(cast(const(char)[]) line, data, length);
        return read;
    }
    catch (OutOfMemoryError)
    {
        outOfMemory();
    }
    catch (Exception e)
    {
        panic("couldn't read input: " ~ e.msg);
    }
    return read;
}

/// `readCount` in `lang.io`: 0 and the bytes, or 3 and the system's message.
int silver_readCount(long count, const(char)** data, size_t* length)
{
    import silver.runtime.streams : readCount;

    SavedRegisters saved = void;
    silver_save_registers(&saved);
    *data = null;
    *length = 0;
    if (testing || count <= 0) return 0;
    standardOutput.settleIfTerminal();
    Failure failure;
    auto bytes = readCount(standardInput, cast(size_t) count, (size_t size) => cast(ubyte[]) room(size), failure);
    if (failure) return failed(failure, data, length);
    // Much less than was asked for doesn't keep the room made for it.
    if (bytes.length < count && bytes.length < 1024)
    {
        newString(cast(const(char)[]) bytes, data, length);
        return 0;
    }
    *data = cast(const(char)*) bytes.ptr;
    *length = bytes.length;
    return 0;
}

/// `writeStandard` in `lang.io`: 0, or 3 and the system's message. Standard output goes first when it's standard
/// error that's written, so what the two hold comes out in the order it was written.
int silver_writeStandard(bool error, const(ubyte)* data, size_t dataLength, const(char)** message, size_t* messageLength)
{
    SavedRegisters saved = void;
    silver_save_registers(&saved);
    *message = null;
    *messageLength = 0;
    auto text = cast(const(char)[]) data[0 .. dataLength];
    Failure failure;
    if (error)
    {
        standardOutput.settle();
        failure = standardError.write(text);
    }
    else if (testing) testedOutput(text, false);
    else failure = standardOutput.write(text);
    return failure ? failed(failure, message, messageLength) : 0;
}

/// `flushStandard` in `lang.io`: 0, or 3 and the system's message.
int silver_flushStandard(bool error, const(char)** message, size_t* messageLength)
{
    SavedRegisters saved = void;
    silver_save_registers(&saved);
    *message = null;
    *messageLength = 0;
    auto failure = error ? standardError.flush() : standardOutput.flush();
    return failure ? failed(failure, message, messageLength) : 0;
}

/// `readWhole` in `lang.file`: a `FileStatus`, with the file or the system's message through the
/// out slots.
int silver_readWhole(const(char)* path, size_t pathLength, bool text, const(char)** data, size_t* length)
{
    import silver.runtime.files : FileStatus, readWhole;

    SavedRegisters saved = void;
    silver_save_registers(&saved);
    *data = null;
    *length = 0;
    try
    {
        // Read straight into a buffer of Silver's, so the file is held once.
        auto outcome = readWhole(path[0 .. pathLength], text, (size_t size) {
            return room(size);
        });
        if (outcome.status == FileStatus.done)
        {
            *data = outcome.text.ptr;
            *length = outcome.text.length;
        }
        else
        {
            newString(outcome.text, data, length);
        }
        return outcome.status;
    }
    catch (OutOfMemoryError)
    {
        outOfMemory();
    }
    return FileStatus.failed;
}

/// `writeWhole` in `lang.file`: a `FileStatus`, with the system's message through the out slots
/// when it failed.
int silver_writeWhole(const(char)* path, size_t pathLength, const(ubyte)* data, size_t dataLength, bool append,
    const(char)** message, size_t* messageLength)
{
    import silver.runtime.files : FileStatus, writeWhole;

    SavedRegisters saved = void;
    silver_save_registers(&saved);
    *message = null;
    *messageLength = 0;
    try
    {
        auto outcome = writeWhole(path[0 .. pathLength], data[0 .. dataLength], append);
        newString(outcome.text, message, messageLength);
        return outcome.status;
    }
    catch (OutOfMemoryError)
    {
        outOfMemory();
    }
    return FileStatus.failed;
}

bool silver_exists(const(char)* path, size_t length)
{
    import silver.runtime.files : pathExists;

    SavedRegisters saved = void;
    silver_save_registers(&saved);
    try return pathExists(path[0 .. length]);
    catch (OutOfMemoryError)
    {
        outOfMemory();
    }
    return false;
}

// With C's linkage a helper takes its name from the C library: `write` here was the one files.d's
// `write` called on Linux.
extern (D):

/// `size` bytes of a new buffer of Silver's, for the caller to fill.
private char[] room(size_t size)
{
    import silver.runtime.buffer : silver_string_append;

    const(char)* made;
    size_t length;
    silver_string_append(null, 0, null, size, false, &made, &length);
    return (cast(char*) made)[0 .. length];
}

/// A failure as the status and message `lang.io`'s intrinsics give one.
private int failed(Failure failure, const(char)** message, size_t* length)
{
    enum failed = 3;
    auto described = describeOutputError(failure.error, failure.system);
    newString(described.message, message, length);
    return failed;
}

/// What `print` and `write` write. Flushed by `flushOutput` where the program ends, which ends it if it fails, and
/// before a panic or an error from `main` is reported.
private void output(const(char)[] text, bool newline)
{
    if (testing)
    {
        testedOutput(text, newline);
        return;
    }
    if (auto failure = standardOutput.writeText(text, newline)) endAfterFailedWrite(failure);
}

/// What `eprint` and `eprintl` write. A failure is ignored.
private void errorOutput(const(char)[] text, bool newline)
{
    standardOutput.settle();
    standardError.writeText(text, newline);
}

private void testedOutput(const(char)[] text, bool newline)
{
    SavedRegisters saved = void;
    silver_save_registers(&saved);
    try testOutput(newline ? text ~ "\n" : text);
    catch (OutOfMemoryError)
    {
        outOfMemory();
    }
}

/// Writes out what's buffered as the program ends, and ends it as a failed write does if that fails: a failure
/// of an earlier `print` can come out now.
void flushOutput() nothrow @nogc
{
    if (auto failure = standardOutput.flush()) endAfterFailedWrite(failure);
}

/// A failed write to standard output ends the program: a closed pipe with status 1 and no message, since
/// the reader has what it asked for, anything else with the system's message and status 1. The runtime
/// ignores SIGPIPE so that the write fails with EPIPE rather than the system killing the process.
/// `outputerror.d` says what counts as closed.
private noreturn endAfterFailedWrite(Failure failure) nothrow @nogc
{
    import core.stdc.stdio : fprintf, stderr;
    import core.stdc.stdlib : exit;

    auto described = describeOutputError(failure.error, failure.system);
    if (!described.closedPipe)
        fprintf(stderr, "error: couldn't write output: %.*s\n", cast(int) described.message.length, described.message.ptr);
    exit(1);
}
