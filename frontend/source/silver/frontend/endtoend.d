/// Runs `silver` and `silverc` on the projects under frontend/tests, and on ones built in the temp
/// directory. Both executables have to be built into out/ first, which `redub build` at the repository's
/// root does, as `runTests.sh` does before testing.
module silver.frontend.endtoend;

version (unittest):

import silver.frontend : makeTree, plan, Plan, removeTree, request;
import std.algorithm : canFind, count, endsWith, startsWith;
import std.array : join, replace;
import std.conv : to;
import std.file : exists, rmdirRecurse, tempDir;
import std.path : buildNormalizedPath, buildPath, dirName;
static import std.process;
static import std.stdio;

immutable root = buildNormalizedPath(dirName(__FILE_FULL_PATH__), "..", "..", "..", "..");
immutable fixtures = buildPath(root, "frontend", "tests");

version (Windows) enum exe = ".exe";
else enum exe = "";

/// The built executable `name` in out/, or in build/ for stampversion, which doesn't ship, failing the test
/// when it isn't there.
string built(string name)
{
    auto path = buildPath(root, name == "stampversion" ? "build" : "out", name ~ exe);
    assert(exists(path), path ~ " isn't there: the front end's end-to-end tests run the built executables, so run "
        ~ "`redub build` at the repository's root first");
    return path;
}

struct Ran
{
    int status;
    /// Standard output and error together, with `\r\n` as `\n`.
    string output;
}

Ran runIn(string[] arguments, string workingDirectory)
{
    auto result = std.process.execute(arguments, null, std.process.Config.none, size_t.max, workingDirectory);
    return Ran(result.status, result.output.replace("\r\n", "\n"));
}

/// What `silver words` plans from `workingDirectory`, run with the built compiler.
Ran planned(string[] words, string workingDirectory)
{
    auto p = plan(built("silverc"), request(words), workingDirectory);
    assert(p.mistake is null, p.mistake);
    return runIn(p.arguments, workingDirectory);
}

/// `silver words` itself, run from `workingDirectory`.
Ran silver(string[] words, string workingDirectory)
{
    built("silverc");
    return runIn([built("silver")] ~ words, workingDirectory);
}

void expectRan(Ran ran, string output, int status = 0)
{
    import std.conv : text;

    assert(ran.status == status && ran.output == output, "exit status " ~ text(ran.status) ~ ", output:\n" ~ ran.output);
}

@("a program uses libraries listed by their paths, one of which uses the other, on both backends")
unittest
{
    auto shop = buildPath(fixtures, "uses-path", "shop");
    foreach (backend; [["-b", "interpreter"], ["-b", "llvm"]])
    {
        expectRan(planned(backend ~ "src/main.ag", shop), "25\n5\n");
        expectRan(planned(backend ~ buildPath("shop", "src", "main.ag"), dirName(shop)), "25\n5\n");
    }
    expectRan(planned([buildPath(shop, "src", "main.ag")], tempDir), "25\n5\n");
}

@("silver build makes an executable of a program in a project")
unittest
{
    auto directory = makeTree("frontend-build", null);
    scope (exit) rmdirRecurse(directory);
    auto output = buildPath(directory, "shop" ~ exe);
    expectRan(planned(["build", "-o", output, "src/main.ag"], buildPath(fixtures, "uses-path", "shop")), "");
    expectRan(runIn([output], directory), "25\n5\n");
}

@("silver test runs a library's tests and a described package's companion tests, on both backends")
unittest
{
    foreach (backend; ["interpreter", "llvm"])
    {
        expectRan(planned(["test", "-b", backend, "geometry"], buildPath(fixtures, "uses-path")), "1 passed, 0 failed\n");
        expectRan(planned(["test", "-b", backend, "ast"], buildPath(fixtures, "compiler-shape")), "2 passed, 0 failed\n");
        expectRan(planned(["test", "-b", backend, buildPath("ast", "node.ag")], buildPath(fixtures, "compiler-shape")),
            "2 passed, 0 failed\n");
    }
}

@("a root with no modules describes libraries and two programs, each run on both backends")
unittest
{
    auto project = buildPath(fixtures, "compiler-shape");
    foreach (backend; ["interpreter", "llvm"])
    {
        expectRan(planned(["-b", backend, "compiler/source/main.ag"], project), "parsed node 9\n");
        expectRan(planned(["-b", backend, "main.ag"], buildPath(project, "frontend")), "the front end\n");
    }
}

@("a package elsewhere uses one package that another project describes, by its directory")
unittest
{
    foreach (backend; ["interpreter", "llvm"])
        expectRan(planned(["-b", backend, "main.ag"], buildPath(fixtures, "uses-described")), "parsed node 7\n");
    // It's given to the compiler with the rest of that project, whose project list names it, and lint is in none.
    auto p = plan("silverc", request(["main.ag"]), buildPath(fixtures, "uses-described"));
    assert(p.arguments.canFind("tool=tool.ast,tool.syntax,tool.compiler,tool.frontend,tool.docs"), p.arguments.join(" "));
    assert(p.arguments.count("--project") == 1, p.arguments.join(" "));
}

@("a root lists a library and a program that have files of their own: each is its own project, and run from its directory")
unittest
{
    auto listing = buildPath(fixtures, "listing");
    foreach (backend; [["-b", "interpreter"], ["-b", "llvm"]])
    {
        expectRan(silver(["run"] ~ backend, buildPath(listing, "app")), "counted 3\n");
        expectRan(silver(["run"] ~ backend ~ "app", listing), "counted 3\n");
        expectRan(silver(backend ~ buildPath("app", "src", "main.ag"), listing), "counted 3\n");
    }
    // The library is used by the described package and by the program, each through its own entry.
    auto p = plan("silverc", request(["run"]), listing);
    assert(p.arguments.canFind("--project") && p.arguments.canFind("listing=listing.report"), p.arguments.join(" "));
    assert(p.arguments.count("--project") == 1 && p.arguments.canFind("words=words"), p.arguments.join(" "));
    assert(!p.arguments.canFind!(a => a.startsWith("app=")), p.arguments.join(" "));
    // The only program here has a file of its own, so it isn't the program of the project here.
    auto ran = silver(["run"], listing);
    assert(ran.status == 1 && ran.output.startsWith("Error AG0015: The package 'listing' only describes others, and none "
        ~ "of the packages it describes is a program"), ran.output);
    expectRan(silver(["test", "-b", "both"], buildPath(listing, "words")), "1 passed, 0 failed\n");
}

@("silver itself runs a project's program and shows the compiler's command line when asked")
unittest
{
    auto shop = buildPath(fixtures, "uses-path", "shop");
    expectRan(silver(["src/main.ag"], shop), "25\n5\n");
    expectRan(silver(["run", "-b", "llvm", "src/main.ag"], shop), "25\n5\n");
    auto shown = silver(["--show-command", "src/main.ag"], shop);
    assert(shown.status == 0 && shown.output.endsWith("src/main.ag\n25\n5\n"), shown.output);
    assert(shown.output.startsWith(built("silverc") ~ " run --from-silver --package shop=src --package cards="), shown.output);
    assert(shown.output.canFind(" --uses shop=cards,geometry --uses cards=geometry --package-file shop=silver.toml "),
        shown.output);
}

/// Copies the directory `from` and everything under it to `to`, keeping execute bits.
void copyTree(string from, string to)
{
    import std.file : copy, dirEntries, mkdirRecurse, PreserveAttributes, SpanMode;
    import std.path : relativePath;

    mkdirRecurse(to);
    foreach (entry; dirEntries(from, SpanMode.breadth))
    {
        auto target = buildPath(to, relativePath(entry.name, from));
        if (entry.isDir) mkdirRecurse(target);
        else copy(entry.name, target, PreserveAttributes.yes);
    }
}

@("silver and silverc copied to a directory use the standard library and the runtime copied beside them, and say so when one isn't there")
unittest
{
    import std.file : copy, PreserveAttributes, write;

    auto install = makeTree("frontend-install", null);
    scope (exit) rmdirRecurse(install);
    // POSIX copies without the execute bit unless it's asked to keep it.
    foreach (name; ["silver", "silverc"]) copy(built(name), buildPath(install, name ~ exe), PreserveAttributes.yes);
    auto work = makeTree("frontend-install-work", ["hello.ag": "import std.shipped\n\ndef main(): Unit {\n"
        ~ "    print(shipped())\n}\n"]);
    scope (exit) rmdirRecurse(work);
    auto copied = buildPath(install, "silver" ~ exe);
    Ran run(string[] words) => runIn([copied] ~ words, work);

    expectRan(run(["hello.ag"]), "The standard library wasn't found. It's the directory `stdlib` beside the compiler, "
        ~ "which would be " ~ buildPath(install, "stdlib") ~ ".\n", 1);

    copyTree(buildPath(root, "stdlib"), buildPath(install, "stdlib"));
    // Only the copy has this module, so a program that imports it found the copy.
    write(buildPath(install, "stdlib", "std", "shipped.ag"), "module std.shipped\n\ndef shipped(): String => \"the copy\"\n");
    expectRan(run(["hello.ag"]), "the copy\n");
    assert(silver(["hello.ag"], work).status != 0, "the repository's standard library has no std.shipped");

    // Where out/ has LLVM's tools, as a Windows release does, so does the copy; else clang is on the PATH.
    if (exists(buildPath(root, "out", "llvm"))) copyTree(buildPath(root, "out", "llvm"), buildPath(install, "llvm"));
    auto output = buildPath(work, "hello" ~ exe);
    expectRan(run(["build", "-o", output, "hello.ag"]), "Linking failed:\nThe runtime wasn't found. It's the directory "
        ~ "`runtime` beside the compiler, which would be " ~ buildPath(install, "runtime") ~ ".\n", 1);

    // The built runtime alone, with no sources: silverc only links it.
    copyTree(buildPath(root, "out", "runtime"), buildPath(install, "runtime"));
    expectRan(run(["build", "-o", output, "hello.ag"]), "");
    expectRan(runIn([output], work), "the copy\n");
    expectRan(run(["build", "-O", "-o", output, "hello.ag"]), "");
    expectRan(runIn([output], work), "the copy\n");
}

@("a file with no silver.toml at or above it runs as before")
unittest
{
    auto directory = makeTree("frontend-no-project", ["hello.ag": "import std.math\n\ndef main(): Unit {\n"
        ~ "    print(\"hello\")\n}\n"]);
    scope (exit) rmdirRecurse(directory);
    auto p = plan("silverc", request(["hello.ag"]), directory);
    assert(p.projectFile is null && p.arguments == ["silverc", "run", "--from-silver", "hello.ag"]);
    expectRan(silver(["hello.ag"], directory), "hello\n");
    expectRan(silver(["-b", "llvm", buildPath(directory, "hello.ag")], tempDir), "hello\n");
}

@("a mistake in a package file is one located message, and the compiler isn't started")
unittest
{
    auto broken = buildPath(fixtures, "broken");
    immutable message = "Error AG0124: `version` isn't a field of a package file. A package file has `name`, `source`, "
        ~ "`uses`, `[[package]]` and `[native.<library>.<platform>]`\n";
    expectRan(silver(["main.ag"], broken), "silver.toml(2,1): " ~ message, 1);
    expectRan(silver(["build", "broken/main.ag"], fixtures), buildPath("broken", "silver.toml") ~ "(2,1): " ~ message, 1);
    auto p = plan("silverc", request(["test", "main.ag"]), broken);
    assert(p.mistake == "silver.toml(2,1): " ~ message[0 .. $ - 1] && p.arguments is null);
}

@("a package named with a capital letter is refused at its name in silver.toml, and the compiler isn't started")
unittest
{
    auto directory = makeTree("frontend-capital-name", ["silver.toml": "name = \"Geo\"\n",
        "main.ag": "module Geo.main\n\ndef main(): Unit {\n    print(1)\n}\n"]);
    scope (exit) rmdirRecurse(directory);
    expectRan(silver(["main.ag"], directory), "silver.toml(1,8): Error AG0127: \"Geo\" isn't a package name: it's one or "
        ~ "more segments joined by `.`, as \"silver.core\", each a lowercase letter or `_` followed by letters, digits "
        ~ "and `_`, as in a module's name\n", 1);
}

@("a compiler message about a package in a project names its package file and field, not an option")
unittest
{
    auto directory = makeTree("frontend-hints", [
        "silver.toml": "name = \"p\"\n\n[[package]]\nname = \"p.a\"\npath = \"a\"\n\n[[package]]\nname = \"p.b\"\npath = \"b\"\n",
        "a/lib.ag": "module p.a.lib\n\ndef one(): Int => 1\n",
        "b/main.ag": "module p.b.main\n\nimport p.a.lib\n\ndef main(): Unit {\n    print(one())\n}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto ran = silver([buildPath("b", "main.ag")], directory);
    assert(ran.status == 1, ran.output);
    assert(ran.output.endsWith("\nList 'p.a' among what 'p.b' uses\nThat list is the `uses` of the package 'p.b' in "
        ~ "silver.toml\n"), ran.output);
    assert(!ran.output.canFind("--uses"), ran.output);
}

@("the file is found in the arguments however the options before it are written")
unittest
{
    Plan p = plan("silverc", request(["test", "--filter", "node", "-b", "both", "--format=json", "ast"]),
        buildPath(fixtures, "compiler-shape"));
    assert(p.projectFile == buildPath(fixtures, "compiler-shape", "silver.toml"), p.projectFile);
    assert(p.scriptHomes == ["tool.ast"]);
    assert(p.arguments[$ - 6 .. $] == ["--filter", "node", "-b", "both", "--format=json", "ast"]);
    assert(p.arguments[0 .. 5] == ["silverc", "test", "--from-silver", "--package", "tool.ast=ast"]);
    p = plan("silverc", request(["-b", "llvm", "main.ag", "after"]), buildPath(fixtures, "uses-described"));
    assert(p.arguments[$ - 4 .. $] == ["-b", "llvm", "main.ag", "after"]);
    assert(p.arguments.canFind("lint=."));
}

@("a library's scripts beside its modules use it and what it uses, on both backends")
unittest
{
    auto scripts = buildPath(fixtures, "scripts");
    auto shapes = buildPath(scripts, "shapes");
    foreach (backend; [["-b", "interpreter"], ["-b", "llvm"]])
    {
        expectRan(planned(backend ~ "demo.ag", shapes), "9\n");
        expectRan(planned(backend ~ "bench.ag", shapes), "17\n");
        expectRan(planned(backend ~ buildPath("shapes", "demo.ag"), scripts), "9\n");
    }
    auto p = plan("silverc", request(["demo.ag"]), shapes);
    assert(p.scriptHomes == ["shapes"] && p.arguments.canFind("shapes=."), p.arguments[2 .. $].join(" "));
}

@("a script started by its path from another directory behaves as it does from its own")
unittest
{
    auto shapes = buildPath(fixtures, "scripts", "shapes");
    expectRan(silver([buildPath(shapes, "demo.ag")], tempDir), "9\n");
    expectRan(silver(["-b", "llvm", buildPath(shapes, "bench.ag")], tempDir), "17\n");
    expectRan(silver([buildPath(fixtures, "scripts", "shop", "tryout.ag")], tempDir), "tryout 2\n");
}

@("a script beside a program's package file uses what the program uses, and is told it can't use the program")
unittest
{
    auto shop = buildPath(fixtures, "scripts", "shop");
    foreach (backend; ["interpreter", "llvm"])
        expectRan(planned(["-b", backend, "tryout.ag"], shop), "tryout 2\n");
    expectRan(planned([buildPath("src", "main.ag")], shop), "shop 1\n");

    auto directory = makeTree("frontend-script-program", [
        "silver.toml": "name = \"app\"\nsource = \"src\"\n",
        "src/main.ag": "module app.main\n\ndef main(): Unit {}\n",
        "tryout.ag": "import app.main\n\ndef main(): Unit {}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    expectRan(silver(["tryout.ag"], directory), "tryout.ag(1,1): Error AG0011: 'tryout' is a file with no `module` line "
        ~ "under the directory of the package 'app', and it can't import 'app.main': 'app.main' declares `main`, so 'app' "
        ~ "is a program, and nothing can use a program, not even a file beside it\nA file beside a program uses only what "
        ~ "the program uses: move what both need to a library they use\n", 1);
}

@("a script in a project under none of its packages uses the standard library alone, and is told where one that needs more goes")
unittest
{
    auto group = buildPath(fixtures, "scripts", "group");
    foreach (backend; ["interpreter", "llvm"])
    {
        expectRan(planned(["-b", backend, "scratch.ag"], group), "8\n");
        expectRan(planned(["-b", backend, buildPath("lib", "try.ag")], group), "hello\n");
    }
    assert(plan("silverc", request(["scratch.ag"]), group).scriptHomes == ["group"]);

    auto directory = makeTree("frontend-script-homeless", [
        "silver.toml": "name = \"g\"\n\n[[package]]\nname = \"g.lib\"\npath = \"lib\"\n",
        "lib/words.ag": "module g.lib.words\n\ndef word(): String => \"w\"\n",
        "scratch.ag": "import g.lib.words\n\ndef main(): Unit {}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto ran = silver(["scratch.ag"], directory);
    assert(ran.status == 1 && ran.output.endsWith("\nA file with no `module` line under the directory of 'g', a "
        ~ "package that only describes others, uses only the standard library, so one that needs 'g.lib' belongs under "
        ~ "the directory of one of the packages it describes, 'g.lib', or of a package that uses it\n"), ran.output);
    assert(!ran.output.canFind("--uses"), ran.output);
}

@("a script that imports what its library doesn't use is told to list it in the library's uses")
unittest
{
    auto directory = makeTree("frontend-script-hint", [
        "geo/silver.toml": "name = \"geo\"\n",
        "geo/shapes.ag": "module geo.shapes\n\ndef sides(): Int => 4\n",
        "units/silver.toml": "name = \"units\"\n",
        "units/length.ag": "module units.length\n\ndef metre(): Int => 1\n",
        "geo/demo.ag": "import geo.shapes\nimport units.length\n\ndef main(): Unit {}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto ran = silver(["demo.ag"], buildPath(directory, "geo"));
    assert(ran.status == 1 && ran.output.endsWith("\nA file with no `module` line under the directory of the package "
        ~ "'geo' uses what 'geo' uses\nList it in `uses` in silver.toml, with a `[[package]]` entry whose `path` is its "
        ~ "directory there\n"),
        ran.output);
}

@("silver test runs the tests of every script in a directory, each beside its own package, on both backends")
unittest
{
    auto scripts = buildPath(fixtures, "scripts");
    foreach (backend; ["interpreter", "llvm"])
    {
        expectRan(planned(["test", "-b", backend, "shapes"], scripts), "2 passed, 0 failed\n");
        // The root only describes another: scratch.ag uses std alone and lib/try.ag uses the package it's in.
        expectRan(planned(["test", "-b", backend, "group"], scripts), "2 passed, 0 failed\n");
        expectRan(planned(["test", "-b", backend, "."], buildPath(scripts, "group")), "2 passed, 0 failed\n");
    }
    assert(plan("silverc", request(["test", "group"]), scripts).scriptHomes == ["group", "group.lib"]);
}

@("with no file, silver run runs the program of the package started in, from its root, a subdirectory or a described package, on both backends")
unittest
{
    auto shop = buildPath(fixtures, "uses-path", "shop");
    auto tool = buildPath(fixtures, "compiler-shape");
    foreach (backend; [["-b", "interpreter"], ["-b", "llvm"]])
    {
        expectRan(silver(["run"] ~ backend, shop), "25\n5\n");
        expectRan(silver(["run"] ~ backend, buildPath(shop, "src")), "25\n5\n");
        expectRan(silver(["run"] ~ backend, buildPath(tool, "compiler")), "parsed node 9\n");
        expectRan(silver(["run"] ~ backend, buildPath(tool, "compiler", "source")), "parsed node 9\n");
        expectRan(silver(["run"] ~ backend, buildPath(tool, "frontend")), "the front end\n");
    }
    auto p = plan("silverc", request(["run", "-b", "llvm"]), buildPath(shop, "src"));
    assert(p.program == "shop" && p.arguments[$ - 4 .. $] == ["--program", "shop", "-b", "llvm"], p.arguments.join(" "));
    assert(p.arguments.canFind("--scripts-in"), p.arguments.join(" "));
}

@("a syntax error in the module of a package's main is reported by silver run on the directory, which doesn't call it a library")
unittest
{
    auto directory = makeTree("frontend-program-unparseable", [
        "silver.toml": "name = \"games\"\n\n[[package]]\nname = \"games.solo\"\npath = \"solo\"\n",
        "solo/main.ag": "module games.solo.main\n\ndef main(): Unit {\n  def = broken\n}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto ran = silver(["run", "solo"], directory);
    assert(ran.status == 1 && ran.output.count("Error AG0001") == 1 && !ran.output.canFind("AG0015")
        && ran.output.canFind("It was read to find which module of 'games.solo' declares `main`"), ran.output);
}

@("several programs are listed with their directories, and one is chosen by its directory")
unittest
{
    auto tool = buildPath(fixtures, "compiler-shape");
    expectRan(silver(["run"], tool), "Error AG0016: The package 'tool' holds more than one program, so which to run has to "
        ~ "be said:\n  'tool.compiler', at compiler, whose `main` is in " ~ buildPath("compiler", "source", "main.ag")
        ~ "\n  'tool.frontend', at frontend, whose `main` is in " ~ buildPath("frontend", "main.ag") ~ "\nChoose one by "
        ~ "its directory, as `silver run compiler`\n", 1);
    assert(silver(["build"], tool).output.canFind("so which to build has to be said"));
    foreach (backend; [["-b", "interpreter"], ["-b", "llvm"]])
    {
        expectRan(silver(["run"] ~ backend ~ "compiler", tool), "parsed node 9\n");
        expectRan(silver(["run"] ~ backend ~ buildPath(tool, "frontend"), tempDir), "the front end\n");
    }
    expectRan(silver(["run", "compiler/source"], tool), "Error AG0141: " ~ buildPath("compiler", "source")
        ~ " is a directory, and no package that silver.toml describes is there, so it has no program to run. Its packages "
        ~ "are 'tool' at ., 'tool.ast' at ast, 'tool.syntax' at syntax, 'tool.compiler' at compiler, 'tool.frontend' at "
        ~ "frontend, 'tool.docs' at docs; name one of those directories, or a file\n", 1);
    expectRan(silver(["run", "compiler", "x"], tool), "`x` follows the directory compiler, and there the program's "
        ~ "arguments follow `--`, as `silver run compiler -- x`.\n", 1);
}

@("a program is given what follows its file untouched, and what follows `--` with no file or with a package's directory, on both backends")
unittest
{
    auto echo = buildPath(fixtures, "arguments");
    foreach (backend; [["-b", "interpreter"], ["-b", "llvm"]])
    {
        expectRan(silver(backend ~ ["show.ag", "-b", "llvm", "--", "a b", ""], echo), "show [-b, llvm, --, a b, ]\n");
        expectRan(silver(["run"] ~ backend ~ ["show.ag"], echo), "show []\n");
        expectRan(silver(["run"] ~ backend ~ ["--", "-b", "x"], echo), "echo [-b, x]\n");
        expectRan(silver(["run"] ~ backend, echo), "echo []\n");
        expectRan(silver(["run"] ~ backend ~ ["arguments", "--", "naïve", "--show-command"], fixtures),
            "echo [naïve, --show-command]\n");
        // The first `--` after the file, the directory or nothing is dropped, and only that one.
        expectRan(silver(["run"] ~ backend ~ ["show.ag", "--", "x"], echo), "show [x]\n");
        expectRan(silver(["run"] ~ backend ~ ["show.ag", "--", "--", "x"], echo), "show [--, x]\n");
        expectRan(silver(["run"] ~ backend ~ ["show.ag", "a", "--", "b"], echo), "show [a, --, b]\n");
        expectRan(silver(["run"] ~ backend ~ ["--", "--", "x"], echo), "echo [--, x]\n");
        expectRan(silver(["run"] ~ backend ~ ["arguments", "--", "--"], fixtures), "echo [--]\n");
        expectRan(runIn([built("silverc")] ~ backend ~ ["show.ag", "--", "--", "x"], echo), "show [--, x]\n");
    }
    expectRan(silver(["run", "--", "a"], fixtures), "Error AG0140: There's no silver.toml in " ~ fixtures ~ " or any "
        ~ "directory above it, so there's no project here to run: name a file, as `silver run hello.ag`\n", 1);
    expectRan(silver(["test", "--", "a"], echo), "`silver test` runs tests, which aren't given arguments, so nothing "
        ~ "follows `--`.\n", 1);
    auto built = silver(["build", "--", "a"], echo);
    assert(built.status == 1 && built.output.startsWith("`a` follows `--`, and a program is given its arguments when it's "
        ~ "run, not when it's built.\nRun `silver --help` for its commands."), built.output);
    built = silver(["build", "show.ag", "a"], echo);
    assert(built.status == 1 && built.output.startsWith("`a` follows `show.ag`, and a program is given its arguments"),
        built.output);
    auto tested = silver(["test", "show.ag", "a"], echo);
    assert(tested.status == 1 && tested.output.startsWith("`a` follows `show.ag`, and `test` takes one path."),
        tested.output);
    auto p = plan("silverc", request(["run", "-b", "llvm", "arguments", "--", "x"]), fixtures);
    assert(p.arguments[$ - 6 .. $] == ["--program", "echo", "-b", "llvm", "--", "x"], p.arguments.join(" "));
}

@("an argument that isn't UTF-8 ends the program before main, through silver, silverc, and a compiled executable")
unittest
{
    auto echo = buildPath(fixtures, "arguments");
    auto directory = makeTree("frontend-not-utf8", null);
    scope (exit) rmdirRecurse(directory);
    auto output = buildPath(directory, "show" ~ exe);
    expectRan(silver(["build", "-o", output, "show.ag"], echo), "");
    foreach (command; [[built("silver"), "show.ag"], [built("silver"), "-b", "llvm", "show.ag"], [built("silver"), "run", "--"],
        [built("silverc"), "show.ag"], [built("silverc"), "-b", "llvm", "show.ag"], [output]])
    {
        expectRan(withBadArgument(command ~ "ok", echo), "error: argument 2 isn't UTF-8: " ~ badShown ~ "\n", 1);
    }
}

@("an argument that starts with --DRT- is the program's, as any other is, and the D runtime under silver, silverc and a compiled program doesn't take it")
unittest
{
    auto echo = buildPath(fixtures, "arguments");
    auto directory = makeTree("frontend-drt", null);
    scope (exit) rmdirRecurse(directory);
    auto output = buildPath(directory, "show" ~ exe);
    expectRan(silver(["build", "-o", output, "show.ag"], echo), "");
    foreach (command; [[built("silver"), "show.ag"], [built("silver"), "-b", "llvm", "show.ag"], [built("silverc"), "show.ag"],
        [built("silverc"), "-b", "llvm", "show.ag"], [output]])
    {
        expectRan(runIn(command ~ ["--DRT-gcopt=profile:0", "x"], echo), "show [--DRT-gcopt=profile:0, x]\n");
        // Nothing of the D runtime's is said about a word it doesn't know, either.
        expectRan(runIn(command ~ ["--DRT-gcopt=nonsense:1"], echo), "show [--DRT-gcopt=nonsense:1]\n");
    }
    expectRan(silver(["run", "--", "--DRT-gcopt=profile:0"], echo), "echo [--DRT-gcopt=profile:0]\n");
    // The words are counted as given, so the one that isn't UTF-8 is still found and is the second.
    foreach (command; [[built("silver"), "show.ag"], [built("silverc"), "show.ag"], [output]])
    {
        expectRan(withBadArgument(command ~ "--DRT-gcopt=profile:0", echo), "error: argument 2 isn't UTF-8: " ~ badShown
            ~ "\n", 1);
    }
}

@("silver build says a program isn't given arguments when it's built, whatever the argument is")
unittest
{
    auto echo = buildPath(fixtures, "arguments");
    auto ran = withBadArgument([built("silver"), "build", "show.ag"], echo);
    assert(ran.status == 1 && ran.output.canFind("a program is given its arguments when it's run, not when it's built"),
        ran.output);
}

/// The argument `withBadArgument` adds, as the message shows it.
version (Windows) enum badShown = `caf\u{D800}.txt`;
else enum badShown = `caf\xFF.txt`;

/// Runs `words` followed by an argument that isn't UTF-8, from `workingDirectory`. On Windows that has
/// an unpaired surrogate, the only such argument there, which std.process can't pass, so the process is
/// started with CreateProcessW; elsewhere it has the byte 0xFF.
Ran withBadArgument(string[] words, string workingDirectory)
{
    version (Windows)
    {
        import core.sys.windows.windows;
        import std.file : readText, remove;
        import std.process : escapeWindowsArgument;
        import std.utf : toUTF16;

        wstring wide;
        foreach (word; words) wide ~= escapeWindowsArgument(word).toUTF16 ~ " ";
        auto line = (wide ~ "caf"w ~ cast(wchar) 0xD800 ~ ".txt\0"w).dup;
        import std.uuid : randomUUID;
        auto outputPath = buildPath(tempDir, "silver-wide-output-" ~ randomUUID().toString() ~ ".txt");
        SECURITY_ATTRIBUTES inherit = {SECURITY_ATTRIBUTES.sizeof, null, TRUE};
        auto file = CreateFileW((outputPath.toUTF16 ~ "\0").ptr, GENERIC_WRITE, FILE_SHARE_READ, &inherit, CREATE_ALWAYS,
            FILE_ATTRIBUTE_NORMAL, null);
        assert(file != INVALID_HANDLE_VALUE);
        STARTUPINFOW startup;
        startup.cb = STARTUPINFOW.sizeof;
        startup.dwFlags = STARTF_USESTDHANDLES;
        startup.hStdOutput = file;
        startup.hStdError = file;
        startup.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
        PROCESS_INFORMATION process;
        auto started = CreateProcessW(null, line.ptr, null, null, TRUE, 0, null,
            (workingDirectory.toUTF16 ~ "\0").ptr, &startup, &process);
        CloseHandle(file);
        assert(started, "CreateProcessW failed");
        WaitForSingleObject(process.hProcess, INFINITE);
        DWORD status;
        GetExitCodeProcess(process.hProcess, &status);
        CloseHandle(process.hProcess);
        CloseHandle(process.hThread);
        scope (exit) remove(outputPath);
        return Ran(cast(int) status, readText(outputPath).replace("\r\n", "\n"));
    }
    else
    {
        return runIn(words ~ "caf\xFF.txt", workingDirectory);
    }
}

@("a package with a main of its own that describes a program lists its own as chosen by its file, and the other by its directory")
unittest
{
    auto directory = makeTree("frontend-root-and-described-programs", [
        "silver.toml": "name = \"par\"\nsource = \"src\"\n\n[[package]]\nname = \"par.tool\"\npath = \"tool\"\n",
        "src/main.ag": "module par.main\n\ndef main(): Unit {\n    print(\"par\")\n}\n",
        "tool/main.ag": "module par.tool.main\n\ndef main(): Unit {\n    print(\"tool\")\n}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    expectRan(silver(["run"], directory), "Error AG0016: The package 'par' holds more than one program, so which to run "
        ~ "has to be said:\n  'par' itself, whose `main` is in " ~ buildPath("src", "main.ag") ~ ", chosen by naming that "
        ~ "file\n  'par.tool', at tool, whose `main` is in " ~ buildPath("tool", "main.ag") ~ "\nChoose one by its "
        ~ "directory, as `silver run tool`, or the program of 'par' itself by its file, as `silver run "
        ~ buildPath("src", "main.ag") ~ "`\n", 1);
    expectRan(silver(["run", "tool"], directory), "tool\n");
    expectRan(silver(["run", buildPath("src", "main.ag")], directory), "par\n");
}

@("a library given to run says it's a library, and that its tests are run with silver test")
unittest
{
    immutable message = "Error AG0015: The package 'tool.ast' is a library: none of its modules declares `main`, so it "
        ~ "has no program to run\nIts tests are run with `silver test`\nA file with no `module` line is a program of its own, "
        ~ "and is run by naming it, as `silver run demo.ag`\n";
    expectRan(silver(["run"], buildPath(fixtures, "compiler-shape", "ast")), message, 1);
    expectRan(silver(["run", "ast"], buildPath(fixtures, "compiler-shape")), message, 1);
    // A library's scripts beside it are programs of their own, not the library's.
    assert(silver(["run"], buildPath(fixtures, "scripts", "shapes")).output.canFind("'shapes' is a library"));
}

@("silver build with no file names the executable after the package, and -o still says where")
unittest
{
    import std.file : remove;

    auto shop = buildPath(fixtures, "uses-path", "shop");
    auto built = buildPath(shop, "shop" ~ exe);
    if (exists(built)) remove(built);
    expectRan(silver(["build"], shop), "");
    scope (exit) remove(built);
    expectRan(runIn([built], tempDir), "25\n5\n");

    auto directory = makeTree("frontend-build-no-file", null);
    scope (exit) rmdirRecurse(directory);
    auto output = buildPath(directory, "front" ~ exe);
    expectRan(silver(["build", "-o", output, "frontend"], buildPath(fixtures, "compiler-shape")), "");
    expectRan(runIn([output], directory), "the front end\n");
    // A described package's executable is named after the last segment of its name, in the working directory.
    expectRan(silver(["build", buildPath(fixtures, "compiler-shape", "frontend")], directory), "");
    expectRan(runIn([buildPath(directory, "frontend" ~ exe)], directory), "the front end\n");
    version (Posix)
    {
        // The default name is the package's directory, which isn't written over.
        expectRan(silver(["build", "frontend"], buildPath(fixtures, "compiler-shape")), "The executable would be "
            ~ "written to frontend, which is a directory: give where to write it with -o.\n", 1);
    }
}

@("with no path, silver test runs the tests of the package started in and of those it describes, on both backends")
unittest
{
    auto tool = buildPath(fixtures, "compiler-shape");
    foreach (backend; ["interpreter", "llvm", "both"])
    {
        // tool.ast's two, and geometry's, which the root opts in; not tool.docs's, which it opts out.
        expectRan(silver(["test", "-b", backend], tool), "3 passed, 0 failed\n");
        expectRan(silver(["test", "-b", backend], buildPath(tool, "ast")), "2 passed, 0 failed\n");
        expectRan(silver(["test", "-b", backend], buildPath(fixtures, "uses-path", "geometry")), "1 passed, 0 failed\n");
        expectRan(silver(["test", "-b", backend], buildPath(fixtures, "scripts", "shapes")), "2 passed, 0 failed\n");
    }
    // From inside a described package, only its tests.
    expectRan(silver(["test"], buildPath(tool, "compiler", "source")), "No tests found\n");
    auto p = plan("silverc", request(["test", "--filter", "node"]), buildPath(tool, "compiler", "source"));
    assert(p.arguments[$ - 3 .. $] == ["--filter", "node", buildPath(tool, "compiler")], p.arguments.join(" "));
    assert(p.scriptHomes == ["tool.compiler"]);
    assert(plan("silverc", request(["test"]), tool).arguments[$ - 1] == ".");
}

@("silver test --format json with no path is one JSON document")
unittest
{
    import std.json : parseJSON;

    auto ran = silver(["test", "--format", "json", "-b", "both"], buildPath(fixtures, "compiler-shape"));
    assert(ran.status == 0, ran.output);
    auto report = parseJSON(ran.output);
    assert(report["summary"]["passed"].integer == 3, ran.output);
    // The tests come from the root's directory and from the package outside it that it opts in.
    string[] files;
    foreach (file; report["files"].array) files ~= file["file"].str;
    assert(files.canFind(buildPath(".", "ast", "node.ag")) && files.canFind(buildPath(fixtures, "uses-path", "geometry",
        "area.ag")) && !files.canFind(buildPath(".", "docs", "example.ag")), files.join(", "));
}

@("silver test leaves out what the file opts out, tests it when it's named, and tests the packages listed under the root")
unittest
{
    auto tool = buildPath(fixtures, "compiler-shape");
    foreach (backend; ["interpreter", "llvm"])
    {
        auto docs = silver(["test", "-b", backend, "docs"], tool);
        assert(docs.status == 1 && docs.output.startsWith("FAIL \"an example that is out of date\"")
            && docs.output.endsWith("0 passed, 1 failed\n"), docs.output);
        // The program and the library the root lists under it, each with a file of its own.
        expectRan(silver(["test", "-b", backend], buildPath(fixtures, "listing")), "2 passed, 0 failed\n");
    }
    auto shown = silver(["test", "--show-command"], tool);
    assert(shown.status == 0 && shown.output.canFind("--also " ~ buildPath(fixtures, "uses-path", "geometry"))
        && shown.output.canFind("\nNot tested, though a silver.toml names them: docs, with `test = false`\n"),
        shown.output);
    assert(!silver(["test"], tool).output.canFind("Not tested"));
}

@("a test that fails in a project opted in fails the run, in the one report")
unittest
{
    import std.json : parseJSON;

    auto directory = makeTree("frontend-test-opted-in", [
        "root/silver.toml": "name = \"root\"\n\n[[package]]\npath = \"../dep\"\ntest = true\n",
        "root/r.ag": "module root.r\n\ntest \"root\" => expect(true)\n",
        "dep/silver.toml": "name = \"dep\"\n",
        "dep/d.ag": "module dep.d\n\ntest \"dep\" => expect(1 == 2)\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto root = buildPath(directory, "root");
    foreach (backend; ["interpreter", "llvm", "both"])
    {
        auto ran = silver(["test", "-b", backend], root);
        assert(ran.status == 1 && ran.output.count("passed") == 1 && ran.output.canFind("FAIL \"dep\"")
            && ran.output.endsWith("1 passed, 1 failed\n"), ran.output);
    }
    auto json = silver(["test", "--format", "json"], root);
    assert(json.status == 1 && parseJSON(json.output)["summary"]["failed"].integer == 1, json.output);
}

@("silver test over a directory in no project runs its loose scripts and leaves out the projects under it")
unittest
{
    auto directory = makeTree("frontend-test-no-project", [
        "loose.ag": "test \"loose\" => expect(true)\n",
        "folder/more.ag": "test \"more\" => expect(true)\n",
        "one/silver.toml": "name = \"one\"\n",
        "one/a.ag": "module one.a\n\ntest \"a\" => expect(true)\n",
        "folder/two/silver.toml": "name = \"two\"\n",
        "folder/two/b.ag": "module two.b\n\ntest \"b\" => expect(true)\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    foreach (backend; ["interpreter", "llvm"])
        expectRan(silver(["test", "-b", backend, "."], directory), "2 passed, 0 failed\n");
    expectRan(silver(["test", "folder"], directory), "1 passed, 0 failed\n");
    // Each project is tested from its own directory.
    expectRan(silver(["test"], buildPath(directory, "one")), "1 passed, 0 failed\n");
}

@("with no file and no project, silver says there's nothing here and runs nothing")
unittest
{
    auto directory = makeTree("frontend-no-file-no-project", null);
    scope (exit) rmdirRecurse(directory);
    expectRan(silver(["run"], directory), "Error AG0140: There's no silver.toml in " ~ directory ~ " or any directory "
        ~ "above it, so there's no project here to run: name a file, as `silver run hello.ag`\n", 1);
    assert(silver(["test", "-b", "llvm"], directory).output.startsWith("Error AG0140: "));
    auto help = silver(["build", "--help"], directory);
    assert(help.status == 0 && help.output.startsWith("Usage: silver build"), help.output);
}

@("silver test over a directory leaves out a project of its own inside it, and still tests one the project uses")
unittest
{
    auto directory = makeTree("frontend-script-nested-project", [
        "outer/silver.toml": "name = \"outer\"
source = \"src\"
uses = [\"used\"]
[[package]]
path = \"used\"
",
        "outer/src/k.ag": "module outer.k

import used.u

def k(): Int => u()

test \"k\" => expect(k() == 4)
",
        "outer/used/silver.toml": "name = \"used\"
",
        "outer/used/u.ag": "module used.u

def u(): Int => 4

test \"u\" => expect(u() == 4)
",
        "outer/nested/silver.toml": "name = \"nested\"
",
        "outer/nested/x.ag": "import outer.k

def main(): Unit {}

test \"k\" => expect(k() == 4)
",
        "outer/nested/deeper/silver.toml": "name = \"deeper\"
",
    ]);
    scope (exit) rmdirRecurse(directory);
    // Run by itself, or tested from its own directory, x.ag can't import outer.k: it's under 'nested'.
    assert(silver([buildPath("outer", "nested", "x.ag")], directory).status == 1);
    assert(silver(["test", buildPath("outer", "nested")], directory).status == 1);
    // From the directory above, nested is another project and isn't tested, and used, which outer uses, is.
    foreach (backend; ["interpreter", "llvm", "both"])
        expectRan(silver(["test", "-b", backend, "outer"], directory), "2 passed, 0 failed
");
    auto json = silver(["test", "--format", "json", "outer"], directory);
    assert(json.status == 0 && !json.output.canFind("x.ag"), json.output);
    auto p = plan("silverc", request(["test", "outer"]), directory);
    assert(p.arguments.canFind("--skip") && p.arguments.canFind(buildPath("outer", "nested")), p.arguments.join(" "));
    assert(!p.arguments.canFind(buildPath("outer", "nested", "deeper")) && !p.arguments.canFind(buildPath("outer", "used")));
    // A file is tested as it is, with nothing skipped.
    assert(!plan("silverc", request(["test", buildPath("outer", "src", "k.ag")]), directory).arguments.canFind("--skip"));
}

/// Whether `message` names no command-line option, as `--uses`.
bool mentionsNoOption(string message)
{
    import std.regex : matchFirst, regex;

    return message.matchFirst(regex(`--[a-z]`)).empty;
}

@("silver run from inside a package tells a file whose module line names no package the name its path gives it")
unittest
{
    auto directory = makeTree("frontend-module-line", [
        "geometry/silver.toml": "name = \"geometry\"",
        "geometry/w.ag": "module w\n\ndef main(): Unit {}\n",
        "geometry/shapes/c.ag": "module c\n\ndef main(): Unit {}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto geometry = buildPath(directory, "geometry");
    immutable w = "w.ag(1,1): Error AG0004: Module 'w' is in no package: no package is named 'w', or by any longer start "
        ~ "of 'w'\nw.ag is in the package 'geometry', at ., so its `module` line is `module geometry.w`\n";
    expectRan(silver(["w.ag"], geometry), w, 1);
    auto c = silver([buildPath("shapes", "c.ag")], geometry);
    assert(c.status == 1 && c.output.endsWith("so its `module` line is `module geometry.shapes.c`\n"), c.output);
    auto up = silver([buildPath("..", "w.ag")], buildPath(geometry, "shapes"));
    assert(up.status == 1 && up.output.endsWith("so its `module` line is `module geometry.w`\n"), up.output);
}

@("a file in no project that imports a package is told what to write in a silver.toml, and no option is named")
unittest
{
    auto directory = makeTree("frontend-lone-import", [
        "app.ag": "import geometry.area\n\ndef main(): Unit {}\n",
        "other.ag": "import geometry.area\n\ndef main(): Unit {}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    expectRan(silver(["app.ag"], directory), "app.ag(1,1): Error AG0002: Module 'geometry.area' not found: no package is "
        ~ "named 'geometry', or by any longer start of 'geometry.area'\nA file in no project uses only the standard "
        ~ "library. To use 'geometry', put a `silver.toml` at or above it that names a package of its own, with "
        ~ "'geometry' in its `uses` and a `[[package]]` entry whose `path` is the directory of 'geometry', whose own "
        ~ "`silver.toml` names it\n", 1);
    auto tested = silver(["test", "."], directory);
    assert(tested.status == 1 && tested.output.canFind("To use 'geometry'") && mentionsNoOption(tested.output),
        tested.output);
}

@("a package listed from inside the directory of a package with no source is refused at its entry")
unittest
{
    auto directory = makeTree("frontend-nested-used", [
        "outer/silver.toml": "name = \"outer\"\nuses = [\"inner\"]\n\n[[package]]\npath = \"inner\"\n",
        "outer/main.ag": "def main(): Unit {}\n",
        "outer/inner/silver.toml": "name = \"inner\"\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto outer = buildPath(directory, "outer");
    expectRan(silver(["main.ag"], outer), "silver.toml(5,8): Error AG0142: 'inner' is at " ~ buildPath(outer, "inner")
        ~ ", inside the directory of 'outer', at " ~ outer ~ ", whose modules are that whole directory, so a file of "
        ~ "'inner' would be a module of both; giving 'outer' a `source` directory below it avoids it\n", 1);
}

@("a syntax error in a module of a script's package is printed once, and a package option by hand in a project is refused")
unittest
{
    auto directory = makeTree("frontend-broken-helper", [
        "kit/silver.toml": "name = \"kit\"\n",
        "kit/good.ag": "module kit.good\n\ndef one(): Int => 1\n",
        "kit/bad.ag": "module kit.bad\n\ndef = broken\n",
        "kit/s.ag": "def main(): Unit {}\n",
        "kit/t.ag": "import kit.bad\n\ndef main(): Unit {}\n",
    ]);
    scope (exit) rmdirRecurse(directory);
    auto kit = buildPath(directory, "kit");
    foreach (script; ["s.ag", "t.ag"])
    {
        auto ran = silver([script], kit);
        assert(ran.status == 1 && ran.output.canFind("Error AG0001") && ran.output.count("Error") == 1, ran.output);
    }
    expectRan(silver(["--uses", "kit", "s.ag"], kit), "Error AG0143: --uses is given by hand, and inside a project "
        ~ "packages are described in its package file, silver.toml: what a package uses is its `uses`, and each "
        ~ "package it uses or describes is a `[[package]]` entry\n", 1);
}

/// The version `silver --version` and `silverc --version` print: a tag's number, then what follows it
/// (`-3-gabc1234`, `-dirty`), or `0.0.0-` and a commit or `dev` where there's no tag or no git.
bool isVersion(string text)
{
    import std.regex : matchFirst, regex;

    return !matchFirst(text, regex(`^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)*$`)).empty;
}

@("silver --version and silverc --version print one line each, with the same version")
unittest
{
    import std.string : chomp;

    auto fromSilver = silver(["--version"], tempDir);
    auto fromCompiler = runIn([built("silverc"), "--version"], tempDir);
    assert(fromSilver.status == 0 && fromSilver.output.startsWith("silver "), fromSilver.output);
    assert(fromCompiler.status == 0 && fromCompiler.output.startsWith("silverc "), fromCompiler.output);
    auto number = fromSilver.output.chomp["silver ".length .. $];
    assert(isVersion(number), "not a version: " ~ number);
    assert(fromCompiler.output.chomp["silverc ".length .. $] == number);
    assert(fromSilver.output.count('\n') == 1 && fromCompiler.output.count('\n') == 1);
}

@("a version is a tag's number, perhaps followed by what git describe adds")
unittest
{
    foreach (good; ["0.1.0", "1.20.3", "0.1.0-3-gabc1234", "0.1.0-3-gabc1234-dirty", "0.0.0-dev", "0.0.0-gabc1234"])
        assert(isVersion(good), good);
    foreach (bad; ["", "v0.1.0", "0.1", "unknown", "0.1.0\n"])
        assert(!isVersion(bad), bad);
}

@("silver --version is silver's wherever it is among the options before the file")
unittest
{
    foreach (words; [["--version"], ["--version", "h.ag"], ["run", "--version"], ["build", "--version", "h.ag"],
        ["--show-command", "--version"]])
    {
        auto ran = silver(words, tempDir);
        assert(ran.status == 0 && ran.output.startsWith("silver ") && ran.output.count('\n') == 1, ran.output);
    }
}

@("an option's value is never silver's --version")
unittest
{
    auto ran = silver(["build", "-o", "--version", "h.ag"], tempDir);
    assert(ran.status != 0 && !ran.output.startsWith("silver "), ran.output);
}

/// Runs the stamper without a SILVER_VERSION that the tests' own environment may carry.
void stamped(string stamper, string stamp, string directory)
{
    auto result = std.process.execute([stamper, stamp, directory], ["SILVER_VERSION": null], std.process.Config.none,
        size_t.max, directory);
    assert(result.status == 0, result.output);
}

@("the version of a repository with no version tag is its commit, whatever other tags it has")
unittest
{
    import std.file : readText;

    auto directory = makeTree("frontend-version", ["f.txt": "x"]);
    scope (exit) removeTree(directory);
    void git(string[] words)
    {
        auto ran = std.process.execute(["git", "-C", directory, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
            "-c", "tag.gpgsign=false"] ~ words);
        assert(ran.status == 0, ran.output);
    }
    git(["init", "-q"]);
    git(["add", "f.txt"]);
    git(["commit", "-q", "-m", "one"]);
    git(["tag", "-a", "release-notes", "-m", "not a version"]);
    auto stamp = buildPath(directory, "stamp", "version.txt");
    auto stamper = built("stampversion");
    stamped(stamper, stamp, directory);
    auto version_ = readText(stamp);
    assert(version_.startsWith("0.0.0-g") && !version_.canFind("release"), version_);

    git(["tag", "-a", "v1.2.3", "-m", "v"]);
    stamped(stamper, stamp, directory);
    assert(readText(stamp) == "1.2.3", readText(stamp));
}

version (Windows)
{
    enum host = "windows", other = "linux";
    /// What the test library's files are called: a MinGW-style import library, and the DLL it names.
    enum linkName = "libnum.dll.a", loadName = "num.dll";
}
else
{
    enum host = "linux", other = "windows";
    /// The shared library under its soname, which is both what's linked and what's loaded.
    enum linkName = "libnum.so.1", loadName = "libnum.so.1";
}

/// Builds the C library `num` into `directory` with clang, as `linkName` and `loadName`. Its function `twice`
/// multiplies by `factor`, so a test can tell two builds apart.
void buildNumLibrary(string directory, int factor = 2)
{
    import std.conv : text;

    import std.file : mkdirRecurse, write;
    import std.string : strip;

    mkdirRecurse(directory);
    auto source = buildPath(directory, "num.c");
    write(source, "#ifdef _WIN32\n__declspec(dllexport)\n#endif\nlong long twice(long long x) { return " ~ text(factor)
        ~ " * x; }\n");
    // As silverc finds it: a release's bundled one, in llvm beside the executables, before the PATH's.
    auto bundled = buildPath(root, "out", "llvm", "clang" ~ exe);
    auto clang = std.process.environment.get("SILVER_CLANG", exists(bundled) ? bundled : "clang");
    version (Windows)
    {
        // Linked as the conformance harness links its libraries: with no C runtime, by lld-link beside clang.
        auto lld = std.process.environment.get("SILVER_LLD",
            std.process.execute([clang, "-print-prog-name=lld-link"]).output.strip);
        auto obj = buildPath(directory, "num.obj");
        auto compiled = std.process.execute([clang, "-c", "-ffreestanding", "-o", obj, source]);
        assert(compiled.status == 0, compiled.output);
        auto linked = std.process.execute([lld, "/nologo", "/dll", "/noentry", "/nodefaultlib", "/out:"
            ~ buildPath(directory, loadName), "/implib:" ~ buildPath(directory, linkName), obj]);
        assert(linked.status == 0, linked.output);
    }
    else
    {
        auto built = std.process.execute([clang, "-shared", "-fPIC", "-ffreestanding", "-Wl,-soname," ~ loadName, "-o",
            buildPath(directory, loadName), source]);
        assert(built.status == 0, built.output);
    }
}

/// An environment with nothing that finds a library: none at all, but on Windows the system's directory.
string[string] cleanEnvironment()
{
    version (Windows) return ["SystemRoot": std.process.environment.get("SystemRoot", `C:\Windows`)];
    else return null;
}

@("silver.toml's [native] table gives a library kept with the project: run on both backends, tested, and built with a copy beside the program")
unittest
{
    import std.file : copy, mkdirRecurse, PreserveAttributes, readText;

    auto project = makeTree("frontend-native", [
        "silver.toml": "name = \"app\"\nsource = \"src\"\n\n[native.num." ~ host ~ "]\nlink = \"vendor/" ~ linkName
            ~ "\"\nload = \"vendor/" ~ loadName ~ "\"\n\n[native.num." ~ other ~ "]\nlink = \"vendor/" ~ other
            ~ "/not-here\"\n",
        "src/num.ag": "module app.num\n\nnative library \"num\"\n\nnative def twice(x: Int64): Int64\n",
        "src/main.ag": "module app.main\n\nimport app.num\n\ndef main(): Unit {\n    print(twice(21))\n}\n\n"
            ~ "test \"twice\" => expect(twice(2) == 4)\n",
        "out/": "",
        "elsewhere/": "",
    ]);
    scope (exit) removeTree(project);
    buildNumLibrary(buildPath(project, "vendor"));

    expectRan(silver(["run"], project), "42\n");
    expectRan(silver(["run", "-b", "llvm"], project), "42\n");
    expectRan(silver(["test", "-b", "both"], project), "1 passed, 0 failed\n");
    expectRan(silver(["test", "-b", "llvm"], project), "1 passed, 0 failed\n");

    // Built, the program has its library beside it, and runs from anywhere with nothing in the environment.
    auto output = buildPath(project, "out", "app" ~ exe);
    expectRan(silver(["build", "-o", output], project), "");
    assert(exists(buildPath(project, "out", loadName)));
    auto ran = std.process.execute([output], cleanEnvironment, std.process.Config.newEnv, size_t.max,
        buildPath(project, "elsewhere"));
    assert(ran.status == 0 && ran.output.replace("\r\n", "\n") == "42\n", ran.output);
    // The two moved together still work.
    auto moved = buildPath(project, "elsewhere", "app" ~ exe);
    copy(output, moved, PreserveAttributes.yes);
    copy(buildPath(project, "out", loadName), buildPath(project, "elsewhere", loadName), PreserveAttributes.yes);
    ran = std.process.execute([moved], cleanEnvironment, std.process.Config.newEnv, size_t.max, tempDir);
    assert(ran.status == 0 && ran.output.replace("\r\n", "\n") == "42\n", ran.output);

    // silverc takes the same files by hand.
    auto byHand = runIn([built("silverc"), "--package", "app=src", "--native-load", "app:num=" ~ buildPath("vendor", loadName),
        buildPath("src", "main.ag")], project);
    expectRan(byHand, "42\n");
    // Without them the library is looked for by name, as before.
    auto unfound = runIn([built("silverc"), "--package", "app=src", buildPath("src", "main.ag")], project);
    assert(unfound.status == 1 && unfound.output.canFind("AG0108"), unfound.output);
}

@("a mistake in a [native] table stops the run, at its line in silver.toml")
unittest
{
    auto project = makeTree("frontend-native-mistake", [
        "silver.toml": "name = \"app\"\n\n[native.num." ~ host ~ "]\nload = \"vendor/gone.so\"\n",
        "main.ag": "def main(): Unit {}\n",
    ]);
    scope (exit) removeTree(project);
    auto ran = silver(["main.ag"], project);
    assert(ran.status == 1 && ran.output.startsWith("silver.toml(4,8): Error AG0158: `load` for the library 'num' is "),
        ran.output);
    // Inside a project the files come from silver.toml, not the command line.
    ran = silver(["--native-load", "app:num=x", "main.ag"], project);
    assert(ran.status == 1 && ran.output.canFind("Error AG0143: --native-load is given by hand"), ran.output);
}

@("each package's table is for its own modules: a test run over two packages gets each one's library, and a program with both is refused")
unittest
{
    string package_(string name)
    {
        return "name = \"" ~ name ~ "\"\nsource = \"src\"\n\n[native.num." ~ host ~ "]\nlink = \"vendor/" ~ linkName
            ~ "\"\nload = \"vendor/" ~ loadName ~ "\"\n";
    }
    enum num = "native library \"num\"\n\nnative def twice(x: Int64): Int64\n";
    auto ws = makeTree("frontend-native-packages", [
        "silver.toml": "name = \"ws\"\nsource = \"src\"\n\n[[package]]\npath = \"a\"\n\n[[package]]\npath = \"b\"\n\n"
            ~ "[[package]]\npath = \"both\"\ntest = false\n",
        "src/": "",
        "a/silver.toml": package_("a"),
        "a/src/num.ag": "module a.num\n\n" ~ num ~ "\ntest \"by two\" => expect(twice(2) == 4)\n",
        "b/silver.toml": package_("b"),
        "b/src/num.ag": "module b.num\n\n" ~ num ~ "\ntest \"by three\" => expect(twice(2) == 6)\n",
        "both/silver.toml": "name = \"both\"\nuses = [\"a\", \"b\"]\n\n[[package]]\npath = \"../a\"\n\n[[package]]\n"
            ~ "path = \"../b\"\n",
        "both/main.ag": "module both.main\n\nimport a.num\nimport b.num\n\ndef main(): Unit {\n    print(a.num.twice(1))\n}\n",
    ]);
    scope (exit) removeTree(ws);
    buildNumLibrary(buildPath(ws, "a", "vendor"), 2);
    buildNumLibrary(buildPath(ws, "b", "vendor"), 3);

    foreach (backend; ["interpreter", "llvm", "both"])
        expectRan(silver(["test", "-b", backend], ws), "2 passed, 0 failed\n");

    // One program with both packages' modules has one file for `num`, so the two tables disagree.
    auto both = buildPath(ws, "both");
    auto ran = silver(["run"], both);
    assert(ran.status == 1, ran.output);
    // Outside the working directory, paths are shown whole.
    auto at = (string[] path...) => buildPath(ws ~ path);
    assert(ran.output.startsWith(at("b", "src", "num.ag") ~ "(3,1): Error AG0018: The library 'num' is given two files to "
        ~ "link against in this program: " ~ at("a", "vendor", linkName) ~ " by " ~ at("a", "silver.toml") ~ ", for 'a', "
        ~ "where a.num names it, and " ~ at("b", "vendor", linkName) ~ " by " ~ at("b", "silver.toml") ~ ", for 'b', here. "
        ~ "A program has one file for each library, so give it in one of the two, or the same file in both\n"), ran.output);
    // By hand, the options that gave them are named.
    auto a = buildPath(ws, "a", "vendor", loadName), b = buildPath(ws, "b", "vendor", loadName);
    ran = runIn([built("silverc"), "--package", "a=" ~ buildPath(ws, "a", "src"), "--package", "b=" ~ buildPath(ws, "b", "src"),
        "--package", "both=.", "--uses", "both=a,b", "--native-load", "a:num=" ~ a, "--native-load", "b:num=" ~ b,
        "main.ag"], both);
    assert(ran.status == 1 && ran.output.canFind("Error AG0018: The library 'num' is given two files to load in this "
        ~ "program: " ~ a ~ " by `--native-load a:num=" ~ a ~ "`, where a.num names it, and " ~ b ~ " by `--native-load "
        ~ "b:num=" ~ b ~ "`, here."), ran.output);
}

/// A program that writes lines until it can't.
enum endless = "def main(): Unit {\n    mutable val i = 0\n    while i < 5000000 {\n        print(\"line {i}\")\n"
    ~ "        i += 1\n    }\n}\n\ntest \"prints\" => print(\"in a test\")\n";

/// Runs `arguments` with its standard output a pipe that is read for one line and then closed, as `| head -1` does,
/// and returns the status and what it wrote to standard error. With `readLine` false the reader closes without reading.
Ran runWithOutputClosed(string[] arguments, string workingDirectory, bool readLine = true)
{
    import std.file : readText, remove;
    import std.stdio : File, stdin;

    auto errors = buildPath(tempDir, "silver-closed-pipe-" ~ to!string(std.process.thisProcessID) ~ ".txt");
    scope (exit) if (exists(errors)) remove(errors);
    auto output = std.process.pipe();
    int status;
    string first;
    {
        auto stderr_ = File(errors, "w");
        auto pid = std.process.spawnProcess(arguments, stdin, output.writeEnd, stderr_, null, std.process.Config.none,
            workingDirectory);
        output.writeEnd.close();
        stderr_.close();
        if (readLine) first = output.readEnd.readln();
        output.readEnd.close();
        status = std.process.wait(pid);
    }
    assert(!readLine || first.replace("\r\n", "\n") == "line 0\n", "the first line was " ~ first);
    return Ran(status, readText(errors).replace("\r\n", "\n"));
}

/// Runs `arguments` with standard output a file opened for reading, which a write to fails on.
Ran runWithOutputUnwritable(string[] arguments, string workingDirectory)
{
    import std.file : readText, remove, write;
    import std.stdio : File, stdin;

    auto base = buildPath(tempDir, "silver-unwritable-" ~ to!string(std.process.thisProcessID));
    write(base ~ ".out", "");
    scope (exit) foreach (suffix; [".out", ".err"]) if (exists(base ~ suffix)) remove(base ~ suffix);
    int status;
    {
        auto unwritable = File(base ~ ".out", "r");
        auto errors = File(base ~ ".err", "w");
        status = std.process.wait(std.process.spawnProcess(arguments, stdin, unwritable, errors, null,
            std.process.Config.none, workingDirectory));
    }
    return Ran(status, readText(base ~ ".err").replace("\r\n", "\n"));
}

@("a program whose standard output is closed by its reader ends with status 1 and no message, on both backends, as silver and silverc run it")
unittest
{
    auto project = makeTree("frontend-closed-pipe", ["main.ag": endless]);
    scope (exit) removeTree(project);
    foreach (backend; ["interpreter", "llvm"])
    {
        auto bySilver = runWithOutputClosed([built("silver"), "-b", backend, "main.ag"], project);
        assert(bySilver.status == 1 && bySilver.output == "", backend ~ ": status " ~ to!string(bySilver.status)
            ~ ", standard error:\n" ~ bySilver.output);
        auto bySilverc = runWithOutputClosed([built("silverc"), "-b", backend, "main.ag"], project);
        assert(bySilverc.status == 1 && bySilverc.output == "", backend ~ ": status " ~ to!string(bySilverc.status)
            ~ ", standard error:\n" ~ bySilverc.output);
    }
    // A built executable too.
    auto exePath = buildPath(project, "endless" ~ exe);
    expectRan(silver(["build", "-o", exePath, "main.ag"], project), "");
    auto built_ = runWithOutputClosed([exePath], project);
    assert(built_.status == 1 && built_.output == "", "status " ~ to!string(built_.status) ~ ", standard error:\n"
        ~ built_.output);
}

@("a program that can't write its output for another reason ends with status 1 and a message, on both backends")
unittest
{
    // The short programs write less than a buffer holds, so a compiled one finds out as it ends: at the end of
    // `main`, or in `exit`.
    auto project = makeTree("frontend-unwritable", [
        "main.ag": endless,
        "short.ag": "def main(): Unit {\n    print(\"hi\")\n}\n",
        "exits.ag": "import std.process\n\ndef main(): Unit {\n    print(\"hi\")\n    exit(3)\n}\n",
    ]);
    scope (exit) removeTree(project);
    foreach (backend; ["interpreter", "llvm"])
        foreach (file; ["main.ag", "short.ag", "exits.ag"])
        {
            auto ran = runWithOutputUnwritable([built("silver"), "-b", backend, file], project);
            assert(ran.status == 1 && ran.output.startsWith("error: couldn't write output: ") && ran.output.count('\n') == 1,
                backend ~ " " ~ file ~ ": status " ~ to!string(ran.status) ~ ", standard error:\n" ~ ran.output);
        }
}

@("silverc's own output, more than a buffer holds, to a standard output it can't write ends with status 1 and a message, not a D exception")
unittest
{
    import std.range : iota;
    import std.algorithm : map;

    // Its Core is tens of kilobytes, so the write fails while silverc runs rather than at its final flush.
    auto big = "def main(): Unit {\n" ~ iota(600).map!(i => "    print(\"line number " ~ to!string(i)
        ~ " of a long program\")\n").join ~ "}\n";
    auto project = makeTree("frontend-unwritable-tool", ["big.ag": big]);
    scope (exit) removeTree(project);
    auto ran = runWithOutputUnwritable([built("silverc"), "--emit-core", "big.ag"], project);
    assert(ran.status == 1 && ran.output.startsWith("error: couldn't write output: ") && ran.output.count('\n') == 1,
        "status " ~ to!string(ran.status) ~ ", standard error:\n" ~ ran.output);
}

@("silver test with standard output closed by its reader ends quietly, on both backends")
unittest
{
    auto project = makeTree("frontend-closed-test", ["main.ag": endless]);
    scope (exit) removeTree(project);
    foreach (backend; ["interpreter", "llvm"])
    {
        // The report is one line, read by nothing: the reader is closed before the tool writes it.
        auto ran = runWithOutputClosed([built("silver"), "test", "-b", backend, "main.ag"], project, false);
        assert(ran.status == 1 && ran.output == "", backend ~ ": status " ~ to!string(ran.status)
            ~ ", standard error:\n" ~ ran.output);
    }
}

/// What runs `file` in `project` as one process, on each backend: `silverc` interpreting it, and its executable.
string[][string] asOneProcess(string project, string file)
{
    auto exePath = buildPath(project, "built-" ~ file ~ exe);
    expectRan(silver(["build", "-o", exePath, file], project), "");
    return ["interpreter": [built("silverc"), "-b", "interpreter", file], "llvm": [exePath]];
}

/// Writes `text` to a program's standard input. When the program has ended, what it did is for the test to report,
/// so the write fails without a word, and without the signal that would end the tests.
void send(std.stdio.File input, string text)
{
    import std.exception : ErrnoException;

    version (Posix)
    {
        import core.sys.posix.signal : SIG_IGN, signal, SIGPIPE;

        auto before = signal(SIGPIPE, SIG_IGN);
        scope (exit) signal(SIGPIPE, before);
    }
    // Unbuffered, so closing it has nothing left to write.
    input.setvbuf(0, std.stdio._IONBF);
    try input.rawWrite(text);
    catch (ErrnoException) {}
}

@("a message flushed to a pipe is there to read while the program waits for the next, on both backends")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import core.atomic : atomicLoad, atomicStore;

    enum server = `def answer<R: Reader<E>, W: Writer<F>, E, F>(source: R, sink: W): Unit ! E | F {
    while val header = source.readLineBytes()? {
        val body = source.readBytes(length(header))?
        sink.print(length(body))?
        sink.writeBytes(body)?
        sink.flush()?
    }
}

def main(): Unit ! IoError => answer(stdin, stdout)?
`;
    auto project = makeTree("frontend-serve", ["serve.ag": server]);
    scope (exit) removeTree(project);
    foreach (backend, command; asOneProcess(project, "serve.ag"))
    {
        auto process = std.process.pipeProcess(command, std.process.Redirect.stdin | std.process.Redirect.stdout, null,
            std.process.Config.none, project);
        // A reply that never comes would leave the test waiting, so the program is ended, which ends its output.
        shared bool answered;
        auto watch = new Thread({
            foreach (_; 0 .. 600)
            {
                if (atomicLoad(answered)) return;
                Thread.sleep(50.msecs);
            }
            std.process.kill(process.pid);
        });
        watch.start();
        string[] replies;
        foreach (message; ["a\r\nb\n", "\xff\x1a\x00\r\n"])
        {
            send(process.stdin, "12345\r\n" ~ message);
            replies ~= cast(string) process.stdout.rawRead(new char[7]).idup;
        }
        process.stdin.close();
        auto status = std.process.wait(process.pid);
        atomicStore(answered, true);
        watch.join();
        assert(replies == ["5\na\r\nb\n", "5\n\xff\x1a\x00\r\n"] && status == 0, backend ~ ": status " ~ to!string(status)
            ~ ", replies " ~ to!string(cast(ubyte[][]) replies));
    }
}

version (Posix)
@("a prompt without a line's end shows on a terminal before the program waits for its answer, on both backends")
unittest
{
    import core.sys.posix.fcntl : O_NOCTTY, O_RDWR;
    import core.sys.posix.poll : poll, pollfd, POLLIN;
    import core.sys.posix.stdlib : grantpt, posix_openpt, ptsname, unlockpt;
    import core.sys.posix.unistd : close, read;
    import std.stdio : File, stderr;
    import std.string : fromStringz;

    auto project = makeTree("frontend-prompt", ["prompt.ag":
        "def main(): Unit ! IoError {\n    write(\"name? \")\n    print(\"hello {read()? ?? \"nobody\"}\")\n}\n"]);
    scope (exit) removeTree(project);
    foreach (backend, command; asOneProcess(project, "prompt.ag"))
    {
        auto terminal = posix_openpt(O_RDWR | O_NOCTTY);
        assert(terminal >= 0 && grantpt(terminal) == 0 && unlockpt(terminal) == 0, "no pseudo-terminal");
        scope (exit) close(terminal);
        // What shows on the terminal until `end` does, or for as long as something keeps coming.
        string shownUntil(string end)
        {
            string shown;
            while (!shown.canFind(end))
            {
                auto waiting = pollfd(terminal, POLLIN);
                if (poll(&waiting, 1, 30_000) <= 0) break;
                char[256] part;
                auto got = read(terminal, part.ptr, part.length);
                if (got <= 0) break;
                shown ~= part[0 .. got];
            }
            return shown;
        }

        // The input is a pipe: glibc writes out a terminal's output itself before it reads from a terminal.
        auto input = std.process.pipe();
        auto screen = File(ptsname(terminal).fromStringz.idup, "w");
        auto pid = std.process.spawnProcess(command, input.readEnd, screen, stderr, null, std.process.Config.none, project);
        screen.close();
        auto prompt = shownUntil("name? ");
        send(input.writeEnd, "jo\n");
        input.writeEnd.close();
        auto answer = shownUntil("hello jo");
        auto status = std.process.wait(pid);
        assert(prompt == "name? " && answer.canFind("hello jo") && status == 0, backend ~ ": status " ~ to!string(status)
            ~ ", the prompt was `" ~ prompt ~ "`, then `" ~ answer ~ "`");
    }
}

@("standard output and error going to one pipe come out in the order they were written, natives' output among them, on both backends")
unittest
{
    enum mixed = `import lang.c

native def puts(text: CString): Int32

def main(): Unit {
    print("a")
    stderr.print("b")!
    write("c\n")
    _ = puts(toCString("d"))
    stdout.print("e")!
    stderr.writeBytes([102, 13, 10])!
    print("g")
    panic("h")
}
`;
    auto project = makeTree("frontend-order", ["mixed.ag": mixed]);
    scope (exit) removeTree(project);
    foreach (backend, command; asOneProcess(project, "mixed.ag"))
    {
        auto ran = std.process.execute(command, null, std.process.Config.none, size_t.max, project);
        assert(ran.output == "a\nb\nc\nd\ne\nf\r\ng\npanic: mixed.ag(13,5): h\n" && ran.status == 101,
            backend ~ ": status " ~ to!string(ran.status) ~ ", output:\n" ~ ran.output);
    }
}

@("a write to a stream that's named gives back its failure, and the program goes on, where print ends it, on both backends")
unittest
{
    enum named = `def main(): Unit {
    mutable val i = 0
    while i < 5000000 {
        stdout.print("line {i}") catch {
            WriteFailed(path, reason) => {
                stderr.print("{path} {reason == ""}")!
                return
            }
        }
        i += 1
    }
}
`;
    auto project = makeTree("frontend-named-failure", [
        "named.ag": named,
        "flushed.ag": "def main(): Unit ! WriteFailed {\n    print(\"hi\")\n    stdout.flush()?\n}\n",
        // Standard output is written out before standard error is, and its failure is still its own.
        "later.ag": "def main(): Unit {\n    print(\"hi\")\n    stderr.print(\"after\")!\n}\n",
    ]);
    scope (exit) removeTree(project);
    foreach (backend, command; asOneProcess(project, "named.ag"))
    {
        foreach (ran; [runWithOutputClosed(command, project), runWithOutputUnwritable(command, project)])
            assert(ran.status == 0 && ran.output == "standard output false\n", backend ~ ": status " ~ to!string(ran.status)
                ~ ", standard error:\n" ~ ran.output);
    }
    foreach (backend, command; asOneProcess(project, "flushed.ag"))
    {
        auto ran = runWithOutputUnwritable(command, project);
        assert(ran.status == 1 && ran.output.startsWith("error: couldn't write standard output: "), backend ~ ": status "
            ~ to!string(ran.status) ~ ", standard error:\n" ~ ran.output);
    }
    foreach (backend, command; asOneProcess(project, "later.ag"))
    {
        auto ran = runWithOutputUnwritable(command, project);
        assert(ran.status == 1 && ran.output.startsWith("after\nerror: couldn't write output: "), backend ~ ": status "
            ~ to!string(ran.status) ~ ", standard error:\n" ~ ran.output);
    }
}

@("input that can't be read is InputFailed with the system's reason, on both backends")
unittest
{
    import std.stdio : File, stderr;

    auto project = makeTree("frontend-unreadable", ["reads.ag": "def main(): Unit {\n    _ = read() catch { e => { print(e); None } }\n"
        ~ "    _ = stdin.readBytes(1) catch { e => { print(e); [] } }\n    _ = stdin.readLineBytes() catch { e => { print(e); None } }\n}\n"]);
    scope (exit) removeTree(project);
    foreach (backend, command; asOneProcess(project, "reads.ag"))
    {
        auto output = std.process.pipe();
        auto pid = std.process.spawnProcess(command, File(buildPath(project, "written.txt"), "w"), output.writeEnd,
            stderr, null, std.process.Config.none, project);
        output.writeEnd.close();
        auto text = output.readEnd.byLineCopy.join("\n");
        assert(std.process.wait(pid) == 0 && text.count("couldn't read input: ") == 3, backend ~ ":\n" ~ text);
    }
}

@("out/ has the silver and silverc that were last built into build/, so these tests run what was built")
unittest
{
    import std.file : read;

    foreach (name; ["silver", "silverc"])
        assert(read(built(name)) == read(buildPath(root, "build", name ~ exe)), built(name) ~ " isn't the "
            ~ buildPath(root, "build", name ~ exe) ~ " last built");
}
