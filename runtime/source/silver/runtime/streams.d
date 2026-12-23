/// The standard streams as bytes, for the runtime and the interpreter alike, each over the C library's own
/// stream: its buffer is the only one, so lines and counted bytes can be taken in any order, and what a native
/// reads or writes keeps its place among what the program does. Nothing here allocates from the collector.
module silver.runtime.streams;

import core.stdc.errno : EINTR, errno;
import core.stdc.stdio : clearerr, EOF, ferror, fflush, FILE, fread;

import silver.runtime.outputerror : systemError;

/// `count` bytes from `input`, or fewer at the end of it, in memory `make` gives for a size. `count` is only what the
/// program asked for, so memory for it is made as the bytes come.
ubyte[] readCount(ref InputStream input, size_t count, scope ubyte[] delegate(size_t) nothrow make,
    out Failure failure) nothrow
{
    enum first = 64 * 1024;
    auto room = make(count < first ? count : first);
    auto got = input.read(room, failure);
    while (!failure && got == room.length && got < count)
    {
        auto wider = make(count - got < got ? count : got * 2);
        wider[0 .. got] = room[];
        room = wider;
        got += input.read(room[got .. $], failure);
    }
    return room[0 .. got];
}

nothrow @nogc:

/// What went wrong with a read or a write, if anything did, as `describeOutputError` takes it.
struct Failure
{
    bool failed;
    int error;
    uint system;

    bool opCast(T : bool)() const nothrow @nogc { return failed; }

    /// The C library's last failure. Read right after the call that failed.
    private static Failure last() nothrow @nogc { return Failure(true, errno, systemError); }
}

/// A stream the program writes to.
struct OutputStream
{
    FILE* file;
    /// The failure of a `settle`, until something can report it.
    private Failure unreported;
    private Terminal terminal;

nothrow @nogc:

    /// `data` is buffered as the C library sees fit, so a failure may be an earlier write's. What was
    /// buffered is gone once one is reported.
    Failure write(const(void)[] data)
    {
        if (unreported) return reported();
        if (data.length == 0 || writeOut(data) == data.length) return Failure.init;
        return failure();
    }

    /// `write`, with the end of a line after `text` if `newline`. A short line is one write.
    Failure writeText(const(char)[] text, bool newline)
    {
        import core.stdc.string : memcpy;

        enum room = 256;
        if (newline && text.length < room)
        {
            char[room] line = void;
            memcpy(line.ptr, text.ptr, text.length);
            line[text.length] = '\n';
            return write(line[0 .. text.length + 1]);
        }
        auto failure = write(text);
        if (failure || !newline) return failure;
        return write("\n");
    }

    Failure flush()
    {
        if (unreported) return reported();
        return fflush(file) == 0 ? Failure.init : failure();
    }

    /// Flushes on behalf of another stream, whose caller isn't told of a failure here: the next `write` or
    /// `flush` is.
    void settle()
    {
        if (!unreported) unreported = flush();
    }

    /// Writes out a prompt before a read waits for its answer. A pipe or a file is left buffered, or a loop
    /// over the input would flush for each line.
    void settleIfTerminal()
    {
        if (isTerminal) settle();
    }

    private bool isTerminal()
    {
        if (terminal == Terminal.unknown) terminal = isTerminalFile(file) ? Terminal.yes : Terminal.no;
        return terminal == Terminal.yes;
    }

    private Failure reported()
    {
        auto failure = unreported;
        unreported = Failure.init;
        return failure;
    }

    private Failure failure()
    {
        auto failure = Failure.last;
        discardBuffer(file);
        clearerr(file);
        return failure;
    }

    /// Unlocked: no other thread writes to the stream (`notes/runtime.md`).
    private size_t writeOut(const(void)[] data)
    {
        version (CRuntime_Microsoft)
        {
            import core.stdc.stdio : fwrite;

            // The UCRT gives a character device no buffer. `fwrite` then buffers for the length of the call, so
            // the call is one write, where `_fwrite_nolock` makes two.
            if (isTerminal) return fwrite(data.ptr, 1, data.length, file);
            return _fwrite_nolock(data.ptr, 1, data.length, file);
        }
        else version (CRuntime_Glibc)
        {
            return fwrite_unlocked(data.ptr, 1, data.length, file);
        }
        else
        {
            import core.stdc.stdio : fwrite;

            return fwrite(data.ptr, 1, data.length, file);
        }
    }
}

/// How `InputStream.readLine` went.
enum LineStatus
{
    line,
    end,
    failed,
    outOfMemory,
}

/// A stream the program reads.
struct InputStream
{
    FILE* file;
    private ubyte* line;
    private size_t lineRoom;

nothrow @nogc:

    /// Fills `room`, or as much of it as there is before the end of the input or a failure, and returns how much.
    size_t read(ubyte[] room, out Failure failure)
    {
        size_t got = 0;
        while (got < room.length)
        {
            got += fread(room.ptr + got, 1, room.length - got, file);
            if (got == room.length || !ferror(file)) break;
            if (failedRead(failure)) break;
        }
        return got;
    }

    /// The next line without its `\n` or `\r\n`, in memory the next call reuses.
    LineStatus readLine(out const(ubyte)[] text, out Failure failure)
    {
        import core.stdc.stdlib : realloc;

        size_t length = 0;
        while (true)
        {
            auto next = nextByte(file);
            if (next == EOF)
            {
                if (ferror(file))
                {
                    if (failedRead(failure)) return LineStatus.failed;
                    continue;
                }
                if (length == 0) return LineStatus.end;
                break;
            }
            if (next == '\n')
            {
                if (length > 0 && line[length - 1] == '\r') length--;
                break;
            }
            if (length == lineRoom)
            {
                auto room = lineRoom == 0 ? 256 : lineRoom * 2;
                auto wider = cast(ubyte*) realloc(line, room);
                if (wider is null) return LineStatus.outOfMemory;
                line = wider;
                lineRoom = room;
            }
            line[length++] = cast(ubyte) next;
        }
        text = line[0 .. length];
        return LineStatus.line;
    }

    /// Gives back what `readLine` used. The stream stays open.
    void release()
    {
        import core.stdc.stdlib : free;

        free(line);
        line = null;
        lineRoom = 0;
    }

    /// Whether the failure `file` has just had is one to report. An interrupted read is to be made again.
    private bool failedRead(out Failure failure)
    {
        auto last = Failure.last;
        clearerr(file);
        if (last.error == EINTR) return false;
        failure = last;
        return true;
    }
}

/// Has `file` carry bytes as they are, which only Windows wouldn't: its text mode writes a `\n` as two bytes, and
/// reading drops a `\r` before one and ends at a Ctrl-Z.
void carryBytes(FILE* file)
{
    version (Windows)
    {
        enum _O_BINARY = 0x8000;
        fflush(file);
        _setmode(_fileno(file), _O_BINARY);
    }
}

private enum Terminal : ubyte
{
    unknown,
    no,
    yes,
}

/// On Windows, whether it's any character device, `NUL` among them.
private bool isTerminalFile(FILE* file)
{
    version (Windows)
    {
        return _isatty(_fileno(file)) != 0;
    }
    else
    {
        import core.sys.posix.stdio : fileno;
        import core.sys.posix.unistd : isatty;

        return isatty(fileno(file)) != 0;
    }
}

/// Drops what a failed write left in `file`'s buffer, so it isn't written later or reported twice.
private void discardBuffer(FILE* file)
{
    // The UCRT empties the buffer before it writes it, but a write that overflowed one has put its next byte there.
    version (CRuntime_Microsoft) fflush(file);
    else version (CRuntime_Glibc) __fpurge(file);
    else version (CRuntime_Musl) __fpurge(file);
    else fpurge(file);
}

version (Windows)
{
    private extern (C) int _fileno(FILE* stream);
    private extern (C) int _isatty(int descriptor);
    private extern (C) int _setmode(int descriptor, int mode);
    private extern (C) size_t _fwrite_nolock(const(void)* data, size_t size, size_t count, FILE* stream);
    private extern (C) int _fgetc_nolock(FILE* stream);

    private alias nextByte = _fgetc_nolock;
}
else
{
    import core.sys.posix.stdio : getc_unlocked;

    private alias nextByte = getc_unlocked;

    version (CRuntime_Glibc)
    {
        private extern (C) size_t fwrite_unlocked(const(void)* data, size_t size, size_t count, FILE* stream);
        private extern (C) void __fpurge(FILE* stream);
    }
    else version (CRuntime_Musl) private extern (C) void __fpurge(FILE* stream);
    else private extern (C) int fpurge(FILE* stream);
}
