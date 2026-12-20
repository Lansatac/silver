/// Whether the stack of the thread checking a program is nearly used up, for work that recurses
/// as deep as the program's declarations nest to stop with a diagnostic rather than overflow. The
/// stack's bounds are the system's, so the check holds on any thread, whatever its size.
module silver.sema.stack;

/// The most room left for the work between two checks and for reporting after one fails.
private enum margin = 1024 * 1024;

/// The lowest address a check allows on this thread, once it's known.
private size_t limit;
private bool limitKnown;

bool stackNearlyFull()
{
    ubyte marker;
    if (!limitKnown)
    {
        limit = lowestAllowed();
        limitKnown = true;
    }
    return cast(size_t) &marker < limit;
}

/// The bottom of this thread's stack with room to spare above it: the margin, or a quarter of a
/// stack smaller than four of them. Zero where the system doesn't say.
private size_t lowestAllowed()
{
    size_t low, high;
    version (Windows)
    {
        GetCurrentThreadStackLimits(&low, &high);
    }
    else version (linux)
    {
        import core.sys.posix.pthread : pthread_attr_destroy, pthread_attr_getstack, pthread_attr_t, pthread_self;

        pthread_attr_t attr;
        if (pthread_getattr_np(pthread_self(), &attr) != 0) return 0;
        scope (exit) pthread_attr_destroy(&attr);
        void* base;
        size_t size;
        if (pthread_attr_getstack(&attr, &base, &size) != 0) return 0;
        low = cast(size_t) base;
        high = low + size;
    }
    else version (OSX)
    {
        import core.sys.darwin.pthread : pthread_get_stackaddr_np, pthread_get_stacksize_np;
        import core.sys.posix.pthread : pthread_self;

        high = cast(size_t) pthread_get_stackaddr_np(pthread_self());
        low = high - pthread_get_stacksize_np(pthread_self());
    }
    else
    {
        return 0;
    }
    auto room = high - low;
    return low + (room / 4 < margin ? room / 4 : margin);
}

version (Windows)
{
    private extern (Windows) void GetCurrentThreadStackLimits(size_t* low, size_t* high) nothrow @nogc;
}
else version (linux)
{
    import core.sys.posix.pthread : pthread_attr_t, pthread_t;

    private extern (C) int pthread_getattr_np(pthread_t thread, pthread_attr_t* attr) nothrow @nogc;
}

version (Windows) version = Known;
version (linux) version = Known;
version (OSX) version = Known;

version (Known)
@("a thread's stack is found nearly full before it overflows, and not while there's room")
unittest
{
    import core.thread : Thread;

    bool full, shallow;
    size_t depth;
    void dive()
    {
        ubyte[1024] frame;
        frame[0] = 1;
        if (stackNearlyFull())
        {
            full = true;
            return;
        }
        depth++;
        dive();
    }
    auto thread = new Thread({ shallow = !stackNearlyFull(); dive(); }, 16 * 1024 * 1024);
    thread.start();
    thread.join();
    assert(shallow && full);
    assert(depth > 1000);
}
