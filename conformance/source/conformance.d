module conformance;

version (unittest)
{
    import std.algorithm : canFind, filter, map, sort;
    import std.array : array, join;
    import std.conv : to;
    import std.exception : collectException;
    import std.file : dirEntries, exists, mkdirRecurse, readBytes = read, readText, rmdirRecurse, SpanMode, tempDir, write;
    import std.parallelism : taskPool;
    import std.path : baseName, buildNormalizedPath, buildPath, dirName, dirSeparator, stripExtension;
    import std.process : Config, environment, pipeProcess, Redirect, thisProcessID, wait;
    import std.range : chunks, front;
    import std.stdio : File, stdin, writeln;
    import std.string : lineSplitter, replace, startsWith, strip;
    import silver.ast : Diagnostic, DiagnosticException, formatDiagnostic, Program, SourceContext;
    import silver.codegen : executablePath, findToolchain, generate, linkExecutable, Optimization, Toolchain;
    import silver.core : lowerProgram, CoreProgram = Program;
    import silver.interpreter : Evaluator, panicReport, panicStatus, ProgramExited, ProgramFailed;
    import silver.loader : describePackages, describeScriptHomes, isCompanionFile, load, Packages, standardLibraryPath;
    import silver.sema : analyze, Analysis, Target;
    import silver.testing : report, runFile, succeeded, TestBackend, testFiles;

    string conformanceDirectory()
    {
        return buildNormalizedPath(dirName(__FILE_FULL_PATH__), "..");
    }

    struct Case
    {
        string name;
        string sourcePath;
        /// What the program prints; for a panic case, what it prints before panicking.
        string expected;
        /// The panic message, from `.panic`. Only `panics/` cases have one.
        string panicMessage;
        /// The error `main` returns, as printed, from `.error`. Only `errors/` cases have one.
        string errorMessage;
        /// The program's standard input, from `.stdin`. Null when the case has none.
        string inputPath;
        /// The program's arguments, from `.args`, one to a line, so an empty line is an empty argument.
        string[] arguments;
        /// The `.stderr` file, which holds what the program writes to standard error. Null when the case has
        /// none, and then standard error is mixed into the output a case compares.
        string standardErrorPath;
        /// The status the program exits with, from `.status`. Only `exits/` cases have one.
        int exitStatus = -1;
    }

    /// Why `actual` isn't what `c` expects on standard error, or null if it is or the case doesn't say.
    string compareStandardError(Case c, string actual)
    {
        if (c.standardErrorPath is null) return null;
        auto expected = exactText(c.standardErrorPath);
        if (actual == expected) return null;
        return "standard error differs.\n--- expected\n" ~ expected ~ "\n--- actual\n" ~ actual;
    }

    /// The arguments in the `.args` file at `path`: each line, without its `\n` or `\r\n`.
    string[] argumentsIn(string path)
    {
        import std.string : chomp, indexOf;

        auto text = cast(string) readBytes(path);
        string[] lines;
        while (text.length > 0)
        {
            auto end = text.indexOf('\n');
            if (end < 0) end = text.length;
            lines ~= text[0 .. end].chomp("\r");
            text = text[end == text.length ? end : end + 1 .. $];
        }
        return lines;
    }

    /// Why the shared libraries of conformance/clibraries/ couldn't be built, or null once they have been.
    __gshared string cLibrariesProblem;

    /// Builds each C file in conformance/clibraries/ with clang into a shared library named after it,
    /// which a case can name in `native library`, once for this process, and makes the directory it's in
    /// one where the linker, the system's loader and so the interpreter look. Returns why it couldn't, or
    /// null.
    string cLibrariesBuilt()
    {
        import std.concurrency : initOnce;

        __gshared bool built;
        initOnce!built({
            cLibrariesProblem = buildCLibraries();
            if (cLibrariesProblem !is null)
            {
                writeln("    note: ", cLibrariesProblem, " A case calling a library of conformance/clibraries/ fails.");
            }
            return true;
        }());
        return cLibrariesProblem;
    }

    enum cLibraryPrefix = "silver-conformance-clibraries-";

    /// Where the process `pid` builds the libraries of conformance/clibraries/.
    string cLibraryDirectory(int pid)
    {
        return buildPath(tempDir, cLibraryPrefix ~ pid.to!string);
    }

    /// This process's directory of built libraries, once it has one.
    __gshared string builtLibraries;

    /// Removes the library directories of processes that have ended, which on Windows couldn't remove
    /// their own while their libraries were loaded, or that were killed.
    void removeDeadLibraryDirectories()
    {
        import std.conv : ConvException;

        foreach (entry; dirEntries(tempDir, cLibraryPrefix ~ "*", SpanMode.shallow))
        {
            int pid;
            try pid = baseName(entry.name)[cLibraryPrefix.length .. $].to!int;
            catch (ConvException) continue;
            if (pid != thisProcessID && !isRunning(pid)) collectException(rmdirRecurse(entry.name));
        }
    }

    bool isRunning(int pid)
    {
        version (Windows)
        {
            import core.sys.windows.winbase : CloseHandle, GetExitCodeProcess, OpenProcess, STILL_ACTIVE;
            import core.sys.windows.winnt : PROCESS_QUERY_INFORMATION;

            auto process = OpenProcess(PROCESS_QUERY_INFORMATION, false, pid);
            if (process is null) return false;
            scope (exit) CloseHandle(process);
            uint status;
            return GetExitCodeProcess(process, &status) && status == STILL_ACTIVE;
        }
        else return exists("/proc/" ~ pid.to!string);
    }

    /// Removes this process's libraries as it ends, unloading them first on Windows, where a loaded one
    /// can't be removed.
    shared static ~this()
    {
        if (builtLibraries is null) return;
        version (Windows)
        {
            import core.sys.windows.winbase : FreeLibrary, GetModuleHandleW;
            import std.utf : toUTF16z;

            foreach (entry; dirEntries(builtLibraries, "*.dll", SpanMode.shallow))
            {
                for (auto module_ = GetModuleHandleW(entry.name.toUTF16z); module_ !is null;
                    module_ = GetModuleHandleW(entry.name.toUTF16z))
                {
                    if (!FreeLibrary(module_)) break;
                }
            }
        }
        collectException(rmdirRecurse(builtLibraries));
    }

    string buildCLibraries()
    {
        import std.process : execute;

        Toolchain toolchain;
        if (auto missing = findToolchain(toolchain)) return missing;
        removeDeadLibraryDirectories();
        // The process's own, since a library another process has loaded can't be replaced on Windows.
        auto directory = cLibraryDirectory(thisProcessID);
        if (exists(directory)) rmdirRecurse(directory);
        mkdirRecurse(directory);
        builtLibraries = directory;
        foreach (entry; dirEntries(buildPath(conformanceDirectory, "clibraries"), "*.c", SpanMode.shallow))
        {
            auto name = baseName(entry.name).stripExtension;
            version (Windows)
            {
                // Linked with no C runtime, as the libraries use none, so Visual Studio isn't needed.
                auto objPath = buildPath(directory, name ~ ".obj");
                auto compiled = execute([toolchain.clang, "-c", "-ffreestanding", "-o", objPath, entry.name]);
                if (compiled.status != 0) return "clang couldn't compile " ~ entry.name ~ ":\n" ~ compiled.output;
                auto linked = execute([toolchain.lld, "/nologo", "/dll", "/noentry", "/nodefaultlib",
                    "/out:" ~ buildPath(directory, name ~ ".dll"), "/implib:" ~ buildPath(directory, name ~ ".lib"), objPath]);
                if (linked.status != 0) return "lld-link couldn't link " ~ entry.name ~ ":\n" ~ linked.output;
            }
            else
            {
                import core.sys.posix.dlfcn : dlopen, RTLD_GLOBAL, RTLD_NOW;
                import std.string : toStringz;

                auto file = "lib" ~ name ~ ".so";
                auto path = buildPath(directory, file);
                auto built = execute([toolchain.clang, "-shared", "-fPIC", "-ffreestanding", "-Wl,-soname," ~ file, "-o",
                    path, entry.name]);
                if (built.status != 0) return "clang couldn't build " ~ entry.name ~ ":\n" ~ built.output;
                // The loader read LD_LIBRARY_PATH when this process started, so the interpreter running in it
                // finds the library by name only because it's already loaded under that name.
                if (dlopen(path.toStringz, RTLD_NOW | RTLD_GLOBAL) is null) return "couldn't load " ~ path;
            }
        }
        void putFirst(string variable)
        {
            version (Windows) enum separator = ";";
            else enum separator = ":";
            auto rest = environment.get(variable, "");
            environment[variable] = rest.length == 0 ? directory : directory ~ separator ~ rest;
        }
        version (Windows)
        {
            putFirst("PATH");
            putFirst("LIB");
        }
        else
        {
            putFirst("LIBRARY_PATH");
            putFirst("LD_LIBRARY_PATH");
        }
        return null;
    }

    /// The case filter from `SILVER_CONFORMANCE_CASES`, or none: comma-separated globs, each matched
    /// against a case's name (`list-sum`) and against its directory and name (`panics/index-*`).
    string[] caseFilter()
    {
        import std.algorithm : splitter;

        return environment.get("SILVER_CONFORMANCE_CASES", "").splitter(',').map!(p => p.strip).filter!(p => p.length > 0).array;
    }

    bool selected(string directory, string name, const string[] filter)
    {
        import std.path : globMatch;

        return filter.length == 0 || filter.canFind!(pattern => globMatch(name, pattern) || globMatch(directory ~ "/" ~ name, pattern));
    }

    /// The names of the `*.ag` cases in `directory` under conformance/, without companion test files.
    string[] caseNames(string directory)
    {
        string[] names;
        foreach (entry; dirEntries(buildPath(conformanceDirectory, directory), "*.ag", SpanMode.shallow))
        {
            // Loaded with the case it's the companion test file of.
            if (!isCompanionFile(entry.name)) names ~= baseName(entry.name).stripExtension;
        }
        return names;
    }

    /// With a filter set, each of its patterns has to select a case somewhere, so a misspelled one
    /// fails instead of running nothing and passing.
    void checkFilterMatches(const string[] filter)
    {
        foreach (pattern; filter)
        {
            bool found;
            foreach (directory; ["tests", "panics", "errors", "exits", "rejected", "testing"])
            {
                found = found || caseNames(directory).canFind!(name => selected(directory, name, [pattern]));
            }
            assert(found, "SILVER_CONFORMANCE_CASES: no case matches `" ~ pattern ~ "`");
        }
    }

    /// Every `*.ag` in `directory` under conformance/ with its `.expected` output, sorted by name,
    /// only those `SILVER_CONFORMANCE_CASES` selects when it's set.
    Case[] casesIn(string directory)
    {
        cLibrariesBuilt();
        auto filter = caseFilter;
        checkFilterMatches(filter);
        auto casesDirectory = buildPath(conformanceDirectory, directory);
        Case[] result;
        foreach (entry; dirEntries(casesDirectory, "*.ag", SpanMode.shallow))
        {
            // Loaded with the case it's the companion test file of.
            if (isCompanionFile(entry.name)) continue;
            auto name = baseName(entry.name).stripExtension;
            if (!selected(directory, name, filter)) continue;
            auto expectedPath = buildPath(casesDirectory, name ~ ".expected");
            assert(exists(expectedPath), "Missing expected output file for " ~ entry.name);
            auto panicPath = buildPath(casesDirectory, name ~ ".panic");
            auto panicMessage = exists(panicPath) ? readText(panicPath).strip : null;
            auto errorPath = buildPath(casesDirectory, name ~ ".error");
            auto errorMessage = exists(errorPath) ? readText(errorPath).strip : null;
            auto inputPath = buildPath(casesDirectory, name ~ ".stdin");
            auto argumentsPath = buildPath(casesDirectory, name ~ ".args");
            auto standardErrorPath = buildPath(casesDirectory, name ~ ".stderr");
            auto statusPath = buildPath(casesDirectory, name ~ ".status");
            result ~= Case(name, entry.name, exactText(expectedPath), panicMessage, errorMessage,
                exists(inputPath) ? inputPath : null, exists(argumentsPath) ? argumentsIn(argumentsPath) : null,
                exists(standardErrorPath) ? standardErrorPath : null,
                exists(statusPath) ? readText(statusPath).strip.to!int : -1);
        }
        assert(result.length > 0 || filter.length > 0, "No conformance .ag files were found in " ~ directory);
        return result.sort!((a, b) => a.name < b.name).release;
    }

    /// Programs that run to the end.
    Case[] cases()
    {
        return casesIn("tests");
    }

    /// Programs that fail at runtime. Both backends must report the same message and stop
    /// with a failing status, after printing the same output.
    Case[] panicCases()
    {
        return casesIn("panics");
    }

    /// Programs whose `main` returns an error. Both backends must print it after the same output
    /// and exit with status 1.
    Case[] errorCases()
    {
        return casesIn("errors");
    }

    /// Programs that call `exit`. Both backends must print the same output and exit with the status
    /// in `.status`, which may be any, 0 and 1 included.
    Case[] exitCases()
    {
        return casesIn("exits");
    }

    /// Programs the compiler rejects, in sema or at a syntax error, whose `.expected` is each error
    /// as `code: message`, with each path relative to rejected/ and written with `/`. Neither backend
    /// sees them.
    Case[] rejectedCases()
    {
        return casesIn("rejected");
    }

    /// Analyzes the rejected case `c`, and returns why it wasn't rejected as expected, or null.
    string runRejected(Case c)
    {
        auto context = new SourceContext();
        Program program;
        Analysis analysis;
        const(Diagnostic)[] errors;
        try
        {
            if (loadAndAnalyze(c, context, program, analysis) is null) return "expected `" ~ c.expected.strip ~ "`, but it was accepted";
            errors = context.collector.errors.array;
        }
        catch (DiagnosticException e)
        {
            // A syntax error in the case's own file is thrown rather than collected.
            errors = [e.diagnostic];
        }
        auto reported = errors.map!(d => cast(string) d.code ~ ": " ~ d.message).join("\n").replace(dirName(c.sourcePath) ~ dirSeparator, "");
        auto expected = c.expected.strip;
        // The same change on both sides, so a message with a backslash in it (an escape) still matches.
        version (Windows)
        {
            reported = reported.replace(dirSeparator, "/");
            expected = expected.replace(dirSeparator, "/");
        }
        return reported == expected ? null : "expected `" ~ c.expected.strip ~ "`, got `" ~ reported ~ "`";
    }

    /// Programs run for their tests, whose `.expected` is what `silver test` reports, with each
    /// location relative to testing/.
    Case[] testingCases()
    {
        return casesIn("testing");
    }

    /// Runs the tests of `c` on `backend`, and returns why the report isn't the expected one, or null.
    string runTesting(Case c, TestBackend backend, string workDirectory, Optimization optimization = Optimization.none)
    {
        auto text = report([runFile(c.sourcePath, packagesFor(c), preludeFor(c), backend, workDirectory, optimization)]);
        return compareOutput(c, text.replace(dirName(c.sourcePath) ~ dirSeparator, ""));
    }

    /// The bytes of the file at `path`, which an expected output is compared with as they are: a program's bytes go
    /// out as given on every system, and `.gitattributes` keeps every file's line endings. They needn't be UTF-8.
    string exactText(string path)
    {
        return cast(string) readBytes(path);
    }

    /// Where `c`'s own package options would be.
    string packagesFile(Case c)
    {
        return buildPath(dirName(c.sourcePath), baseName(c.sourcePath).stripExtension ~ ".packages");
    }

    /// The prelude `c` is loaded with: none, as no case loads the standard library, unless its
    /// `.prelude` names a module of one of its packages, for a case of how a prelude behaves.
    string preludeFor(Case c)
    {
        auto named = buildPath(dirName(c.sourcePath), baseName(c.sourcePath).stripExtension ~ ".prelude");
        return exists(named) ? readText(named).strip : null;
    }

    /// The packages `c` is loaded with. A case's `.packages`, when it has one, holds its command
    /// line's package options, one to a line, with directories taken from the case's own. Otherwise
    /// each `*_support` directory beside the case is a package, and the case uses them all.
    Packages packagesFor(Case c)
    {
        import std.file : isDir;
        import std.string : indexOf;

        auto directory = dirName(c.sourcePath);
        auto described = packagesFile(c);
        string[][string] options;
        if (exists(described))
        {
            foreach (line; readText(described).lineSplitter.map!(l => l.strip).filter!(l => l.length > 0))
            {
                auto space = line.indexOf(' ');
                assert(space > 0, "A line of " ~ described ~ " isn't an option and its value: " ~ line);
                options[line[0 .. space]] ~= line[space + 1 .. $].strip;
            }
        }
        else
        {
            string[] support;
            foreach (entry; dirEntries(directory, "*_support", SpanMode.shallow))
            {
                if (!entry.isDir) continue;
                auto name = baseName(entry.name);
                support ~= name;
                options["--package"] ~= name ~ "=" ~ name;
            }
            // A bundle's members can use the ranges that stand in for std's.
            if (exists(buildPath(directory, bundlePackage)))
            {
                support ~= rangePackage;
                options["--package"] ~= rangePackage ~ "=" ~ buildPath(conformanceDirectory, "tests", rangePackage);
            }
            if (support.length > 0) options["--uses"] ~= support.sort.release.join(",");
            // Every package used std, through the prelude, so any can use what stands in for it.
            if (support.canFind(rangePackage))
            {
                foreach (name; support.filter!(s => s != rangePackage)) options["--uses"] ~= name ~ "=" ~ rangePackage;
            }
        }
        Packages packages;
        auto mistake = describePackages(options.get("--package", null), options.get("--uses", null),
            options.get("--project", null), directory, packages);
        if (mistake is null) mistake = describeScriptHomes(options.get("--scripts-in", null), directory, packages);
        assert(mistake is null, described ~ ": " ~ mistake);
        return packages;
    }

    /// Loads and analyzes `c`. Returns why that failed, or null if it worked.
    string loadAndAnalyze(Case c, SourceContext context, out Program program, out Analysis analysis)
    {
        program = load(readText(c.sourcePath), c.sourcePath, packagesFor(c), preludeFor(c), context);
        if (!context.collector.hasErrors)
        {
            analysis = analyze(program, context.collector, Target.host);
        }
        if (!context.collector.hasErrors)
        {
            return null;
        }
        return "loading or analyzing reported errors:\n"
            ~ context.collector.errors.map!(d => formatDiagnostic(d, context.sources)).join("\n");
    }

    /// Loads, analyzes and lowers `c` to Core. Returns why that failed, or null if it worked.
    string prepare(Case c, SourceContext context, out Program program, out CoreProgram lowered)
    {
        Analysis analysis;
        if (auto failure = loadAndAnalyze(c, context, program, analysis))
        {
            return failure;
        }
        try
        {
            lowered = lowerProgram(program, analysis);
        }
        catch (DiagnosticException e)
        {
            return "lowering failed: " ~ formatDiagnostic(e.diagnostic, context.sources);
        }
        // Throwable, so a failed assertion counts against its case alone.
        catch (Throwable e)
        {
            return "lowering threw: " ~ e.msg ~ " (" ~ e.file ~ ":" ~ e.line.to!string ~ ")";
        }
        return null;
    }

    /// The cases a backend isn't expected to pass yet, from `file` in conformance/. Each passing
    /// case is removed from its list, and one that passes while still listed is a failure.
    string[] pendingCases(string file)
    {
        auto path = buildPath(conformanceDirectory, file);
        if (!exists(path))
        {
            return [];
        }
        return readText(path).lineSplitter
            .map!(line => line.strip)
            .filter!(line => line.length > 0 && !line.startsWith("#"))
            .array;
    }

    enum interpretedPending = "interpreted-pending.txt";
    enum compiledPending = "compiled-pending.txt";

    /// Why each case in `items` failed, by name, from `results` in the same order.
    string[string] failuresByName(Case[] items, string[] results)
    {
        string[string] failures;
        foreach (i, c; items)
        {
            if (results[i] !is null)
            {
                failures[c.name] = results[i];
            }
        }
        return failures;
    }

    /// What's wrong with a run of `all` that had `failed` against the pending list `file`, or
    /// null if nothing is: every failure is pending, and every pending case failed.
    string pendingProblems(string what, Case[] all, string[string] failed, string file)
    {
        auto pending = pendingCases(file);
        string[] failures;
        foreach (name; failed.keys.sort)
        {
            if (!pending.canFind(name))
            {
                failures ~= name ~ ": " ~ failed[name];
            }
        }
        auto unexpectedPasses = all.map!(c => c.name).filter!(name => pending.canFind(name) && name !in failed).array;

        string message;
        if (failures.length > 0)
        {
            message ~= what ~ " failures:\n\n" ~ failures.join("\n\n") ~ "\n\n";
        }
        if (unexpectedPasses.length > 0)
        {
            message ~= "These now pass; remove them from " ~ file ~ ": " ~ unexpectedPasses.join(", ");
        }
        return message.length == 0 ? null : message;
    }

    /// How the compiled cases of one run are built.
    struct Build
    {
        Toolchain toolchain;
        Optimization optimization;
    }

    struct CompiledRun
    {
        int status;
        string output;
        /// What it wrote to standard error, kept apart from `output` only when the case has a `.stderr`.
        string errorOutput;
    }

    /// Compiles `c` in `workDirectory` and runs it. Returns why it couldn't, or null with `run` set.
    string compileAndRun(Case c, const Build build, string workDirectory, out CompiledRun run)
    {
        auto context = new SourceContext();
        Program program;
        CoreProgram lowered;
        if (auto failure = prepare(c, context, program, lowered))
        {
            return failure;
        }

        string ir;
        try
        {
            ir = generate(lowered, program.sources);
        }
        catch (DiagnosticException e)
        {
            return "codegen failed: " ~ formatDiagnostic(e.diagnostic, context.sources);
        }
        // Throwable, so a failed assertion in codegen counts against its case alone.
        catch (Throwable e)
        {
            return "codegen threw: " ~ e.msg ~ " (" ~ e.file ~ ":" ~ e.line.to!string ~ ")";
        }

        auto irPath = buildPath(workDirectory, c.name ~ ".ll");
        auto exePath = executablePath(buildPath(workDirectory, c.name));
        write(irPath, ir);
        auto linked = linkExecutable(build.toolchain, irPath, exePath, lowered.libraries, build.optimization);
        if (!linked.succeeded)
        {
            return "linking failed (IR kept at " ~ irPath ~ "):\n" ~ linked.output;
        }

        auto runDirectory = buildPath(workDirectory, c.name ~ ".run");
        if (exists(runDirectory)) rmdirRecurse(runDirectory);
        mkdirRecurse(runDirectory);
        auto separate = c.standardErrorPath !is null;
        auto process = pipeProcess([exePath] ~ c.arguments,
            Redirect.stdin | Redirect.stdout | (separate ? Redirect.stderr : Redirect.stderrToStdout),
            null, Config.none, runDirectory);
        if (c.inputPath !is null)
        {
            process.stdin.rawWrite(readBytes(c.inputPath));
        }
        process.stdin.close();
        auto output = process.stdout.byChunk(4096).join;
        // Read after standard output, so a program writing more than a pipe holds to standard error would
        // stall; a case's standard error is a few lines.
        auto errorOutput = separate ? process.stderr.byChunk(4096).join : null;
        auto status = wait(process.pid);
        run = CompiledRun(status, cast(string) output, cast(string) errorOutput);
        return null;
    }

    shared size_t interpretedRuns;

    /// A new, empty directory for an interpreted program to start in, since the cases share the
    /// process's own. A compiled one starts in a directory of its own beside its executable.
    string newRunDirectory()
    {
        import core.atomic : atomicOp;

        auto directory = buildPath(tempDir, "silver-conformance-run-" ~ thisProcessID.to!string ~ "-"
            ~ atomicOp!"+="(interpretedRuns, 1).to!string);
        if (exists(directory)) rmdirRecurse(directory);
        mkdirRecurse(directory);
        return directory;
    }

    /// Runs `evaluator` with `c`'s input as standard input.
    void runWithInput(Case c, Evaluator evaluator)
    {
        if (c.inputPath is null)
        {
            evaluator.run();
            return;
        }
        // Standard input is global, and cases run concurrently.
        synchronized
        {
            auto original = stdin;
            stdin = File(c.inputPath, "rb");
            scope (exit) stdin = original;
            evaluator.run();
        }
    }

    /// `run` applied to every item concurrently, in the order of `items`.
    string[] inParallel(T)(T[] items, string delegate(T) run)
    {
        auto results = new string[](items.length);
        foreach (i, item; taskPool.parallel(items, 1))
        {
            results[i] = run(item);
        }
        return results;
    }


    enum bundleSize = 12;
    enum bundleEntry = "conformanceEntry";
    /// The package beside a bundle's program that holds its members, found as a case's support is.
    enum bundlePackage = "bundle_support";
    /// The package in tests/ that stands in for std.range in cases that use ranges for something else.
    enum rangePackage = "range_support";

    struct Bundle
    {
        /// A generated program running every member in turn.
        Case program;
        Case[] members;
    }

    /// Whether `c` can run as an imported module, in a process shared with other cases.
    bool isBundleable(Case c)
    {
        bool importsSibling(string line)
        {
            auto statement = line.startsWith("public ") ? line["public ".length .. $] : line;
            return statement.startsWith("import ") && !statement.startsWith("import lang")
                && !statement.startsWith("import " ~ rangePackage);
        }

        // A bundle's members are loaded with the bundle's packages and no prelude, not their own, and
        // run with its arguments, which are none.
        if (c.inputPath !is null || c.arguments !is null || c.standardErrorPath !is null || exists(packagesFile(c))
            || preludeFor(c) !is null)
        {
            return false;
        }
        auto text = readText(c.sourcePath);
        // Each needs an empty directory to start in.
        if (text.canFind("import std.file"))
        {
            return false;
        }
        // A shebang has to stay at the very start, where a bundle member's module line goes.
        if (text.startsWith("#!"))
        {
            return false;
        }
        auto lines = text.lineSplitter.map!(line => line.strip).array;
        // The bundle calls each member's `main` with nothing.
        return lines.canFind!(line => line.startsWith("def main()"))
            && !lines.canFind!(line => line.startsWith("module ") || importsSibling(line));
    }

    /// Writes `members` to `directory` as modules, and a program there that runs each of them.
    Bundle makeBundle(string name, Case[] members, string directory)
    {
        mkdirRecurse(buildPath(directory, bundlePackage));
        string imports;
        string calls;
        string expected;
        foreach (c; members)
        {
            auto file = "t_" ~ c.name.replace("-", "_");
            auto moduleName = bundlePackage ~ "." ~ file;
            auto source = ("module " ~ moduleName ~ "\n" ~ readText(c.sourcePath))
                .replace("\ndef main(", "\ndef " ~ bundleEntry ~ "(");
            write(buildPath(directory, bundlePackage, file ~ ".ag"), source);
            imports ~= "import " ~ moduleName ~ "\n";
            // Dropped, since a `main` can return `Unit ! E`.
            calls ~= "    _ = " ~ moduleName ~ "." ~ bundleEntry ~ "()\n";
            expected ~= c.expected;
        }
        auto path = buildPath(directory, "bundle.ag");
        write(path, imports ~ "def main(): Unit {\n" ~ calls ~ "}\n");
        return Bundle(Case(name, path, expected, null, null, null), members);
    }

    /// Why each case in `all` failed when compiled, by name; a case that passed has no entry.
    /// A bundle that fails has its members rerun alone, so failures are reported per case.
    string[string] compiledFailures(Case[] all, const string[] pending, const Build build, string workDirectory)
    {
        Case[] alone;
        Case[] grouped;
        auto bundling = environment.get("SILVER_CONFORMANCE_UNBUNDLED") is null;
        foreach (c; all)
        {
            if (bundling && !pending.canFind(c.name) && isBundleable(c))
            {
                grouped ~= c;
            }
            else
            {
                alone ~= c;
            }
        }

        Bundle[] bundles;
        foreach (members; grouped.chunks(bundleSize))
        {
            auto name = "bundle-" ~ bundles.length.to!string;
            bundles ~= makeBundle(name, members, buildPath(workDirectory, name ~ ".src"));
        }
        auto programs = bundles.map!(b => b.program).array;
        auto bundleResults = inParallel(programs, (Case c) => runCompiled(c, build, workDirectory));
        foreach (i, bundle; bundles)
        {
            if (bundleResults[i] !is null)
            {
                alone ~= bundle.members;
            }
        }

        auto results = inParallel(alone, (Case c) => runCompiled(c, build, workDirectory));
        string[string] failures;
        foreach (i, c; alone)
        {
            if (results[i] !is null)
            {
                failures[c.name] = results[i];
            }
        }
        foreach (i, bundle; bundles)
        {
            if (bundleResults[i] !is null && !bundle.members.canFind!(c => (c.name in failures) !is null))
            {
                failures[bundle.program.name] = "failed, though its members pass alone ("
                    ~ bundle.members.map!(c => c.name).join(", ") ~ "): " ~ bundleResults[i];
            }
        }
        return failures;
    }

    /// Compiles and runs `c`, and returns why its output didn't match, or null if it did.
    string runCompiled(Case c, const Build build, string workDirectory)
    {
        CompiledRun run;
        if (auto failure = compileAndRun(c, build, workDirectory, run))
        {
            return failure;
        }
        if (run.status != 0)
        {
            return "the program exited with status " ~ run.status.to!string ~ ":\n" ~ run.output;
        }
        if (auto failure = compareOutput(c, run.output)) return failure;
        return compareStandardError(c, run.errorOutput);
    }

    /// Compiles and runs the panic case `c`, and returns why it didn't panic as expected, or null.
    string runCompiledPanic(Case c, const Build build, string workDirectory)
    {
        CompiledRun run;
        if (auto failure = compileAndRun(c, build, workDirectory, run))
        {
            return failure;
        }
        if (run.status != panicStatus)
        {
            return "expected exit status " ~ panicStatus.to!string ~ ", got " ~ run.status.to!string ~ ":\n" ~ run.output;
        }
        if (!run.output.startsWith(c.expected ~ "panic: ") || !run.output.canFind(c.panicMessage))
        {
            return "output differs.\n--- expected\n" ~ c.expected ~ "panic: ... " ~ c.panicMessage
                ~ "\n--- actual\n" ~ run.output;
        }
        // The interpreted run reports its own failure, so only a report it gives is compared.
        auto interpreted = interpretedPanicReport(c);
        if (interpreted !is null && run.output != c.expected ~ interpreted ~ "\n")
        {
            return "the report differs from the interpreter's.\n--- interpreted\n" ~ c.expected ~ interpreted
                ~ "\n--- compiled\n" ~ run.output;
        }
        return null;
    }

    /// What the interpreter's driver reports when it runs the panic case `c`, or null if it doesn't panic.
    string interpretedPanicReport(Case c)
    {
        auto context = new SourceContext();
        Program program;
        CoreProgram lowered;
        if (prepare(c, context, program, lowered) !is null) return null;
        auto directory = newRunDirectory();
        // A file a case left open mustn't fail the case here.
        scope (exit) collectException(rmdirRecurse(directory));
        try
        {
            runWithInput(c, new Evaluator(lowered, false, c.arguments, directory));
        }
        catch (DiagnosticException e)
        {
            return panicReport(e.diagnostic, context.sources);
        }
        return null;
    }

    /// Compiles and runs the error case `c`, and returns why it didn't report its error as expected, or null.
    string runCompiledError(Case c, const Build build, string workDirectory)
    {
        CompiledRun run;
        if (auto failure = compileAndRun(c, build, workDirectory, run))
        {
            return failure;
        }
        if (run.status != 1)
        {
            return "expected exit status 1, got " ~ run.status.to!string ~ ":\n" ~ run.output;
        }
        return compareOutput(c, run.output, c.expected ~ "error: " ~ c.errorMessage ~ "\n");
    }

    /// Compiles and runs the exit case `c`, and returns why it didn't exit as expected, or null.
    string runCompiledExit(Case c, const Build build, string workDirectory)
    {
        CompiledRun run;
        if (auto failure = compileAndRun(c, build, workDirectory, run))
        {
            return failure;
        }
        if (run.status != c.exitStatus)
        {
            return "expected exit status " ~ c.exitStatus.to!string ~ ", got " ~ run.status.to!string ~ ":\n" ~ run.output;
        }
        return compareOutput(c, run.output);
    }

    /// Interprets the exit case `c`, and returns why it didn't exit as expected, or null.
    string runInterpretedExit(Case c)
    {
        auto context = new SourceContext();
        Program program;
        CoreProgram lowered;
        if (auto failure = prepare(c, context, program, lowered))
        {
            return failure;
        }

        auto directory = newRunDirectory();
        // A file a case left open mustn't fail the case here.
        scope (exit) collectException(rmdirRecurse(directory));
        auto evaluator = new Evaluator(lowered, false, c.arguments, directory);
        try
        {
            runWithInput(c, evaluator);
        }
        catch (ProgramExited e)
        {
            if (e.status != c.exitStatus)
            {
                return "expected exit status " ~ c.exitStatus.to!string ~ ", got " ~ e.status.to!string;
            }
            return compareOutput(c, evaluator.output);
        }
        catch (ProgramFailed e)
        {
            return "expected exit status " ~ c.exitStatus.to!string ~ ", but main returned the error `" ~ e.msg ~ "`";
        }
        catch (DiagnosticException e)
        {
            return "the program failed at runtime: " ~ formatDiagnostic(e.diagnostic, context.sources);
        }
        return "expected exit status " ~ c.exitStatus.to!string ~ ", but the program finished";
    }

    /// Interprets the error case `c`, and returns why `main` didn't return the expected error, or null.
    string runInterpretedError(Case c)
    {
        auto context = new SourceContext();
        Program program;
        CoreProgram lowered;
        if (auto failure = prepare(c, context, program, lowered))
        {
            return failure;
        }

        auto directory = newRunDirectory();
        // A file a case left open mustn't fail the case here.
        scope (exit) collectException(rmdirRecurse(directory));
        auto evaluator = new Evaluator(lowered, false, c.arguments, directory);
        try
        {
            runWithInput(c, evaluator);
        }
        catch (ProgramFailed e)
        {
            if (e.msg != c.errorMessage)
            {
                return "expected the error `" ~ c.errorMessage ~ "`, got `" ~ e.msg ~ "`";
            }
            return compareOutput(c, evaluator.output);
        }
        catch (DiagnosticException e)
        {
            return "the program failed at runtime: " ~ formatDiagnostic(e.diagnostic, context.sources);
        }
        return "expected the error `" ~ c.errorMessage ~ "`, but the program finished";
    }

    /// Interprets the panic case `c`, and returns why it didn't fail as expected, or null.
    string runInterpretedPanic(Case c)
    {
        auto context = new SourceContext();
        Program program;
        CoreProgram lowered;
        if (auto failure = prepare(c, context, program, lowered))
        {
            return failure;
        }

        auto directory = newRunDirectory();
        // A file a case left open mustn't fail the case here.
        scope (exit) collectException(rmdirRecurse(directory));
        auto evaluator = new Evaluator(lowered, false, c.arguments, directory);
        try
        {
            runWithInput(c, evaluator);
        }
        catch (DiagnosticException e)
        {
            if (e.diagnostic.message != c.panicMessage)
            {
                return "expected the error `" ~ c.panicMessage ~ "`, got `" ~ e.diagnostic.message ~ "`";
            }
            return compareOutput(c, evaluator.output);
        }
        return "expected the error `" ~ c.panicMessage ~ "`, but the program finished";
    }

    /// Interprets `c` and returns why its output didn't match, or null if it did.
    string runInterpreted(Case c)
    {
        auto context = new SourceContext();
        Program program;
        CoreProgram lowered;
        if (auto failure = prepare(c, context, program, lowered))
        {
            return failure;
        }

        auto directory = newRunDirectory();
        // A file a case left open mustn't fail the case here.
        scope (exit) collectException(rmdirRecurse(directory));
        auto evaluator = new Evaluator(lowered, false, c.arguments, directory);
        try
        {
            runWithInput(c, evaluator);
        }
        catch (DiagnosticException e)
        {
            return "the program failed at runtime: " ~ formatDiagnostic(e.diagnostic, context.sources)
                ~ "\n--- output so far\n" ~ evaluator.output;
        }
        if (auto failure = compareOutput(c, evaluator.output)) return failure;
        return compareStandardError(c, evaluator.errorOutput);
    }

    /// Why `actual` isn't `c`'s expected output, or null if it is.
    string compareOutput(Case c, string actual)
    {
        return compareOutput(c, actual, c.expected);
    }

    string compareOutput(Case c, string actual, string expected)
    {
        if (actual == expected)
        {
            return null;
        }
        return "output differs.\n--- expected\n" ~ expected ~ "\n--- actual\n" ~ actual;
    }

    /// Every compiled case runs optimized as well, against the same expected output, which adds
    /// about half as long again. `SILVER_CONFORMANCE_UNOPTIMIZED` leaves those runs out.
    bool optimizedSkipped()
    {
        return environment.get("SILVER_CONFORMANCE_UNOPTIMIZED") !is null;
    }

    /// Sets `build` for running `what` compiled, or says why it's skipped and returns false.
    bool findBuild(string what, Optimization optimization, out Build build)
    {
        if (optimization == Optimization.full && optimizedSkipped)
        {
            writeln("    note: SILVER_CONFORMANCE_UNOPTIMIZED is set. Optimized ", what, " was skipped.");
            return false;
        }
        build.optimization = optimization;
        if (auto missing = findToolchain(build.toolchain))
        {
            writeln("    note: ", missing, " The ", what, " was skipped.");
            return false;
        }
        return true;
    }

    string described(string kind, Optimization optimization)
    {
        return (optimization == Optimization.full ? "Optimized " : "Compiled ") ~ kind;
    }

    /// A new directory for the files of one compiled run.
    string workDirectoryFor(string kind, Optimization optimization)
    {
        auto directory = buildPath(tempDir, "silver-conformance-" ~ kind
            ~ (optimization == Optimization.full ? "-optimized-" : "-") ~ thisProcessID.to!string);
        // A failed run keeps its files, and a later process can be given the same ID.
        if (exists(directory)) rmdirRecurse(directory);
        mkdirRecurse(directory);
        return directory;
    }

    /// Fails with `problems` if there are any. Failures keep their IR for inspection; a clean
    /// run leaves nothing behind.
    void finish(string problems, string workDirectory)
    {
        if (problems is null)
        {
            rmdirRecurse(workDirectory);
        }
        assert(problems is null, problems);
    }

    void checkCompiled(Optimization optimization)
    {
        Build build;
        if (!findBuild("compiled conformance", optimization, build)) return;
        auto workDirectory = workDirectoryFor("tests", optimization);
        auto all = cases;
        auto failed = compiledFailures(all, pendingCases(compiledPending), build, workDirectory);
        finish(pendingProblems(described("conformance", optimization), all, failed, compiledPending), workDirectory);
    }

    void checkCompiledPanics(Optimization optimization)
    {
        Build build;
        if (!findBuild("compiled panic conformance", optimization, build)) return;
        auto workDirectory = workDirectoryFor("panics", optimization);
        auto all = panicCases;
        auto failed = failuresByName(all, inParallel(all, (Case c) => runCompiledPanic(c, build, workDirectory)));
        finish(pendingProblems(described("panic", optimization), all, failed, compiledPending), workDirectory);
    }

    void checkCompiledErrors(Optimization optimization)
    {
        Build build;
        if (!findBuild("compiled error conformance", optimization, build)) return;
        auto workDirectory = workDirectoryFor("errors", optimization);
        auto all = errorCases;
        auto failed = failuresByName(all, inParallel(all, (Case c) => runCompiledError(c, build, workDirectory)));
        finish(pendingProblems(described("error", optimization), all, failed, compiledPending), workDirectory);
    }

    void checkCompiledExits(Optimization optimization)
    {
        Build build;
        if (!findBuild("compiled exit conformance", optimization, build)) return;
        auto workDirectory = workDirectoryFor("exits", optimization);
        auto all = exitCases;
        auto failed = failuresByName(all, inParallel(all, (Case c) => runCompiledExit(c, build, workDirectory)));
        finish(pendingProblems(described("exit", optimization), all, failed, compiledPending), workDirectory);
    }

    void checkCompiledTesting(Optimization optimization)
    {
        Build build;
        if (!findBuild("compiled testing conformance", optimization, build)) return;
        // Of its own, since each test program is named after its file alone.
        auto workDirectory = workDirectoryFor("testing", optimization);
        auto all = testingCases;
        auto failed = failuresByName(all,
            inParallel(all, (Case c) => runTesting(c, TestBackend.llvm, workDirectory, optimization)));
        finish(pendingProblems(described("testing", optimization), all, failed, compiledPending), workDirectory);
    }

    /// Runs lang's own tests, the compiler's package's, on `backend`, and returns its report if any of
    /// them didn't pass. The standard library's are a stage of their own (stdlib/tests/run.sh).
    string runLang(TestBackend backend, string workDirectory, Optimization optimization = Optimization.none)
    {
        auto runs = testFiles(buildPath(standardLibraryPath(), "lang"))
            .map!(file => runFile(file, Packages([]), null, backend, workDirectory, optimization)).array;
        return succeeded(runs) ? null : report(runs);
    }

    void checkLang(Optimization optimization)
    {
        Build build;
        if (!findBuild("lang's compiled tests", optimization, build)) return;
        auto workDirectory = workDirectoryFor("lang", optimization);
        // Unoptimized, both backends, which have to agree; optimized, compiled alone.
        auto problems = runLang(optimization == Optimization.full ? TestBackend.llvm : TestBackend.both, workDirectory,
            optimization);
        finish(problems is null ? null : described("lang tests", optimization) ~ " failed:\n" ~ problems, workDirectory);
    }

    /// Every case as the compiler written in Silver is given it (`compiler/tests/check`), whatever
    /// `SILVER_CONFORMANCE_CASES` selects: the files of `lang`, then for each case the file it starts
    /// from, its prelude, its companion test file, its packages with what each uses and every file
    /// under its directory, what a file with no `module` line uses, and for a rejected case the
    /// code of its first error and the file and line it's at. Paths are whole, written with `/`, and
    /// `-` stands for no directory or file.
    string caseList()
    {
        import std.path : absolutePath, relativePath;

        static string slashes(string path)
        {
            return buildNormalizedPath(absolutePath(path)).replace("\\", "/");
        }

        static string[] filesUnder(string directory)
        {
            string[] files;
            foreach (entry; dirEntries(directory, "*.ag", SpanMode.depth))
            {
                if (entry.isFile) files ~= slashes(entry.name);
            }
            return files.sort.release;
        }

        struct Listed
        {
            string directory;
            Case c;
        }

        Listed[] all;
        foreach (directory; ["tests", "panics", "errors", "exits", "testing", "rejected"])
        {
            foreach (name; caseNames(directory).sort.release)
            {
                all ~= Listed(directory, Case(name, buildPath(conformanceDirectory, directory, name ~ ".ag")));
            }
        }
        auto described = inParallel(all, (Listed listed) {
            auto c = listed.c;
            auto packages = packagesFor(c);
            auto text = "case " ~ listed.directory ~ "/" ~ c.name ~ "\nstart " ~ slashes(c.sourcePath) ~ "\n";
            if (auto prelude = preludeFor(c)) text ~= "prelude " ~ prelude ~ "\n";
            auto companion = c.sourcePath.stripExtension ~ ".test.ag";
            if (listed.directory == "testing" && exists(companion)) text ~= "companion " ~ slashes(companion) ~ "\n";
            foreach (p; packages.declared)
            {
                text ~= "package " ~ p.name ~ " " ~ (p.directory.length == 0 ? "-" : slashes(p.directory)) ~ "\n";
                text ~= "uses " ~ p.name ~ " " ~ p.uses.join(",") ~ "\n";
                if (p.directory.length > 0 && exists(p.directory))
                {
                    foreach (file; filesUnder(p.directory)) text ~= "file " ~ p.name ~ " " ~ file ~ "\n";
                }
            }
            text ~= "scriptuses " ~ packages.scriptUses.join(",") ~ "\n";
            foreach (home; packages.scriptHomes) text ~= "scripthome " ~ home.package_ ~ " " ~ slashes(home.directory) ~ "\n";
            if (listed.directory == "rejected")
            {
                auto context = new SourceContext();
                Program program;
                Analysis analysis;
                Diagnostic first;
                auto rejected = false;
                try
                {
                    rejected = loadAndAnalyze(c, context, program, analysis) !is null;
                    if (rejected) first = context.collector.errors.front;
                }
                catch (DiagnosticException e)
                {
                    // A syntax error in a file is thrown rather than collected.
                    rejected = true;
                    first = e.diagnostic;
                }
                if (rejected)
                {
                    // An error about the packages is at no file.
                    text ~= "expect " ~ cast(string) first.code ~ " " ~ (first.span.file.length == 0 ? "-" : slashes(first.span.file)) ~ " "
                        ~ context.sources.locate(first.span).line.to!string ~ "\n";
                }
            }
            return text ~ "end\n";
        });
        auto lang = buildPath(standardLibraryPath(), "lang");
        auto text = "lang " ~ slashes(lang) ~ "\n";
        foreach (file; filesUnder(lang)) text ~= "langfile " ~ file ~ "\n";
        return text ~ described.join;
    }
}

/// Run by compiler/tests/run.sh (run.ps1), which names the file to write in `SILVER_CASE_LIST`. Without
/// it nothing is listed, since listing analyzes every rejected case a second time.
@("The cases are listed for the compiler written in Silver")
unittest
{
    auto list = environment.get("SILVER_CASE_LIST");
    if (list is null) return;
    mkdirRecurse(dirName(list));
    write(list, caseList());
}

@("lang's own tests pass interpreted and compiled, and agree")
unittest
{
    checkLang(Optimization.none);
}

@("lang's own tests pass optimized")
unittest
{
    checkLang(Optimization.full);
}

@("Interpreted conformance programs match their expected output")
unittest
{
    auto all = cases;
    auto failed = failuresByName(all, inParallel(all, (Case c) => runInterpreted(c)));
    auto problems = pendingProblems("Interpreted conformance", all, failed, interpretedPending);
    assert(problems is null, problems);
}

@("Compiled conformance programs match their expected output")
unittest
{
    checkCompiled(Optimization.none);
}

@("Optimized conformance programs match their expected output")
unittest
{
    checkCompiled(Optimization.full);
}

@("Interpreted programs that panic report the expected error")
unittest
{
    auto all = panicCases;
    auto failed = failuresByName(all, inParallel(all, (Case c) => runInterpretedPanic(c)));
    auto problems = pendingProblems("Interpreted panic", all, failed, interpretedPending);
    assert(problems is null, problems);
}

@("Compiled programs that panic report what the interpreter does and exit with the panic status")
unittest
{
    checkCompiledPanics(Optimization.none);
}

@("Optimized programs that panic report what the interpreter does and exit with the panic status")
unittest
{
    checkCompiledPanics(Optimization.full);
}

@("Interpreted tests report what the expected report says")
unittest
{
    auto all = testingCases;
    auto failed = failuresByName(all, inParallel(all, (Case c) => runTesting(c, TestBackend.interpreter, tempDir)));
    auto problems = pendingProblems("Interpreted testing", all, failed, interpretedPending);
    assert(problems is null, problems);
}

@("Compiled tests report what the expected report says")
unittest
{
    checkCompiledTesting(Optimization.none);
}

@("Optimized tests report what the expected report says")
unittest
{
    checkCompiledTesting(Optimization.full);
}

@("Interpreted programs whose main returns an error report it")
unittest
{
    auto all = errorCases;
    auto failed = failuresByName(all, inParallel(all, (Case c) => runInterpretedError(c)));
    auto problems = pendingProblems("Interpreted error", all, failed, interpretedPending);
    assert(problems is null, problems);
}

@("Compiled programs whose main returns an error print it and exit with status 1")
unittest
{
    checkCompiledErrors(Optimization.none);
}

@("Optimized programs whose main returns an error print it and exit with status 1")
unittest
{
    checkCompiledErrors(Optimization.full);
}

@("Interpreted programs that call exit end with its status after printing what came before")
unittest
{
    auto all = exitCases;
    auto failed = failuresByName(all, inParallel(all, (Case c) => runInterpretedExit(c)));
    auto problems = pendingProblems("Interpreted exit", all, failed, interpretedPending);
    assert(problems is null, problems);
}

@("Compiled programs that call exit end with its status after printing what came before")
unittest
{
    checkCompiledExits(Optimization.none);
}

@("Optimized programs that call exit end with its status after printing what came before")
unittest
{
    checkCompiledExits(Optimization.full);
}

@("Programs that sema rejects report the expected error")
unittest
{
    auto all = rejectedCases;
    auto failed = failuresByName(all, inParallel(all, (Case c) => runRejected(c)));
    auto problems = pendingProblems("Rejected", all, failed, interpretedPending);
    assert(problems is null, problems);
}