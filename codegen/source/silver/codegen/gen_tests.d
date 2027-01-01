/// Code generation tests. Each one compiles a Silver program to IR and checks it, and links and
/// runs it when clang is available.
module silver.codegen.gen_tests;

version (unittest):

import core.exception : AssertError;
import std.algorithm : any, canFind, count, endsWith, filter, findSplitAfter, findSplitBefore, map, splitter, startsWith;
import std.array : array, join, split;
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
import silver.loader : load, Packages;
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
    auto program = load(source, "main.ag", Packages([]), null, context);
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

/// Fails the test unless every line of `ir` naming a struct is one that lays a value out in memory,
/// builds one to return it, takes one apart after a call, or keeps one in memory alive: a struct is
/// never another instruction's operand or result.
void structsOnlyInMemory(string ir, string file = __FILE__, size_t line = __LINE__)
{
    import std.string : lineSplitter;

    auto allowed = [" = type ", " = alloca ", " = getelementptr ", " = insertvalue ", " = extractvalue ", "  ret ",
        " = call ", "define ", "call void @llvm.memcpy.", "@silver_alloc(", "@silver_array_append(", " constant ", "attributes #",
        " global ", "call void asm sideeffect \"\", \"*m\"(ptr readonly nocapture elementtype(%T."];
    auto others = ir.lineSplitter.filter!(text => (text.canFind("%T.") || text.canFind("{"))
        && !text.startsWith("define ") && !text.startsWith("declare ") && !allowed.canFind!(use => text.canFind(use))).array;
    auto calls = ir.lineSplitter.filter!(text => text.canFind(" = call ") && text.canFind("%T.") && !text.canFind(" = call %T.")
        && !text.canFind("ptrtoint")).array;
    if (others.length > 0 || calls.length > 0)
    {
        throw new AssertError("A struct is an operand or result in:\n" ~ (others ~ calls).join("\n"), file, line);
    }
}

@("codegen compiles an empty main into a program that exits cleanly and prints nothing")
unittest
{
    Run run;
    if (!compileAndRun("def main(): Unit => ()", run)) return;

    run.status.should.equal(0);
    run.output.should.equal("");
}

@("codegen prints an Int with print")
unittest
{
    Run run;
    if (!compileAndRun("def main(): Unit {\n    print(42)\n}", run)) return;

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
        if (!compileAndRun("def main(): Unit {\n    _ = read() catch { e => { print(e); None } }\n}", run, Optimization.none, tempDir)) return;

        run.status.should.equal(0);
        run.output.should.equal("couldn't read input: Is a directory\n");
    }
}

@("codegen passes a local to a native by loading it from its slot")
unittest
{
    Run run;
    if (!compileAndRun("def main(): Unit {\n    val a = 7\n    write(a)\n    print(())\n}", run)) return;

    run.output.should.equal("7()\n");
}

@("codegen divides, shifts and compares signed or unsigned by the operands' type")
unittest
{
    auto source = "def main(): Unit {\n    val a: Int8 = -7\n    val b: Int8 = 2\n    val c: UInt8 = 250\n"
        ~ "    print(a / b)\n    print(a % b)\n    print(a >> 1)\n    print(c >> 1)\n"
        ~ "    print(a < b)\n    print(c > 3)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("-3\n-1\n-4\n125\ntrue\ntrue\n");
}

@("codegen's Float arithmetic negates zero to -0.0, and a NaN isn't equal to itself")
unittest
{
    auto source = "def main(): Unit {\n    val a = 1.5\n    val z = 0.0\n    print(a * 2.0 - 0.5)\n    print(-a)\n"
        ~ "    print(-z)\n    print(a != a)\n    print(z / z != z / z)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("2.5\n-1.5\n-0.0\nfalse\ntrue\n");
}

@("codegen computes a Float32 in single precision, and converts it to and from a Float")
unittest
{
    auto source = "def main(): Unit {\n    val a: Float32 = 0.1\n    val d = Float(a)\n    print(a * 3 - a)\n"
        ~ "    print(Float32(d + 1.0))\n    print(d)\n    print(Int(a * 20))\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("0.20000002\n1.1\n0.10000000149011612\n2\n");
}

@("codegen calls a native by its symbol, with the C calling convention")
unittest
{
    auto source = "native def sqrt(x: Float): Float\nnative(\"silver_nowNanos\") def nowNanos(): Int\n"
        ~ "def main(): Unit {\n    print(sqrt(16.0))\n    val now = nowNanos()\n"
        ~ "    print(now > 1600000000000000000)\n}";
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
        ~ "def main(): Unit {\n    seed(true)\n    print(upper(97) > 0)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(0);
}

@("a native type crosses into C, and an option of one crosses with None as null")
unittest
{
    auto source = "native type Block\nnative def malloc(size: UInt64): Block?\nnative def free(block: Block?): Unit\n"
        ~ "native def realloc(block: Block, size: UInt64): Block\n"
        ~ "def main(): Unit {\n    val b = malloc(8)\n    print(b != None)\n    free(b)\n    free(None)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("true\n");
}

@("a native returning Unit is called for its effect, and one returning Never ends the program")
unittest
{
    auto source = "native def srand(seed: UInt32): Unit\nnative def exit(status: Int32): Never\n"
        ~ "def main(): Unit {\n    srand(7)\n    print(1)\n    exit(3)\n    print(2)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(3);
    run.output.should.equal("1\n");
}

@("codegen calls a Silver function, passing its arguments and using its result")
unittest
{
    auto source = "def add(a: Int, b: Int): Int => a + b\ndef answer(): Int => 42\n"
        ~ "def main(): Unit {\n    print(add(3, 4))\n    print(answer())\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(0);
    run.output.should.equal("7\n42\n");
}

@("a Unit argument is still evaluated")
unittest
{
    auto source = "def second(u: Unit, x: Int): Int => x\n"
        ~ "def main(): Unit {\n    print(second(print(1), 2))\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("1\n2\n");
}

@("a mutable argument reaches the function it's passed on to")
unittest
{
    auto source = "def show(mutable n: Int): Unit => print(n)\n"
        ~ "def forward(mutable n: Int): Unit => show(&n)\n"
        ~ "def main(): Unit {\n    mutable val count = 5\n    forward(&count)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("5\n");
}

@("nothing after a call to a Silver function that returns Never runs")
unittest
{
    auto source = "native def exit(status: Int32): Never\ndef stop(): Never => exit(3)\n"
        ~ "def main(): Unit {\n    stop()\n    print(1)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(3);
    run.output.should.equal("");
}

@("natives that bind one symbol and cross alike can both be called")
unittest
{
    // Signedness that decides no extension doesn't change what crosses.
    Run run;
    if (!compileAndRun("native(\"llabs\") def a(x: Int64): Int64\nnative(\"llabs\") def b(x: UInt64): UInt64\n"
        ~ "def main(): Unit {\n    print(a(-1))\n    print(b(2))\n}", run)) return;
    run.output.should.equal("1\n2\n");
}

@("codegen declares a native taking and returning structures with the types clang gives the same C signature")
unittest
{
    auto source = "native type Vector2(x: Float32, y: Float32)\nnative type Five(a: Int32, b: Int32, c: Int32, d: Int32, e: Int32)\n"
        ~ "native type Triple(a: Float32, b: Float32, c: Float32)\n"
        ~ "native def add(a: Vector2, b: Vector2): Vector2\nnative def reverse(f: Five): Five\nnative def rotate(t: Triple): Triple\n"
        ~ "def main(): Unit {\n    print(add(Vector2(1.0, 2.0), Vector2(3.0, 4.0)))\n"
        ~ "    print(reverse(Five(1, 2, 3, 4, 5)))\n    print(rotate(Triple(1.0, 2.0, 3.0)))\n}";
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
        auto source = "native library \"m\"\nnative def cbrt(x: Float): Float\ndef main(): Unit {\n    print(Int(cbrt(27.0) + 0.5))\n}";
        generateSource(source, libraries);
        libraries.should.equal(["m"]);

        Run run;
        if (!compileAndRun(source, run)) return;
        run.output.should.equal("3\n");
    }
}

@("locals of one name in sibling blocks, and one in a let's value, keep their own values")
unittest
{
    auto source = "def main(): Unit {\n    {\n        val c = 1\n        print(c)\n    }\n    {\n        val c = 2\n        print(c)\n    }\n"
        ~ "    val a = {\n        val b = 3\n        b\n    }\n    print(a)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("1\n2\n3\n");
}

@("an option, a sum with payloads and a sum of markers hold what they were given")
unittest
{
    auto source = "type Color = Red | Green\ntype Shape = Circle(r: Float) | Empty\n"
        ~ "def main(): Unit {\n    val o: Int? = 1\n    val c = Green\n    val s: Shape = Circle(1.0)\n"
        ~ "    print(o)\n    print(c)\n    print(s)\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("Some(1)\nGreen\nCircle(1.0)\n");
}

@("a lambda reads what it captured, and a named function can be called as a value")
unittest
{
    auto source = "def double(x: Int): Int => x * 2\n"
        ~ "def main(): Unit {\n    val n = 10\n    val add: (Int) -> Int = x => x + n\n    val f = double\n"
        ~ "    print(add(1))\n    print(f(4))\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("11\n8\n");
}

@("each instance of a generic function works at its own type")
unittest
{
    auto source = "type Box<T>(value: T)\ndef identity<T>(x: T): T => x\n"
        ~ "def main(): Unit {\n    print(identity(1))\n    print(identity(\"s\"))\n    print(identity(Box([1.5])))\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("1\ns\nBox([1.5])\n");
}

@("each instance of a generic type holds its own field and member types")
unittest
{
    auto source = "type Pair<A, B>(left: A, right: B)\ntype Result<T, E> = Good(value: T) | Bad(error: E)\ntype Tag<T>\n"
        ~ "def main(): Unit {\n    val p = Pair(1, 2.5)\n    val q = Pair((), true)\n    val r: Result<Int, String> = Good(1)\n"
        ~ "    val t = Tag<Int>\n    print(p)\n    print(q)\n    print(r)\n    print(t)\n}";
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
        ~ "    print(line)
    print(node)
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
    // never another instruction's operand or result.
    structsOnlyInMemory(ir);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("Line(Point(0, 0), Some(Point(3, 4)))
Node(1, Some(Node(2, None)))
");
}

@("a type holding one with a cycle is built, compared, hashed and read alike, optimized or not")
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
    print(boxedSecond(boxed) + plainSecond(plain))
    print(boxed == boxed with (second = 3))
    print(hash(boxed) == hash(Pair(Some(Node(1, Node(2, None))), 3)))
    print(boxed.first?.next)
    print(plain)
}";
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

    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int, s: Int, t: Int)\n"
        ~ "def sum(w: Wide): Int => w.a + w.l\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)\n    print(sum(w with (l = 30)))\n}";
    auto ir = generateSource(source);

    auto wide = structNamed(ir, "{ i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }");
    ir.count(" = type { i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }").should.equal(1);
    ir.should.contain("getelementptr " ~ wide ~ ", ptr %w.addr, i32 0, i32 11");
    ir.lineSplitter.filter!(text => text.canFind(" = getelementptr ")).map!(text => text.length).maxElement.should.be.lessThan(80);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("31\n");
}

@("codegen loads only the field read from an array's element, a sum's payload and an option in a local")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int, s: Int, t: Int)\n"
        ~ "type Shape = Box(wide: Wide, tag: Int) | Nothing\n"
        ~ "def third(ws: [Wide]): Int => ws[0].c\n"
        ~ "def tagOf(shape: Shape): Int => match shape {\n    Box(_, tag) => tag\n    Nothing => 0\n}\n"
        ~ "def last(maybe: Wide?): Int => if val w = maybe => w.l else 0\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)\n"
        ~ "    print(third([w]))\n    print(tagOf(Box(w, 13)))\n    print(last(w))\n    print(last(None))\n}";
    auto ir = generateSource(source);

    size_t loads(string name) => functionLines(ir, "define internal i64 @\"main." ~ name ~ "\"").count!(text => text.canFind(" = load "));
    // The array's three scalars and the field; it's on no cycle, so it doesn't check the stack.
    loads("third").should.equal(4);
    // Neither reads the twenty fields of the `Wide` beside the one wanted.
    loads("tagOf").should.be.lessThan(20);
    loads("last").should.be.lessThan(40);

    Run run;
    if (!compileAndRun(source, run)) return;
    run.output.should.equal("3\n13\n12\n0\n");
}

@("codegen copies a wide value that is already in memory whole, and writes only the field an assignment replaces")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int, s: Int, t: Int)\n"
        ~ "type Shape = Box(wide: Wide) | Nothing\n"
        ~ "def swap(w: Wide): Wide {\n    mutable val out = w\n    out = out with (a = out.l, l = out.a)\n    out\n}\n"
        ~ "def keep(ws: [Wide], w: Wide): [Wide] {\n    mutable val all = ws\n    all ~= [w]\n    all[0] = w\n    all\n}\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)\n    val copy = w\n    val box = Box(copy)\n"
        ~ "    val late = () => copy.l\n    val kept = keep([swap(w)], copy)\n"
        ~ "    print(swap(w))\n    print(box)\n    print(late())\n    print(kept[1].a + kept[0].l + kept.length())\n}";
    auto ir = generateSource(source);

    size_t stores(string[] lines) => lines.count!(text => text.canFind("  store i64"));
    size_t copies(string[] lines) => lines.count!(text => text.canFind("@llvm.memcpy"));
    // The two fields swapped, and nothing else: the parameter arrives as its caller's place.
    auto swap = functionLines(ir, "define internal " ~ structNamed(ir, "{ i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }") ~ " @\"main.swap\"");
    stores(swap).should.equal(2);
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
    run.output.should.equal("Wide(12, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 1, 13, 14, 15, 16, 17, 18, 19, 20)\nBox(Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20))\n12\n"
        ~ "15\n");
}

@("a part of a value wider than sixteen scalars is a struct of its own in its holder's layout, and a type without one is laid out as before")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int)\n"
        ~ "type Two(left: Wide, right: Wide, n: Int)\n"
        ~ "type Around(inner: Wide)\n"
        ~ "type Small(x: Int, y: Bool)\n"
        ~ "type Holder(s: Small, t: Small, n: Int)\n"
        ~ "def pick(two: Two, which: Bool): Wide? => if which => two.left else None\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n    val two = Two(w, w with (j = 20), 3)\n"
        ~ "    val all = [two, two with (n = 4)]\n    print(all[1].right.j + all[1].n)\n"
        ~ "    print(pick(two, true))\n    print((two.left, 5))\n    print([Around(w)][0].inner.c)\n"
        ~ "    val h = Holder(Small(1, true), Small(2, false), 3)\n    print([h, h][1])\n}";
    auto ir = generateSource(source);

    // A type with nothing wider is laid out as its scalars one after another, as it always was,
    // and an array's element is that size.
    auto holder = structNamed(ir, "{ i64, i8, i64, i8, i64 }");
    ir.should.contain("getelementptr (" ~ holder ~ ", ptr null, i32 1)");
    // A field, a tuple's element and an option's payload wider than that are structs of their own,
    // and a record around one value is laid out as that value.
    auto wide = structNamed(ir, "{ i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }");
    auto two = structNamed(ir, "{ " ~ wide ~ ", " ~ wide ~ ", i64 }");
    ir.should.contain("getelementptr (" ~ two ~ ", ptr null, i32 1)");
    structNamed(ir, "{ i8, " ~ wide ~ " }");
    structNamed(ir, "{ " ~ wide ~ ", i64 }");
    ir.should.not.contain("{ " ~ wide ~ " }");
    // A function still returns its result's scalars one after another.
    ir.should.contain("define internal " ~ structNamed(ir, "{ i8, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }")
        ~ " @\"main.pick\"");
    structsOnlyInMemory(ir);

    Run run, optimized;
    if (!compileAndRun(source, run) || !compileAndRun(source, optimized, Optimization.full)) return;
    run.output.should.equal("24\nSome(Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18))\n(Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18), 5)\n3\n"
        ~ "Holder(Small(1, true), Small(2, false), 3)\n");
    optimized.should.equal(run);
}

@("moving a part of a value wider than sixteen scalars from one place to another is one copy, not a load and store a scalar")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int)\n"
        ~ "type Two(left: Wide, right: Wide, n: Int)\n"
        ~ "def bump(mutable w: Wide): Unit {\n    w = w with (a = w.a + 1)\n}\n"
        ~ "def twice(mutable two: Two): Unit {\n    bump(&two.left)\n}\n"
        ~ "def mirrored(two: Two): Two => two with (left = two.right)\n"
        ~ "def first(maybe: Wide?): Int {\n    if val w = maybe => w.a + w.j else 0\n}\n"
        ~ "def swapped(mutable two: Two): Unit {\n    two = two with (left = two.right, right = two.left)\n}\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n    mutable val two = Two(w, w with (a = 20), 3)\n"
        ~ "    twice(&two)\n    print(two.left.a)\n    print(mirrored(two).left.a)\n"
        ~ "    print(first(two.right))\n    print(first(None))\n    swapped(&two)\n    print(two.left.a * 100 + two.right.a)\n}";
    auto ir = generateSource(source);

    string[] body(string name)
    {
        import std.algorithm : countUntil;
        import std.string : lineSplitter;

        auto lines = ir.lineSplitter.array;
        auto start = lines.countUntil!(text => text.startsWith("define ") && text.canFind("@\"main." ~ name ~ "\"("));
        assert(start >= 0, "no function " ~ name);
        return lines[start .. start + lines[start .. $].countUntil("}")];
    }

    size_t copies(string[] lines) => lines.count!(text => text.canFind("@llvm.memcpy"));
    size_t scalarStores(string[] lines) => lines.count!(text => text.canFind("  store i64"));
    size_t loads(string[] lines) => lines.count!(text => text.canFind(" = load "));

    // The field taken out for the mutable argument and put back: a copy each way.
    auto twice = body("twice");
    copies(twice).should.equal(2);
    scalarStores(twice).should.equal(0);
    loads(twice).should.equal(0);
    // The result's scalars leaving, the parameter arriving as its caller's place; the field copied
    // from the other and the whole copied to the result in between.
    auto mirrored = body("mirrored");
    scalarStores(mirrored).should.equal(0);
    loads(mirrored).should.equal(37);
    copies(mirrored).should.be.greaterThan(1);
    // The option copied to its local and the payload bound from it; then the tag and two fields read.
    auto first = body("first");
    copies(first).should.equal(2);
    loads(first).should.equal(3);
    // Two fields swapped are copied, not stored a scalar at a time. That each is read before either
    // is written is lowering's doing: it replaces them one at a time in a copy of `two`, each read
    // from `two`, and the output below checks it.
    auto swapped = body("swapped");
    scalarStores(swapped).should.be.lessThan(19);

    Run run, optimized;
    if (!compileAndRun(source, run) || !compileAndRun(source, optimized, Optimization.full)) return;
    run.output.should.equal("2\n20\n30\n0\n2002\n");
    optimized.should.equal(run);
}

@("a wide field two fields down, taken out for a mutable argument and put back, is a copy each way, and the field around it isn't loaded and stored a scalar at a time")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int)\n"
        ~ "type Two(left: Wide, right: Wide, n: Int)\n"
        ~ "type Outer(first: Two, second: Two, n: Int)\n"
        ~ "def bump(mutable w: Wide): Unit {\n    w = w with (a = w.a + 1)\n}\n"
        ~ "def deep(mutable outer: Outer): Unit {\n    bump(&outer.second.left)\n}\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n"
        ~ "    mutable val outer = Outer(Two(w, w, 1), Two(w with (a = 20), w with (a = 30), 2), 3)\n"
        ~ "    deep(&outer)\n    print(outer.second.left.a)\n    print(outer.second.right.a + outer.first.left.a)\n}";
    auto ir = generateSource(source);

    // What lowering writes for the put-back is `outer = outer with second = (outer.second with
    // left = place)`: only `left` changes, so only it is written.
    auto deep = functionLines(ir, "define internal void @\"main.deep\"(");
    deep.count!(text => text.canFind("@llvm.memcpy")).should.equal(2);
    deep.count!(text => text.canFind(" = load ")).should.equal(0);
    deep.count!(text => text.canFind("  store ")).should.equal(0);

    Run run, optimized;
    if (!compileAndRun(source, run) || !compileAndRun(source, optimized, Optimization.full)) return;
    run.output.should.equal("21\n31\n");
    optimized.should.equal(run);
}

@("assigning a field any number of fields down, or putting one back after a mutable argument, writes only that field, and a wide one is copied")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int)\n"
        ~ "type Two(left: Wide, right: Wide, n: Int)\n"
        ~ "type Outer(first: Two, second: Two, n: Int)\n"
        ~ "type Top(outer: Outer, m: Int)\n"
        ~ "def bump(mutable w: Wide): Unit {\n    w = w with (a = w.a + 1)\n}\n"
        ~ "def deeper(mutable top: Top): Unit {\n    bump(&top.outer.second.left)\n"
        ~ "    top.outer.first.right = top.outer.second.left\n    top.outer.second.right = top.outer.second.right\n"
        ~ "    top.outer.second.right.j = top.outer.first.left.a\n}\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n"
        ~ "    mutable val top = Top(Outer(Two(w, w, 1), Two(w with (a = 20), w with (a = 30), 2), 3), 4)\n"
        ~ "    deeper(&top)\n    print(top.outer.first.right.a * 100 + top.outer.second.left.a)\n"
        ~ "    print(top.outer.second.right.j * 100 + top.outer.second.right.a)\n    print(top.outer.first.left)\n}";
    auto ir = generateSource(source);

    // Lowering puts an assigned field's value in a `let` first, and assigns the local in a block
    // that ends with it, so each field assigned is two copies or two loads and stores, as the
    // put-back three fields down is two copies. Nothing else of `top` is read or written.
    auto deeper = functionLines(ir, "define internal void @\"main.deeper\"(");
    deeper.count!(text => text.canFind("@llvm.memcpy")).should.equal(6);
    deeper.count!(text => text.canFind(" = load ")).should.equal(2);
    deeper.count!(text => text.canFind("  store ")).should.equal(2);

    Run run, optimized;
    if (!compileAndRun(source, run) || !compileAndRun(source, optimized, Optimization.full)) return;
    run.output.should.equal("2121\n130\nWide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n");
    optimized.should.equal(run);
}

@("a param wider than sixteen scalars is the address of its caller's place, which the caller lends where it is or copies to a slot that calls share")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int)\n"
        ~ "type Two(left: Wide, right: Wide, n: Int)\n"
        ~ "type Narrow(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int)\n"
        ~ "def total(w: Wide): Int => w.a + w.j\n"
        ~ "def onward(w: Wide, n: Int): Int => if n == 0 => total(w) else onward(w, n - 1)\n"
        ~ "def make(n: Int): Wide => Wide(n, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n"
        ~ "def sum(n: Narrow): Int => n.a + n.p\n"
        ~ "def change(mutable w: Wide, seen: Wide): Int {\n    w.a = 50\n    seen.a\n}\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n    val two = Two(w, w with (a = 20), 3)\n"
        ~ "    print(total(w) + total(two.right) + onward(w, 3))\n"
        ~ "    print(total(make(2)) + total(make(3)) + total(make(4)) + total(make(5)))\n    print(total(w with (a = 6)))\n"
        ~ "    print(sum(Narrow(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)))\n"
        ~ "    mutable val m = w\n    print(change(&m, m) * 100 + m.a)\n}";
    auto ir = generateSource(source);

    // The callee reads through the pointer, which no one writes while it runs, and keeps nothing of it.
    ir.should.contain("define internal i64 @\"main.total\"(ptr noalias nocapture nonnull readonly %w)");
    ir.should.contain("define internal i64 @\"main.onward\"(ptr noalias nocapture nonnull readonly %w, i64 %n)");
    // A value sixteen scalars wide is still its scalars.
    ir.should.contain("define internal i64 @\"main.sum\"(" ~ iota(16).map!(i => "i64 %%n.%s".format(i)).join(", ") ~ ")");
    // The callee reads only what it uses and stores nothing.
    auto total = functionLines(ir, "define internal i64 @\"main.total\"(");
    total.count!(text => text.canFind(" = load ")).should.equal(2);
    total.count!(text => text.canFind("  store ")).should.equal(0);
    // Passed on as it came.
    functionLines(ir, "define internal i64 @\"main.onward\"(").count!(text => text.canFind("(ptr %w, i64 ")).should.equal(1);

    auto main = functionLines(ir, "define internal void @\"main.main\"(");
    auto wide = structNamed(ir, "{ i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i64 }");
    // A local and a field of one are lent where they are.
    main.count!(text => text.canFind("@\"main.total\"(ptr %w.addr)")).should.equal(1);
    main.count!(text => text.canFind("@\"main.onward\"(ptr %w.addr, i64 3)")).should.equal(1);
    // `two.right`'s address: once to write it when `two` is made, once to lend it.
    main.count!(text => text.canFind("getelementptr " ~ structNamed(ir, "{ " ~ wide ~ ", " ~ wide ~ ", i64 }")
        ~ ", ptr %two.addr, i32 0, i32 1")).should.equal(2);
    // The four results of `make` are each written to a slot, and they share one, since none is in
    // use once its call returns, as does the copy of `m` that `change` is given while `m` is passed
    // to it mutably. With `w`, `m` and the local a `with` is built in, which is lent where it is,
    // that's at most four slots of the type.
    main.count!(text => text.canFind(" = alloca " ~ wide)).should.be.lessThan(5);
    auto changed = main.filter!(text => text.canFind("@\"main.change\"(")).array;
    changed.length.should.equal(1);
    auto passed = changed[0].findSplitAfter("@\"main.change\"(")[1].findSplitBefore(")")[0].split(", ");
    passed.length.should.equal(2);
    passed[0].should.not.equal(passed[1]);

    Run run, optimized;
    if (!compileAndRun(source, run) || !compileAndRun(source, optimized, Optimization.full)) return;
    run.output.should.equal("52\n54\n16\n17\n150\n");
    optimized.should.equal(run);
}

@("codegen reads a local's value before the code that assigns the local, in an array, an append and a record")
unittest
{
    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int, s: Int, t: Int)\n"
        ~ "def wide(n: Int): Wide => Wide(n, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)\n"
        ~ "def bump(mutable w: Wide): Int {\n    w = wide(w.a + 100)\n    w.a\n}\n"
        ~ "def main(): Unit {\n    mutable val w = wide(1)\n    val both = [w, {\n        w = wide(2)\n        w\n    }]\n    print(both[0].a * 10 + both[1].a)\n"
        ~ "    mutable val all = [wide(0)]\n    all ~= [w, {\n        w = wide(3)\n        w\n    }]\n    print(all[1].a * 10 + all[2].a)\n"
        ~ "    w = w with (a = bump(&w), b = w.a)\n    print(w.a * 1000 + w.b)\n"
        ~ "    w = w with (a = w.c, c = w.a)\n    print(w.a * 1000 + w.c)\n"
        ~ "    all[0] = w\n    w = wide(9)\n    print(all[0].a)\n}";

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
        ~ "def main(): Unit {\n    print(twice(down(3)))\n    print(apply(x => x + 1, 2))\n    print(apply(x => twice(x), 2))\n}");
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
    auto ir = generateSource(temporariesChain(40) ~ "def main(): Unit {\n    print(link1(1))\n}");
    bool checks(size_t i) => functionLines(ir, "define internal i64 @\"main.link%s\"".format(i))
        .any!(text => text.canFind("@silver_stack_limit"));
    iota(1, 41).any!(i => checks(i)).should.equal(true);
}

@("recursion through another module's functions checks where a function value lands, and that module's functions don't")
unittest
{
    // depth -> lang.dictionary's update -> the lambda, through a function value -> depth.
    auto ir = generateSource("def depth(n: Int): Int => update([0: n], 0, 0, x => if x <= 0 => 0 else depth(x - 1) + 1)[0] ?? 0\n"
        ~ "def main(): Unit {\n    print(depth(3))\n}");
    bool checks(string first) => functionLines(ir, first).any!(text => text.canFind("@silver_stack_limit"));
    // depth makes the lambda that calls it, which is a cycle the call graph sees.
    checks("define internal i64 @\"main.depth\"").should.equal(true);
    auto defines = ir.splitter("\ndefine ").array[1 .. $];
    // The lambda calling depth checks, and update is on no cycle of direct calls.
    auto lambdas = defines.filter!(f => f.canFind("@\"main.lambda.")).map!(f => f.findSplitBefore("\n}")[0]).array;
    lambdas.map!(f => f.canFind("@silver_stack_limit")).array.should.equal([true]);
    auto updates = defines.filter!(f => f.findSplitBefore("(")[0].canFind("@\"lang.dictionary.update")).array;
    updates.length.should.be.greaterThan(0);
    updates.any!(f => f.findSplitBefore("\n}")[0].canFind("@silver_stack_limit")).should.equal(false);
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
        ~ "def main(): Unit {\n    print(\"before\")\n    print(down(0))\n}";
    Run run;
    if (!compileAndRun(source, run)) return;
    run.status.should.equal(101);
    run.output.startsWith("before\npanic: ").should.equal(true);
    run.output.should.contain("Stack overflow");
}

@("functions that end by calling each other run at any depth optimized, though each has an array to let go of, called by name or through a value")
unittest
{
    // An array literal is made by the runtime, which writes where it is to slots of the function's: LLVM
    // makes no later call a jump unless it knows the runtime doesn't keep them.
    Run run;
    if (!compileAndRun(`
def make(n: Int, k: Int): [Int] => if k > 0 => make(n + 1, k - 1) else [n, n]
def even(n: Int, xs: [Int]): Int {
    if n == 0 { return length(xs) }
    val next = make(n, 1)
    odd(n - 1, next)
}
def odd(n: Int, xs: [Int]): Int {
    if n == 0 { return -length(xs) }
    val next = make(n, 1)
    even(n - 1, next)
}
// A function that only reads what it's given, and a lambda. Each takes only an array: that and a closure's
// environment fill the four registers Windows passes arguments in, and a call that needs more isn't a jump.
def hop(xs: [Int]): Int => if xs[0] <= 0 => length(xs) else pick(xs[0])(make(xs[0] - 1, 0))
def pick(n: Int): ([Int]) -> Int {
    if n % 3 == 0 { return hop }
    xs => hop([xs[0] - 1, 0, 0])
}
def main() {
    print(even(50000000, [1, 2]))
    print(hop([50000000]))
}
`, run, Optimization.full)) return;
    run.should.equal(Run(0, "2\n3\n"));
}

// Each of these overflows unmarked: every one unoptimized, and two optimized as well, the one whose
// arguments don't fit in registers and the one that gives back more than LLVM returns in them.
@("calls marked `tail` run at any depth, optimized or not, whatever they pass and give back")
unittest
{
    enum source = `
type Wide(rows: [Int], a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int,
    m: Int, n: Int, o: Int)
type Bad(code: Int)

def sum(n: Int, acc: Int): Int {
    if n == 0 { return acc }
    tail sum(n - 1, acc + n)
}
def ping(n: Int, xs: [Int], s: String, x: Float, acc: Int): (Int, String, [Int]) {
    if n == 0 { return (acc, s, xs) }
    tail pong([n], n - 1, s, x + 1.0, acc + length(xs), true)
}
def pong(xs: [Int], n: Int, s: String, x: Float, acc: Int, b: Bool): (Int, String, [Int]) {
    if n == 0 { return (acc, s, xs) }
    tail ping(n - 1, xs, s, x, if b => acc + 1 else acc)
}
def even(n: Int): Bool {
    if n == 0 { return true }
    tail odd(n - 1)
}
def odd(n: Int): Bool {
    if n == 0 { return false }
    tail even(n - 1)
}
def hop(n: Int): Int {
    if n <= 0 { return n }
    tail pick(n)(n - 1)
}
def pick(n: Int): (Int) -> Int {
    if n % 3 == 0 { return hop }
    m => tail hop(m - n % 2)
}
def dig(n: Int): Int ! Bad {
    if n < 0 { fail Bad(n) }
    tail dug(n - 2)?
}
def dug(n: Int): Int ! Bad {
    if n == 1 { return 11 }
    tail dig(n)?
}
def log(mutable xs: [Int], n: Int): Unit {
    if n == 0 { return }
    xs[0] += 1
    tail logged(n - 1, &xs)
}
def logged(n: Int, mutable xs: [Int]): Unit {
    if n == 0 { return }
    xs[1] += 1
    tail log(&xs, n - 1)
}
def down(w: Wide, n: Int): Wide {
    if n == 0 { return w }
    tail up(n - 1, w with (a = w.a + 1))
}
def up(n: Int, w: Wide): Wide {
    if n == 0 { return w }
    tail down(w with (b = w.b + 1), n - 1)
}
def steps(n: Int): Int {
    def go(at: Int, made: Int): Int {
        if at <= 0 { return made }
        tail go(at - 1, made + 1)
    }
    go(n, 0)
}

def main(): Unit {
    val deep = 5000000
    print(sum(deep, 0))
    print(ping(deep, [1, 2], "a", 1.5, 0))
    print(even(deep))
    print(hop(deep))
    print("{dig(deep) ?? 0} {dig(deep + 1) ?? 0}")
    mutable val xs = [0, 0]
    log(&xs, deep)
    print(xs)
    print(down(Wide([1], 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13), deep))
    print(steps(deep))
}
`;
    enum expected = "12500002500000\n(5000001, a, [2])\ntrue\n-1\n0 11\n[2500000, 2500000]\n"
        ~ "Wide([1], 2500000, 2500000, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13)\n5000000\n";
    foreach (optimization; [Optimization.none, Optimization.full])
    {
        Run run;
        if (!compileAndRun(source, run, optimization)) return;
        run.should.equal(Run(0, expected));
    }
}

// What each passes is fresh, so nothing makes the calls shorter. The first takes seven registers and
// the second five: more than Linux has and than Windows has, where each used to overflow.
@("functions that end by calling each other with more than registers hold run at any depth optimized, though none of the calls is marked")
unittest
{
    Run run;
    if (!compileAndRun(`
def make(n: Int, k: Int): [Int] => if k > 0 => make(n + 1, k - 1) else [n, n]
def word(n: Int, s: [Int], t: [Int]): Int {
    if n == 0 { return length(s) }
    if n % 3 == 0 { space(n - 1, make(n, 1), make(n, 2)) } else { digit(n - 1, make(n, 2), t) }
}
def space(n: Int, s: [Int], t: [Int]): Int {
    if n == 0 { return -length(s) }
    if n % 5 == 0 { word(n - 1, t, make(n, 1)) } else { digit(n - 1, make(n, 2), make(n, 1)) }
}
def digit(n: Int, s: [Int], t: [Int]): Int {
    if n == 0 { return length(t) }
    if n % 7 == 0 { word(n - 1, make(n, 1), s) } else { space(n - 1, t, make(n, 2)) }
}
def main() {
    print(word(20000000, [1], [2]))
}
`, run, Optimization.full)) return;
    run.should.equal(Run(0, "-2\n"));
    if (!compileAndRun(`
def make(n: Int, k: Int): String => if k > 0 => make(n + 1, k - 1) else "{n}"
def even(n: Int, a: Int, s: String): Int {
    if n == 0 { return if s == "1" => a else 0 }
    if n % 5 == 0 { odd(n - 1, a + n % 2, make(n, 1)) } else { third(n - 1, a + 1, make(n, 2)) }
}
def odd(n: Int, a: Int, s: String): Int {
    if n == 0 { return if s == "2" => a else 1 }
    if n % 7 == 0 { even(n - 1, a + n % 3, make(n, 2)) } else { third(n - 1, a + 2, make(n, 1)) }
}
def third(n: Int, a: Int, s: String): Int {
    if n == 0 { return if s == "3" => a else 2 }
    if n % 3 == 0 { even(n - 1, a + n % 4, make(n, 0)) } else { odd(n - 1, a - 1, make(n, 2)) }
}
def main() {
    print(even(20000000, 1, "a"))
}
`, run, Optimization.full)) return;
    run.should.equal(Run(0, "1\n"));
}

@("a loop keeps up to six pointers alive with one asm, since one per pointer stopped LLVM inlining a range's steps")
unittest
{
    auto ir = generateSource("def total(a: [Int], b: [Int], c: [Int], d: [Int], e: [Int], f: [Int], g: [Int]): Int {\n"
        ~ "    mutable val sum = 0\n    for x in a { sum += x + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] }\n    sum\n}\n"
        ~ "def main(): Unit {\n    val xs = [1]\n    print(total(xs, xs, xs, xs, xs, xs, xs))\n}");
    // Seven arrays, each a pointer and a length, kept where the loop is left: six, then one.
    auto kept = functionLines(ir, "define internal i64 @\"main.total\"").filter!(text => text.canFind("asm sideeffect"))
        .map!(text => text.findSplitBefore("(")[0]).array;
    kept.should.equal(["  call void asm sideeffect \"\", \"r,r,r,r,r,r\"", "  call void asm sideeffect \"\", \"r\""]);
}

// With `memory(inaccessiblemem: readwrite)` alone, clang -O2 keeps the slot and deletes every store to
// it, and a keep that keeps nothing passes every test that runs a program.
@("a value wider than sixteen scalars is kept alive in its memory, whose stores the optimizer keeps and whose pointers a loop doesn't load again")
unittest
{
    import std.algorithm : all;
    import std.file : readText;
    import std.string : lineSplitter;
    import silver.codegen.toolchain : optimizeIr;

    auto source = "type Db(xs: [Int], a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int)\n"
        ~ "def walk(db: Db, n: Int): Int {\n    mutable val sum = 0\n    mutable val ys: [Int] = []\n"
        ~ "    for i in 0..n { sum += db.xs[i % 3]; ys ~= [i] }\n    sum + ys[0] + db.o\n}\n"
        ~ "def main(): Unit {\n    val db = Db([1, 2, 3], 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)\n    print(walk(db, 5))\n}";
    auto ir = generateSource(source);
    auto keep = "  call void asm sideeffect \"\", \"*m\"(ptr readonly nocapture elementtype(%T.";
    auto walk = functionLines(ir, "define internal i64 @\"main.walk\"");
    // At the loop's head, since it appends, and where it's left: `db` by its address, `ys` loaded.
    walk.filter!(text => text.startsWith(keep)).map!(text => text.split(" ")[$ - 2 .. $].join(" ")).array
        .should.equal(["%db) #2", "%db) #2"]);
    walk.count!(text => text.canFind("asm sideeffect \"\", \"r\"")).should.equal(2);

    Run optimized;
    if (!compileAndRun(source, optimized, Optimization.full)) return;
    optimized.output.should.equal("24\n");

    Toolchain toolchain;
    if (findToolchain(toolchain) !is null) return;
    auto directory = buildPath(tempDir, "silver-codegen-" ~ randomUUID().toString());
    mkdirRecurse(directory);
    scope (exit) rmdirRecurse(directory);
    write(buildPath(directory, "main.ll"), ir);
    optimizeIr(toolchain, buildPath(directory, "main.ll"), buildPath(directory, "optimized.ll")).succeeded.should.equal(true);
    auto lines = readText(buildPath(directory, "optimized.ll")).lineSplitter.array;
    // Once `walk` is inlined, what's kept is `main`'s slot.
    auto kept = lines.filter!(text => text.canFind("asm sideeffect \"\", \"*m\"")).map!(text => text.findSplitBefore(") #")[0]
        .split(" ")[$ - 1]).array;
    kept.length.should.equal(3);
    auto slot = kept[0];
    kept.all!(name => name == slot).should.equal(true);
    lines.any!(text => text.canFind(" = alloca %T.") && text.startsWith("  " ~ slot ~ " ")).should.equal(true);
    lines.any!(text => text.startsWith("  store ptr ") && text.canFind(", ptr " ~ slot ~ ",")).should.equal(true);
    lines.any!(text => text.canFind(" = load ") && text.canFind("ptr " ~ slot ~ ",")).should.equal(false);
}

@("codegen marks what lets clang optimize, and an optimized program prints and panics as an unoptimized one does")
unittest
{
    auto source = "type Node(value: Int, next: Node?)\n"
        ~ "def pick(xs: [Int], node: Node): Int => xs[node.value]\n"
        ~ "def main(): Unit {\n    print(pick([10, 20, 30], Node(1, Node(0, None))))\n    print(pick([10, 20, 30], Node(3, None)))\n}";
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

@("a function's checks share one call of silver_panic, which says where the one that failed is, so a small function with several stays cheap enough to inline")
unittest
{
    import std.file : readText;
    import silver.codegen.toolchain : optimizeIr;

    auto source = "type Wide(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int, k: Int, l: Int, m: Int, n: Int, o: Int, p: Int, q: Int, r: Int)\n"
        ~ "def see(t: Wide, n: Int): Int => t.a * 3 + t.e * 5 + t.j * 7 + n\n"
        ~ "def main(): Unit {\n    val w = Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)\n    print(see(w, 1))\n"
        ~ "    print(see(w with (j = 9223372036854775807), 1))\n}";
    auto ir = generateSource(source);
    auto see = functionLines(ir, "define internal i64 @\"main.see\"");
    see.count!(text => text.canFind("@silver_panic(")).should.equal(1);
    see.count!(text => text == "  br label %.panic").should.equal(6);

    Run plain, optimized;
    if (!compileAndRun(source, plain) || !compileAndRun(source, optimized, Optimization.full)) return;
    plain.status.should.equal(101);
    plain.output.should.equal("99\npanic: main.ag(2,54): Integer overflow\n");
    optimized.should.equal(plain);

    Toolchain toolchain;
    if (findToolchain(toolchain) !is null) return;
    auto directory = buildPath(tempDir, "silver-codegen-" ~ randomUUID().toString());
    mkdirRecurse(directory);
    scope (exit) rmdirRecurse(directory);
    write(buildPath(directory, "main.ll"), ir);
    optimizeIr(toolchain, buildPath(directory, "main.ll"), buildPath(directory, "optimized.ll")).succeeded.should.equal(true);
    readText(buildPath(directory, "optimized.ll")).canFind("@main.see(").should.equal(false);
}

// Review 6 (silver-23b.9): with -O, `main.main` and whatever else is inlined into `silver_main` take
// its attributes, and LLVM infers `nounwind` for it without `uwtable`, so the outermost frames get no
// unwind table. A D Error from the runtime (out of memory) then aborts with "uncaught exception reached
// top of stack" (status 134), where unoptimized it reaches Thread.join (status 139 there today).
@("silver_main, which an optimized program's main is inlined into, keeps an unwind table")
unittest
{
    auto ir = generateSource("def main(): Unit {\n    print(1)\n}");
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
        ~ "    print(differs)\n    print(sin(1.0) == sin(hidden[1] + 0.7))\n    print(exp2(3.0))\n}";
    auto ir = generateSource(source);
    ir.should.contain("declare ccc double @pow(double, double) nobuiltin");
    ir.should.contain("declare ccc double @exp2(double) nobuiltin");

    Run plain, optimized;
    if (!compileAndRun(source, plain) || !compileAndRun(source, optimized, Optimization.full)) return;
    plain.output.should.equal("0\ntrue\n8.0\n");
    optimized.should.equal(plain);
}

// IEEE defines these to the bit, so LLVM may fold them and the answer can't differ from the library's.
@("lang.math's exact float functions are LLVM's intrinsics, at f64 and f32")
unittest
{
    auto source = "import lang.math\n"
        ~ "def main(): Unit {\n    val hidden = [-2.5, 0.1]\n    val h = Float32(hidden[0])\n"
        ~ "    print([abs(hidden[0]), copySign(hidden[1], hidden[0]), sqrt(hidden[1]), fma(hidden[1], 10.0, -1.0)])\n"
        ~ "    print([floor(hidden[0]), ceil(hidden[0]), trunc(hidden[0]), round(hidden[0]), min(hidden[0], 1.0), max(hidden[0], 1.0)])\n"
        ~ "    print([abs(h), copySign(h, h), sqrt(-h), fma(h, h, h), floor(h), ceil(h), trunc(h), round(h), min(h, h), max(h, h)])\n}";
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
        ~ "    for i in 0..5 {\n        _ = keepEven(&xs, i)\n        keepAll(&all, i)\n    }\n"
        ~ "    print(xs)\n    print(all)\n    print(evens(5))\n}";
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
