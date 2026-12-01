/// Code generation tests. Each one compiles a Silver program to IR and checks it, and links and
/// runs it when clang is available.
module silver.codegen.gen_tests;

version (unittest):

import core.exception : AssertError;
import std.algorithm : any, canFind, count, endsWith, filter, findSplitBefore, map, splitter, startsWith;
import std.array : array, join;
import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
import std.format : format;
import std.path : buildPath;
import std.process : escapeShellCommand, escapeShellFileName, execute, executeShell;
import std.range : iota;
import std.stdio : writeln;
import std.string : indexOf, replace;
import std.uuid : randomUUID;

import fluent.asserts;

import silver.ast;
import silver.codegen.gen : generate;
import silver.codegen.toolchain : executablePath, findToolchain, linkExecutable, Optimization, Toolchain;
import silver.core : lowerProgram;
import silver.loader : load, Packages, standardPrelude, withStandardLibrary;
import silver.sema : analyze;

/// IR for `source`, loaded as main.ag with the real stdlib. Load or sema errors fail the test,
/// so every failure here is about lowering or codegen.
string generateSource(string source, string file = __FILE__, size_t line = __LINE__)
{
    string[] libraries;
    return generateSource(source, libraries, file, line);
}

/// ditto, with the libraries the program has to be linked with.
string generateSource(string source, out string[] libraries, string file = __FILE__, size_t line = __LINE__)
{
    auto context = new SourceContext;
    auto program = load(source, "main.ag", Packages(withStandardLibrary([])), standardPrelude, context);
    if (!context.collector.hasErrors)
    {
        auto analysis = analyze(program, context.collector);
        if (!context.collector.hasErrors)
        {
            auto lowered = lowerProgram(program, analysis);
            libraries = lowered.libraries.dup;
            return generate(lowered, program.sources);
        }
    }
    throw new AssertError("The test program failed to load or analyze:\n"
        ~ context.collector.errors.map!(d => formatDiagnostic(d, context.sources)).join("\n"), file, line);
}

struct Run
{
    int status;
    /// stdout and stderr, with Windows newlines normalized.
    string output;
}

/// Generates IR for `source` and, if clang is available, links and runs it. Returns
/// false without running when a tool is missing, so the caller can skip its checks on the
/// result. `inputPath` is the program's standard input, if it has one. A link failure fails the
/// test and keeps the IR on disk for inspection.
bool compileAndRun(string source, out Run run, Optimization optimization = Optimization.none, string inputPath = null,
    string file = __FILE__, size_t line = __LINE__)
{
    string[] libraries;
    auto ir = generateSource(source, libraries, file, line);

    Toolchain toolchain;
    if (auto missing = findToolchain(toolchain))
    {
        writeln("    note: ", missing, " The program was generated but not run.");
        return false;
    }

    auto directory = buildPath(tempDir, "silver-codegen-" ~ randomUUID().toString());
    mkdirRecurse(directory);
    auto irPath = buildPath(directory, "main.ll");
    auto exePath = executablePath(buildPath(directory, "main"));
    write(irPath, ir);

    auto linked = linkExecutable(toolchain, irPath, exePath, libraries, optimization);
    if (!linked.succeeded)
    {
        throw new AssertError("Linking failed (IR kept at " ~ irPath ~ "):\n" ~ linked.output
            ~ "\n--- IR\n" ~ ir, file, line);
    }

    auto result = inputPath is null ? execute([exePath])
        : executeShell(escapeShellCommand(exePath) ~ " < " ~ escapeShellFileName(inputPath));
    run = Run(result.status, result.output.replace("\r\n", "\n"));
    rmdirRecurse(directory);
    return true;
}

/// The name of the struct type defined as `fields` in `ir`, which fails the test if there is none.
string structNamed(string ir, string fields, string file = __FILE__, size_t line = __LINE__)
{
    import std.string : lineSplitter;

    auto definition = " = type " ~ fields;
    foreach (text; ir.lineSplitter)
    {
        if (text.endsWith(definition)) return text[0 .. $ - definition.length];
    }
    throw new AssertError("No struct type is defined as " ~ fields ~ " in:\n" ~ ir, file, line);
}

/// The lines of `ir` between the one that starts with `first` and the next `}`.
string[] functionLines(string ir, string first, string file = __FILE__, size_t line = __LINE__)
{
    import std.algorithm : countUntil;
    import std.array : array;
    import std.string : lineSplitter;

    auto lines = ir.lineSplitter.array;
    auto start = lines.countUntil!(text => text.startsWith(first));
    if (start < 0) throw new AssertError("No line starts with " ~ first ~ " in:\n" ~ ir, file, line);
    return lines[start .. start + lines[start .. $].countUntil("}")];
}

@("codegen compiles an empty main into a program that exits cleanly and prints nothing")
unittest
{
    Run run;
    if (!compileAndRun("def main(): Unit => ()", run)) return;

    run.status.should.equal(0);
    run.output.should.equal("");
}

// A let gets a stack slot named after its Local, stores its value there, and each use loads
// from it. Mutable locals will need the slot anyway, so immutable ones share the scheme and
// LLVM's mem2reg turns them into registers.
@("codegen stores a let's value in its slot, and a use of the local loads it")
unittest
{
    auto source = "def main(): Unit {\n    val a = 7\n    val b = a\n}";
    auto ir = generateSource(source);

    ir.should.contain("%a.addr = alloca i64");
    ir.should.contain("store i64 7, ptr %a.addr");
    ir.should.contain("%.t0 = load i64, ptr %a.addr");
    ir.should.contain("%b.addr = alloca i64");
    ir.should.contain("store i64 %.t0, ptr %b.addr");
    ir.indexOf("store i64 7, ptr %a.addr").should.be.lessThan(ir.indexOf("%.t0 = load i64, ptr %a.addr"));

    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(0);
}

@("codegen prints an Int with printl")
unittest
{
    Run run;
    if (!compileAndRun("def main(): Unit {\n    printl(42)\n}", run)) return;

    run.status.should.equal(0);
    run.output.should.equal("42\n");
}

@("codegen's read reports input it can't read as InputFailed, with the OS's message")
unittest
{
    // Windows can't make a directory a program's standard input.
    version (Posix)
    {
        Run run;
        if (!compileAndRun("def main(): Unit {\n    printl(read())\n}", run, Optimization.none, tempDir)) return;

        run.status.should.equal(0);
        run.output.should.equal("Error(couldn't read input: Is a directory)\n");
    }
}

@("codegen declares each runtime function once, and prints the String a value is formatted to")
unittest
{
    import std.algorithm : count;

    auto ir = generateSource("def main(): Unit {\n    printl(1)\n    print(())\n    printl(2)\n}");

    ir.count("declare void @silver_printl(ptr, i64)").should.equal(1);
    ir.count("declare void @silver_format_int(i64, ptr, ptr)").should.equal(1);
    ir.count("call void @silver_printl(").should.equal(2);
    ir.count("call void @silver_print(").should.equal(1);
    ir.should.contain("call void @silver_format_int(i64 1,");
}

@("codegen passes a local to a native by loading it from its slot")
unittest
{
    Run run;
    if (!compileAndRun("def main(): Unit {\n    val a = 7\n    print(a)\n    printl(())\n}", run)) return;

    run.output.should.equal("7()\n");
}

@("codegen picks signed or unsigned instructions from the operands' type")
unittest
{
    auto source = "def main(): Unit {\n    val a: Int8 = -7\n    val b: Int8 = 2\n    val c: UInt8 = 250\n"
        ~ "    printl(a / b)\n    printl(a % b)\n    printl(a >> 1)\n    printl(c >> 1)\n"
        ~ "    printl(a < b)\n    printl(c > 3)\n}";
    auto ir = generateSource(source);

    ir.should.contain("sdiv i8");
    ir.should.contain("srem i8");
    ir.should.contain("ashr i8");
    ir.should.contain("lshr i8");
    ir.should.contain("icmp slt i8");
    ir.should.contain("icmp ugt i8");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("-3\n-1\n-4\n125\ntrue\ntrue\n");
}

@("codegen lowers Float arithmetic to the floating-point instructions, negating with fneg")
unittest
{
    auto source = "def main(): Unit {\n    val a = 1.5\n    printl(a * 2.0 - 0.5)\n    printl(-a)\n    printl(a != a)\n}";
    auto ir = generateSource(source);

    ir.should.contain("fneg double");
    ir.should.contain("fcmp une double");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("2.5\n-1.5\nfalse\n");
}

@("codegen holds a Float32 as an LLVM float, rounding a constant and converting with fptrunc and fpext")
unittest
{
    auto source = "def main(): Unit {\n    val a: Float32 = 0.1\n    val d = Float(a)\n    printl(a * 3 - a)\n"
        ~ "    printl(Float32(d + 1.0))\n    printl(d)\n    printl(Int(a * 20))\n}";
    auto ir = generateSource(source);

    ir.should.contain("fmul float");
    ir.should.contain("fsub float");
    ir.should.contain("fptrunc double");
    ir.should.contain("fpext float");
    ir.should.contain("@silver_format_float32");
    ir.should.contain("float 0x3FB99999A0000000");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("0.20000002\n1.1\n0.10000000149011612\n2\n");
}

@("codegen declares a native from its signature and calls it with the C calling convention")
unittest
{
    auto source = "native def sqrt(x: Float): Float\nnative(\"silver_nowNanos\") def nowNanos(): Int\n"
        ~ "def main(): Unit {\n    printl(sqrt(16.0))\n    val now = nowNanos()\n"
        ~ "    printl(now > 1600000000000000000)\n}";
    auto ir = generateSource(source);

    ir.should.contain("declare ccc double @sqrt(double) nobuiltin");
    ir.should.contain("call ccc double @sqrt(double 0x4030000000000000)");
    ir.should.contain("declare ccc i64 @silver_nowNanos()");
    ir.should.not.contain("silver_sqrt");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("4.0\ntrue\n");
}

// C passes `bool` and integers narrower than `int` extended to 32 bits, and LLVM leaves that to
// the attributes, so without them the callee can read garbage in the upper bits.
@("codegen extends Bool and small integers at the C boundary, on parameters and results")
unittest
{
    auto ir = generateSource("native def f(a: Int8, b: UInt16, c: Bool, d: Int32, e: UInt64): UInt8\n"
        ~ "native def g(): Int16\nnative def h(): Bool\n"
        ~ "def main(): Unit {\n    val x = f(-1, 2, true, 3, 4)\n    val y = g()\n    val z = h()\n}");

    ir.should.contain("declare ccc zeroext i8 @f(i8 signext, i16 zeroext, i1 zeroext, i32, i64)");
    ir.should.contain("call ccc zeroext i8 @f(i8 signext -1, i16 zeroext 2, i1 zeroext true, i32 3, i64 4)");
    ir.should.contain("declare ccc signext i16 @g()");
    ir.should.contain("declare ccc zeroext i1 @h()");

    // The attribute goes after a parameter's type, or clang refuses the declaration.
    auto source = "native(\"toupper\") def upper(c: UInt8): Int32\nnative(\"srand\") def seed(value: Bool): Unit\n"
        ~ "def main(): Unit {\n    seed(true)\n    printl(upper(97) > 0)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(0);
}

@("codegen passes a native type as a pointer, and an option of one as a pointer that may be null")
unittest
{
    auto source = "native type Block\nnative def malloc(size: UInt64): Block?\nnative def free(block: Block?): Unit\n"
        ~ "native def realloc(block: Block, size: UInt64): Block\n"
        ~ "def main(): Unit {\n    val b = malloc(8)\n    printl(b != None)\n    free(b)\n    free(None)\n}";
    auto ir = generateSource(source);

    ir.should.contain("declare ccc ptr @malloc(i64) nobuiltin");
    ir.should.contain("declare ccc void @free(ptr) nobuiltin");
    ir.should.contain("icmp ne ptr");
    ir.should.contain("select i1");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("true\n");
}

@("codegen calls a native returning Unit as void, and one returning Never as noreturn")
unittest
{
    auto source = "native def srand(seed: UInt32): Unit\nnative def exit(status: Int32): Never\n"
        ~ "def main(): Unit {\n    srand(7)\n    printl(1)\n    exit(3)\n    printl(2)\n}";
    auto ir = generateSource(source);

    ir.should.contain("declare ccc void @srand(i32) nobuiltin\n");
    ir.should.contain("call ccc void @srand(i32 7)");
    ir.should.contain("declare ccc void @exit(i32) nobuiltin noreturn");
    ir.should.contain("call ccc void @exit(i32 3)\n  unreachable");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(3);
    run.output.should.equal("1\n");
}

@("codegen calls a Silver function directly, passing its arguments and using its result")
unittest
{
    auto source = "def add(a: Int, b: Int): Int => a + b\ndef answer(): Int => 42\n"
        ~ "def main(): Unit {\n    printl(add(3, 4))\n    printl(answer())\n}";
    auto ir = generateSource(source);

    ir.should.contain("define internal i64 @\"main.add\"(i64 %a, i64 %b)");
    ir.should.contain("call i64 @\"main.add\"(i64 3, i64 4)");
    ir.should.contain("call i64 @\"main.answer\"()");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(0);
    run.output.should.equal("7\n42\n");
}

@("codegen leaves a Unit parameter out of the definition and the call, but still evaluates its argument")
unittest
{
    auto source = "def second(u: Unit, x: Int): Int => x\n"
        ~ "def main(): Unit {\n    printl(second(printl(1), 2))\n}";
    auto ir = generateSource(source);

    ir.should.contain("define internal i64 @\"main.second\"(i64 %x)");
    ir.should.contain("call i64 @\"main.second\"(i64 2)");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("1\n2\n");
}

@("codegen passes a mutable argument as a pointer to its slot, which the callee reads through")
unittest
{
    auto source = "def show(mutable n: Int): Unit => printl(n)\n"
        ~ "def forward(mutable n: Int): Unit => show(mutable n)\n"
        ~ "def main(): Unit {\n    mutable val count = 5\n    forward(mutable count)\n}";
    auto ir = generateSource(source);

    ir.should.contain("define internal void @\"main.show\"(ptr %n)");
    ir.should.contain("load i64, ptr %n");
    ir.should.not.contain("%n.addr");
    ir.should.contain("call void @\"main.forward\"(ptr %count.addr)");
    ir.should.contain("call void @\"main.show\"(ptr %n)");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("5\n");
}

@("codegen ends the block after a call to a Silver function that returns Never")
unittest
{
    auto source = "native def exit(status: Int32): Never\ndef stop(): Never => exit(3)\n"
        ~ "def main(): Unit {\n    stop()\n    printl(1)\n}";
    auto ir = generateSource(source);

    ir.should.contain("call void @\"main.stop\"()\n  unreachable");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(3);
    run.output.should.equal("");
}

@("natives that bind one symbol and cross alike are declared once")
unittest
{
    // Signedness that decides no extension doesn't change what crosses.
    generateSource("native(\"llabs\") def a(x: Int64): Int64\nnative(\"llabs\") def b(x: UInt64): UInt64\n"
        ~ "def main(): Unit {\n    val x = a(1)\n    val y = b(2)\n}").should.contain("declare ccc i64 @llabs(i64)");
}

@("codegen declares a native taking and returning structures with the types clang gives the same C signature")
unittest
{
    auto source = "native type Vector2(x: Float32, y: Float32)\nnative type Five(a: Int32, b: Int32, c: Int32, d: Int32, e: Int32)\n"
        ~ "native type Triple(a: Float32, b: Float32, c: Float32)\n"
        ~ "native def add(a: Vector2, b: Vector2): Vector2\nnative def reverse(f: Five): Five\nnative def rotate(t: Triple): Triple\n"
        ~ "def main(): Unit {\n    printl(add(Vector2(1.0, 2.0), Vector2(3.0, 4.0)))\n"
        ~ "    printl(reverse(Five(1, 2, 3, 4, 5)))\n    printl(rotate(Triple(1.0, 2.0, 3.0)))\n}";
    auto ir = generateSource(source);
    version (Windows)
    {
        ir.should.contain("declare ccc i64 @add(i64, i64)");
        ir.should.contain("declare ccc void @reverse(ptr sret([20 x i8]) align 4, ptr)");
        ir.should.contain("declare ccc void @rotate(ptr sret([12 x i8]) align 4, ptr)");
    }
    else
    {
        ir.should.contain("declare ccc <2 x float> @add(<2 x float>, <2 x float>)");
        ir.should.contain("declare ccc void @reverse(ptr sret([20 x i8]) align 4, ptr byval([20 x i8]) align 8)");
        ir.should.contain("declare ccc { <2 x float>, float } @rotate(<2 x float>, float)");
    }
}

version (linux)
{
    @("codegen links the native library a program's natives come from")
    unittest
    {
        string[] libraries;
        auto source = "native library \"m\"\nnative def cbrt(x: Float): Float\ndef main(): Unit {\n    printl(Int(cbrt(27.0) + 0.5))\n}";
        generateSource(source, libraries);
        libraries.should.equal(["m"]);

        Run run;
        if (!compileAndRun(source, run)) return;
        run.output.should.equal("3\n");
    }
}

@("codegen shares a slot between locals that are never live together, and not with a local in a let's value")
unittest
{
    auto source = "def main(): Unit {\n    {\n        val c = 1\n        printl(c)\n    }\n    {\n        val c = 2\n        printl(c)\n    }\n"
        ~ "    val a = {\n        val b = 3\n        b\n    }\n    printl(a)\n}";
    auto ir = generateSource(source);

    ir.should.contain("store i64 1, ptr %c.addr\n");
    ir.should.contain("store i64 2, ptr %c.addr\n");
    ir.should.contain("store i64 3, ptr %b.addr\n");
    ir.should.contain("  %c.addr = alloca i64\n  %b.addr = alloca i64\n");
    ir.count(".addr = alloca ").should.equal(2);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("1\n2\n3\n");
}

@("codegen lays an option out as a tag and a payload, a sum as a tag and a pointer, and an all-marker sum as its tag")
unittest
{
    auto source = "type Color = Red | Green\ntype Shape = Circle(r: Float) | Empty\n"
        ~ "def main(): Unit {\n    val o: Int? = 1\n    val c = Green\n    val s: Shape = Circle(1.0)\n"
        ~ "    printl(o)\n    printl(c)\n    printl(s)\n}";
    auto ir = generateSource(source);

    ir.should.contain("%o.addr = alloca " ~ structNamed(ir, "{ i8, i64 }"));
    ir.should.contain("%c.addr = alloca i32");
    ir.should.contain("%s.addr = alloca " ~ structNamed(ir, "{ i32, ptr }"));

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("Some(1)\nGreen\nCircle(1.0)\n");
}

@("codegen passes a lambda its environment after its params, and calls a named function as a value through a thunk")
unittest
{
    auto source = "def double(x: Int): Int => x * 2\n"
        ~ "def main(): Unit {\n    val n = 10\n    val add: (Int) -> Int = x => x + n\n    val f = double\n"
        ~ "    printl(add(1))\n    printl(f(4))\n}";
    auto ir = generateSource(source);

    ir.should.contain("(i64 %x, ptr %.env)");
    ir.should.contain("@\".thunk.");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("11\n8\n");
}

@("codegen names each instance of a generic function apart, with its type arguments quoted")
unittest
{
    auto source = "type Box<T>(value: T)\ndef identity<T>(x: T): T => x\n"
        ~ "def main(): Unit {\n    printl(identity(1))\n    printl(identity(\"s\"))\n    printl(identity(Box([1.5])))\n}";
    auto ir = generateSource(source);

    ir.should.contain("define internal i64 @\"main.identity<Int>.");
    ir.should.contain("define internal " ~ structNamed(ir, "{ ptr, i64 }") ~ " @\"main.identity<String>.");
    ir.should.contain("define internal " ~ structNamed(ir, "{ ptr, i64, ptr }") ~ " @\"main.identity<Box<[Float]>>.");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("1\ns\nBox([1.5])\n");
}

@("codegen lays out each instance of a generic type from its own field and member types")
unittest
{
    auto source = "type Pair<A, B>(left: A, right: B)\ntype Result<T, E> = Good(value: T) | Bad(error: E)\ntype Tag<T>\n"
        ~ "def main(): Unit {\n    val p = Pair(1, 2.5)\n    val q = Pair((), true)\n    val r: Result<Int, String> = Good(1)\n"
        ~ "    val t = Tag<Int>\n    printl(p)\n    printl(q)\n    printl(r)\n    printl(t)\n}";
    auto ir = generateSource(source);

    ir.should.contain("%p.addr = alloca " ~ structNamed(ir, "{ i64, double }"));
    ir.should.contain("%q.addr = alloca i1");
    ir.should.contain("%r.addr = alloca " ~ structNamed(ir, "{ i32, ptr }"));
    ir.should.not.contain("%t.addr");

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("Pair(1, 2.5)\nPair((), true)\nGood(1)\nTag\n");
}

@("codegen passes and returns a declared type as its fields' scalars, and boxes only a field that holds the type")
unittest
{
    auto source = "type Point(x: Int, y: Int)
type Line(from: Point, to: Point?)
type Node(value: Int, next: Node?)
"
        ~ "def shift(line: Line): Line => if line.from.x > 0 => line with (from = Point(0, 0)) else line
"
        ~ "def main(): Unit {
    val line = shift(Line(Point(1, 2), Point(3, 4)))
    val node = Node(1, Node(2, None))
"
        ~ "    printl(line)
    printl(node)
}";
    auto ir = generateSource(source);

    // A `Bool` is a byte in a struct, and a bit everywhere else.
    auto line = structNamed(ir, "{ i64, i64, i8, i64, i64 }");
    ir.should.contain("define internal " ~ line ~ " @\"main.shift\"(i64 %line.0, i64 %line.1, i1 %line.2, i64 %line.3, i64 %line.4)");
    ir.should.contain("%line.addr = alloca " ~ line);
    auto node = structNamed(ir, "{ i64, ptr }");
    ir.should.contain("%node.addr = alloca " ~ node);
    ir.should.contain("getelementptr " ~ node);

    // A struct is laid out in memory, built to be returned and taken apart after a call, and is
    // never another instruction's operand or result: every line naming one is one of these.
    import std.string : lineSplitter;

    auto allowed = [" = type ", " = alloca ", " = getelementptr ", " = insertvalue ", " = extractvalue ", "  ret ",
        " = call ", "define ", "call void @llvm.memcpy.", "@silver_alloc(", "@silver_array_append(", " constant ", "attributes #"];
    auto others = ir.lineSplitter.filter!(text => (text.canFind("%T.") || text.canFind("{"))
        && !text.startsWith("define ") && !allowed.canFind!(use => text.canFind(use)));
    others.should.equal(cast(string[])[]);
    ir.lineSplitter.filter!(text => text.canFind(" = call ") && text.canFind("%T.") && !text.canFind(" = call %T.")
        && !text.canFind("ptrtoint")).should.equal(cast(string[])[]);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("Line(Point(0, 0), Some(Point(3, 4)))
Node(1, Some(Node(2, None)))
");
}

@("codegen boxes the field that closes a cycle, so a type holding the cyclic one is by value like any other")
unittest
{
    auto source = "import lang.hash
type Node(value: Int, next: Node?)
type Pair<A, B>(first: A, second: B)
def boxedSecond(p: Pair<Node?, Int>): Int => p.second
def plainSecond(p: Pair<Int, Int>): Int => p.second
def main(): Unit {
    val boxed = Pair(Some(Node(1, Node(2, None))), 3)
    val plain = Pair(1, 2)
    printl(boxedSecond(boxed) + plainSecond(plain))
    printl(boxed == boxed with (second = 3))
    printl(hash(boxed) == hash(Pair(Some(Node(1, Node(2, None))), 3)))
    printl(boxed.first?.next)
    printl(plain)
}";
    auto ir = generateSource(source);

    // Both pairs are their fields' scalars. Only `Node.next` is a pointer, to a `Node`'s scalars, and
    // null for `None`.
    ir.should.contain("define internal i64 @\"main.boxedSecond\"(i1 %p.0, i64 %p.1, ptr %p.2, i64 %p.3)");
    ir.should.contain("define internal i64 @\"main.plainSecond\"(i64 %p.0, i64 %p.1)");
    ir.should.contain("%boxed.addr = alloca " ~ structNamed(ir, "{ i8, i64, ptr, i64 }"));
    ir.should.contain("%plain.addr = alloca " ~ structNamed(ir, "{ i64, i64 }"));
    auto node = structNamed(ir, "{ i64, ptr }");
    ir.should.contain("call ptr @silver_alloc(i64 ptrtoint (ptr getelementptr (" ~ node ~ ", ptr null, i32 1) to i64))");
    ir.should.contain("store ptr null, ptr ");
    ir.should.contain("@.none.0 = private unnamed_addr constant " ~ node ~ " zeroinitializer");
    ir.should.contain("define private i1 @\"main.equal.Node.");
    ir.should.contain("(i64 %a.0, ptr %a.1, i64 %b.0, ptr %b.1)");

    // Derived functions recurse through the box, and check the stack as every function does.
    auto equality = ir[ir.indexOf("define private i1 @\"main.equal.Node.") .. $];
    equality = equality[0 .. equality.indexOf("\n}\n")];
    equality.should.contain("@silver_stack_limit");
    equality.should.contain(", ptr @.none.0");
    equality.should.contain("call i1 @\"main.equal.Node?.");

    Run run, optimized;
    if (!compileAndRun(source, run) || !compileAndRun(source, optimized, Optimization.full)) return;
    run.output.should.equal("5\ntrue\ntrue\nSome(Node(2, None))\nPair(1, 2)\n");
    optimized.should.equal(run);
}

@("codegen names each struct type once, so reaching into a wide product doesn't spell it out")
unittest
{
    import std.algorithm : maxElement;
    import std.string : lineSplitter;

    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int)\n"
        ~ "def sum(w: Wide): Int => w.a + w.l\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)\n    printl(sum(w with (l = 30)))\n}";
    auto ir = generateSource(source);

    auto wide = structNamed(ir, "{ i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }");
    ir.count(" = type { i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }").should.equal(1);
    ir.should.contain("getelementptr " ~ wide ~ ", ptr %w.addr, i32 0, i32 11");
    ir.lineSplitter.filter!(text => text.canFind(" = getelementptr ")).map!(text => text.length).maxElement.should.be.lessThan(80);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("31\n");
}

@("codegen loads only the field read from an array's element, a sum's payload and an option in a local")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int)\n"
        ~ "type Shape = Box(wide: Wide, tag: Int) | Nothing\n"
        ~ "def third(ws: [Wide]): Int => ws[0].c\n"
        ~ "def tagOf(shape: Shape): Int => match shape {\n    Box(_, tag) => tag\n    Nothing => 0\n}\n"
        ~ "def last(maybe: Wide?): Int => if val w = maybe => w.l else 0\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)\n"
        ~ "    printl(third([w]))\n    printl(tagOf(Box(w, 13)))\n    printl(last(w))\n    printl(last(None))\n}";
    auto ir = generateSource(source);

    size_t loads(string name) => functionLines(ir, "define internal i64 @\"main." ~ name ~ "\"").count!(text => text.canFind(" = load "));
    // The array's three scalars and the field; it's on no cycle, so it doesn't check the stack.
    loads("third").should.equal(4);
    // Neither reads the twelve fields of the `Wide` beside the one wanted.
    loads("tagOf").should.be.lessThan(12);
    loads("last").should.be.lessThan(24);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("3\n13\n12\n0\n");
}

@("codegen copies a wide value that is already in memory whole, and writes only the field an assignment replaces")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int)\n"
        ~ "type Shape = Box(wide: Wide) | Nothing\n"
        ~ "def swap(w: Wide): Wide {\n    mutable val out = w\n    out = out with (a = out.l, l = out.a)\n    out\n}\n"
        ~ "def keep(ws: [Wide], w: Wide): [Wide] {\n    mutable val all = ws\n    all ~= [w]\n    all[0] = w\n    all\n}\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)\n    val copy = w\n    val box = Box(copy)\n"
        ~ "    val late = () => copy.l\n    val kept = keep([swap(w)], copy)\n"
        ~ "    printl(swap(w))\n    printl(box)\n    printl(late())\n    printl(kept[1].a + kept[0].l + kept.length())\n}";
    auto ir = generateSource(source);

    size_t stores(string[] lines) => lines.count!(text => text.canFind("  store i64"));
    size_t copies(string[] lines) => lines.count!(text => text.canFind("@llvm.memcpy"));
    // Its parameter's twelve scalars arriving, the two fields swapped, and nothing else.
    auto swap = functionLines(ir, "define internal " ~ structNamed(ir, "{ i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }") ~ " @\"main.swap\"");
    stores(swap).should.equal(14);
    copies(swap).should.equal(4);
    // The appended element and the assigned one, which the runtime says where to write. Neither is
    // stored a scalar at a time, as the parameter is.
    auto keep = functionLines(ir, "define internal " ~ structNamed(ir, "{ ptr, i64, ptr }") ~ " @\"main.keep\"");
    stores(keep).should.be.lessThan(24);
    copies(keep).should.equal(2);
    keep.count!(text => text.canFind("@silver_array_append")).should.equal(1);
    keep.count!(text => text.canFind("@silver_array_copy")).should.equal(1);
    // `copy`, the sum's payload and the lambda's capture.
    copies(functionLines(ir, "define internal void @\"main.main\"")).should.equal(3);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("Wide(12, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 1)\nBox(Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12))\n12\n"
        ~ "15\n");
}

@("codegen reads a local's value before the code that assigns the local, in an array, an append and a record")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int)\n"
        ~ "def wide(n: Int): Wide => Wide(n, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)\n"
        ~ "def bump(mutable w: Wide): Int {\n    w = wide(w.a + 100)\n    w.a\n}\n"
        ~ "def main(): Unit {\n    mutable val w = wide(1)\n    val both = [w, {\n        w = wide(2)\n        w\n    }]\n    printl(both[0].a * 10 + both[1].a)\n"
        ~ "    mutable val all = [wide(0)]\n    all ~= [w, {\n        w = wide(3)\n        w\n    }]\n    printl(all[1].a * 10 + all[2].a)\n"
        ~ "    w = w with (a = bump(mutable w), b = w.a)\n    printl(w.a * 1000 + w.b)\n"
        ~ "    w = w with (a = w.c, c = w.a)\n    printl(w.a * 1000 + w.c)\n"
        ~ "    all[0] = w\n    w = wide(9)\n    printl(all[0].a)\n}";

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("12\n23\n103103\n3103\n3\n");
}

@("only a function that recursion can pass through checks the stack: one on a cycle, or one a function value reaches that calls something")
unittest
{
    auto ir = generateSource("def twice(x: Int): Int => x * 2\n"
        ~ "def down(n: Int): Int => if n == 0 => 0 else 1 + down(n - 1)\n"
        ~ "def apply(f: (Int) -> Int, x: Int): Int => f(x)\n"
        ~ "def main(): Unit {\n    printl(twice(down(3)))\n    printl(apply(x => x + 1, 2))\n    printl(apply(x => twice(x), 2))\n}");
    bool checks(string first) => functionLines(ir, first).any!(text => text.canFind("@silver_stack_limit"));
    checks("define internal i64 @\"main.twice\"").should.equal(false);
    checks("define internal i64 @\"main.apply\"").should.equal(false);
    checks("define internal void @\"main.main\"").should.equal(false);
    checks("define internal i64 @\"main.down\"").should.equal(true);
    // The first lambda calls nothing; the second calls twice.
    auto lambdas = ir.splitter("\ndefine private i64 @\"main.lambda.").array[1 .. $].map!(f => f.findSplitBefore("\n}")[0]).array;
    lambdas.length.should.equal(2);
    lambdas.map!(f => f.canFind("@silver_stack_limit")).array.should.equal([false, true]);
}

/// A chain of `count` functions on no cycle, `link1` to the last, each calling `c` eight times when
/// `n` is negative and keeping one field of each 4 KB result. No local holds a result, so a link
/// has no slot for one, but clang -O0 gives every call's result its own memory and spills its
/// scalars: each link's frame is 32,880 bytes on Windows.
string temporariesChain(size_t count)
{
    auto source = "type A(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int)\n"
        ~ "type B(a: A, b: A, c: A, d: A, e: A, f: A, g: A, h: A)\n"
        ~ "type C(a: B, b: B, c: B, d: B, e: B, f: B, g: B, h: B)\n"
        ~ "def a(n: Int): A => A(n, n, n, n, n, n, n, n)\n"
        ~ "def b(n: Int): B => B(a(n), a(n), a(n), a(n), a(n), a(n), a(n), a(n))\n"
        ~ "def c(n: Int): C => C(b(n), b(n), b(n), b(n), b(n), b(n), b(n), b(n))\n";
    foreach (i; 1 .. count + 1)
    {
        source ~= "def link%s(n: Int): Int {\n    if n < 0 { return %-(%s + %) }\n    %s\n}\n".format(
            i, "abcdefgh".map!(field => "c(n).h.h.%s".format(field)), i == count ? "n" : "link%s(n)".format(i + 1));
    }
    return source;
}

@("a function's results from calls that no local holds count toward the unchecked frames below a check")
unittest
{
    // 40 links are 1.3 MB of unchecked frames under the 1 MB margin.
    auto ir = generateSource(temporariesChain(40) ~ "def main(): Unit {\n    printl(link1(1))\n}");
    bool checks(size_t i) => functionLines(ir, "define internal i64 @\"main.link%s\"".format(i))
        .any!(text => text.canFind("@silver_stack_limit"));
    iota(1, 41).any!(i => checks(i)).should.equal(true);
}

@("recursion through another module's functions checks where a function value lands, and that module's functions don't")
unittest
{
    // depth -> std.range's fold -> its iteration -> the lambda, through a function value -> depth.
    auto ir = generateSource("import std.range\n"
        ~ "def depth(xs: [Int]): Int => xs.map(x => if x <= 0 => 0 else depth([x - 1]) + 1).fold(0, (a, b) => a + b)\n"
        ~ "def main(): Unit {\n    printl(depth([3]))\n}");
    bool checks(string first) => functionLines(ir, first).any!(text => text.canFind("@silver_stack_limit"));
    // depth makes the lambda that calls it, which is a cycle the call graph sees.
    checks("define internal i64 @\"main.depth\"").should.equal(true);
    auto defines = ir.splitter("\ndefine ").array[1 .. $];
    // The lambda calling depth checks, the one adding calls nothing, and std.range's functions are
    // on no cycle of direct calls.
    auto lambdas = defines.filter!(f => f.canFind("@\"main.lambda.")).map!(f => f.findSplitBefore("\n}")[0]).array;
    lambdas.map!(f => f.canFind("@silver_stack_limit")).array.should.equal([true, false]);
    auto ranges = defines.filter!(f => f.findSplitBefore("(")[0].canFind("@\"std.range.")).array;
    ranges.length.should.be.greaterThan(0);
    ranges.any!(f => f.findSplitBefore("\n}")[0].canFind("@silver_stack_limit")).should.equal(false);
}

// Optimized, the links' frames are a few dozen bytes, and this panicked before their frames were
// counted. It overflows inside the chain, at a function the interpreter, which checks on every
// call, needn't agree on, so it isn't a conformance case.
@("a recursion calling a chain of unchecked frames bigger than the margin overflows as a panic")
unittest
{
    // Each link holds a sum whose other variant is 32 KB, so its slot is that big, though only
    // one line of IR makes it: 40 links are 1.3 MB.
    auto source = "type A(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int)\n"
        ~ "type B(a: A, b: A, c: A, d: A, e: A, f: A, g: A, h: A)\n"
        ~ "type C(a: B, b: B, c: B, d: B, e: B, f: B, g: B, h: B)\n"
        ~ "type D(a: C, b: C, c: C, d: C, e: C, f: C, g: C, h: C)\n"
        ~ "type E = Small(k: Int) | Big(d: D)\n";
    foreach (i; 1 .. 41)
    {
        source ~= ("def link%s(n: Int): Int {\n    val e = Small(n)\n"
            ~ "    val k = match e {\n        Small(k) => k\n        Big(d) => d.a.a.a.a\n    }\n    k + %s\n}\n")
            .format(i, i == 40 ? "0" : "link%s(n)".format(i + 1));
    }
    source ~= "def down(n: Int): Int {\n    val here = if n % 16 == 0 => link1(n) else 0\n    here + down(n + 1)\n}\n"
        ~ "def main(): Unit {\n    printl(\"before\")\n    printl(down(0))\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(101);
    run.output.startsWith("before\npanic: ").should.equal(true);
    run.output.should.contain("Stack overflow");
}

@("the pointers kept alive where a loop is left go to one asm for up to six")
unittest
{
    auto ir = generateSource("def total(a: [Int], b: [Int], c: [Int], d: [Int], e: [Int], f: [Int], g: [Int]): Int {\n"
        ~ "    mutable val sum = 0\n    for x in a { sum += x + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] }\n    sum\n}\n"
        ~ "def main(): Unit {\n    val xs = [1]\n    printl(total(xs, xs, xs, xs, xs, xs, xs))\n}");
    // Seven arrays, each a pointer and a length, kept where the loop is left: six, then one.
    auto kept = functionLines(ir, "define internal i64 @\"main.total\"").filter!(text => text.canFind("asm sideeffect"))
        .map!(text => text.findSplitBefore("(")[0]).array;
    kept.should.equal(["  call void asm sideeffect \"\", \"r,r,r,r,r,r\"", "  call void asm sideeffect \"\", \"r\""]);
}

@("codegen marks what lets clang optimize, and an optimized program prints and panics as an unoptimized one does")
unittest
{
    auto source = "type Node(value: Int, next: Node?)\n"
        ~ "def pick(xs: [Int], node: Node): Int => xs[node.value]\n"
        ~ "def main(): Unit {\n    printl(pick([10, 20, 30], Node(1, Node(0, None))))\n    printl(pick([10, 20, 30], Node(3, None)))\n}";
    auto ir = generateSource(source);
    ir.should.contain("define internal void @\"main.main\"() #0 {");
    ir.should.contain("attributes #0 = { nounwind uwtable }");
    ir.should.contain("declare noalias ptr @silver_alloc(i64) nounwind allockind(\"alloc,uninitialized\") allocsize(0)");
    ir.should.contain("declare void @silver_panic(ptr, ptr) nounwind noreturn cold");

    Run plain, optimized;
    if (!compileAndRun(source, plain) || !compileAndRun(source, optimized, Optimization.full)) return;
    plain.status.should.equal(101);
    plain.output.startsWith("20\npanic: ").should.equal(true);
    optimized.should.equal(plain);
}
// Review 6 (silver-23b.9): with -O, `main.main` and whatever else is inlined into `silver_main` take
// its attributes, and LLVM infers `nounwind` for it without `uwtable`, so the outermost frames get no
// unwind table. A D Error from the runtime (out of memory) then aborts with "uncaught exception reached
// top of stack" (status 134), where unoptimized it reaches Thread.join (status 139 there today).
@("silver_main, which an optimized program's main is inlined into, keeps an unwind table")
unittest
{
    auto ir = generateSource("def main(): Unit {\n    printl(1)\n}");
    ir.should.contain("attributes #0 = { nounwind uwtable }");
    ir.should.contain("define void @silver_main() #0 {");
}

// LLVM knows the C library's functions by name, and would work out `pow(2.0, 10.0)` itself or call
// `exp2` for `pow(2.0, x)`, neither of which rounds as the library's `pow` does.
@("a native is an opaque call when optimized, whatever C library function it's named like")
unittest
{
    auto source = "native def pow(base: Float, exponent: Float): Float\nnative def sin(x: Float): Float\n"
        ~ "native def exp2(x: Float): Float\n"
        ~ "def main(): Unit {\n    val hidden = [2.0, 0.3]\n    mutable val differs = 0\n"
        ~ "    for i in 0..2000 {\n        val x = Float(i) * 0.149 - 150.0\n"
        ~ "        if pow(2.0, x) != pow(hidden[0], x) { differs += 1 }\n    }\n"
        ~ "    printl(differs)\n    printl(sin(1.0) == sin(hidden[1] + 0.7))\n    printl(exp2(3.0))\n}";
    auto ir = generateSource(source);
    ir.should.contain("declare ccc double @pow(double, double) nobuiltin");
    ir.should.contain("declare ccc double @exp2(double) nobuiltin");

    Run plain, optimized;
    if (!compileAndRun(source, plain) || !compileAndRun(source, optimized, Optimization.full)) return;
    plain.output.should.equal("0\ntrue\n8.0\n");
    optimized.should.equal(plain);
}

// IEEE defines these to the bit, so LLVM may fold them and the answer can't differ from the library's.
@("std.math's exact float functions are LLVM's intrinsics, at f64 and f32")
unittest
{
    auto source = "import std.math\n"
        ~ "def main(): Unit {\n    val hidden = [-2.5, 0.1]\n    val h = Float32(hidden[0])\n"
        ~ "    printl([abs(hidden[0]), copySign(hidden[1], hidden[0]), sqrt(hidden[1]), fma(hidden[1], 10.0, -1.0)])\n"
        ~ "    printl([floor(hidden[0]), ceil(hidden[0]), trunc(hidden[0]), round(hidden[0]), min(hidden[0], 1.0), max(hidden[0], 1.0)])\n"
        ~ "    printl([abs(h), copySign(h, h), sqrt(-h), fma(h, h, h), floor(h), ceil(h), trunc(h), round(h), min(h, h), max(h, h)])\n}";
    auto ir = generateSource(source);
    foreach (operation; ["fabs", "sqrt", "floor", "ceil", "trunc", "round"])
    {
        ir.should.contain("declare double @llvm.%s.f64(double)".format(operation));
        ir.should.contain("declare float @llvm.%s.f32(float)".format(operation));
    }
    foreach (operation; ["copysign", "minimum", "maximum"])
    {
        ir.should.contain("declare double @llvm.%s.f64(double, double)".format(operation));
        ir.should.contain("declare float @llvm.%s.f32(float, float)".format(operation));
    }
    ir.should.contain("declare double @llvm.fma.f64(double, double, double)");
    ir.should.contain("declare float @llvm.fma.f32(float, float, float)");

    Run plain, optimized;
    if (!compileAndRun(source, plain) || !compileAndRun(source, optimized, Optimization.full)) return;
    plain.output.should.equal("[2.5, -0.1, 0.31622776601683794, 5.551115123125783e-17]\n"
        ~ "[-3.0, -2.0, -2.0, -3.0, -2.5, 1.0]\n"
        ~ "[2.5, -2.5, 1.5811388, 3.75, -3.0, -2.0, -2.0, -3.0, -2.5, -2.5]\n");
    optimized.should.equal(plain);
}

// Room claimed at the frontier and then not filled is lost, and the next append copies the array.
@("appending a literal asks for room only after any element that can leave has been evaluated")
unittest
{
    auto source = "def parse(i: Int): Int? => if i % 2 == 0 => Some(i) else None\n"
        ~ "def keepEven(mutable xs: [Int], i: Int): Int? {\n    xs ~= [parse(i)?]\n    Some(i)\n}\n"
        ~ "def keepAll(mutable xs: [Int?], i: Int): Unit {\n    xs ~= [parse(i)]\n}\n"
        ~ "def evens(n: Int): [Int] {\n    mutable val xs: [Int] = []\n"
        ~ "    for i in 0..n { xs ~= [if i % 2 == 1 { continue } else { i }, i] }\n    xs\n}\n"
        ~ "def main(): Unit {\n    mutable val xs: [Int] = []\n    mutable val all: [Int?] = []\n"
        ~ "    for i in 0..5 {\n        _ = keepEven(mutable xs, i)\n        keepAll(mutable all, i)\n    }\n"
        ~ "    printl(xs)\n    printl(all)\n    printl(evens(5))\n}";
    auto ir = generateSource(source);

    /// Whether `first` comes before `second` in the function `name`.
    bool ordered(string name, string first, string second)
    {
        import std.array : split;

        foreach (chunk; ir.split("\n}\n"))
        {
            auto at = chunk.indexOf("define internal ");
            if (at < 0 || !chunk[at .. $][0 .. chunk[at .. $].indexOf("\n")].canFind("@\"main." ~ name ~ "\"(")) continue;
            auto a = chunk.indexOf(first, at);
            auto b = chunk.indexOf(second, at);
            assert(a >= 0 && b >= 0, chunk);
            return a < b;
        }
        assert(0, "no function " ~ name);
    }

    ordered("keepEven", "@\"main.parse\"", "@silver_array_append").should.equal(true);
    ordered("keepAll", "@silver_array_append", "@\"main.parse\"").should.equal(true);
    ordered("evens", ".after.jump", "@silver_array_append").should.equal(true);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("[0, 2, 4]\n[Some(0), None, Some(2), None, Some(4)]\n[0, 0, 2, 2, 4, 4]\n");
}
