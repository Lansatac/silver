/// The CPU time the calling thread has used. Unlike the time on a clock it doesn't grow while
/// other processes have the machine, so tests that bound how long checking takes measure with it.
module silver.sema.cputime;

import core.time : Duration, hnsecs, nsecs, seconds;

Duration threadCpuTime() nothrow @nogc
{
    version (Windows)
    {
        import core.sys.windows.winbase : FILETIME, GetCurrentThread, GetThreadTimes;

        FILETIME creation, exit, kernel, user;
        if (!GetThreadTimes(GetCurrentThread(), &creation, &exit, &kernel, &user)) assert(0, "GetThreadTimes failed");
        static long ticks(FILETIME t) => cast(long)((cast(ulong) t.dwHighDateTime << 32) | t.dwLowDateTime);
        return hnsecs(ticks(kernel) + ticks(user));
    }
    else
    {
        import core.sys.posix.time : clock_gettime, CLOCK_THREAD_CPUTIME_ID, timespec;

        timespec now;
        if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) != 0) assert(0, "clock_gettime failed");
        return seconds(now.tv_sec) + nsecs(now.tv_nsec);
    }
}

/// The CPU time used since it was started, as `StopWatch` gives the time on a clock.
struct CpuTimer
{
    private Duration start;

    static CpuTimer started() => CpuTimer(threadCpuTime());

    Duration peek() const => threadCpuTime() - start;

    void reset()
    {
        start = threadCpuTime();
    }
}

@("a thread's CPU time grows with work it does, and not while it sleeps")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;

    auto timer = CpuTimer.started();
    Thread.sleep(200.msecs);
    assert(timer.peek < 100.msecs, "slept");
    timer.reset();
    ulong x = 1;
    while (timer.peek < 50.msecs) x = x * 6364136223846793005 + 1;
    assert(timer.peek >= 50.msecs && x != 0);
}
