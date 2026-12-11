/// Tests of expressions with no type of their own: what they take from where they go, in
/// inference, overload choice and method calls (docs/language/types.md, "A type of its own").
module silver.sema.untyped_tests;

version (unittest):

import std.algorithm : canFind, count;
import std.array : replace, replicate;
import std.conv : to;
import silver.sema.cputime : CpuTimer;
import std.format : format;

import fluent.asserts;

import silver.ast : DiagnosticCode;
import silver.sema.check_tests : shouldDeclareType, shouldHaveType;
import silver.sema.resolution_tests;

private enum declarations = `
type Box<T>(items: [T])
type Other(n: Int)
def id<T>(x: T): T => x
def opt<T>(x: T, y: T?): T? => y
def none<T>(): T? => None
def same<T>(a: T, b: T): T => a
def two<T>(a: T, b: T): [T] => [a, b]
def mp<T, U>(xs: [T], f: (T) -> U): [U] => []
def dbl(x: Int): Int => x * 2
def dbl(x: Float): Float => x * 2.0
`;

/// `body` in `main`, after the declarations above and `more`.
private Analyzed analyzedUntyped(string body, string more = "")
{
    return analyzed(declarations ~ more ~ "def main(): Unit {\n" ~ body ~ "\n}");
}

@("the expected type reaches a literal through nested generic calls, and each call is an instance of it")
unittest
{
    auto a = analyzedUntyped(`    val v: UInt8 = id(id(1))
    val w: [UInt8]? = id(id([7, 8]))`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("1", "UInt8");
    a.shouldHaveType("id(1)", "UInt8");
    a.shouldHaveType("7", "UInt8");
    // The least type that does: the array, which is promoted where it lands.
    a.shouldHaveType("id([7, 8])", "[UInt8]");
}

@("with nothing expected a generic call of literals binds what they are by themselves")
unittest
{
    auto a = analyzedUntyped(`    val one = id(id(1))
    val maybe = opt(1, None)
    val pair = two(opt(1, None), 2)
    val mapped = mp([1], x => x + 1)`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("one", 1), "Int");
    a.shouldDeclareType(At("maybe", 1), "Int?");
    a.shouldDeclareType(At("pair", 1), "[Int?]");
    a.shouldDeclareType(At("mapped", 1), "[Int]");
}

@("what an argument with a type of its own gives comes before what one without would be, whichever is written first")
unittest
{
    auto a = analyzedUntyped(`    val small: UInt8 = 3
    val n = 5
    val first = same(id(1), small)
    val array = same([1, 2], [small])
    val block = same({ 1 }, small)
    val branch = same(if n > 1 => 1 else 2, small)
    val both = two(opt(n, None), n)`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("first", 1), "UInt8");
    a.shouldDeclareType(At("array", 1), "[UInt8]");
    a.shouldDeclareType(At("block", 1), "UInt8");
    a.shouldDeclareType(At("branch", 1), "UInt8");
    a.shouldDeclareType(At("both", 1), "[Int?]");
}

@("arguments share the least type each accepts, in whatever order they're written")
unittest
{
    auto a = analyzedUntyped(`    val n = 5
    val f = 2.5
    val small: UInt8 = 3
    val after = same(Some(2), 1)
    val before = same(1, Some(2))
    val wrapped = two(opt(1, None), 2)
    val unwrapped = two(2, opt(1, None))
    val value = two(opt(1, None), n)
    val valueFirst = two(n, opt(1, None))
    val some = same(Some(1), n)
    val none = two(n, None)
    val noneFirst = two(None, n)
    val optional = two(n, Some(n))
    val optionalFirst = two(Some(n), n)
    val floats = two(1, 2.5)
    val floatsFirst = two(2.5, 1)
    val smalls = two(1, small)
    val asked: [Int?] = two(n, n)
    val literals: [UInt8] = two(1, 2)`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("after", 1), "Int?");
    a.shouldDeclareType(At("before", 1), "Int?");
    a.shouldDeclareType(At("wrapped", 1), "[Int?]");
    a.shouldDeclareType(At("unwrapped", 1), "[Int?]");
    a.shouldDeclareType(At("value", 1), "[Int?]");
    a.shouldDeclareType(At("valueFirst", 1), "[Int?]");
    a.shouldDeclareType(At("some", 1), "Int?");
    a.shouldDeclareType(At("none", 2), "[Int?]");
    a.shouldDeclareType(At("noneFirst", 1), "[Int?]");
    a.shouldDeclareType(At("optional", 1), "[Int?]");
    a.shouldDeclareType(At("optionalFirst", 1), "[Int?]");
    a.shouldDeclareType(At("floats", 1), "[Float]");
    a.shouldDeclareType(At("floatsFirst", 1), "[Float]");
    a.shouldDeclareType(At("smalls", 1), "[UInt8]");
    a.shouldHaveType("two(n, n)", "[Int?]");

    analyzedUntyped("    val n = 5\n    val f = 2.5\n    val r = two(n, f)").shouldReport(DiagnosticCode.TypeMismatch, At("two", 2));
    analyzedUntyped("    val n = 5\n    val r = two(n, 2.5)").shouldReport(DiagnosticCode.TypeMismatch, At("2.5", 1));
    analyzedUntyped("    val r = two(\"a\", 2.0)").shouldReport(DiagnosticCode.TypeMismatch, At("2.0", 2));
}

@("an argument that can't be typed at its turn is tried again after the ones that follow it")
unittest
{
    auto a = analyzedUntyped(`    val boxes = two(Box([]), Box([1]))
    val tuples = two((1, []), (2, [3]))
    val nested = two([[]], [[1]])`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("boxes", 1), "[Box<Int>]");
    a.shouldDeclareType(At("tuples", 1), "[(Int, [Int])]");
    a.shouldDeclareType(At("nested", 1), "[[[Int]]]");
}

@("a bare Error takes its error union from where it goes, and never makes a type argument of its own")
unittest
{
    auto a = analyzedUntyped(`    val t: Int ! String = Ok(1)
    val direct: Int ! String = id(Error("a"))
    val twice: Int ! String = id(id(Error("b")))
    val beside = same(Error("c"), t)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType(`id(Error("a"))`, "Int ! String");
    a.shouldHaveType(`id(Error("b"))`, "Int ! String");
    a.shouldDeclareType(At("beside", 1), "Int ! String");
    analyzedUntyped(`    val e = id(Error("x"))`).shouldReport(DiagnosticCode.UntypedErrorUnion, At("Error", 1));
}

@("an expression with nothing to make it anything is reported where it needs a type, however it's wrapped")
unittest
{
    analyzedUntyped("    val v = id(id(None))").shouldReport(DiagnosticCode.UntypedNone, At("None", 2));
    analyzedUntyped("    val v = id(id([]))").shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 2));
    analyzedUntyped("    val v = id(Box([]))").shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 2));
    analyzedUntyped("    val v = id((1, None))").shouldReport(DiagnosticCode.UntypedNone, At("None", 2));
    analyzedUntyped("    val v = id(none())").shouldReport(DiagnosticCode.CannotInferTypeArgument, At("none", 2));
    analyzedUntyped("    val v = same(none(), none())").collector.diagnostics.length.shouldEqual(2);
}

@("a generic or overloaded function's name needs the whole function type, and is reported once")
unittest
{
    analyzedUntyped("    val v = mp([1], id)").shouldReport(DiagnosticCode.CannotInferTypeArgument, At("id", 2));
    analyzedUntyped("    val v = mp([1], dbl)").shouldReport(DiagnosticCode.AmbiguousOverload, At("dbl", 3));
    auto a = analyzedUntyped(`    val f: (Int) -> Int = id(dbl)
    val g: (Float) -> Float = id(id(dbl))
    val h = same(dbl, f)`);
    a.shouldHaveNoDiagnostics();
    a.shouldResolve(At("dbl", 3), At("dbl", 1));
    a.shouldResolve(At("dbl", 4), At("dbl", 2));
    a.shouldResolve(At("dbl", 5), At("dbl", 1));
}

@("overload choice tries an argument with no type of its own by the check each function would give it")
unittest
{
    enum overloads = `def ov(x: UInt8): String => "u8"
def ov(o: Other): String => "other"
def ob(b: Box<Int>): String => "box"
def ob(o: Other): String => "other"
def h(xs: [Int]): String => "array"
def h(xs: [Int]?): String => "option"
def lists(xs: [Int]): String => "ints"
def lists(s: String): String => "string"
def show(x: Float): String => "float"
def show(x: String): String => "string"
`;
    auto a = analyzedUntyped(`    val c = true
    val r1 = ov(id(1))
    val r2 = ov(if c => 1 else 2)
    val r3 = ob(Box([]))
    val r4 = h([])
    val r5 = lists(mp([1], x => x + 1))
    val r6 = show(dbl(1.0))`, overloads);
    a.shouldHaveNoDiagnostics();
    a.shouldCall(At("ov", 3), At("ov", 1));
    a.shouldHaveType("id(1)", "UInt8");
    a.shouldCall(At("ov", 4), At("ov", 1));
    a.shouldCall(At("ob", 3), At("ob", 1));
    a.shouldCall(At("h", 3), At("h", 1));
    a.shouldCall(At("lists", 3), At("lists", 1));
    a.shouldCall(At("show", 3), At("show", 1));

    // An inner call of an overloaded function is chosen by its own arguments, whatever it's passed to.
    analyzedUntyped("    val r = show(dbl(1))", overloads).shouldReport(DiagnosticCode.NoMatchingOverload, At("show", 3));
    // A lambda's body isn't looked at to choose, so what's wrong in it is reported once, by the check.
    analyzedUntyped(`    val r = lists(mp([1], x => x + "a"))`, overloads).collector.diagnostics.length.shouldEqual(1);
}

@("a receiver with no type of its own is a first argument, unless what it is by itself has the field")
unittest
{
    enum methods = `def m8(d: [String: Int8]): Int => 1
def u(x: UInt8): Int => 2
def ob(b: Box<Int>): Int => 3
def k(x: Int?): Int => 4
def ap(f: (Int) -> Int, x: Int): Int => f(x)
def from(r: Interval<Int>): String => "a function"
def bytes(xs: [UInt8]): Int => 5
`;
    auto a = analyzedUntyped(`    val c = true
    val r1 = ["a": 77].m8()
    val r2 = (if c => 55 else 66).u()
    val r3 = Box([]).ob()
    val r4 = none().k()
    val r5 = dbl.ap(4)
    val r6 = id(1).u()
    val r7 = [56, 57].bytes()`, methods);
    a.shouldHaveNoDiagnostics();
    // What the receiver was by itself, an `[Int]` with no field `bytes`, is taken back.
    a.shouldHaveType("56", "UInt8");
    a.shouldHaveType("[56, 57]", "[UInt8]");
    a.shouldHaveType("55", "UInt8");
    a.shouldHaveType("id(1)", "UInt8");

    // An `Interval` has a field `from`, so that's what a range literal's `.from` is.
    analyzedUntyped("    val r = (1..5).from()", methods).shouldReport(DiagnosticCode.NotCallable, At("1..5", 1));
    // And a field of what a call is by itself.
    auto b = analyzedUntyped("    val held = id(Box([1])).items", methods);
    b.shouldHaveNoDiagnostics();
    b.shouldDeclareType(At("held", 1), "[Int]");
}

@("with nothing expected, the parts of an array, if or match that have a type decide what the literals are")
unittest
{
    auto a = analyzedUntyped(`    val small: UInt8 = 3
    val c = true
    val branch = if c => 1 else small
    val elements = [1, small, 2]
    val optional = [small, None]
    val entries = ["a": small, "b": 4]
    val arm = match c {
        true => 5
        false => small
    }`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("branch", 1), "UInt8");
    a.shouldDeclareType(At("elements", 1), "[UInt8]");
    a.shouldDeclareType(At("optional", 1), "[UInt8?]");
    a.shouldDeclareType(At("entries", 1), "[String: UInt8]");
    a.shouldDeclareType(At("arm", 1), "UInt8");
    // A float literal isn't an integer, so it's joined as before, and that's the error.
    analyzedUntyped(`    val small: UInt8 = 3
    val elements = [small, 1.5]`).collector.diagnostics.length.shouldEqual(1);
}

@("a function whose result is worked out from its body is checked once when a trial reaches it first")
unittest
{
    auto a = analyzed(`import ranges
def ov(x: [Int]): String => "ints"
def ov(x: String): String => "string"
def pick<T>(a: T, b: T): T => a
def main(): Unit {
    val r = ov(pick([], later().array()))
}
def later(): Range<Int> {
    val wrong: Int = "s"
    [1, 2].iterate()
}`, rangeFiles());
    a.shouldReport(DiagnosticCode.TypeMismatch, At(`"s"`, 1));
}

@("checking stays linear in how deep calls with no type of their own nest")
unittest
{
    enum depth = 200;
    string nested(string open, string innermost, string close)
    {
        return open.replicate(depth) ~ innermost ~ close.replicate(depth);
    }
    auto timer = CpuTimer.started();
    auto a = analyzed(format(`import ranges
def q<T>(x: T, y: T?): T? => y
def id<T>(x: T): T => x
def ov(x: UInt8): String => "u8"
def ov(x: String): String => "string"
type Tree<K, V>(keys: [K], values: [V])
def empty<K, V>(): Tree<K, V> => Tree([], [])
def insert<K, V>(t: Tree<K, V>, k: K, v: V): Tree<K, V> => t
def main(): Unit {
    val alone = %s
    val t: Tree<String, Int> = %s
    val chosen = ov(%s)
    val chain = [1, 2]%s.array()
}`, nested("q(", "1", ", None)"), nested("insert(", "empty()", `, "a", 1)`), nested("id(", "1", ")"),
        ".map(x => x + 1).filter(x => x > 1)".replicate(depth / 2)), rangeFiles());
    a.shouldHaveNoDiagnostics();
    // Three times the work at each level, as a trial per level was, wouldn't finish at this depth.
    assert(timer.peek.total!"seconds" < 20, format("took %s", timer.peek));
}

@("the steps a literal takes count through a generic call, so wrapping an argument doesn't change the function chosen")
unittest
{
    auto a = analyzedUntyped(`    val bare = wide(1)
    val wrapped = wide(id(1))
    val twice = wide(id(id(1)))
    val array = wide(id([1]))
    val pair = wide(two(1, 2))`, `def wide(x: Int): Int => 0
def wide(x: UInt8): String => ""
def wide(x: [Int]): Int => 0
def wide(x: [UInt8]): String => ""
`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("bare", 1), "Int");
    a.shouldDeclareType(At("wrapped", 1), "Int");
    a.shouldDeclareType(At("twice", 1), "Int");
    a.shouldDeclareType(At("array", 1), "Int");
    a.shouldDeclareType(At("pair", 1), "Int");
}

@("checking stays linear in how deep blocks nest in an arm that is tried against the other arm's type")
unittest
{
    enum depth = 19;
    string value = "None";
    foreach (i; 0 .. depth) value = format("{ val q%s = if c => small else %s\n None }", i, value);
    auto timer = CpuTimer.started();
    auto a = analyzed(format(`def main(): Unit {
    val c = true
    val small: UInt8 = 3
    val r = if c => small else %s
}`, value));
    a.shouldHaveNoDiagnostics();
    // Twice the work at each level, as a failed try and then typing it again is, takes minutes at this depth.
    assert(timer.peek.total!"seconds" < 5, format("took %s", timer.peek));
}

@("checking stays linear in how deep blocks nest in an argument that is tried against several functions")
unittest
{
    enum depth = 11;
    string value = "[1]";
    foreach (i; 0 .. depth) value = format("{ val q%s = ov(%s)\n [1] }", i, value);
    auto timer = CpuTimer.started();
    auto a = analyzed(format(`def ov(xs: [Int]): String => "ints"
def ov(s: String): String => "string"
def main(): Unit {
    val r = ov(%s)
}`, value));
    a.shouldHaveNoDiagnostics();
    // A trial for each function and then the check, at each level, takes minutes at this depth.
    assert(timer.peek.total!"seconds" < 5, format("took %s", timer.peek));
}

@("checking stays linear in how deep lambdas that are typed alone and then against a type nest in each other's statements")
unittest
{
    enum depth = 18;
    string value = `"z"`;
    foreach (i; 0 .. depth) value = format("((x%s: Int) => { val q%s = %s\n 2 }).call8()", i, i, value);
    auto timer = CpuTimer.started();
    auto a = analyzed(format(`def call8(f: (Int) -> UInt8): String => "c"
def main(): Unit {
    val r = %s
}`, value));
    a.shouldHaveNoDiagnostics();
    // Statements with no return in them typed for each typing of the lambda take minutes at this depth.
    assert(timer.peek.total!"seconds" < 5, format("took %s", timer.peek));
}

private enum shared_ = `type W = :Int | :String
def first<T>(xs: [T]): T? => None
def ap<T>(x: T, f: (T) -> T): T => f(x)
def pick<T>(x: T, xs: [T]): [T] => xs
def setg<T>(mutable x: T, v: T): Unit {}
def smaller<T: Ord>(a: T, b: T): T => if a < b => a else b
def lookup(x: Int): Int? => None
def fold<T, A>(xs: [T], seed: A, f: (A, T) -> A): A => seed
def dlof<A, T>(xs: [T], seed: A, f: (A, T) -> A): A => seed
`;

@("what the expected type gives a type parameter comes after what values give, and is the least that every argument accepts")
unittest
{
    auto a = analyzedUntyped(`    val n = 5
    val ints = [1, 2]
    val passed: Int? = id(5)
    val applied: Int? = ap(1, y => y + 1)
    val outer: (Int?)? = id(None)
    val promoted: (Int?)? = first(ints)
    val injected: W = smaller(n, n)
    val literal: W = smaller(10, 9)
    val folded: Int? = fold(ints, 0, (acc: Int?, x) => lookup(x))
    val reordered: Int? = dlof(ints, 0, (acc: Int?, x) => lookup(x))
    val summed = fold(ints, 0, (acc, x) => acc + x)
    val failed: Int ! String = id(Error("x"))`, shared_);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("id(5)", "Int");
    a.shouldHaveType("ap(1, y => y + 1)", "Int");
    a.shouldHaveType("id(None)", "(Int?)?");
    a.shouldHaveType("first(ints)", "Int?");
    a.shouldHaveType("smaller(n, n)", "Int");
    a.shouldHaveType("smaller(10, 9)", "Int");
    // A lambda's written parameter type counts from the start.
    a.shouldHaveType("fold(ints, 0, (acc: Int?, x) => lookup(x))", "Int?");
    a.shouldHaveType("dlof(ints, 0, (acc: Int?, x) => lookup(x))", "Int?");
    a.shouldDeclareType(At("summed", 1), "Int");
    a.shouldHaveType(`id(Error("x"))`, "Int ! String");
    // Without it, the lambda refuses nothing: the expected type makes the accumulator an `Int`
    // before the lambda is looked at, and what it returns doesn't fit that.
    foreach (f; ["fold", "dlof"])
    {
        analyzedUntyped("    val ints = [1, 2]\n    val r: Int? = " ~ f ~ "(ints, 0, (acc, x) => lookup(x))", shared_)
            .shouldReport(DiagnosticCode.LambdaTypesStand, At("lookup(x)", 1));
    }
    // An accumulator a value with a type of its own gives is only fitted.
    analyzedUntyped("    val ints = [1, 2]\n    val n = 0\n    val r = fold(ints, n, (acc, x) => lookup(x))", shared_)
        .shouldReport(DiagnosticCode.TypeMismatch, At("lookup(x)", 1));
}

@("an expected type never refuses a call that fits by itself, however it's wrapped")
unittest
{
    foreach (expr; ["first(ints)", "id(n)", "same(n, n)", "opt(n, None)", "two(n, n)", "mp(ints, x => x + 1)"])
    {
        foreach (type; ["W", "Int?", "(Int?)?", "[Int]?", "Int ! String", "[Int]", "W?"])
        {
            enum start = "    val n = 5\n    val ints = [1, 2]\n";
            auto alone = analyzedUntyped(format("%s    val t = %s\n    val v: %s = t", start, expr, type), shared_);
            if (alone.collector.diagnostics.length > 0) continue;
            foreach (wrapped; [expr, "id(" ~ expr ~ ")", "id(id(" ~ expr ~ "))", "{ " ~ expr ~ " }", "(" ~ expr ~ ")"])
            {
                auto a = analyzedUntyped(format("%s    val v: %s = %s", start, type, wrapped), shared_);
                assert(a.collector.diagnostics.length == 0, format("val v: %s = %s: %s", type, wrapped,
                    a.collector.diagnostics[0].message));
            }
        }
    }
}

@("a literal in an array decides with a float literal beside it, and a float literal is never an integer")
unittest
{
    auto a = analyzedUntyped("    val halves = pick(1.5, [2])\n    val wholes = pick(11, [2.5])\n    val counts = pick(1, [2])", shared_);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("halves", 1), "[Float]");
    a.shouldDeclareType(At("wholes", 1), "[Float]");
    a.shouldDeclareType(At("counts", 1), "[Int]");
    analyzedUntyped("    val n = 5\n    val r = pick(1.5, [n])", shared_).shouldReport(DiagnosticCode.TypeMismatch, At("pick", 2));
}

@("a mutable argument never makes the type parameter an option")
unittest
{
    analyzedUntyped("    mutable val n = 2\n    setg(mutable n, None)", shared_)
        .shouldReport(DiagnosticCode.TypeMismatch, At("None", 4));
    analyzedUntyped("    mutable val n: Int? = Some(2)\n    setg(mutable n, None)\n    setg(mutable n, 3)", shared_)
        .shouldHaveNoDiagnostics();
}

@("an array or a lambda argument is asked what it accepts, not fitted by the type it has")
unittest
{
    auto a = analyzedUntyped(`    val n = 5
    val o: Int? = None
    val wrapped: [Int?] = id([n, n])
    val picked = pick(o, [n, n])
    val f: (Int) -> Int? = id((x: Int) => n)`, shared_);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("id([n, n])", "[Int?]");
    a.shouldDeclareType(At("picked", 1), "[Int?]");
    a.shouldHaveType("id((x: Int) => n)", "(Int) -> Int?");
}

@("the least candidate is the one without the option that was added, though an error union of it isn't one of the other")
unittest
{
    enum more = "type Oops(why: String)\ndef half(x: Int): Int ! Oops => if x % 2 == 0 => x / 2 else Error(Oops(\"odd\"))\n";
    auto a = analyzedUntyped("    val n = 3\n    val e = two(n, Error(Oops(\"x\")))\n    val f = two(Error(Oops(\"x\")), n)", more);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType(`two(n, Error(Oops("x")))`, "[Int ! Oops]");
    a.shouldHaveType(`two(Error(Oops("x")), n)`, "[Int ! Oops]");
    analyzedUntyped("    val q: Int? ! Oops = half(4)", more).shouldReport(DiagnosticCode.TypeMismatch, At("half(4)", 1));
}

@("a lambda's written parameter type is the only one it takes for the type parameter there")
unittest
{
    enum both = "def both<T>(f: (T) -> Bool, g: (T) -> Bool): Bool => true\n";
    analyzedUntyped("    val r = both((x: Int8) => true, y => y > 1)", both).shouldHaveNoDiagnostics();
    analyzedUntyped("    val r = both((x: Int8) => true, (y: Int16) => true)", both)
        .shouldReport(DiagnosticCode.TypeMismatch, At("both", 2));
}

@("type parameters are found in the order the lambdas allow, whatever order they're declared in")
unittest
{
    enum more = "def conv<T, U>(x: T, f: (T) -> U, g: (U) -> T): U => f(x)\n"
        ~ "def vnoc<U, T>(x: T, f: (T) -> U, g: (U) -> T): U => f(x)\n"
        ~ "def round<T, U>(f: (T) -> U, g: (U) -> T): Unit {}\n";
    // Each lambda waits for the other's result, and a literal can't say what `T` is without them,
    // since `g`'s result is one of its parts: each needs another first, which is an error.
    analyzedUntyped("    val forward = conv(1, x => \"s\", y => 2)", more)
        .shouldReport(DiagnosticCode.CannotInferTypeArgument, At("conv(1, x => \"s\", y => 2)", 1));
    analyzedUntyped("    val backward = vnoc(1, x => \"s\", y => 2)", more)
        .shouldReport(DiagnosticCode.CannotInferTypeArgument, At("vnoc(1, x => \"s\", y => 2)", 1));
    analyzedUntyped("    round(x => 1, y => 2)", more).shouldReport(DiagnosticCode.CannotInferTypeArgument, At("round(x => 1, y => 2)", 1));
    // Written out, or with a value that gives `T` (a lambda refuses only what's expected), it works.
    auto a = analyzedUntyped("    val n = 1\n    val written = conv<Int, String>(1, x => \"s\", y => 2)\n"
        ~ "    val given = conv(n, x => \"s\", y => 2)\n    val annotated = conv(1, (x: Int) => \"s\", y => 2)", more);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("written", 1), "String");
    a.shouldDeclareType(At("given", 1), "String");
    a.shouldDeclareType(At("annotated", 1), "String");
}

@("checking stays linear in how deep generic calls nest against a nested option")
unittest
{
    enum depth = 100;
    auto timer = CpuTimer.started();
    auto a = analyzedUntyped(format(`    val n = 5
    val none: ((Int?)?)? = %s
    val some = %s
    val value: ((Int?)?)? = %s
    val mixed = %s`, "id(".replicate(depth) ~ "None" ~ ")".replicate(depth),
        "opt(".replicate(depth) ~ "1" ~ ", None)".replicate(depth),
        "same(".replicate(depth) ~ "Some(n)" ~ ", n)".replicate(depth),
        "same(".replicate(depth) ~ "n" ~ ", None)".replicate(depth)));
    // Each call tries what's expected without its options, then with them, then what the argument is by itself.
    assert(timer.peek.total!"seconds" < 20, format("took %s", timer.peek));
    a.shouldHaveNoDiagnostics();
}

@("checking stays linear in how deep lambdas nest when each level's first candidate is wrong")
unittest
{
    enum depth = 40;
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x\ndef eq<T>(a: T, b: T): Bool => true\n";
    // `h(1, ...)` is an `Int` by itself, found without its lambda's body, which the `2.5` beside
    // it refuses, so each lambda is typed once, as taking a `Float`.
    string value = "eq(h(77, x0 => eq(x0, x0)), 2.5)";
    foreach (i; 1 .. depth) value = format("eq(h(1, x%s => %s), 2.5)", i, value);
    auto timer = CpuTimer.started();
    auto a = analyzedUntyped("    val r = " ~ value, more);
    assert(timer.peek.total!"seconds" < 20, format("took %s", timer.peek));
    a.shouldHaveNoDiagnostics();

    // A lambda refuses nothing the expected type gives, so the innermost returns an `Int?` where
    // an `Int` was found, which is the one error.
    value = "lookup(1)";
    foreach (i; 0 .. depth) value = format("ap(0, y%s => %s)", i, value);
    timer.reset();
    a = analyzedUntyped("    val r: Int? = " ~ value, shared_);
    assert(timer.peek.total!"seconds" < 20, format("took %s", timer.peek));
    a.shouldReport(DiagnosticCode.LambdaTypesStand, At("lookup(1)", 1));
}

@("checking a wrong program stays linear in how deep in lambdas its error is")
unittest
{
    enum depth = 40;
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x\ndef eq<T>(a: T, b: T): Bool => true\n";
    string value = `eq(77, "wrong")`;
    foreach (i; 0 .. depth) value = format("eq(h(1, x%s => %s), 2.5)", i, value);
    auto timer = CpuTimer.started();
    auto a = analyzedUntyped("    val r = " ~ value, more);
    assert(timer.peek.total!"seconds" < 20, format("took %s", timer.peek));
    a.shouldReport(DiagnosticCode.TypeMismatch, At("77", 1));
}

@("checking stays linear in how deep lambdas nest when each level's first candidate is wrong and the innermost body reads every parameter")
unittest
{
    // Each level could take its lambda as taking an `Int` or a `Float`, and the array in the
    // innermost body fails unless every parameter is a `Float`, so a remembered check is found
    // again only under the same types for all of them. The `2.5` is asked before the lambda part.
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x\ndef eq<T>(a: T, b: T): Bool => true\n"
        ~ "def seeAll<T>(xs: [T]): Bool => true\n";
    string nested(size_t depth, string delegate(string) innermost)
    {
        string params;
        foreach (i; 0 .. depth) params ~= format("%sx%s", i == 0 ? "" : ", ", i);
        string value = innermost(params);
        foreach_reverse (i; 0 .. depth) value = format("eq(h(1, x%s => %s), 2.5)", i, value);
        return "    val r = " ~ value;
    }
    foreach (depth; [7, 12])
    {
        auto timer = CpuTimer.started();
        auto a = analyzedUntyped(nested(depth, ps => "seeAll([" ~ ps ~ "])"), more);
        assert(timer.peek.total!"seconds" < 10, format("%s deep took %s", depth, timer.peek));
        a.shouldHaveNoDiagnostics();
    }

    // A wrong program whose error is in a statement, which is typed apart from the tests around it.
    auto timer = CpuTimer.started();
    auto a = analyzedUntyped(nested(12, ps => "{ val bad: String = x11\n seeAll([" ~ ps ~ "]) }"), more);
    assert(timer.peek.total!"seconds" < 10, format("took %s", timer.peek));
    a.shouldReport(DiagnosticCode.TypeMismatch, At("x11", 2));

    // One whose failing expression reads every parameter is slow, each level typing its lambda's
    // body with both candidates under every choice for the ones around it, so it's only shallow.
    timer.reset();
    a = analyzedUntyped(nested(5, ps => "seeAll([" ~ ps ~ ", \"wrong\"])"), more);
    assert(timer.peek.total!"seconds" < 10, format("took %s", timer.peek));
    a.shouldReport(DiagnosticCode.TypeMismatch, At("\"wrong\"", 1));
}

@("a lambda body that fails in a test is remembered by what it read before its error, also by the check around the test")
unittest
{
    // The innermost body's error, in `eq(x11, "s")`, reads only `x11`, and the array after it
    // reads every parameter. A statement's error wouldn't show this: a block's statements are
    // typed apart from the test, so they don't fail it.
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x\ndef eq<T>(a: T, b: T): Bool => true\n"
        ~ "def seeAll2<T>(b: Bool, xs: [T]): Bool => true\n";
    enum depth = 12;
    string params;
    foreach (i; 0 .. depth) params ~= format("%sx%s", i == 0 ? "" : ", ", i);
    string value = format("seeAll2(eq(x%s, \"s\"), [%s])", depth - 1, params);
    foreach_reverse (i; 0 .. depth) value = format("eq(h(1, x%s => %s), 2.5)", i, value);
    auto timer = CpuTimer.started();
    auto a = analyzedUntyped("    val r = " ~ value, more);
    assert(timer.peek.total!"seconds" < 10, format("took %s", timer.peek));
    a.shouldReport(DiagnosticCode.TypeMismatch, At(format("eq(x%s, \"s\")", depth - 1), 1));
}

@("what a call is by itself is found without typing the lambda bodies its type doesn't depend on, so lambdas nested in every part check in linear time")
unittest
{
    // `h(1, x => ...)` is an `Int` by itself whatever its body says, and `h(2.5, z => true)` a
    // `Float`, so each level types its first lambda's body with `x` a `Float` only.
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x
def eq<T>(a: T, b: T): Bool => true
"
        ~ "def seeAll<T>(xs: [T]): Bool => true
";
    foreach (depth; [7, 12])
    {
        string params;
        foreach (i; 0 .. depth) params ~= format("%sx%s", i == 0 ? "" : ", ", i);
        string value = "seeAll([" ~ params ~ "])";
        foreach_reverse (i; 0 .. depth) value = format("eq(h(1, x%s => %s), h(2.5, z%s => true))", i, value, i);
        auto timer = CpuTimer.started();
        auto a = analyzedUntyped("    val r = " ~ value, more);
        assert(timer.peek.total!"msecs" < 1000, format("%s deep took %s", depth, timer.peek));
        a.shouldHaveNoDiagnostics();
    }
}

@("a lambda's body is checked once, so lambdas nested in calls whose types depend on their bodies check in linear time")
unittest
{
    // `h2(1, x => ...)` is an `(Int, U)` with `U` what the body gives with `x` an `Int`. Each
    // body is typed with one set of parameter types, so checking these takes time in proportion
    // to their size; at this depth, typing each body twice a level would never finish.
    enum more = "def h2<T, U>(x: T, f: (T) -> U): (T, U) => (x, f(x))
def eq<T>(a: T, b: T): Bool => true
def seeAll<T>(xs: [T]): Bool => true
";
    enum depth = 64;
    string params;
    foreach (i; 0 .. depth) params ~= format("%sx%s", i == 0 ? "" : ", ", i);
    string nested(string shape, string innermost)
    {
        string value = innermost;
        foreach_reverse (i; 0 .. depth) value = shape.replace("#", i.to!string).replace("@", value);
        return value;
    }
    foreach (shape; ["eq(h2(1.0, x# => @), (2.5, true))", "mp(xs, x# => @)", "id(mp(xs, x# => @))", "eq(mp(xs, x# => @), [])"])
    {
        auto timer = CpuTimer.started();
        auto a = analyzedUntyped("    val xs = [1, 2]\n    val r = " ~ nested(shape, "seeAll([" ~ params ~ "])"), more);
        assert(timer.peek.total!"seconds" < 10, format("%s took %s", shape, timer.peek));
        a.shouldHaveNoDiagnostics();
    }
    {
        // What the `return`s are by themselves is found before the type they share, which makes
        // each `ap`'s `T` a `Float` after the lambda in it was checked, by itself, with an `Int`.
        auto timer = CpuTimer.started();
        auto shape = "(() => { if true { return 2.5 }; ap(1, y# => @) })()";
        auto a = analyzedUntyped("    val r = " ~ nested(shape, "1"), more ~ "def ap<T>(x: T, f: (T) -> T): T => f(x)\n");
        assert(timer.peek.total!"seconds" < 10, format("returns took %s", timer.peek));
        a.shouldHaveNoDiagnostics();
    }

    // The other part makes each `T` a `Float` after the lambda was checked with an `Int`, which
    // only checking its body again would do: that's the error, at the outermost.
    auto timer = CpuTimer.started();
    auto a = analyzedUntyped("    val r = " ~ nested("eq(h2(1, x# => @), h2(2.5, z# => true))","seeAll([" ~ params ~ "])"), more);
    assert(timer.peek.total!"seconds" < 10, format("took %s", timer.peek));
    a.shouldReport(DiagnosticCode.LambdaTypesStand, At("x0", 1));
}

@("a part whose type comes from a lambda's body is checked with it, and when a type parameter needs its lambda's types to be otherwise that's an error asking for a type")
unittest
{
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x
def h2<T, U>(x: T, f: (T) -> U): (T, U) => (x, f(x))
def eq<T>(a: T, b: T): T => b
def wrap<T>(x: T): [T] => [x]
";
    auto a = analyzedUntyped(`    val n = 1
    val q = eq(h(1, x => x > 0), 2.5)
    val p = eq(h2(1.0, x => x), (2.5, 2.5))
    val s = eq(h2(1, x => lookup(x)), (1, Some(2)))`, more ~ "def lookup(x: Int): Int? => Some(x)\n");
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("q", 1), "Float");
    a.shouldDeclareType(At("p", 1), "(Float, Float)");
    a.shouldDeclareType(At("s", 1), "(Int, Int?)");
    foreach (line; ["eq(h2(1, x => x), (2.5, 2.5))", "eq([h2(1, x => x)], [(2.5, 2.5)])", "eq(wrap(h2(1, x => x)), [(2.5, 2.5)])"])
    {
        analyzedUntyped("    val r = " ~ line, more).shouldReport(DiagnosticCode.LambdaTypesStand, At("x =>", 1));
    }
    // What's expected doesn't change the types the lambda was checked with either.
    analyzedUntyped("    val r: (Float, Float) = eq(h2(1, x => x), (2.5, 2.5))", more)
        .shouldReport(DiagnosticCode.LambdaTypesStand, At("x =>", 1));
}

private void shouldEqual(size_t actual, size_t expected, string file = __FILE__, size_t line = __LINE__)
{
    import core.exception : AssertError;

    if (actual != expected) throw new AssertError(format("Expected %s, got %s", expected, actual), file, line);
}

@("a lambda body's statements are reported as typed under the candidate chosen, not under one that was tried and refused")
unittest
{
    // `cm(1, ...)`'s type by itself depends on its lambda's body, so the body is typed with
    // `xv: Int`, a candidate the `2.5` then refuses; the statement is wrong as a `Float` too, and
    // that is the one error.
    enum more = "def cm<T, U>(x: T, f: (T) -> U): T => x\ndef eq<T>(a: T, b: T): Bool => true\n";
    auto a = analyzedUntyped("    val r = eq(cm(1, xv => { val s: String = xv\n        true }), cm(2.5, z => true))", more);
    a.shouldReport(DiagnosticCode.TypeMismatch, At("xv", 2));
    assert(a.collector.diagnostics[0].message.canFind("Float"), a.collector.diagnostics[0].message);
}

@("a form that doesn't type is reported at the part that refuses what the others share, or at the form when they tie")
unittest
{
    enum more = "def chk<T>(x: T, f: (T) -> Bool): T => x\ndef onlyInt(x: Int): Bool => true\n"
        ~ "def pair<T>(a: T, b: T): [T] => [a, b]\n";
    string inMain(string line) => "    val n = 3\n    val small: UInt8 = 4\n    val c = n > 2\n    val half = 2.5\n    " ~ line;
    analyzedUntyped(inMain("val a: [Float] = [1, 2, n, 4]")).shouldReport(DiagnosticCode.TypeMismatch, At("n", 4));
    analyzedUntyped(inMain("val a = [1, 300, small]")).shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedUntyped(inMain("val a: Int ! String = if c => 1 else Error(5)")).shouldReport(DiagnosticCode.TypeMismatch, At("5", 2));
    analyzedUntyped(inMain("val a: Int? = Some(\"s\")")).shouldReport(DiagnosticCode.TypeMismatch, At("\"s\"", 1));
    analyzedUntyped(inMain("val a = [n, half]")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Array elements have different types `Int` and `Float`");
    analyzedUntyped(inMain("val a = [n, half]")).shouldReport(DiagnosticCode.TypeMismatch, At("[n, half]", 1));
    analyzedUntyped(inMain("val a = [n: 1, half: 2]")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Dictionary keys have different types `Int` and `Float`");
    analyzedUntyped(inMain("val a = [(1, 2.5), (2.5, 3)]")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Array elements have different types `(Int, Float)` and `(Float, Int)`");
    analyzedUntyped(inMain("val a = pair(n, \"s\")"), more).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("`T` has to be one type, and the arguments for it are `Int` and `String`, which share none");
    analyzedUntyped(inMain("val a = n..None")).onlyMessage(DiagnosticCode.InvalidOperand)
        .should.equal("`a..b` needs integer bounds, got `Int?`");
    // A lambda's body is reported once, as typed with what the other parts chose.
    analyzedUntyped(inMain("val a = [chk(2.5, x => onlyInt(x)), chk(1.5, z => true)]"), more)
        .shouldReport(DiagnosticCode.TypeMismatch, At("x)), chk(1.5", 1));
    // What a lambda returns is reported at the value that isn't what a `return` with a type gives.
    analyzedUntyped(inMain("val a = (x: Int) => { if x > 1 { return \"a\" }; n }")).shouldReport(DiagnosticCode.TypeMismatch, At("n }", 1));
}

@("checking stays linear in how deep lambdas nest when the calls that hold them are inside forms")
unittest
{
    // What `[h(1, x => ...)]` is by itself is found without typing the body, as what the call
    // inside it is, and so through an `if`, a block, `Some`, a tuple and a call around the call.
    enum more = "def h<T>(x: T, f: (T) -> Bool): T => x\ndef eq<T>(a: T, b: T): Bool => true\n"
        ~ "def seeAll<T>(xs: [T]): Bool => true\ndef same1<T>(x: T): T => x\n";
    enum depth = 12;
    string params;
    foreach (i; 0 .. depth) params ~= format("%sx%s", i == 0 ? "" : ", ", i);
    foreach (shape; ["eq([h(1, x%s => %s)], [h(2.5, z => true)])", "eq(if true => h(1, x%s => %s) else h(1, y => true), h(2.5, z => true))",
        "eq({ h(1, x%s => %s) }, { h(2.5, z => true) })", "eq(Some(h(1, x%s => %s)), Some(h(2.5, z => true)))",
        "eq((h(1, x%s => %s), 1), (h(2.5, z => true), 2))", "eq(same1(h(1, x%s => %s)), same1(h(2.5, z => true)))",
        "eq([[h(1, x%s => %s)]], [[h(2.5, z => true)]])", "eq(h(1, x%s => { if true { return %s }; false }), h(2.5, z => true))"])
    {
        string value = "seeAll([" ~ params ~ "])";
        foreach_reverse (i; 0 .. depth) value = format(shape, i, value);
        auto timer = CpuTimer.started();
        auto a = analyzedUntyped("    val r = " ~ value, more);
        assert(timer.peek.total!"seconds" < 10, format("%s took %s", shape, timer.peek));
        a.shouldHaveNoDiagnostics();
    }
}

@("checking stays linear in how deep lambdas with a `return` nest in one another")
unittest
{
    // What a lambda returns is found from its `return`s, each typed by itself first and then
    // against the type they share. A lambda with a `return` that's inside another one, in what it
    // returns or in a statement of it, mustn't be typed afresh each time the outer one is.
    enum more = "def opt(n: Int): Int? => Some(n)
";
    // The depths are as shallow as shows it, since each level multiplies the time while it isn't linear.
    foreach (depth, shape; [15: "((x%s: Int) => { if x%s > 0 { return %s }; 2 })(1)",
        14: "((x%s: Int) => { val k%s = %s; if k%2$s > 0 { return 1 }; 2 })(1)",
        13: "((x%s: Int) => { val k%s = opt(%s)?; k%2$s })(1)!",
        12: "((x%s: Int) => { if x%s > 0 { return %s }; 2.5 })(1)",
        7: "((x%s: Int) => { val k%s = %s; if k%2$s > 0.5 { return 1 }; 2.5 })(1)"])
    {
        // The innermost value is what the shape compares it with: a `k` of `1` isn't compared with `0.5`.
        string value = depth == 7 ? "2.5" : "1";
        foreach_reverse (i; 0 .. depth) value = format(shape, i, i, value);
        auto timer = CpuTimer.started();
        auto a = analyzedUntyped("    val r = " ~ value, more);
        assert(timer.peek.total!"msecs" < 1000, format("%s took %s", shape, timer.peek));
        a.shouldHaveNoDiagnostics();
    }
}
