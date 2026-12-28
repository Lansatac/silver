/// Tests of overloading: which declarations of one name can coexist, and which one a call or a
/// function value chooses.
module silver.sema.overload_tests;

version (unittest):

import std.algorithm : all, any, canFind, countUntil, filter, map;
import std.array : array;
import std.conv : to;
import std.format : format;
import std.range : iota;

import silver.ast : DiagnosticCode;
import silver.sema.resolve : SymbolId;
import silver.sema.check_tests : shouldHaveType;
import silver.sema.resolution_tests;
import silver.sema.target : Target;

/// `body` in `main`, after `declarations`.
private Analyzed analyzedWith(string declarations, string body)
{
    return analyzed(declarations ~ "\ndef main(): Unit {\n" ~ body ~ "\n}");
}

// Declarations

@("functions of one name can differ in their parameter types or in how many they take")
unittest
{
    analyzed("def f(x: Int): Unit => ()\ndef f(x: String): Unit => ()\ndef f(x: Int, y: Int): Unit => ()\ndef main(): Unit => ()")
        .shouldHaveNoDiagnostics();
}

@("two functions of one name can't take the same parameter types")
unittest
{
    analyzed("def f(x: Int): Unit => ()\ndef f(y: Int): String => \"a\"\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
}

@("functions that differ only in which parameters are mutable are overloads, which the call's marks choose between")
unittest
{
    enum decls = "type G(n: Int)\ndef advance(g: G): Int => 1\ndef advance(mutable g: G): String => \"\"";
    auto a = analyzedWith(decls, "mutable val g = G(1)\nval p = g.advance()\nval q = g&.advance()\nval r = advance(g)\nval s = advance(&g)");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("g.advance()", "Int");
    a.shouldHaveType("g&.advance()", "String");
    a.shouldHaveType("advance(g)", "Int");
    a.shouldHaveType("advance(&g)", "String");
    analyzedWith(decls, "val g = G(1)\nval p = g.advance()").shouldHaveNoDiagnostics();
}

@("an overloaded name taken as a value needs its exact type, mutable parameters included")
unittest
{
    enum decls = "type G(n: Int)\ndef advance(g: G): Int => 1\ndef advance(mutable g: G): String => \"\"";
    auto a = analyzedWith(decls, "val p: (G) -> Int = advance\nval q: (mutable G) -> String = advance");
    a.shouldHaveNoDiagnostics();
    analyzedWith(decls, "val p: (mutable G) -> Int = advance").shouldReport(DiagnosticCode.NoMatchingOverload, At("advance", 3));
}

@("x.f() reaches only functions that don't change x, and x&.f() only those that do")
unittest
{
    // Whether the receiver is a place doesn't decide which function a call reaches: its mark does.
    enum decls = "def f(x: Int?): Int => 1\ndef f(mutable x: Int): String => \"\"";
    auto a = analyzedWith(decls, "mutable val w = 1\nval b = w.f()\nval c = w&.f()");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("w.f()", "Int");
    a.shouldHaveType("w&.f()", "String");
    analyzedWith(decls, "val u = 1\nval c = u.f()").shouldHaveNoDiagnostics();
    analyzedWith(decls, "val u = 1\nval c = u&.f()").shouldReport(DiagnosticCode.AssignToImmutable, At("u", 2));
    auto b = analyzedWith("def f(x: Int): Int => 1\ndef f(mutable x: Int?): String => \"\"", "mutable val w = 1\nval b = w.f()");
    b.shouldHaveNoDiagnostics();
    b.shouldHaveType("w.f()", "Int");
    auto c = analyzedWith("type S(n: Int)\ndef up(s: S): Int => 1\ndef up<T>(mutable x: T): String => \"\"",
        "mutable val s = S(1)\nval b = s.up()\nval c = up(&s)\nval d = s&.up()");
    c.shouldHaveNoDiagnostics();
    c.shouldHaveType("s.up()", "Int");
    c.shouldHaveType("up(&s)", "String");
    c.shouldHaveType("s&.up()", "String");
}

@("a call without mutable doesn't reach the only mutable function")
unittest
{
    enum decls = "type G(n: Int)\ndef advance(mutable g: G): Int => 1";
    auto a = analyzedWith(decls, "mutable val g = G(1)\nval a = advance(g)");
    a.shouldReport(DiagnosticCode.MutabilityMismatch, At("g", 3));
    assert(a.collector.diagnostics[0].message.canFind("`mutable`"));
    analyzedWith(decls, "mutable val g = G(1)\nval a = g&.advance()").shouldHaveNoDiagnostics();
    analyzedWith(decls, "val g = G(1)\nval a = g&.advance()").shouldReport(DiagnosticCode.AssignToImmutable, At("g", 3));
    auto b = analyzedWith(decls, "mutable val g = G(1)\nval a = g.advance()");
    b.shouldReport(DiagnosticCode.MutabilityMismatch, At("g", 3));
    assert(b.collector.diagnostics[0].message.canFind("write `g&.advance(...)`"), b.collector.diagnostics[0].message);
}

@("x.f() that only an overload changing x fits says to write x&.f()")
unittest
{
    enum decls = "type G(n: Int)\ndef advance(g: Int): Int => 1\ndef advance(mutable g: G): String => \"\"";
    auto a = analyzedWith(decls, "mutable val g = G(1)\nval a = g.advance()");
    a.shouldReport(DiagnosticCode.MutabilityMismatch, At("g", 4));
    assert(a.collector.diagnostics[0].message.canFind("write `g&.advance(...)`"), a.collector.diagnostics[0].message);
    analyzedWith(decls, "val g = G(1)\nval a = g&.advance()").shouldReport(DiagnosticCode.AssignToImmutable, At("g", 4));
    analyzedWith(decls, "val g: G? = G(1)\nval a = g?.advance()").shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("g", 4));
    // `advance(g: Int)` fits but for the mark, so it's `g = g.advance()`.
    analyzedWith(decls, "mutable val g = 1\ng&.advance()").shouldHaveNoDiagnostics();
}

@("a candidate that fits but for mutable says so in the listing")
unittest
{
    auto a = analyzedWith("def f(x: Int, y: Int): Unit => ()\ndef f(mutable x: Int, y: String): Unit => ()",
        "mutable val v = 1\nf(v, true)");
    a.shouldReport(DiagnosticCode.NoMatchingOverload, At("f", 3));
    assert(a.collector.diagnostics[0].message.canFind("argument 1 has to be marked `&`"));
}

@("two functions with the same mutable parameters are duplicates")
unittest
{
    auto a = analyzed("def f(mutable x: Int): Unit => ()\ndef f(mutable y: Int): Unit => ()\ndef main(): Unit => ()");
    a.shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
}

@("nested defs that differ only in mutable are overloads, and those with the same mutable parameters duplicates")
unittest
{
    auto a = analyzedWith("", "def f(x: Int): Int => 1\ndef f(mutable x: Int): String => \"\"\nmutable val v = 1\nval p = f(v)\nval q = f(&v)");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("f(v)", "Int");
    a.shouldHaveType("f(&v)", "String");
    analyzedWith("", "def f(mutable x: Int): Int => 1\ndef f(mutable y: Int): Int => 2")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
}

@("a forwarded or a listed function that differs from another only in mutable doesn't clash with it")
unittest
{
    auto files = [
        "a.ag": "module a\ndef same(x: Int): Int => 1",
        "b.ag": "module b\ndef same(mutable y: Int): String => \"\"",
        "two.ag": "module two\nforward import a : same\nforward import b : same",
        "own.ag": "module own\nforward import a : same\ndef same(mutable z: Int): String => \"\"",
    ];
    auto a = analyzed("import two\nimport own\ndef main(): Unit {\n    mutable val v = 1\n    val p = two.same(v)\n    val q = two.same(&v)\n}", files);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("two.same(v)", "Int");
    a.shouldHaveType("two.same(&v)", "String");
    analyzed("import a : same\nimport b : same\ndef main(): Unit {\n    mutable val v = 1\n    val q = same(&v)\n}", files)
        .shouldHaveType("same(&v)", "String");
}

@("generic overloads are the same when only their type parameters' names differ")
unittest
{
    analyzed("def f<T>(x: T): Unit => ()\ndef f<U>(x: U): Unit => ()\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzed("def f<A, B>(x: A, y: B): Unit => ()\ndef f<B, A>(x: B, y: A): Unit => ()\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzed("def f<A, B>(x: A, y: B): Unit => ()\ndef f<A>(x: A, y: A): Unit => ()\ndef f<T>(x: T): Unit => ()\n"
        ~ "def f(x: Int): Unit => ()\ndef f<T>(x: [T]): Unit => ()\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
}

@("an alias doesn't make an overload")
unittest
{
    analyzed("alias Count = Int\ndef f(x: Int): Unit => ()\ndef f(x: Count): Unit => ()\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
}

@("natives that bind one symbol need signatures C passes alike, wherever they are and whether or not they are called")
unittest
{
    enum main = "\ndef main(): Unit => ()";
    // Int64 and UInt64 cross alike, Int8 and UInt8 don't.
    analyzed(`native("abs") def a(x: Int64): Int64
native("abs") def b(x: UInt64): UInt64` ~ main).shouldHaveNoDiagnostics();
    analyzed(`native("abs") def a(x: Int8): Int8
native("abs") def b(x: UInt8): UInt8` ~ main).shouldReport(DiagnosticCode.NativeSymbolMismatch, At("b", 1));
    auto message = analyzed(`native("abs") def a(x: Int32): Int32
native("abs") def b(x: Float): Float` ~ main).onlyMessage(DiagnosticCode.NativeSymbolMismatch);
    assert(message.canFind("`b` binds the C symbol `abs` as `(Float) -> Float`"));
    assert(message.canFind("`main.a` at "));
    // A different number of parameters, and a result that never returns, differ too.
    analyzed(`native("f") def a(x: Int): Int
native("f") def b(x: Int, y: Int): Int` ~ main).shouldReport(DiagnosticCode.NativeSymbolMismatch, At("b", 1));
    analyzed(`native("f") def a(): Unit
native("f") def b(): Never` ~ main).shouldReport(DiagnosticCode.NativeSymbolMismatch, At("b", 1));
    // A narrow result is extended differently as signed and as unsigned.
    analyzed(`native("abs") def a(x: Int32): Int8
native("abs") def b(x: Int32): UInt8` ~ main).shouldReport(DiagnosticCode.NativeSymbolMismatch, At("b", 1));
    // Structures by value: of different sizes, and one that crosses like a 64-bit integer on Windows
    // but in a float register on System V, so a program can't depend on the platform.
    enum structures = "native type P(a: Int32, b: Int32)\nnative type Q(a: Int32, b: Int32, c: Int32)\n"
        ~ "native type F(a: Float32, b: Float32)\n";
    analyzed(structures ~ `native("s") def sa(x: P): Int
native("s") def sb(x: Q): Int` ~ main).shouldReport(DiagnosticCode.NativeSymbolMismatch, At("sb", 1));
    analyzed(structures ~ `native("s") def sa(x: F): Int
native("s") def sb(x: Int): Int` ~ main).shouldReport(DiagnosticCode.NativeSymbolMismatch, At("sb", 1));
    analyzed(structures ~ `native("s") def sa(x: P): Int
native("s") def sb(x: P): Int` ~ main).shouldHaveNoDiagnostics();
    // Across modules, including the standard library's: `lang.time` binds the runtime's `silver_nowNanos`.
    auto lib = ["lib.ag": "module lib\nnative(\"abs\") def a(x: Int8): Int8"];
    analyzed("import lib\nnative(\"abs\") def b(x: Int32): Int32" ~ main, lib)
        .shouldReport(DiagnosticCode.NativeSymbolMismatch, At("b", 1));
    analyzed("import lang.time\nnative(\"silver_nowNanos\") def now(): Int32" ~ main)
        .shouldReport(DiagnosticCode.NativeSymbolMismatch, At("now", 1));
    analyzed("import lang.time\nnative(\"silver_nowNanos\") def now(): Int" ~ main).shouldHaveNoDiagnostics();
}

@("a native that binds a symbol the standard library binds differently is reported at the program's own declaration")
unittest
{
    import std.algorithm : endsWith;

    // `aaa` sorts before `lang.time`, but the standard library's declaration isn't the user's to change.
    auto a = analyzed("import lang.time
import aaa
def main(): Unit => ()",
        ["aaa.ag": "module aaa
native(\"silver_nowNanos\") def now(): Int32"]);
    a.shouldReport(DiagnosticCode.NativeSymbolMismatch, At("now", 1, "aaa"));
    assert(a.collector.diagnostics[0].span.file.endsWith("aaa.ag"), a.collector.diagnostics[0].span.file);
}

@("a third native that binds a symbol like the first isn't reported against the second, already reported")
unittest
{
    analyzed("native(\"abs\") def a(x: Int32): Int32
native(\"abs\") def b(x: Int8): Int8
"
        ~ "native(\"abs\") def c(x: Int32): Int32
def main(): Unit => ()")
        .shouldReport(DiagnosticCode.NativeSymbolMismatch, At("b", 1));
}

@("two natives of one name need different symbols")
unittest
{
    analyzed("native def f(x: Float): Float\nnative def f(x: Int): Int\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzed("native def f(x: Float): Float\nnative(\"g\") def f(x: Int): Int\ndef f(x: Bool): Bool => x\ndef main(): Unit => ()")
        .shouldHaveNoDiagnostics();
}

@("functions of one name in different modules are never duplicates")
unittest
{
    analyzed("import lib\ndef f(x: Int): Unit => ()\ndef main(): Unit => ()", ["lib.ag": "module lib\ndef f(x: Int): Unit => ()"])
        .shouldHaveNoDiagnostics();
}

// Choosing by the arguments' types

private enum shows = "def show(x: Int): Unit => ()\ndef show(x: String): Unit => ()\ndef show(x: Bool): Unit => ()";

@("a call chooses the overload its argument's type fits")
unittest
{
    auto a = analyzedWith(shows, "    val i = 1\n    val s = \"a\"\n    show(i)\n    show(s)\n    show(true)\n    show(1)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("show", 4), At("show", 1));
    a.shouldCall(At("show", 5), At("show", 2));
    a.shouldCall(At("show", 6), At("show", 3));
    a.shouldCall(At("show", 7), At("show", 1));
    a.shouldHaveType("show(s)", "Unit");
}

@("a call that no overload fits lists each one and why")
unittest
{
    auto a = analyzedWith(shows, "    show(1.5)");
    a.shouldReport(DiagnosticCode.NoMatchingOverload, At("show", 4));
    auto message = a.collector.diagnostics[0].message;
    assert(message.canFind("show(Int) argument 1 is `Float`, not `Int`"), message);
    assert(message.canFind("show(Bool)"), message);
    analyzedWith(shows, "    show(1, 2)").shouldReport(DiagnosticCode.NoMatchingOverload, At("show", 4));
}

@("the number of arguments alone can choose, and then arguments adapt as for a lone function")
unittest
{
    auto a = analyzedWith("def f(x: UInt8): Unit => ()\ndef f(x: Int, y: Int): Unit => ()",
        "    val r = f(if true => 1 else 2)\n    f(3, 4)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
    a.shouldCall(At("f", 4), At("f", 2));
}

@("an exact match beats a promotion")
unittest
{
    auto a = analyzedWith("def f(x: Int): Unit => ()\ndef f(x: Int?): Unit => ()",
        "    val i = 1\n    val o: Int? = 1\n    f(i)\n    f(o)\n    f(None)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
    a.shouldCall(At("f", 4), At("f", 2));
    a.shouldCall(At("f", 5), At("f", 2));
}

@("overload choice binds a function's type parameters as the call of it would with nothing expected")
unittest
{
    // The expected type takes no part: `g(1)` is `g<T>(T)` by its argument, and is then checked
    // with what's expected as a call of it alone would be, so the `1` isn't a `String`.
    enum decls = "def g<T>(x: T): [T] => [x]\ndef g(x: Int?): [String] => []";
    auto a = analyzedWith(decls, "    val xs: [String] = g(1)");
    a.shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    a.shouldCall(At("g", 3), At("g", 1));
    analyzedWith(decls, "    val xs: [Int?] = g(1)").shouldHaveNoDiagnostics();
}

@("a call's result that isn't what's expected says which function its arguments chose")
unittest
{
    enum decls = "def sq(x: Float): Float => x * x\ndef sq(x: Float32): Float32 => x * x\n"
        ~ "def id<T>(x: T): T => x\ndef one(x: Int): Int => x";
    foreach (body, at; ["    val u: Float32 = sq(2.0)": At("sq", 3), "    val u: Float32 = 2.0.sq()": At("2.0", 1),
        "    val u: Float32 = id(sq(2.0))": At("sq", 3)])
    {
        auto a = analyzedWith(decls, body);
        a.shouldReport(DiagnosticCode.TypeMismatch, at);
        assert(a.collector.diagnostics[0].message == "Type `Float` is not assignable to type `Float32`; "
            ~ "its arguments choose `sq(Float)`, whatever is expected", a.collector.diagnostics[0].message);
    }
    // A function that's the only one of its name says nothing more, and nor does a call where no
    // other function would have given what's expected.
    auto lone = analyzedWith(decls, "    val u: Float32 = one(2)");
    lone.shouldReport(DiagnosticCode.TypeMismatch, At("one", 2));
    assert(lone.collector.diagnostics[0].message == "Type `Int` is not assignable to type `Float32`",
        lone.collector.diagnostics[0].message);
    auto neither = analyzedWith(decls, "    val u: String = sq(2.0)");
    neither.shouldReport(DiagnosticCode.TypeMismatch, At("sq", 3));
    assert(neither.collector.diagnostics[0].message == "Type `Float` is not assignable to type `String`",
        neither.collector.diagnostics[0].message);
}

@("of functions that promote an argument, the one with the narrower parameters is chosen")
unittest
{
    enum types = "type Box<T>(value: T)\ntype Held = :Box<Int> | :Box<String>\ntype A\ntype B\ntype Mine = :Int | :String\n"
        ~ "type S = :Float | :String\n";
    // The narrower parameter, the wider one and an argument, with the two declared both ways round.
    enum rows = [["Box<Int>?", "Held?", "Box(1)"], ["Int?", "Mine?", "1"], ["Int?", "(Int?)?", "1"], ["() -> Int ! A", "() -> Int ! A | B", "() => 1"],
        ["Int8", "S", "1"], ["() -> Int8 ! A", "() -> Float32 ! A | B", "() => 1"], ["Float", "Float32?", "1"], ["[UInt16]", "[Float32]", "[1]"],
        ["(Int?, [Int8])", "(Mine?, [Float])", "(1, [1])"], ["[String: Int8]", "[String: Float]", "[\"a\": 1]"],
        ["Box<Int8>", "Box<Float>?", "Box(1)"], ["() -> Int8", "() -> Float", "() => 1"]];
    string source = types, calls;
    foreach (i, row; rows)
    {
        foreach (narrow; [1, 2])
        {
            source ~= "def f%sx%s(x: %s): Unit => ()\ndef f%1$sx%2$s(x: %4$s): Unit => ()\n".format(i, narrow, row[narrow - 1], row[2 - narrow]);
            calls ~= "    f%sx%s(%s)\n".format(i, narrow, row[2]);
        }
    }
    auto a = analyzedWith(source, calls);
    a.shouldHaveNoDiagnostics();
    foreach (i, row; rows)
    {
        foreach (narrow; [1, 2]) a.shouldCall(At("f%sx%s".format(i, narrow), 3), At("f%sx%s".format(i, narrow), narrow));
    }
    foreach (row; [["Held", "Box<Int>?", "Box(1)"], ["(Int?)?", "Mine", "1"], ["Int8", "Int16", "1"], ["Mine", "Float", "1"]])
    {
        analyzedWith("%sdef f(x: %s): Unit => ()\ndef f(x: %s): Unit => ()".format(types, row[0], row[1]), "    f(" ~ row[2] ~ ")")
            .shouldReport(DiagnosticCode.AmbiguousOverload, At("f", 3));
    }
}

@("narrower is asked of all the parameters together, so a type parameter used twice counts")
unittest
{
    auto a = analyzedWith("def s<T>(a: T, b: T): Unit => ()\ndef s<T, U>(a: T, b: U): Unit => ()\n"
        ~ "def t<T, U>(a: T, b: U, c: Int?): Unit => ()\ndef t<T>(a: T, b: T, c: Int8): Unit => ()\n"
        ~ "def g<T>(x: T): Unit => ()\ndef g<T>(x: T?): Unit => ()\n"
        ~ "def h<T>(a: T, b: T): Unit => ()\ndef h(a: Int8, b: Int8?): Unit => ()",
        "    s(1, 2)\n    s(1, \"a\")\n    val o: Int? = 1\n    g(o)\n    g(1)\n    h(1, None)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("s", 3), At("s", 1));
    a.shouldCall(At("s", 4), At("s", 2));
    a.shouldCall(At("g", 3), At("g", 2));
    a.shouldCall(At("g", 4), At("g", 1));
    // `T` can be the `Int8?` that both of the other's parameters go into, whichever comes first.
    a.shouldCall(At("h", 3), At("h", 2));
}

@("an argument with no type of its own is as it is where it's what it would be with nothing expected")
unittest
{
    auto a = analyzedWith("def f<T>(x: T): Unit => ()\ndef f(x: [Int?]?): Unit => ()\ndef two<T>(a: T, b: T): [T] => [a, b]\n"
        ~ "def g(x: (Int8, Int?)): Unit => ()\ndef g(x: (Int, Int?)): Unit => ()\n"
        ~ "def pick<T>(d: Float, x: T): T => x\ndef h<T>(x: T): Unit => ()\ndef h(x: Int?): Unit => ()",
        "    f([1, None])\n    f(two(1, Some(2)))\n    g((1, None))\n    h(pick(1, 2))");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
    a.shouldCall(At("f", 4), At("f", 1));
    a.shouldCall(At("g", 3), At("g", 2));
    a.shouldCall(At("h", 3), At("h", 1));
}

@("no function beats one that beats it, however many others are between them")
unittest
{
    enum decls = "type A\ntype B\ntype Box<T>(value: T)\ntype W<T> = :Box<T> | :String\ntype S = :Float | :String\n"
        ~ "type M = :Int8 | :Int?\ntype L = :[Float] | :Box<Float>\ntype F = :(Int) -> Float | :S\n"
        ~ "def todo(): Never => todo()\n";
    enum types = ["Int8", "Int", "Float", "Float32", "String", "S", "M", "L", "F", "Int?", "(Int8?)?", "Float?", "S?", "() -> Int ! A",
        "() -> Int8 ! A | B", "() -> Float? ! A", "() -> Float32 ! A | B", "[Int8]", "[Float]", "[Float?]", "[S]?", "(Int8, Float)", "(Float, Int8)",
        "(Float, Float32?)", "(Int) -> Int8", "(Float) -> Float", "[String: Int8]", "[String: Float]", "Box<Int8>", "Box<Float>",
        "Box<Float>?", "W<Int8>", "W<Float>", "T", "T?", "(T?)?", "() -> T ! A", "() -> T ! A | B", "[T]", "[T]?", "(T, T)", "(T, Int8)",
        "(Float, T)", "(T) -> T", "[String: T]", "Box<T>", "W<T>"];
    string name(size_t i, size_t j) => "f%sx%s".format(i, j);
    // The functions would type the lambda differently, so a call they tie on is an error and has no callee.
    string source = decls, calls;
    foreach (i, a; types)
    {
        foreach (j; i + 1 .. types.length)
        {
            foreach (type; [a, types[j]])
            {
                source ~= "def %s%s(x: %s, g: (%s) -> Unit): Unit => ()\n".format(name(i, j), type.canFind("T") ? "<T>" : "", type, type);
            }
            calls ~= "    %s(todo(), y => ())\n".format(name(i, j));
        }
    }
    auto a = analyzedWith(source, calls);
    auto names = a.names["main"];
    auto beaten = new size_t[][](types.length);
    foreach (i; 0 .. types.length)
    {
        foreach (j; i + 1 .. types.length)
        {
            auto callee = a.analysis.calleeOf(names.calls[At(name(i, j), 3).offsetIn(a)]);
            if (callee is null) continue;
            if (SymbolId(*callee) == names.declarations[At(name(i, j), 1).offsetIn(a)]) beaten[j] ~= i;
            else beaten[i] ~= j;
        }
    }
    assert(beaten[types.countUntil("Float")] == [0, 1] && beaten[types.countUntil("T")].length == types.length - 1, beaten.to!string);

    // Taking away what nothing left beats ends with nothing left, unless some beat each other in a circle.
    auto left = types.length.iota.array;
    while (true)
    {
        auto next = left.filter!(i => beaten[i].any!(j => left.canFind(j))).array;
        if (next.length == left.length) break;
        left = next;
    }
    assert(left.length == 0, "%-(`%s`%|, %)".format(left.map!(i => types[i])));
}


@("a literal prefers its default type, and two other types tie")
unittest
{
    auto a = analyzedWith("def f(x: Int8): Unit => ()\ndef f(x: Int): Unit => ()\ndef g(x: Int8): Unit => ()\ndef g(x: String): Unit => ()",
        "    f(1)\n    g(1)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 2));
    a.shouldCall(At("g", 3), At("g", 1));
    analyzedWith("def f(x: Int8): Unit => ()\ndef f(x: Int16): Unit => ()", "    f(1)")
        .shouldReport(DiagnosticCode.AmbiguousOverload, At("f", 3));
}

@("an integer literal is an integer first, and a float only where no integer type fits")
unittest
{
    auto a = analyzedWith("def f(x: Int): Unit => ()\ndef f(x: Float): Unit => ()\n"
        ~ "def h(x: Int8): Unit => ()\ndef h(x: Float): Unit => ()\n"
        ~ "def k(x: Float32): Unit => ()\ndef k(x: Float): Unit => ()\n"
        ~ "def p(x: Int8?): Unit => ()\ndef p(x: Float32?): Unit => ()\n"
        ~ "def q(x: [Float32]): Unit => ()\ndef q(x: [UInt16]): Unit => ()",
        "    f(1)\n    h(1)\n    h(-1)\n    k(1)\n    k(-1)\n    p(1)\n    q([1, 2])");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
    a.shouldCall(At("h", 3), At("h", 1));
    a.shouldCall(At("h", 4), At("h", 1));
    a.shouldCall(At("k", 3), At("k", 2));
    a.shouldCall(At("k", 4), At("k", 2));
    a.shouldCall(At("p", 3), At("p", 1));
    a.shouldCall(At("q", 3), At("q", 2));
    a.shouldHaveType("1", 4, "Float");

    // Two integer types tie, and so do two functions that are each narrower in a different parameter.
    analyzedWith("def g(x: Int8, y: Float): Unit => ()\ndef g(x: Float, y: Int8): Unit => ()", "    g(1, 2)")
        .shouldReport(DiagnosticCode.AmbiguousOverload, At("g", 3));
}

@("an integer goes where a float is wanted only part by part, so an option can leave a literal's call a tie")
unittest
{
    analyzedWith("def f(x: Int8?): Unit => ()\ndef f(x: Float): Unit => ()", "    f(1)")
        .shouldReport(DiagnosticCode.AmbiguousOverload, At("f", 3));
    auto a = analyzedWith("def n(x: Float): Unit => ()\ndef n<T>(x: T?): Unit => ()", "    n(1)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("n", 3), At("n", 1));
}

@("of two functions that fit, one beats the other when it takes as it is every argument the other does and one more")
unittest
{
    auto a = analyzedWith("def f(x: Int8, y: String?): Unit => ()\ndef f(x: Float, y: String): Unit => ()\n"
        ~ "def g(x: Int, y: Int?): Unit => ()\ndef g(x: Int?, y: Int): Unit => ()\n"
        ~ "def h(x: Int, y: Int?): Unit => ()\ndef h(x: Int?, y: Int): Unit => ()\ndef h<T>(x: T, y: T): Unit => ()",
        "    f(1, \"a\")\n    g(1, None)\n    h(1, 2)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 2));
    a.shouldCall(At("g", 3), At("g", 1));
    a.shouldCall(At("h", 4), At("h", 3));

    analyzedWith("def g(x: Int, y: Int?): Unit => ()\ndef g(x: Int?, y: Int): Unit => ()", "    g(1, 2)")
        .shouldReport(DiagnosticCode.AmbiguousOverload, At("g", 3));
}

@("nested overloads read an integer literal as an integer first")
unittest
{
    auto a = analyzed("def main(): Unit {\n    def h(x: Int8): Unit => ()\n    def h(x: Float): Unit => ()\n"
        ~ "    def k(x: Float32): Unit => ()\n    def k(x: Float): Unit => ()\n    h(1)\n    k(1)\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("1", 1, "Int8");
    a.shouldHaveType("1", 2, "Float");
}

@("a literal's value counts toward fitting, so a function whose parameter it doesn't fit isn't a candidate")
unittest
{
    auto a = analyzedWith("def h(x: Int8): Unit => ()\ndef h(x: Float): Unit => ()\n"
        ~ "def g(x: Int8): Unit => ()\ndef g(x: Int16): Unit => ()\n"
        ~ "def u(x: UInt8): Unit => ()\ndef u(x: Float): Unit => ()\n"
        ~ "def k(x: Float32): Unit => ()\ndef k(x: Float): Unit => ()\n"
        ~ "type S = :Int8 | :String\ndef m(x: S): Unit => ()\ndef m(x: Float?): Unit => ()",
        "    h(300)\n    h(-129)\n    g(300)\n    u(200)\n    u(-1)\n    u(300)\n    k(1e40)\n    m(300)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("h", 3), At("h", 2));
    a.shouldCall(At("h", 4), At("h", 2));
    a.shouldCall(At("g", 3), At("g", 2));
    a.shouldCall(At("u", 3), At("u", 1));
    a.shouldCall(At("u", 4), At("u", 2));
    a.shouldCall(At("u", 5), At("u", 2));
    a.shouldCall(At("k", 3), At("k", 2));
    a.shouldCall(At("m", 3), At("m", 2));
    a.shouldHaveType("300", 1, "Float");
    a.shouldHaveType("300", 2, "Int16");

    // Fitting none, it's no candidate for any, and the error says why for each.
    auto none = analyzedWith("def g(x: Int8): Unit => ()\ndef g(x: UInt8): Unit => ()", "    g(300)");
    none.shouldReport(DiagnosticCode.NoMatchingOverload, At("g", 3));
    assert(none.collector.diagnostics[0].message.canFind("`300` doesn't fit in `UInt8`"), none.collector.diagnostics[0].message);
    // A lone function takes it as its parameter, and the range check reports it once.
    analyzedWith("def k32(x: Float32): Unit => ()", "    k32(1e40)").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e40", 1));
    // Arithmetic on literals fits by its type, not its value: each literal fits a `UInt8`.
    auto sum = analyzedWith("def u(x: UInt8): Unit => ()\ndef u(x: Float): Unit => ()", "    u(200 + 100)");
    sum.shouldHaveNoDiagnostics();
    sum.shouldCall(At("u", 3), At("u", 1));
}

@("a literal reads as what checking made it, so wrapping it doesn't change the function chosen")
unittest
{
    auto a = analyzedWith("def h(x: Int8): Unit => ()\ndef h(x: Float): Unit => ()\ndef id<T>(x: T): T => x\n"
        ~ "type S = :Int8 | :Int\ndef w(x: S): Unit => ()\ndef w(x: Float): Unit => ()",
        "    val c = true\n    h(id(1))\n    h(if c => 1 else 2)\n    h({ 1 })\n    h((1))\n    h(id(id(-1)))\n    h(id(300))\n    w(1)");
    // Neither a `S` nor a `Float` goes where the other is wanted.
    a.shouldReport(DiagnosticCode.AmbiguousOverload, At("w", 3));
    foreach (n; 3 .. 8) a.shouldCall(At("h", n), At("h", 1));
    a.shouldCall(At("h", 8), At("h", 2));
}

@("only the literals that are an argument's value are read, not one in a condition or in a call inside it")
unittest
{
    auto a = analyzedWith("def h(x: Int8): Unit => ()\ndef h(x: Float): Unit => ()\ndef big(x: Float): Bool => x > 0.5\n"
        ~ "def pick<T>(c: Bool, x: T): T => x",
        "    val fl = 2.0\n    h(if fl == 1 => 1 else 2)\n    h(if big(1) => 1 else 2)\n    h(pick(big(1), 2))\n    h(pick(fl > 1, 2))");
    a.shouldHaveNoDiagnostics();
    foreach (n; 3 .. 7) a.shouldCall(At("h", n), At("h", 1));
}

@("a literal for a parameter of an inner generic call that has a type whatever is chosen isn't read as the argument's")
unittest
{
    auto defs = "def h(x: Int8): Unit => ()\ndef h(x: Float): Unit => ()\n"
        ~ "def pickf<T>(f: Float, x: T): T => x\ndef pick8<T>(f: Int8, x: T): T => x";
    auto a = analyzedWith(defs, "    h(pickf(1, 2))\n    h(pick8(1, 300))");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("h", 3), At("h", 1));
    a.shouldCall(At("h", 4), At("h", 2));
    // One that's out of range there is wrong whichever `h` is chosen, and is reported as that.
    analyzedWith(defs, "    h(pick8(300, 2))").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
}

@("a call is ambiguous when no overload fits every argument at least as well as the others")
unittest
{
    auto a = analyzedWith("def f(x: Int, y: Int?): Unit => ()\ndef f(x: Int?, y: Int): Unit => ()", "    val i = 1\n    f(i, i)");
    a.shouldReport(DiagnosticCode.AmbiguousOverload, At("f", 3));
    auto message = a.collector.diagnostics[0].message;
    assert(message.canFind("`f(Int, Int?)` and `f(Int?, Int)`"), message);
}

@("an argument that's already wrong doesn't make the call ambiguous too")
unittest
{
    analyzedWith("def f(x: Int, y: Int?): Unit => ()\ndef f(x: Int?, y: Int): Unit => ()", "    val i = 1\n    f(nope, i)")
        .shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
}

@("an argument that's already wrong leaves what an overloaded call gives unknown")
unittest
{
    auto shows = "type Full\ndef f(x: String): Unit => ()\ndef f(x: Int): Unit ! Full => ()";
    foreach (call; ["f(nope)", "f(nope + 1)", "f([nope])", "val u: Unit = f(nope)"])
    {
        analyzedWith(shows, "    " ~ call).shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    }
    analyzedWith("def f<T>(x: T): Unit => ()\ntype Full\ndef f(x: Int): Unit ! Full => ()", "    f(nope)")
        .shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzedWith(shows, "    val x: UInt8? = 1\n    f(x ?? 300)").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
}

@("an argument with a lambda whose body is wrong leaves what an overloaded call gives unknown")
unittest
{
    enum decls = "type Full\ntype P(x: Int)\ndef apply<T, U>(x: T, f: (T) -> U): U => f(x)\n";
    // Chosen by what's left open, the call would drop an error, or tie.
    foreach (shows; ["def f<T>(x: T): Unit => ()\ndef f(x: Int): Unit ! Full => ()", "def f(x: Int): Unit => ()\ndef f(x: P): Unit => ()"])
    {
        foreach (call; ["f(apply(4, n => n.nope))", "f([apply(4, n => n.nope)][0])", "apply(4, n => n.nope).f()"])
        {
            analyzedWith(decls ~ shows, "    " ~ call).shouldReport(DiagnosticCode.UnknownMember, At("n.nope", 1));
        }
    }
}

@("a call given an argument that can't finish means the same whichever of its functions is declared first")
unittest
{
    enum decls = "def todo(): Never => todo()\ninterface Shown {\n    def shown(x: Self): String\n}\n";
    foreach (functions; [["def f(x: Int, y: Int): Int => x", "def f(x: Int, y: String): String => y"],
        ["def f<T: Shown>(x: T, y: Int): Int => 1", "def f<T>(x: T, y: String): Int => 1"]])
    {
        size_t[] errors;
        foreach (order; [[0, 1], [1, 0]])
        {
            auto a = analyzedWith(decls ~ functions[order[0]] ~ "\n" ~ functions[order[1]], "    mutable val m = 1\n    m&.f(todo())");
            errors ~= a.collector.diagnostics.length;
        }
        assert(errors[0] == errors[1], functions.to!string);
    }
}

@("mutable arguments choose an overload with a mutable parameter of exactly their type")
unittest
{
    auto a = analyzedWith("def f(mutable x: Int): Unit => ()\ndef f(mutable x: String): Unit => ()\ndef f(x: Bool): Unit => ()",
        "    mutable val n = 1\n    mutable val s = \"a\"\n    f(&n)\n    f(&s)\n    f(true)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 4), At("f", 1));
    a.shouldCall(At("f", 5), At("f", 2));
    a.shouldCall(At("f", 6), At("f", 3));
    analyzedWith("def f(mutable x: Int): Unit => ()\ndef f(x: String): Unit => ()", "    val n = 1\n    f(n)")
        .shouldReport(DiagnosticCode.NoMatchingOverload, At("f", 3));
}

@("array, tuple and Some literals are compared by their shape")
unittest
{
    auto a = analyzedWith("def f(x: [UInt8]): Unit => ()\ndef f(x: String): Unit => ()\n"
        ~ "def g(x: (Int8, String)): Unit => ()\ndef g(x: Bool): Unit => ()\n"
        ~ "def h(x: UInt8?): Unit => ()\ndef h(x: [Int]): Unit => ()",
        "    f([1, 2])\n    g((1, \"a\"))\n    h(Some(1))\n    h([])");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
    a.shouldCall(At("g", 3), At("g", 1));
    a.shouldCall(At("h", 3), At("h", 1));
    a.shouldCall(At("h", 4), At("h", 2));
}

// Lambdas

@("a lambda chooses by how many parameters it has, and is then checked against the one chosen")
unittest
{
    auto a = analyzedWith("def apply(f: (Int) -> Unit): Unit => f(1)\ndef apply(f: (Int, Int) -> Unit): Unit => f(1, 2)",
        "    apply(x => ())\n    apply((x, y) => ())");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("apply", 3), At("apply", 1));
    a.shouldCall(At("apply", 4), At("apply", 2));
}

@("a lambda whose parameters say nothing can't choose between parameter types, and an annotated one can")
unittest
{
    enum decls = "def apply(f: (Int) -> Unit): Unit => f(1)\ndef apply(f: (String) -> Unit): Unit => f(\"a\")";
    analyzedWith(decls, "    apply(x => ())").shouldReport(DiagnosticCode.AmbiguousOverload, At("apply", 3));
    auto a = analyzedWith(decls, "    apply((x: String) => ())");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("apply", 3), At("apply", 2));
}

// Generics

@("a function that isn't generic beats a generic one that fits as well")
unittest
{
    auto a = analyzedWith("def f<T>(x: T): Unit => ()\ndef f(x: Int): Unit => ()", "    f(1)\n    f(\"a\")");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 2));
    a.shouldCall(At("f", 4), At("f", 1));
}

@("a generic exact match beats a promotion")
unittest
{
    auto a = analyzedWith("def f<T>(x: T): Unit => ()\ndef f(x: Int?): Unit => ()", "    val i = 1\n    f(i)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
}

@("the more specific generic wins")
unittest
{
    auto a = analyzedWith("def f<T>(x: T): Unit => ()\ndef f<T>(x: [T]): Unit => ()", "    val xs = [1]\n    f(xs)\n    f(1)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 2));
    a.shouldCall(At("f", 4), At("f", 1));
}

@("a generic overload's parameters have to fit together")
unittest
{
    auto a = analyzedWith("def f<T>(x: T, y: T): Unit => ()\ndef f(x: Int, y: String): Unit => ()",
        "    f(1, \"a\")\n    f(\"a\", \"b\")");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 2));
    a.shouldCall(At("f", 4), At("f", 1));
    analyzedWith("def f<T>(x: [T]): Unit => ()\ndef f(x: String): Unit => ()", "    f(1)")
        .shouldReport(DiagnosticCode.NoMatchingOverload, At("f", 3));
}

@("written type arguments only fit a generic overload with that many")
unittest
{
    auto a = analyzedWith("def f<T>(x: T): Unit => ()\ndef f(x: Int): Unit => ()\ndef f<A, B>(x: A, y: B): Unit => ()",
        "    f<Int>(1)\n    f(1)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 4), At("f", 1));
    a.shouldCall(At("f", 5), At("f", 2));
}

// Modules

private enum libraries = [
    "a.ag": "module a\ndef shared(x: Int): Unit => ()\ndef only(x: Int): Unit => ()",
    "b.ag": "module b\ndef shared(x: String): Unit => ()\ndef shared(x: Bool): Unit => ()\ndef only(x: Int?): Unit => ()",
];

@("overloads in different imported modules combine when only one module's fits")
unittest
{
    auto a = analyzed("import a\nimport b\ndef main(): Unit {\n    shared(1)\n    shared(\"a\")\n    b.shared(true)\n}", libraries);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("shared", 1), At("shared", 1, "a"));
    a.shouldCall(At("shared", 2), At("shared", 1, "b"));
    a.shouldCall(At("shared", 3), At("shared", 2, "b"));
}

@("an imported function that fits exactly and isn't generic beats other modules' that convert")
unittest
{
    auto a = analyzed("import a\nimport b\ndef main(): Unit {\n    only(1)\n    val n = 2\n    n.only()\n}", libraries);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("only", 1), At("only", 1, "a"));
    a.shouldCall(At("only", 2), At("only", 1, "a"));
    auto b = analyzed("import a\nimport b\ndef main(): Unit {\n    b.only(1)\n}", libraries);
    b.shouldHaveNoDiagnostics();
    b.shouldCall(At("only", 1), At("only", 1, "b"));
}

@("an imported function that fits exactly and isn't generic beats other modules' generic ones")
unittest
{
    auto files = [
        "foo.ag": "module foo\ntype Foo(x: Int)\ndef toJson(f: Foo): String => \"foo\"",
        "json.ag": "module json\ndef toJson<T>(x: T?): String => \"any\"\ndef toJson<T>(xs: [T]): String => \"array\"",
    ];
    auto a = analyzed("import foo\nimport json\ndef main(): Unit {\n    val f = Foo(1)\n"
        ~ "    val s = toJson(f)\n    val t = f.toJson()\n    val u = toJson([f])\n}", files);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("toJson", 1), At("toJson", 1, "foo"));
    a.shouldCall(At("toJson", 2), At("toJson", 1, "foo"));
    a.shouldCall(At("toJson", 3), At("toJson", 2, "json"));
}

@("a call that functions of two imported modules fit equally well is ambiguous, and one that fits better is chosen")
unittest
{
    auto files = [
        "a.ag": "module a\ndef f(x: Int): Unit => ()\ndef g(x: Int?): Unit => ()\ndef h<T>(x: T): Unit => ()",
        "b.ag": "module b\ndef f(x: Int): Unit => ()\ndef g(x: Int?): Unit => ()\ndef h(x: Int?): Unit => ()",
    ];
    foreach (call; ["f", "g"])
    {
        analyzed("import a\nimport b\ndef main(): Unit {\n    " ~ call ~ "(1)\n}", files)
            .shouldReport(DiagnosticCode.AmbiguousName, At(call, 1));
    }
    auto h = analyzed("import a\nimport b\ndef main(): Unit {\n    h(1)\n}", files);
    h.shouldHaveNoDiagnostics();
    h.shouldCall(At("h", 1), At("h", 1, "a"));
}

@("a conformance chooses among imported modules by fit as a call does")
unittest
{
    auto files = [
        "down.ag": "module down\ntype Down(n: Int)\ndef next(d: Down): (Int, Down)? => None",
        "gen.ag": "module gen\ndef next<T>(x: T?): (Int, T?)? => None",
    ];
    analyzed("import down\nimport gen\nconform Down: Range<Int>\ndef main(): Unit {\n    for x in Down(3) { print(x) }\n}", files)
        .shouldHaveNoDiagnostics();
}

@("this module's functions come first, unless an imported one takes an argument as it is that they promote")
unittest
{
    auto files = ["a.ag": libraries["a.ag"] ~ "\ndef tied(x: Int?): Unit => ()\ndef wide<T>(x: T): Unit => ()\ndef bare<T>(x: T): Unit => ()\ndef boxed<T>(xs: [T]): Unit => ()"
        ~ "\ndef mixed(x: Int, y: Int?): Unit => ()", "b.ag": "module b"];
    auto a = analyzed("import a\nimport b\ndef only(x: String): Unit => ()\ndef shared(x: Int?): Unit => ()\n"
        ~ "def tied<T>(x: T?): Unit => ()\ndef wide(x: Int): Unit => ()\ndef mixed(x: Int?, y: Int): Unit => ()\n"
        ~ "def bare(x: Int?): Unit => ()\ndef boxed(xs: [Int]?): Unit => ()\n"
        ~ "def main(): Unit {\n    val n = 1\n    val o: Int? = n\n"
        ~ "    only(\"a\")\n    only(1)\n    shared(1)\n    shared(n)\n    n.shared()\n    shared(o)\n"
        ~ "    tied(o)\n    wide(n)\n    mixed(n, n)\n    bare(n)\n    boxed([n])\n}", files);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("only", 2), At("only", 1));
    a.shouldCall(At("only", 3), At("only", 1, "a"));
    // `a.shared(Int)` takes an `Int` as it is, and this module's `shared(Int?)` promotes it.
    a.shouldCall(At("shared", 2), At("shared", 1, "a"));
    a.shouldCall(At("shared", 3), At("shared", 1, "a"));
    a.shouldCall(At("shared", 4), At("shared", 1, "a"));
    a.shouldCall(At("shared", 5), At("shared", 1));
    // Fitting alike, this module's is called, though the imported one is the more specific.
    a.shouldCall(At("tied", 2), At("tied", 1));
    a.shouldCall(At("wide", 2), At("wide", 1));
    // Promoting one that this module's takes as it is, it isn't nearer.
    a.shouldCall(At("mixed", 2), At("mixed", 1));
    // A parameter that's only a type parameter takes anything, so it's never the nearer one.
    a.shouldCall(At("bare", 2), At("bare", 1));
    a.shouldCall(At("boxed", 2), At("boxed", 1, "a"));
}

@("a function two imports lead to is one of those that fit, so a lambda's result still becomes what it takes")
unittest
{
    auto files = ["a.ag": "module a\ndef wide(xs: [UInt8]): Unit => ()", "b.ag": "module b\nforward import a",
        "c.ag": "module c\ndef wide(xs: [Int]): Unit => ()"];
    enum rest = "def wide(x: String): Unit => ()\ndef wide(x: Bool): Unit => ()\n"
        ~ "def one<T, U>(x: T, f: (T) -> U): [U] => [f(x)]\ndef main(): Unit {\n    wide(one(1, x => 1))\n}";
    auto a = analyzed("import a\nimport b\n" ~ rest, files);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("wide", 3), At("wide", 1, "a"));
    auto two = analyzed("import a\nimport b\nimport c\n" ~ rest, files);
    two.shouldHaveNoDiagnostics();
    two.shouldCall(At("wide", 3), At("wide", 1, "c"));
}

@("a function over a sum leaves a member's own imported function to a call with the member")
unittest
{
    auto files = ["store.ag": "module store\ntype Store(items: [Int])\ndef size(s: Store): Int => 1\n"
        ~ "def opIndex(s: Store, key: String): Int => 2"];
    auto a = analyzed("import store\ntype Value = :Int | :Store\n"
        ~ "def size(v: Value): Int => match v {\n    s: Store => size(s)\n    _ => 0\n}\n"
        ~ "def opIndex(v: Value, key: String): Int => match v {\n    s: Store => s[key]\n    _ => 0\n}\n"
        ~ "def main(): Unit {\n    val v: Value = Store([])\n    print(size(v))\n    print(v[\"a\"])\n}", files);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("size", 2), At("size", 1, "store"));
    a.shouldCall(At("size", 3), At("size", 1));
}

@("this module's function of a name can call the prelude's")
unittest
{
    // The prelude's `show<T>` fits a `Point` too, as the real prelude's `print<T>` does.
    auto prelude = ["kit/base.ag": "module kit.base\nforward import console",
        "console.ag": "module console\ndef show<T>(value: T): Unit => ()"];
    auto a = analyzed("type Point(x: Int, y: Int)\ndef show(p: Point): Unit => show(\"({p.x}, {p.y})\")\n"
        ~ "def main(): Unit => show(Point(1, 2))", prelude, Target.host, false, "kit.base");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("show", 2), At("show", 1, "console"));
    a.shouldCall(At("show", 3), At("show", 1));
}

@("a private overload isn't visible from another module")
unittest
{
    auto files = ["lib.ag": "module lib\nprivate def f(x: Int): Unit => ()\ndef f(x: String): Unit => ()"];
    analyzed("import lib\ndef main(): Unit {\n    lib.f(\"a\")\n    f(\"a\")\n}", files).shouldHaveNoDiagnostics();
    analyzed("import lib\ndef main(): Unit {\n    f(1)\n}", files).shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

// Method calls

@("x.f() chooses among overloads by the receiver's type")
unittest
{
    auto a = analyzedWith(shows, "    val i = 1\n    val r = i.show()\n    val s = \"a\".show()");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("show", 4), At("show", 1));
    a.shouldCall(At("show", 5), At("show", 2));
}

@("a literal receiver adapts to the overload it fits")
unittest
{
    auto a = analyzedWith("def f(x: UInt8): Unit => ()\ndef f(x: String): Unit => ()", "    (200).f()");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("f", 3), At("f", 1));
    a.shouldHaveType("200", "UInt8");
}

@("x.f() finds imported overloads as a plain name does")
unittest
{
    auto a = analyzed("import a\nimport b\ndef main(): Unit {\n    val r = true.shared()\n}", libraries);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("shared", 1), At("shared", 2, "b"));
}

// Function values

@("an overloaded function used as a value is chosen by its expected type")
unittest
{
    auto a = analyzedWith(shows ~ "\ndef call(f: (Bool) -> Unit): Unit => f(true)",
        "    val f: (String) -> Unit = show\n    val r = call(show)");
    a.shouldHaveNoDiagnostics();
    a.shouldResolve(At("show", 4), At("show", 2));
    a.shouldResolve(At("show", 5), At("show", 3));
}

@("an overloaded function used as a value needs a type to choose by")
unittest
{
    analyzedWith(shows, "    val f = show").shouldReport(DiagnosticCode.AmbiguousOverload, At("show", 4));
    analyzedWith(shows, "    val f: (Float) -> Unit = show").shouldReport(DiagnosticCode.NoMatchingOverload, At("show", 4));
}

@("an overloaded function passed to an overloaded function chooses by the parameter's arity")
unittest
{
    auto a = analyzedWith(shows ~ "\ndef call(f: (Int) -> Unit): Unit => f(1)\ndef call(f: () -> Unit): Unit => f()",
        "    val r = call(show)");
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("call", 3), At("call", 1));
    a.shouldResolve(At("show", 4), At("show", 1));
}

@("review: injection binds nothing during choice either, so a generic sum parameter doesn't fit a member")
unittest
{
    enum decls = "type Box<T>(value: T)\ntype W<T> = :Box<T> | :String\n"
        ~ "def g<T>(w: W<T>): Int => 1\ndef g(b: Box<Int>?): String => \"s\"";
    // `Box<Int>` against `W<T>` binds nothing, so the generic doesn't fit a value of it.
    auto a = analyzedWith(decls, "    val b = Box(1)\n    val r = g(b)");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("g(b)", "String");
    // Written out, it's made what each asks for, and neither is narrower.
    analyzedWith(decls, "    val r = g(Box(1))").shouldReport(DiagnosticCode.AmbiguousOverload, At("g", 3));
}

// Nested defs

@("nested defs of one name are overloads when their parameter types differ")
unittest
{
    auto a = analyzedWith("", "    def f(x: Int): Int => x\n    def f(x: String): String => x\n    def f(x: Int, y: Int): Int => x + y\n"
        ~ "    val a = f(1)\n    val b = f(\"s\")\n    val c = f(1, 2)");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("f(1)", "Int");
    a.shouldHaveType("f(\"s\")", "String");
}

@("two nested defs of one name can't take the same parameter types, and a def can't join a val")
unittest
{
    analyzedWith("", "    def f(x: Int): Int => x\n    def f(y: Int): String => \"a\"").shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzedWith("", "    val f = 1\n    def f(y: Int): Int => y").shouldReport(DiagnosticCode.DuplicateDeclaration, At("f", 2));
}

@("a call that ties only with an overload reported as a duplicate reports just the duplicate, even from the duplicate's own body")
unittest
{
    // The duplicate is reported on entering the block, before the body of either def is checked.
    analyzedWith("", "    def f(x: Int): String => \"a\"\n    def f(y: Int): String => f(1)\n    print(f(2))")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzedWith("def f(x: Int): String => \"a\"\ndef f(y: Int): String => f(1)", "    print(f(2))")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    // Parameter types that name the enclosing function's type parameter are compared too.
    analyzedWith("def g<T>(x: T): Int {\n    def h(a: T): Int => 1\n    def h(b: T): Int => 2\n    h(x)\n}", "    print(g(1))")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("h", 2));
    analyzedWith("def g<T>(x: T): Int {\n    def h(a: T): Int => 1\n    def h(b: [T]): Int => 2\n    h(x)\n}", "    print(g(1))")
        .shouldHaveNoDiagnostics();
}

@("an overloaded name used as a value that matches only an overload and its reported duplicate reports just the duplicate")
unittest
{
    analyzedWith("", "    def f(x: Int): Int => 1
    def f(y: Int): Int => 2
    val g: (Int) -> Int = f
    print(g(1))")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzedWith("def f(x: Int): Int => 1
def f(y: Int): Int => 2", "    val g: (Int) -> Int = f
    print(g(1))")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
}

@("a conformance that finds only a function and its reported duplicate reports just the duplicate")
unittest
{
    analyzedWith("interface A { def a(x: Self): Int }\ndef a(x: Int): Int => 1\ndef a(y: Int): Int => 2\nconform Int: A\n"
        ~ "def use<T: A>(x: T): Int => a(x)", "    print(use(1))")
        .shouldReport(DiagnosticCode.DuplicateOverload, At("a", 3));
}

@("a nested def of a name an enclosing block has already declared is shadowing, not an overload")
unittest
{
    analyzedWith("", "    def f(x: Int): Int => x\n    {\n        def f(x: String): String => x\n    }")
        .shouldReport(DiagnosticCode.ShadowedDeclaration, At("f", 2));
}

@("a call of nested overloads that fits none is reported, and a literal adapts to the one it can")
unittest
{
    analyzedWith("", "    def f(x: Int): Int => x\n    def f(x: String): String => x\n    val a = f(true)")
        .shouldReport(DiagnosticCode.NoMatchingOverload, At("f", 3));
    analyzedWith("", "    def f(x: UInt8): Int => 1\n    def f(x: Bool): Int => 2\n    val a = f(1)").shouldHaveNoDiagnostics();
}

@("nested overloads see themselves and what's before them, and the later ones aren't there yet")
unittest
{
    analyzedWith("", "    def f(x: Int): Int => x\n    def f(x: String): Int => f(1)\n    val a = f(\"s\")").shouldHaveNoDiagnostics();
    analyzedWith("", "    def f(x: Int): Int => f(\"s\")\n    def f(x: String): Int => 1")
        .shouldReport(DiagnosticCode.TypeMismatch, At("\"s\"", 1));
}

@("an overloaded nested def used as a value is chosen by its expected type")
unittest
{
    analyzedWith("", "    def f(x: Int): Int => x\n    def f(x: String): String => x\n    val g: (String) -> String = f")
        .shouldHaveNoDiagnostics();
    analyzedWith("", "    def f(x: Int): Int => x\n    def f(x: String): String => x\n    val g = f")
        .shouldReport(DiagnosticCode.AmbiguousOverload, At("f", 3));
    analyzedWith("", "    def f(x: Int): Int => x\n    def f(x: String): String => x\n    val g: (Bool) -> Bool = f")
        .shouldReport(DiagnosticCode.NoMatchingOverload, At("f", 3));
}

// A marked first argument that no function changing it fits

@("x&.f(args) with no function that changes x fitting is x = x.f(args), a Unit, and f(&x, args) needs one")
unittest
{
    enum decls = "type C(n: Int)\ndef add(c: C, k: Int): C => C(c.n + k)\ndef add(c: C, k: String): C => c\n"
        ~ "def add(mutable c: C, k: Bool): Int => 1";
    auto a = analyzedWith(decls, "mutable val c = C(1)\nval p = c&.add(2)\nval q = add(&c, true)\nval r = c&.add(true)");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("c&.add(2)", "Unit");
    a.shouldHaveType("add(&c, true)", "Int");
    a.shouldHaveType("c&.add(true)", "Int");
    // Written out, `&` on the first argument needs a `mutable` parameter, as on any other.
    auto b = analyzedWith(decls, "mutable val c = C(1)\nval q = add(&c, \"a\")");
    b.shouldReport(DiagnosticCode.NoMatchingOverload, At("add(&c", 1));
    assert(b.collector.diagnostics[0].message.canFind("argument 1 is marked `&`, and its parameter isn't `mutable`"),
        b.collector.diagnostics[0].message);
    // The receiver is passed as any argument is, so it can be promoted.
    analyzedWith("def wrap(x: Int?): Int => 1", "mutable val n = 1\nn&.wrap()").shouldHaveNoDiagnostics();
    // What's expected is the place's type, which decides a generic result.
    analyzedWith("def keep<T>(xs: [T]): [T] => xs", "mutable val xs: [Int8] = []\nxs&.keep()").shouldHaveNoDiagnostics();
}

@("x = x.f(args) has to type-check as the assignment would, and the error names it")
unittest
{
    enum decls = "def count(xs: [Int]): Int => length(xs)";
    auto a = analyzedWith(decls, "mutable val xs = [1]\nxs&.count()");
    a.shouldReport(DiagnosticCode.TypeMismatch, At("xs&.count()", 1));
    assert(a.collector.diagnostics[0].message.canFind("`xs = xs.count(...)`"), a.collector.diagnostics[0].message);
    analyzedWith(decls, "val xs = [1]\nxs&.count()").shouldReport(DiagnosticCode.AssignToImmutable, At("xs&", 1));
    analyzedWith(decls, "[1]&.count()").shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("[1]", 1));
    analyzedWith(decls, "mutable val xs = [1]\nval f = () => xs&.count()").shouldReport(DiagnosticCode.CapturedMutable, At("xs&", 1));
}

@("an argument of x = x.f(args) can't write x's local, which is read before it")
unittest
{
    enum decls = "type C(n: Int, m: Int)\ndef with2(c: C, k: Int): C => c\ndef take(mutable c: C): Int => 1\n"
        ~ "def both(c: C, mutable d: Int): C => c";
    analyzedWith(decls, "mutable val c = C(1, 2)\nc&.with2(take(&c))").shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("c))", 1));
    analyzedWith(decls, "mutable val c = C(1, 2)\nc&.both(&c.m)").shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("c.m)", 1));
    analyzedWith(decls, "mutable val c = C(1, 2)\nmutable val d = 1\nc&.both(&d)\nc&.with2(c.n)").shouldHaveNoDiagnostics();
}

@("an unused value of the type of the first argument's place says how to change it")
unittest
{
    enum decls = "type C(n: Int)\ndef add(c: C, k: Int): C => C(c.n + k)";
    auto a = analyzedWith(decls, "mutable val c = C(1)\nc.add(2)\nadd(c, 3)");
    assert(a.collector.diagnostics.length == 2 && a.collector.diagnostics.all!(d => d.code == DiagnosticCode.UnusedValue));
    assert(a.collector.diagnostics[0].message.canFind("write `c&.add(...)`"), a.collector.diagnostics[0].message);
    // A call written out is suggested as the method call, which is what falls back.
    assert(a.collector.diagnostics[1].message.canFind("write `c&.add(...)`"), a.collector.diagnostics[1].message);
    // Not for a place that can't be changed, or a value of another type.
    auto b = analyzedWith(decls ~ "\ndef n(c: C): Int => c.n", "val c = C(1)\nc.add(2)\nmutable val d = C(1)\nd.n()");
    assert(b.collector.diagnostics.length == 2 && !b.collector.diagnostics[0].message.canFind("write")
        && !b.collector.diagnostics[1].message.canFind("write"));
    // Nor for a nested `def`, which a method call doesn't find.
    auto c = analyzedWith("type C(n: Int)", "mutable val c = C(1)\ndef add(d: C, k: Int): C => d\nadd(c, 3)");
    c.shouldReport(DiagnosticCode.UnusedValue, At("add(c, 3)", 1));
    assert(!c.collector.diagnostics[0].message.canFind("write"), c.collector.diagnostics[0].message);
}

@("a receiver that doesn't fit in x = x.f(args) is reported once, not again as the assignment's type")
unittest
{
    import std.algorithm : map;
    import std.array : join;

    // `inc` takes an `Int`, which an `Int8` isn't: that's the error, and `small = small.inc()`
    // isn't checked as an assignment on top of it.
    auto a = analyzedWith("def inc(x: Int): Int => x + 1", "mutable val small: Int8 = 3\nsmall&.inc()");
    assert(a.collector.diagnostics.length == 1, a.collector.diagnostics.map!(d => d.message).join("\n"));
}

@("the unused-value hint isn't given when x&.f(args) would reach a function that changes x and gives a value")
unittest
{
    // `c&.step()` is the second `step`, whose `C` would be just as unused, so suggesting it is wrong.
    enum decls = "type C(n: Int)\ndef step(c: C): C => C(c.n + 1)\ndef step(mutable c: C): C { val old = c\n c = C(c.n + 1)\n old }";
    auto a = analyzedWith(decls, "mutable val c = C(1)\nc.step()");
    a.shouldReport(DiagnosticCode.UnusedValue, At("c.step()", 1));
    assert(!a.collector.diagnostics[0].message.canFind("write"), a.collector.diagnostics[0].message);
}

@("the unused-value hint is given when x&.f(args) would reach a function changing x that gives (), and not after a missing mark")
unittest
{
    // `c&.step()` reaches the second `step`, which gives nothing, so the hint holds.
    enum decls = "type C(n: Int)\ndef step(c: C): C => C(c.n + 1)\ndef step(mutable c: C): Unit { c = C(c.n + 1) }";
    auto a = analyzedWith(decls, "mutable val c = C(1)\nc.step()\nstep(c)");
    assert(a.collector.diagnostics.length == 2, a.collector.diagnostics[0].message);
    // With no other arguments, the hint writes none.
    assert(a.collector.diagnostics[0].message.canFind("write `c&.step()`"), a.collector.diagnostics[0].message);
    assert(a.collector.diagnostics[1].message.canFind("write `c&.step()`"), a.collector.diagnostics[1].message);
    // `mp(&xs)` would still leave its `[Int]` unused.
    auto b = analyzedWith("def mp(mutable xs: [Int]): [Int] => xs", "mutable val xs = [1]\nmp(xs)");
    assert(b.collector.diagnostics.length == 2 && b.collector.diagnostics[0].code == DiagnosticCode.MutabilityMismatch);
    assert(b.collector.diagnostics.all!(d => !d.message.canFind("write `")), b.collector.diagnostics[$ - 1].message);
}

@("x&.f(args) on a val says it can't be assigned f's result, since f doesn't change it")
unittest
{
    auto a = analyzedWith("def inc(x: Int): Int => x + 1", "val n = 1\nn&.inc()");
    a.shouldReport(DiagnosticCode.AssignToImmutable, At("n&", 1));
    assert(a.collector.diagnostics[0].message.canFind("cannot be assigned `inc`'s result"), a.collector.diagnostics[0].message);
}

@("the unused-value hint isn't given when an argument writes the place, which the suggested call is rejected for")
unittest
{
    import std.algorithm : any;

    enum decls = "def add(n: Int, k: Int): Int => n + k\ndef bumpI(mutable n: Int): Int { n = n + 1\n n }";
    auto a = analyzedWith(decls, "mutable val n = 1\nn.add(1, n&.bumpI())\nadd(n, n&.bumpI())");
    assert(a.collector.diagnostics.any!(d => d.code == DiagnosticCode.UnusedValue));
    assert(a.collector.diagnostics.all!(d => !d.message.canFind("write `")), a.collector.diagnostics[$ - 1].message);
    // Without the write, the hint is given.
    auto b = analyzedWith(decls, "mutable val n = 1\nn.add(1)");
    assert(b.collector.diagnostics.length == 1 && b.collector.diagnostics[0].message.canFind("write `n&.add(...)`"),
        b.collector.diagnostics[0].message);
}
