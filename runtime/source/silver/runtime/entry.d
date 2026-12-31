/// The runtime linked into every compiled Silver program. It's plain D with druntime, so
/// druntime's startup runs before any Silver code and the GC is available.
///
/// Generated IR calls into it through `extern(C)` functions only. Silver types cross that
/// boundary as:
///
///   Int -> long -> i64          Bool -> bool -> i1 zeroext
///   Float -> double -> double   String -> (const(char)*, size_t) -> ptr, i64 (no terminator)
///   Unit -> no argument, `void` return
///   [T] -> (T*, size_t) -> ptr, i64
///
/// Composite values (String, Option, closures) cross as separate scalars or a pointer, never
/// as a struct by value: hand-written IR doesn't get the platform's struct-passing rules
/// applied, and the two sides would silently disagree. A String is returned through three
/// out-pointers, for the same reason, the third for the header of its buffer.
///
/// D exceptions mustn't unwind through Silver frames, which are `nounwind` whatever table they have,
/// so every `extern(C)` function is `nothrow` and turns failures, running out of memory among them,
/// into `silver_panic`.
module silver.runtime.entry;

/// What generated code defines to run the program's `main`, which the runtime calls on a thread of its own.
extern (C) void silver_main();

private enum stackSize = 256 * 1024 * 1024;
/// Room for the runtime's own frames below the deepest Silver one.
private enum margin = 1024 * 1024;

/// Every word after the program's name is the program's, so druntime doesn't take `--DRT-` options from
/// the command line. Its options from the environment are off unless a program turns them on.
extern (C) __gshared bool rt_cmdline_enabled = false;

/// The lowest address a Silver function may start at. Generated code checks it on entry,
/// and panics rather than running off the end of the stack.
extern (C) __gshared void* silver_stack_limit;

private void runProgram()
{
    ubyte marker;
    silver_stack_limit = &marker - stackSize + margin;
    silver_main();
}

/// The C `main` that generated code defines calls this, so the runtime can be a library like any other:
/// a linker looks for the entry point only in objects. It starts druntime as dmd's own `main` would.
extern (C) int silver_start(int argc, char** argv)
{
    import silver.runtime.clock : clockOutOfMemory;
    import silver.runtime.panic : outOfMemory;

    clockOutOfMemory = &outOfMemory;
    return _d_run_main(argc, argv, &runMain);
}

// dmd names the C runtime only in the object that defines `main`, which here is generated code's. So
// this object, which every program pulls out of the library, names the one dmd is configured for.
// The runtime's recipe configures it for `vcruntime140`, and with it go the Universal C Runtime, which
// is part of Windows, and the stdio functions it defines only in its headers. These are MinGW's libraries,
// which leave a program importing only `ucrtbase.dll` and the system's DLLs.
version (Windows)
{
    // First, so `memcpy` and the like come from it, which Windows has, rather than `vcruntime140.dll`,
    // which it doesn't; `vcruntime140`'s library then gives only the startup code that's linked in.
    pragma(lib, "ucrtbase");
    pragma(lib, __traits(getTargetInfo, "cppRuntimeLibrary"));
    pragma(lib, "legacy_stdio_definitions");
    pragma(lib, "oldnames");

    /// What clang calls before a frame of over a page, with its size in RAX: touches each page from the
    /// caller's stack pointer down to the frame's end, in order, so Windows' guard page grows the stack
    /// page by page. Visual Studio's C runtime has it and MinGW's import libraries don't. It moves no
    /// stack pointer and changes no register but the flags, as callers expect.
    extern (C) void __chkstk() nothrow @nogc
    {
        asm nothrow @nogc
        {
            naked;
            push RCX;
            push RAX;
            lea RCX, [RSP + 24];
            cmp RAX, 0x1000;
            jb Llast;
        Lpage:
            sub RCX, 0x1000;
            test qword ptr [RCX], RCX;
            sub RAX, 0x1000;
            cmp RAX, 0x1000;
            ja Lpage;
        Llast:
            sub RCX, RAX;
            test qword ptr [RCX], RCX;
            pop RAX;
            pop RCX;
            ret;
        }
    }
}

private alias MainFunction = extern (C) int function(char[][] args);
private extern (C) int _d_run_main(int argc, char** argv, MainFunction mainFunction);

private extern (C) int runMain(char[][] args)
{
    import core.stdc.stdio : fprintf, stderr;
    import core.thread : Thread;
    import silver.runtime.arguments : takeArguments;
    import silver.runtime.io : flushOutput, openStreams;
    import silver.runtime.memory : takeHeap;

    takeHeap();
    ignoreClosedPipes();
    openStreams();
    // As an error returned from `main` is reported.
    if (auto mistake = takeArguments(cast(string[]) args))
    {
        fprintf(stderr, "error: %.*s\n", cast(int) mistake.length, mistake.ptr);
        return 1;
    }
    auto thread = new Thread(&runProgram, stackSize);
    thread.start();
    thread.join();
    flushOutput();
    return 0;
}

/// A write to a closed pipe then fails with EPIPE, which the write reports, rather than killing the process.
private void ignoreClosedPipes() nothrow @nogc
{
    version (Posix)
    {
        import core.sys.posix.signal : SIG_IGN, SIGPIPE, signal;

        signal(SIGPIPE, SIG_IGN);
    }
}
