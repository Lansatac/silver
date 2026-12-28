/// Type checking tests. An expression is found by its exact source text (its nth whole-word
/// occurrence), and types are compared as `TypeTable.describe` prints them, e.g. "Int?".
module silver.sema.check_tests;

version (unittest):

import core.exception : AssertError;
import fluent.asserts;
import std.format : format;
import std.sumtype : get, has, match;

import silver.ast;
import silver.sema.typing : FieldInfo;
import silver.sema.constant : ConstChar, ConstInt, ConstUInt, ConstUnit;
import silver.sema.resolution_tests;
import silver.sema.target : Target;

/// Asserts that the expression whose source is exactly the `nth` occurrence of `text` has type `expected`.
void shouldHaveType(const Analyzed a, string text, size_t nth, string expected,
    string moduleName = "main", string file = __FILE__, size_t line = __LINE__)
{
    auto start = occurrence(a.sources[moduleName], text, nth);
    size_t[2] span = [start, start + text.length];
    auto id = span in a.names[moduleName].exprs;
    if (id is null)
    {
        throw new AssertError(format("No expression spans exactly `%s` #%s", text, nth), file, line);
    }
    if (!a.analysis.hasType(*id))
    {
        throw new AssertError(format("`%s` #%s has no type", text, nth), file, line);
    }
    auto actual = a.analysis.types.describe(a.analysis.typeOf(*id));
    if (actual != expected)
    {
        throw new AssertError(format("`%s` #%s has type %s, expected %s", text, nth, actual, expected), file, line);
    }
}

/// Shorthand for the first occurrence.
void shouldHaveType(const Analyzed a, string text, string expected,
    string file = __FILE__, size_t line = __LINE__)
{
    a.shouldHaveType(text, 1, expected, "main", file, line);
}

/// Asserts that the function, param or local declared at `declaration` has type `expected`.
void shouldDeclareType(const Analyzed a, At declaration, string expected,
    string file = __FILE__, size_t line = __LINE__)
{
    auto start = occurrence(a.sources[declaration.moduleName], declaration.word, declaration.nth);
    auto symbol = start in a.names[declaration.moduleName].declarations;
    if (symbol is null)
    {
        throw new AssertError(format("%s isn't a declaration", declaration), file, line);
    }
    if (!a.analysis.hasType(*symbol))
    {
        throw new AssertError(format("%s has no type", declaration), file, line);
    }
    auto actual = a.analysis.types.describe(a.analysis.typeOf(*symbol));
    if (actual != expected)
    {
        throw new AssertError(format("%s has type %s, expected %s", declaration, actual, expected), file, line);
    }
}

/// Asserts that every expression in a module was given a type.
void shouldTypeEveryExpression(const Analyzed a, string moduleName = "main",
    string file = __FILE__, size_t line = __LINE__)
{
    foreach (span, id; a.names[moduleName].exprs)
    {
        if (!a.analysis.hasType(id))
        {
            throw new AssertError(format("`%s` has no type", a.sources[moduleName][span[0] .. span[1]]), file, line);
        }
    }
}

/// `body` as the body of `main`.
private Analyzed analyzedMain(string body)
{
    return analyzed("def main(): Unit {\n" ~ body ~ "\n}");
}

// Literals, locals, and declarations

@("type checking gives each literal its type")
unittest
{
    auto a = analyzedMain(`val i = 1
    val f = 1.5
    val s = "s"
    val b = true
    val u = ()`);
    a.shouldHaveType("1", "Int");
    a.shouldHaveType("1.5", "Float");
    a.shouldHaveType(`"s"`, "String");
    a.shouldHaveType("true", "Bool");
    a.shouldHaveType("()", "Unit");
    a.shouldHaveNoDiagnostics();
}

@("type checking gives an unannotated local its initializer's type, and an annotated one its annotation")
unittest
{
    auto a = analyzedMain(`val plain = 1
    val maybe: Int? = 1
    print(plain)
    print(maybe)`);
    a.shouldDeclareType(At("plain", 1), "Int");
    a.shouldDeclareType(At("maybe", 1), "Int?");
    a.shouldHaveType("plain", 2, "Int");
    a.shouldHaveType("maybe", 2, "Int?");
    a.shouldHaveNoDiagnostics();
}

@("type checking records function and parameter types from their annotations")
unittest
{
    auto a = analyzed(`def f(x: Int, g: (Int) -> Bool): String? => None
def main(): Unit => ()`);
    a.shouldDeclareType(At("f", 1), "(Int, (Int) -> Bool) -> String?");
    a.shouldDeclareType(At("x", 1), "Int");
    a.shouldDeclareType(At("g", 1), "(Int) -> Bool");
    a.shouldHaveNoDiagnostics();
}

@("type checking finds a function declared after its caller")
unittest
{
    auto a = analyzed(`def main(): Unit => print(later(1))
def later(x: Int): Bool => true`);
    a.shouldHaveType("later(1)", "Bool");
    a.shouldHaveNoDiagnostics();
}

@("type checking reports an unknown type once, at its name")
unittest
{
    analyzed("def f(x: Nope): Int => 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnknownType, At("Nope", 1));
    analyzed("def f(): Nope => 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnknownType, At("Nope", 1));
    analyzedMain("val x: Nope = 1\n    print(x + 1)")
        .shouldReport(DiagnosticCode.UnknownType, At("Nope", 1));
}

// Assignability

@("print and write take a value of any type")
unittest
{
    analyzedMain(`print(1)
    print("s")
    print(true)
    write([Some((1, "a"))])
    print((x: Int) => x + 1 == 2)`).shouldHaveNoDiagnostics();
}

@("type checking promotes T to T?, but not T? to T")
unittest
{
    analyzedMain("val maybe: Int? = 1").shouldHaveNoDiagnostics();
    analyzedMain("val maybe: Int? = 1\n    val sure: Int = maybe")
        .shouldReport(DiagnosticCode.TypeMismatch, At("maybe", 2));
}

@("type checking reports an argument of the wrong type, at the argument")
unittest
{
    analyzed(`def f(x: Int): Int => x
def main(): Unit => print(f("a"))`)
        .shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("type checking reports a body that doesn't match the return type")
unittest
{
    analyzed(`def f(): Int => "a"
def main(): Unit => ()`)
        .shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("type checking checks a return statement against the function's return type")
unittest
{
    analyzed(`def f(): Int {
    return "a"
}
def main(): Unit => ()`)
        .shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("type checking reports an assignment of the wrong type")
unittest
{
    analyzedMain(`mutable val x = 1
    x = "a"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("type checking reports a call with the wrong number of arguments, or of something that isn't a function")
unittest
{
    analyzed("def f(x: Int): Int => x\ndef main(): Unit => print(f(1, 2))")
        .shouldReport(DiagnosticCode.WrongArgumentCount, At("f", 2));
    analyzedMain("val x = 1\n    x()")
        .shouldReport(DiagnosticCode.NotCallable, At("x", 2));
}

@("type checking gives a call its function's return type, even when an argument is wrong")
unittest
{
    auto a = analyzed(`def f(x: Int): Bool => true
def main(): Unit => print(f("a"))`);
    a.shouldHaveType(`f("a")`, "Bool");
    a.shouldHaveType(`"a"`, "String");
}

// Int and Float

@("type checking lets an integer literal be a Float where one is expected")
unittest
{
    auto a = analyzedMain(`val f: Float = 1
    val g: Float = -2`);
    a.shouldHaveType("1", "Float");
    a.shouldHaveType("-2", "Float");
    a.shouldHaveType("2", "Float");
    a.shouldHaveNoDiagnostics();
}

@("type checking lets an integer literal argument be a Float")
unittest
{
    auto a = analyzed(`native def g(x: Float): Unit
def main(): Unit => g(2)`);
    a.shouldHaveType("2", "Float");
    a.shouldHaveNoDiagnostics();
}

@("type checking lets an integer literal beside a Float operand be a Float")
unittest
{
    auto a = analyzedMain(`val x = 1.5
    val y = x * 2
    val z = 0 == x`);
    a.shouldHaveType("x * 2", "Float");
    a.shouldHaveType("2", "Float");
    a.shouldHaveType("0", "Float");
    a.shouldHaveType("0 == x", "Bool");
    a.shouldHaveNoDiagnostics();
}

@("type checking never converts an Int value to Float")
unittest
{
    analyzedMain("val i = 1\n    val f: Float = i")
        .shouldReport(DiagnosticCode.TypeMismatch, At("i", 2));
    analyzedMain("val i = 1\n    print(i + 1.5)")
        .shouldReport(DiagnosticCode.InvalidOperand, At("i", 2));
    analyzedMain("val i = 1\n    val f = 1.5\n    print(i < f)")
        .shouldReport(DiagnosticCode.InvalidOperand, At("i", 2));
}

// Float32

@("type checking gives a float or integer literal the type Float32 where one is expected")
unittest
{
    auto a = analyzedMain(`val f: Float32 = 1.5
    val g: Float32 = -2.5
    val h: Float32 = 3
    val i: Float32 = -4
    val j = 5.5`);
    a.shouldHaveType("1.5", "Float32");
    a.shouldHaveType("-2.5", "Float32");
    a.shouldHaveType("3", "Float32");
    a.shouldHaveType("-4", "Float32");
    a.shouldHaveType("5.5", "Float");
    a.shouldHaveNoDiagnostics();
}

@("type checking gives a float literal the Float32 of an argument, result, element, option or sum member")
unittest
{
    auto a = analyzed(`type Box(value: Float32)
type Number = :Float32 | :Int
def g(x: Float32): Float32 => 2.5
def main(): Unit {
    val a = g(0.5)
    val b = Box(0.25)
    val xs: [Float32] = [1.5]
    val maybe: Float32? = 0.75
    val n: Number = 1.75
}`);
    a.shouldHaveType("2.5", "Float32");
    a.shouldHaveType("0.5", "Float32");
    a.shouldHaveType("0.25", "Float32");
    a.shouldHaveType("1.5", "Float32");
    a.shouldHaveType("0.75", "Float32");
    a.shouldHaveType("1.75", "Float32");
    a.shouldHaveNoDiagnostics();
}

@("type checking lets a literal beside a Float32 operand be a Float32")
unittest
{
    auto a = analyzedMain(`val x: Float32 = 1.5
    val y = x * 2.5
    val z = 0.5 + x
    val w = x == 7
    val v = -x`);
    a.shouldHaveType("x * 2.5", "Float32");
    a.shouldHaveType("2.5", "Float32");
    a.shouldHaveType("0.5", "Float32");
    a.shouldHaveType("7", "Float32");
    a.shouldHaveType("-x", "Float32");
    a.shouldHaveNoDiagnostics();
}

@("type checking keeps Float and Float32 values apart, and Float64 is Float")
unittest
{
    analyzedMain("val x: Float32 = 1.5\n    val d = 2.5\n    print(x + d)")
        .shouldReport(DiagnosticCode.InvalidOperand, At("x + d", 1));
    analyzedMain("val x: Float32 = 1.5\n    val d = 2.5\n    print(x < d)")
        .shouldReport(DiagnosticCode.InvalidOperand, At("x < d", 1));
    analyzedMain("val d = 2.5\n    val x: Float32 = d").shouldReport(DiagnosticCode.TypeMismatch, At("d", 2));
    analyzed("def f(x: Float32): Unit => ()\ndef main(): Unit {\n    val d = 1.5\n    f(d)\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("d", 2));
    analyzedMain("val n = 1\n    val x: Float32 = n").shouldReport(DiagnosticCode.TypeMismatch, At("n", 2));
    analyzedMain("val x: Float32 = 1.5\n    val y: Float64 = x").shouldReport(DiagnosticCode.TypeMismatch, At("x", 2));
    analyzedMain("val x: Float64 = 1.5\n    val y: Float = x").shouldHaveNoDiagnostics();
}

@("type checking converts between Float32, Float and the integers by calling the type")
unittest
{
    auto a = analyzedMain(`val x: Float32 = 1.5
    val d = 2.5
    val n = 7
    val a = Float(x)
    val b = Float32(d)
    val c = Float32(n)
    val e = Int(x)
    val f = Float32(1)`);
    a.shouldHaveType("Float(x)", "Float");
    a.shouldHaveType("Float32(d)", "Float32");
    a.shouldHaveType("Float32(n)", "Float32");
    a.shouldHaveType("Int(x)", "Int");
    a.shouldHaveType("Float32(1)", "Float32");
    a.shouldHaveNoDiagnostics();
}

@("a float literal that rounds to infinity as a Float32 is out of range, and one that fits is not")
unittest
{
    analyzedMain("val x: Float32 = 1e40").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e40", 1));
    analyzedMain("val x: Float32 = -1e40").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e40", 1));
    analyzedMain("val x: Float32? = Some(1e40)").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e40", 1));
    analyzedMain("val x: Float32 = 3.4028235e38\n    val y: Float32 = 1e-50\n    val z = 1e30").shouldHaveNoDiagnostics();
}

@("a float literal argument doesn't fix a type parameter: the expected type or another argument does, else it's a Float")
unittest
{
    auto a = analyzed(`def id<T>(x: T): T => x
def pair<T>(a: T, b: T): T => b
def main(): Unit {
    val d: Float32 = id(1.5)
    val e = id(2.5)
    val f: Float32 = id(-3.5)
    val g = pair(4, 4.5)
    val h = pair(Float32(1.0), 5.5)
    val i = pair(6.5, Float32(1.0))
    val j: Float32 = id(7)
}`);
    a.shouldHaveType("id(1.5)", "Float32");
    a.shouldHaveType("1.5", "Float32");
    a.shouldHaveType("id(2.5)", "Float");
    a.shouldHaveType("id(-3.5)", "Float32");
    a.shouldHaveType("pair(4, 4.5)", "Float");
    a.shouldHaveType("4", "Float");
    a.shouldHaveType("pair(Float32(1.0), 5.5)", "Float32");
    a.shouldHaveType("5.5", "Float32");
    a.shouldHaveType("pair(6.5, Float32(1.0))", "Float32");
    a.shouldHaveType("6.5", "Float32");
    a.shouldHaveType("id(7)", "Float32");
    a.shouldHaveNoDiagnostics();
}

@("integer literals nested in an array, tuple, option or dictionary literal wait for a float literal argument")
unittest
{
    auto a = analyzed(`def pick<T>(x: T, xs: [T]): [T] => xs
def tup<T>(x: T, t: (T, T)): T => x
def op<T>(x: T, o: T?): T => x
def dict<T>(x: T, d: [T: String]): T => x
def main(): Unit {
    val ra = pick(1.5, [2])
    val rb = pick(-1.25, [2, 3])
    val rc = pick(1.75, [2.5, 3])
    val rd = tup(1.5, (7, 8))
    val re = op(1.5, Some(9))
    val rf = dict(1.5, [4: "a"])
    val rg = pick(5, [6])
    val rh = pick(11, [2.5])
    val ri = pick(Float32(1.0), [12])
    val rj: [Float32] = pick(1.0625, [13])
}`);
    a.shouldDeclareType(At("ra", 1), "[Float]");
    a.shouldDeclareType(At("rb", 1), "[Float]");
    a.shouldDeclareType(At("rc", 1), "[Float]");
    a.shouldDeclareType(At("rd", 1), "Float");
    a.shouldDeclareType(At("re", 1), "Float");
    a.shouldDeclareType(At("rf", 1), "Float");
    a.shouldDeclareType(At("rg", 1), "[Int]");
    a.shouldDeclareType(At("rh", 1), "[Float]");
    a.shouldDeclareType(At("ri", 1), "[Float32]");
    a.shouldHaveType("13", "Float32");
    a.shouldHaveNoDiagnostics();
}

@("a float literal never becomes an integer type through a type parameter")
unittest
{
    analyzed("def id<T>(x: T): T => x\ndef main(): Unit {\n    val n: Int = id(1.5)\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("1.5", 1));
}

@("a float literal too large for a Float is out of range wherever it's a Float, and the largest one is not")
unittest
{
    analyzedMain("val x: Float = 1e400").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e400", 1));
    analyzedMain("val x: Float = -1e400").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e400", 1));
    analyzedMain("val x = 1e400").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e400", 1));
    analyzedMain("val d = 2.5\n    val x = d + 1e400").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e400", 1));
    analyzed("def f(x: Float): Unit => ()\ndef main(): Unit => f(1e400)")
        .shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e400", 1));
    analyzed("val limit: Float = 1e400\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.LiteralOutOfRange, At("1e400", 1));
    analyzedMain("val a = 1.7976931348623157e308\n    val b = 1e-400\n    val c = Float32(1e40)").shouldHaveNoDiagnostics();
}

@("a Float32 isn't an operand of a bit operator, and crosses into C as a float")
unittest
{
    analyzedMain("val x: Float32 = 1.5\n    print(x & 1)").shouldReport(DiagnosticCode.InvalidOperand, At("x", 2));
    analyzedMain("val x: Float32 = 1.5\n    print(~x)").shouldReport(DiagnosticCode.InvalidOperand, At("x", 2));
    analyzed("native def g(x: Float32): Float32\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
}

// Operators

@("type checking gives arithmetic its operands' numeric type")
unittest
{
    auto a = analyzedMain(`val i = 1 + 2 * 3
    val f = 1.5 / 2.5
    val n = -i`);
    a.shouldHaveType("1 + 2 * 3", "Int");
    a.shouldHaveType("1.5 / 2.5", "Float");
    a.shouldHaveType("-i", "Int");
    a.shouldHaveNoDiagnostics();
}

@("type checking reports arithmetic on something that isn't a number, at that operand")
unittest
{
    analyzedMain(`print("a" + 1)`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a"`, 1));
    analyzedMain(`print(1 * true)`).shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
    analyzedMain(`print(-true)`).shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
}

@("type checking gives comparisons, equality and logic the type Bool")
unittest
{
    auto a = analyzedMain(`val lt = 1 < 2
    val eq = "a" == "b"
    val both = true && !false`);
    a.shouldHaveType("1 < 2", "Bool");
    a.shouldHaveType(`"a" == "b"`, "Bool");
    a.shouldHaveType("true && !false", "Bool");
    a.shouldHaveNoDiagnostics();
}

@("type checking gives `~` on Strings the type String, and comparing Strings the type Bool")
unittest
{
    auto a = analyzedMain(`val joined = "a" ~ "b"
    val lt = "a" < "b"
    val le = "a" <= "b"
    val gt = "a" > "b"
    val ge = "a" >= "b"`);
    a.shouldHaveType(`"a" ~ "b"`, "String");
    a.shouldHaveType(`"a" < "b"`, "Bool");
    a.shouldHaveType(`"a" <= "b"`, "Bool");
    a.shouldHaveType(`"a" > "b"`, "Bool");
    a.shouldHaveType(`"a" >= "b"`, "Bool");
    a.shouldHaveNoDiagnostics();
}

@("type checking reports `~` on anything but Strings, blaming the wrong operand")
unittest
{
    analyzedMain(`print(1 ~ 2)`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`print("a" ~ 1)`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`print(1 ~ "a")`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`print(true ~ "a")`).shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
    analyzedMain(`print("a" ~ ())`).shouldReport(DiagnosticCode.InvalidOperand, At("()", 1));
}

@("type checking only orders two values of one type")
unittest
{
    analyzedMain(`print("a" < 1)`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a"`, 1));
    analyzedMain(`print(1 >= "a")`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`print("a" < true)`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a" < true`, 1));
    analyzedMain(`print(true < "a")`).shouldReport(DiagnosticCode.InvalidOperand, At(`true < "a"`, 1));
}

@("a type that isn't a number, a String or a Char is ordered through its conformance to Ord")
unittest
{
    analyzedMain(`print(false < true)
    print((1, "a") <= (1, "b"))
    print([1] > [2])
    val x: UInt8? = 1
    print(x < Some(2))
    print(None >= x)
    val t: (UInt8, Int8) = (1, 2)
    print(t < (1, 3))`).shouldHaveNoDiagnostics();
    analyzed("type Point(x: Int)\ndef compare(a: Point, b: Point): Ordering => compare(a.x, b.x)\nconform Point: Ord\n"
        ~ "def main(): Unit => print(Point(1) < Point(2))").shouldHaveNoDiagnostics();
    analyzed("def smaller<T: Ord>(a: T, b: T): T => if a < b => a else b\ndef main(): Unit => print(smaller(2.5, 1.5))")
        .shouldHaveNoDiagnostics();

    static string messageOf(const Analyzed a) => a.collector.diagnostics[0].message;
    auto unordered = analyzed("type Point(x: Int)\ndef main(): Unit => print(Point(1) < Point(2))");
    unordered.shouldReport(DiagnosticCode.InvalidOperand, At("Point(1)", 1));
    messageOf(unordered).should.equal("`<` compares two values of an `Ord`, and `Point` isn't one: no conformance says so");
    analyzed("def f(): Unit => ()
def main(): Unit => print((1, f) < (1, f))").shouldReport(DiagnosticCode.InvalidOperand, At("(1, f)", 1));
    // A value isn't wrapped to meet an option, as it is for `==`.
    auto wrapped = analyzedMain(`val x: Int? = 1
    print(x < 2)`);
    wrapped.shouldReport(DiagnosticCode.InvalidOperand, At("x < 2", 1));
    messageOf(wrapped).should.equal("`<` can't compare `Int?` and `Int`; `None` is before every `Some`, so write the "
        ~ "`Some(...)` out, or take the value out of the option first");
    analyzedMain(`val x: Int? = 1
    print(2 >= x)`).shouldReport(DiagnosticCode.InvalidOperand, At("2 >= x", 1));
    auto opaque = analyzed("def f<T>(a: T, b: T): Bool => a < b\ndef main(): Unit => ()");
    opaque.shouldReport(DiagnosticCode.OpaqueTypeParameter, At("a", 2));
    messageOf(opaque).should.equal(
        "`T` could be any type, so its values can't be ordered with `<`; a bound says they can, as in `T: Ord`");
}

@("derivedCompare orders a declared type whose parts are all ordered, and can only be called")
unittest
{
    static string messageOf(const Analyzed a) => a.collector.diagnostics[0].message;
    enum main = "\ndef main(): Unit => ()";
    analyzed("type Rank = Two | Three\ndef compare(a: Rank, b: Rank): Ordering => derivedCompare(a, b)\nconform Rank: Ord\n"
        ~ "type Card(rank: Rank, n: Int)\ndef compare(a: Card, b: Card): Ordering => a.derivedCompare(b)\nconform Card: Ord\n"
        ~ "type Box<T>(value: T)\ndef compare<T: Ord>(a: Box<T>, b: Box<T>): Ordering => derivedCompare(a, b)" ~ main)
        .shouldHaveNoDiagnostics();

    auto field = analyzed("type Plain(x: Int)\ntype Card(n: Int, plain: Plain)\n"
        ~ "def compare(a: Card, b: Card): Ordering => derivedCompare(a, b)" ~ main);
    field.shouldReport(DiagnosticCode.InvalidOperand, At("derivedCompare(a, b)", 1));
    messageOf(field).should.equal("`derivedCompare` needs every part of `Card` to be an `Ord`, and its field `plain`, "
        ~ "a `Plain`, isn't one: no conformance says so");
    auto member = analyzed("type Plain(x: Int)\ntype Mixed = Empty | :Plain\n"
        ~ "def compare(a: Mixed, b: Mixed): Ordering => derivedCompare(a, b)" ~ main);
    messageOf(member).should.equal("`derivedCompare` needs every part of `Mixed` to be an `Ord`, and its member `Plain`, "
        ~ "a `Plain`, isn't one: no conformance says so; it has the functions, so `conform Plain: Ord` is all that's missing");
    auto inner = analyzed("type Shape = Dot | Held(f: () -> Int)\n"
        ~ "def compare(a: Shape, b: Shape): Ordering => derivedCompare(a, b)" ~ main);
    messageOf(inner).should.equal("`derivedCompare` needs every part of `Shape` to be an `Ord`, and the field `f` of `Held`, "
        ~ "a `() -> Int`, isn't one: no conformance says so");
    auto generic = analyzed("type Box<T>(value: T)\ndef compare<T>(a: Box<T>, b: Box<T>): Ordering => derivedCompare(a, b)" ~ main);
    generic.shouldReport(DiagnosticCode.InvalidOperand, At("derivedCompare(a, b)", 1));

    analyzedMain(`print(derivedCompare(1, 2))`).shouldReport(DiagnosticCode.InvalidOperand, At("derivedCompare(1, 2)", 1));
    analyzedMain(`print(derivedCompare((1, 2), (1, 3)))`).shouldReport(DiagnosticCode.InvalidOperand, At("derivedCompare((1, 2), (1, 3))", 1));
    analyzedMain(`val f = derivedCompare`).shouldReport(DiagnosticCode.NotSupportedYet, At("derivedCompare", 1));
}

@("operator diagnostics on Strings name the operator as it's written")
unittest
{
    static string messageOf(const Analyzed a) => a.collector.diagnostics[0].message;
    assert(messageOf(analyzedMain(`print(1 ~ 2)`)) == "`~` needs a String or an array, got `Int`");
    assert(messageOf(analyzedMain(`print("a" <= true)`)) == "`<=` can't compare `String` and `Bool`");
    assert(messageOf(analyzedMain(`print("a" < 1.5)`)) == "`<` can't compare `String` and `Float`");
}

@("type checking reports equality between different types, and logic on non-Bools")
unittest
{
    analyzedMain(`print("a" == 1)`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a"`, 1));
    analyzedMain(`print(!1)`).shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    analyzedMain(`print(1 || true)`).shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

// Options

@("type checking gives Some and None the option they're used as")
unittest
{
    auto a = analyzedMain(`val m: UInt8? = 1
    val joined = if true => Some(1) else None
    val promoted = if true => 1 else None
    val nested: (Int?)? = Some(None)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("if true => Some(1) else None", "Int?");
    a.shouldHaveType("if true => 1 else None", "Int?");
}

@("type checking reports a None with no option to take its type from")
unittest
{
    analyzedMain("val x = None").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("val x = if true => None else None").shouldReport(DiagnosticCode.UntypedNone, At("if", 1));
    analyzedMain("print(None)").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain(`val s = "{None}"`).shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("val s = String(None)").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("val s = Some(None)").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("print(None == None)").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("print(None ?? None)").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("if val x = None { }").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain("val x: Int = None").shouldReport(DiagnosticCode.TypeMismatch, At("None", 1));
}

@("type checking checks a literal against the option's payload")
unittest
{
    analyzedMain("val x: UInt8? = 300").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedMain("val x: UInt8? = Some(300)").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedMain("val x: UInt8? = -1").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1", 1));
    analyzedMain("val x: (UInt8?)? = 300").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedMain(`val x: String? = 1`).shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    analyzedMain(`val x: Int? = Some("a")`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`val x: Int? = Some(Some(1))`).shouldReport(DiagnosticCode.TypeMismatch, At("Some(1)", 1));
}

@("name resolution reserves Some and None")
unittest
{
    analyzed("type None\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("None", 1));
    analyzed("type Some(x: Int)\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("Some", 1));
    analyzedMain("val f = Some").shouldReport(DiagnosticCode.UnknownName, At("Some", 1));
    analyzedMain("val x = Some(1, 2)").shouldReport(DiagnosticCode.UnknownName, At("Some", 1));
}

@("type checking needs an option on the left of ?? and a fitting value on the right")
unittest
{
    analyzedMain("print(1 ?? 2)").shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`val x: Int? = 1
    print(x ?? "a")`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`val x: Int? = 1
    val y: String? = "a"
    print(x ?? y)`).shouldReport(DiagnosticCode.TypeMismatch, At("y", 2));
    analyzedMain("val x: UInt8? = 1\n    print(x ?? 300)").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
}

@("type checking gives ?? the payload's type unless the right side is an option")
unittest
{
    auto a = analyzedMain(`val x: Int? = 1
    val nested: (Int?)? = 1
    val y = x ?? 0
    val z = x ?? None
    val w = x ?? x
    val u = nested ?? x`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("x ?? 0", "Int");
    a.shouldHaveType("x ?? None", "Int?");
    a.shouldHaveType("x ?? x", "Int?");
    a.shouldHaveType("nested ?? x", "Int?");
}

@("if val binds the payload in the true branch only, and needs an option")
unittest
{
    auto a = analyzedMain(`val x: Int? = 1
    if val y = x {
        val z = y
        print(z + 1)
    }`);
    a.shouldHaveNoDiagnostics();
    analyzedMain(`if val y = 1 { }`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`val x: Int? = 1
    if val y = x { } else { print(y) }`).shouldReport(DiagnosticCode.UnknownName, At("y", 2));
    analyzedMain(`val x: Int? = 1
    if val y = x { }
    print(y)`).shouldReport(DiagnosticCode.UnknownName, At("y", 2));
    analyzedMain(`val x: Int? = 1
    if val x = x { }`).shouldReport(DiagnosticCode.ShadowedDeclaration, At("x", 2));
    analyzedMain(`val x: Int? = 1
    if val y = x {
        y = 2
    }`).shouldReport(DiagnosticCode.AssignToImmutable, At("y", 2));
}

@("type checking compares an option with its payload, but doesn't order the two")
unittest
{
    analyzedMain(`val x: UInt8? = 1
    print(x == 2)
    print(2 == x)
    print(x == None)
    print(None == x)
    print(x == Some(2))
    print(Some(2) == x)
    print(Some(1) == None)`).shouldHaveNoDiagnostics();

    analyzedMain(`val x: Int? = 1
    print(x == "a")`).shouldReport(DiagnosticCode.InvalidOperand, At(`x == "a"`, 1));
    analyzedMain(`val x: UInt8? = 1
    print(x == 300)`).shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedMain("print(3 == None)").shouldReport(DiagnosticCode.ComparedWithNone, At("3 == None", 1));
    analyzed("def f(a: () -> Int, b: (() -> Int)?): Bool => b == a\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
}

@("postfix ? needs an option, in a function that returns one")
unittest
{
    analyzed("def f(x: Int?): Int? => Some(x? + 1)\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
    analyzed("def f(x: Int?): Int => x?\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidPropagation, At("x?", 1));
    analyzed("def f(x: Int): Int? => x?\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidOperand, At("x", 2));
}

@("?. reads a field of an option, staying one option deep")
unittest
{
    enum types = "type Inner(n: Int)\ntype Outer(i: Inner?, plain: Inner)\n";
    auto a = analyzed(types ~ `def main(): Unit {
    val o: Outer? = None
    val p = o?.plain
    val i = o?.i
    val n = o?.i?.n
}`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("o?.plain", "Inner?");
    a.shouldHaveType("o?.i", "Inner?");
    a.shouldHaveType("o?.i?.n", "Int?");

    analyzed(types ~ "def f(o: Outer): Inner => o?.plain\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidOperand, At("o", 2));
    analyzed(types ~ "def f(o: Outer?): Int? => o?.nope\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnknownMember, At("o?.nope", 1));
    analyzed(types ~ "def f(o: Outer?): Inner => o.plain\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnknownMember, At("o.plain", 1));
    analyzed(types ~ "def main(): Unit {\n    mutable val o: Outer?\n    o?.plain = Inner(1)\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("o?.plain", 1));
}

@("an operator in a constant takes scalars, so `??` isn't one there")
unittest
{
    analyzed("val x: Int = None ?? 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("None", 1));
    analyzed("val x: Int = Some(1) ?? 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("Some(1)", 1));
    analyzed("val y: Int = 1\nval x: Int = y ?? 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidOperand, At("y", 2));
}

// Values dropped where Unit is expected

@("a dropped call that is itself wrong is reported once, not for its result as well")
unittest
{
    analyzed("def main(): Unit {\n    print(1, 2)\n}").shouldReport(DiagnosticCode.UnsatisfiedBound, At("print", 1));
}

@("type checking reports a value dropped where Unit is expected, wherever it lands")
unittest
{
    enum number = "def number(): Int => 1\n";
    analyzed(number ~ "def a(): Unit { number() }\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("number()", 2));
    analyzed(number ~ "def b(): Unit => number()\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("number()", 2));
    analyzed("def c(x: Bool): Unit {\n    if x { 1 } else { () }\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("1", 1));
    analyzed(number ~ "def d(x: Bool): Unit {\n    if x => number()\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("number()", 2));
    analyzed(number ~ "def e(x: Bool): Unit {\n    while x { number() }\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("number()", 2));
    analyzed("def f(): Unit {\n    for x in [1] { x }\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("x", 2));
    analyzed("def g(): Unit {\n    val k = (x: Int): Unit => x\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("x", 2));
    analyzed(number ~ "def each(xs: [Int], f: (Int) -> Unit): Unit {\n    for x in xs { f(x) }\n}\ndef k(): Unit {\n    each([1], x => number())\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("number()", 2));
    analyzed(number ~ "def h(x: Int): Unit {\n    match x {\n        1 => number()\n        _ => ()\n    }\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At("number()", 2));
    analyzed(number ~ `def a(): Unit { _ = number() }
def c(x: Bool): Unit {
    if x { _ = 1 } else { _ = "text" }
}
def d(x: Bool): Unit {
    if x { _ = number() }
    while x { _ = number() }
}
def main(): Unit => ()`).shouldHaveNoDiagnostics();
}

@("type checking still needs Unit where nothing's a block's value")
unittest
{
    analyzed("def number(): Int => 1\ndef main(): Unit {\n    val x: Unit = number()\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("number()", 2));
    analyzed("def main(): Unit {\n    return 1\n}").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    analyzed(`def main(): Unit {
    val x: Unit = { 1 }
}`).shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

// If, while, blocks, and Never

@("type checking gives an if with an else the type its branches share")
unittest
{
    auto a = analyzed(`def f(c: Bool): Int => if c => 1 else 2
def main(): Unit => ()`);
    a.shouldHaveType("if c => 1 else 2", "Int");
    a.shouldHaveNoDiagnostics();
}

@("type checking gives an if without an else the type Unit")
unittest
{
    auto a = analyzedMain("if true => print(1)");
    a.shouldHaveType("if true => print(1)", "Unit");
    a.shouldHaveNoDiagnostics();
}

@("type checking reports an if whose branches have different types, at the if")
unittest
{
    analyzedMain(`print(if true => false else "a")`).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Branches have different types `Bool` and `String`");
    analyzedMain(`print(if true => false else "a")`).shouldReport(DiagnosticCode.TypeMismatch, At("if", 1));
    // A literal takes the type of the branch that has one, so it's what's reported.
    analyzedMain(`print(if true => 1 else "a")`).shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

@("type checking reports a condition that isn't a Bool")
unittest
{
    analyzedMain("print(if 1 => 2 else 3)").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    analyzedMain("while 1 { }").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

@("type checking gives a block ending in return the type Never, so the other branch decides the if")
unittest
{
    auto a = analyzed(`def f(c: Bool): Int {
    val v = if c { return 1 } else { 2 }
    v
}
def main(): Unit => ()`);
    a.shouldHaveType("{ return 1 }", "Never");
    a.shouldHaveType("if c { return 1 } else { 2 }", "Int");
    a.shouldDeclareType(At("v", 1), "Int");
    a.shouldHaveNoDiagnostics();
}

@("type checking accepts a function body that ends in a return statement")
unittest
{
    analyzed(`def f(c: Bool): Int {
    if c {
        return 1
    }
    return 2
}
def main(): Unit => ()`).shouldHaveNoDiagnostics();
}

@("type checking gives a block its last expression's type, or Unit")
unittest
{
    auto a = analyzedMain(`val n = { 1 }
    val u = { val x = 1 }`);
    a.shouldHaveType("{ 1 }", "Int");
    a.shouldHaveType("{ val x = 1 }", "Unit");
    a.shouldHaveNoDiagnostics();
}

// Names, modules, and cascades

@("type checking gives a module-qualified function its declared type")
unittest
{
    auto a = analyzed("import geo.shapes\ndef main(): Unit => print(geo.shapes.area(2, 3))", shapes);
    a.shouldHaveType("geo.shapes.area", "(Float, Float) -> Float");
    a.shouldHaveType("geo.shapes.area(2, 3)", "Float");
    a.shouldHaveNoDiagnostics();
}

@("type checking reports a member that the value's type doesn't have, at the value")
unittest
{
    analyzedMain("val x = 1\n    print(x.size)").shouldReport(DiagnosticCode.UnknownMember, At("x", 2));
}

@("type checking doesn't report again where name resolution already did")
unittest
{
    analyzedMain("print(nope + 1)").shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzedMain("print(nope(1))").shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzedMain("print(-nope)").shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzed("import geo.shapes\ndef main(): Unit => print(geo.shapes.nope(1))", shapes)
        .shouldReport(DiagnosticCode.UnknownModuleMember, At("geo", 2));
    analyzed("import geo.shapes\ndef main(): Unit => print(geo.shapes + 1)", shapes)
        .shouldReport(DiagnosticCode.ModuleIsNotAValue, At("geo", 2));
}

@("type checking gives every expression in a program a type")
unittest
{
    auto a = analyzed(`def f(x: Int, y: Float): Float {
    mutable val total = y
    while total < 10.0 {
        total = total + 1
    }
    if x > 2 => total * 2 else -total
}
def main(): Unit {
    print(f(1, 2))
    print(if true { "a" } else { "b" })
}`);
    a.shouldHaveNoDiagnostics();
    a.shouldTypeEveryExpression();
}

// Declared types

@("type checking gives a param, local or function its declared type")
unittest
{
    auto a = analyzed(`type Point(x: Int)
type Marker
def f(p: Point, m: Marker, maybe: Point?): Point {
    val q = p
    q
}
def main(): Unit => ()`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("p", 1), "Point");
    a.shouldDeclareType(At("m", 1), "Marker");
    a.shouldDeclareType(At("maybe", 1), "Point?");
    a.shouldDeclareType(At("q", 1), "Point");
    a.shouldDeclareType(At("f", 1), "(Point, Marker, Point?) -> Point");
}

@("type checking treats a declared type by name, so the same fields don't make the same type")
unittest
{
    analyzed(`type Meters(value: Int)
type Feet(value: Int)
def f(m: Meters): Unit => ()
def g(x: Feet): Unit => f(x)
def main(): Unit => ()`)
        .shouldReport(DiagnosticCode.TypeMismatch, At("x", 2));
}

@("type checking keeps same-named types in different modules apart")
unittest
{
    auto files = ["lib.ag": "module lib\ntype Point(x: Int)"];
    analyzed(`import lib
type Point(x: Int)
def f(p: Point): Unit => ()
def g(q: lib.Point): Unit => f(q)
def main(): Unit => ()`, files)
        .shouldReport(DiagnosticCode.TypeMismatch, At("q", 2));
}

@("type checking treats plain and qualified names for a type as the same type")
unittest
{
    auto files = ["lib.ag": "module lib\ntype Point(x: Int)"];
    analyzed(`import lib
def f(p: Point): Unit => ()
def g(q: lib.Point): Unit => f(q)
def main(): Unit => ()`, files)
        .shouldHaveNoDiagnostics();
}

// Constructing declared types

/// `body` as the body of `main`, with `Point` and `Origin` declared.
private Analyzed analyzedWithTypes(string body)
{
    return analyzed("type Point(x: Int, y: Int)\ntype Origin\ndef main(): Unit {\n" ~ body ~ "\n}");
}

@("type checking gives a constructor a function type, and a construction the declared type")
unittest
{
    auto a = analyzedWithTypes(`val p = Point(1, 2)
    val make = Point`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("Point", 2, "(Int, Int) -> Point");
    a.shouldHaveType("Point(1, 2)", "Point");
    a.shouldDeclareType(At("p", 1), "Point");
    a.shouldDeclareType(At("make", 1), "(Int, Int) -> Point");
    a.shouldTypeEveryExpression();
}

@("type checking gives a marker's name the marker type, since it's already a value")
unittest
{
    auto a = analyzedWithTypes(`val o = Origin`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("Origin", 2, "Origin");
    a.shouldDeclareType(At("o", 1), "Origin");
}

@("type checking reports a marker called like a function")
unittest
{
    analyzedWithTypes(`val o = Origin()`).shouldReport(DiagnosticCode.NotCallable, At("Origin", 2));
}

@("type checking reports a construction with the wrong number of arguments")
unittest
{
    analyzedWithTypes(`val p = Point(1)`).shouldReport(DiagnosticCode.WrongArgumentCount, At("Point", 2));
    analyzedWithTypes(`val p = Point(1, 2, 3)`).shouldReport(DiagnosticCode.WrongArgumentCount, At("Point", 2));
    analyzedWithTypes(`val p = Point()`).shouldReport(DiagnosticCode.WrongArgumentCount, At("Point", 2));
}

@("type checking checks each constructor argument against its field")
unittest
{
    analyzedWithTypes(`val p = Point(1, "a")`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzed(`type Meters(value: Int)
type Feet(value: Int)
def main(): Unit {
    val feet = Feet(1)
    val meters = Meters(feet)
}`).shouldReport(DiagnosticCode.TypeMismatch, At("feet", 2));
}

@("type checking adapts an integer literal to a Float field, but not an Int value")
unittest
{
    enum box = "type Box(value: Float)\ndef main(): Unit {\n";
    analyzed(box ~ "    val b = Box(1)\n}").shouldHaveNoDiagnostics();
    analyzed(box ~ "    val i = 1\n    val b = Box(i)\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("i", 2));
}

@("type checking promotes a constructor argument to an option field")
unittest
{
    analyzed("type Box(value: Int?)\ndef main(): Unit {\n    val b = Box(1)\n}").shouldHaveNoDiagnostics();
}

@("type checking finds constructors and fields of types declared later")
unittest
{
    auto a = analyzed(`def main(): Unit {
    val line = Line(Point(1))
    val v = line.start.x
}
type Line(start: Point)
type Point(x: Int)`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("line", 1), "Line");
    a.shouldDeclareType(At("v", 1), "Int");
}

@("type checking accepts a type whose fields refer back to it")
unittest
{
    auto a = analyzed(`type Node(value: Int, next: Node?)
def push(v: Int, n: Node): Node => Node(v, n)
def rest(n: Node): Node? => n.next
def main(): Unit => ()`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("Node", 5, "(Int, Node?) -> Node");
    a.shouldHaveType("n.next", "Node?");
}

@("type checking treats plain and qualified constructors as the same type")
unittest
{
    auto files = ["geo.ag": "module geo\ntype Point(x: Int)\ntype Origin"];
    auto a = analyzed(`import geo
def same(p: geo.Point, o: geo.Origin): Unit => ()
def main(): Unit {
    same(Point(1), Origin)
    same(geo.Point(2), geo.Origin)
}`, files);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("Point(1)", "Point");
    a.shouldHaveType("geo.Point(2)", "Point");
    a.shouldHaveType("geo.Origin", 2, "Origin");
}

@("type checking keeps same-named imported and local constructions apart")
unittest
{
    auto files = ["geo.ag": "module geo\ntype Point(x: Int)"];
    analyzed(`import geo
type Point(y: Int)
def own(p: Point): Unit => ()
def main(): Unit {
    own(geo.Point(1))
}`, files).shouldReport(DiagnosticCode.TypeMismatch, At("geo", 2));
}

// Reading fields

@("type checking gives a field read the field's declared type")
unittest
{
    auto a = analyzed(`type Mixed(count: Int, ratio: Float, name: String, maybe: Int?, f: (Int) -> Bool)
def read(m: Mixed): Unit {
    val a = m.count
    val b = m.ratio
    val c = m.name
    val d = m.maybe
    val e = m.f
    val g = m.f(1)
}
def main(): Unit => ()`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("a", 1), "Int");
    a.shouldDeclareType(At("b", 1), "Float");
    a.shouldDeclareType(At("c", 1), "String");
    a.shouldDeclareType(At("d", 1), "Int?");
    a.shouldDeclareType(At("e", 1), "(Int) -> Bool");
    a.shouldDeclareType(At("g", 1), "Bool");
}

@("type checking reads fields through other fields and from any expression")
unittest
{
    auto a = analyzed(`type Point(x: Int)
type Line(start: Point)
def make(): Line => Line(Point(1))
def main(): Unit {
    val line = make()
    val fromChain = line.start.x
    val fromCall = make().start
    val fromConstruction = Point(2).x
}`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("fromChain", 1), "Int");
    a.shouldDeclareType(At("fromCall", 1), "Point");
    a.shouldDeclareType(At("fromConstruction", 1), "Int");
    a.shouldTypeEveryExpression();
}

@("type checking finds a field by the object's type, so types can reuse a field name")
unittest
{
    auto a = analyzed(`type Count(value: Int)
type Label(value: String)
def main(): Unit {
    val n = Count(1).value
    val s = Label("a").value
}`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("n", 1), "Int");
    a.shouldDeclareType(At("s", 1), "String");
}

@("type checking keeps field names apart from locals and functions")
unittest
{
    analyzed(`type Point(x: Int, main: Int)
def main(): Unit {
    val x = Point(1, 2).x
    val y = Point(1, 2).main
}`).shouldHaveNoDiagnostics();
}

@("type checking reads the fields of an imported type")
unittest
{
    auto files = ["geo.ag": "module geo\ntype Point(x: Int)"];
    auto a = analyzed("import geo\ndef main(): Unit {\n    val v = geo.Point(1).x\n}", files);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("v", 1), "Int");
}

@("type checking reports a field the type doesn't have, at the start of the read")
unittest
{
    analyzedWithTypes(`val p = Point(1, 2)
    val v = p.nope`).shouldReport(DiagnosticCode.UnknownMember, At("p", 2));
    analyzedWithTypes(`val v = Origin.x`).shouldReport(DiagnosticCode.UnknownMember, At("Origin", 2));
    // The constructor is a function, not an instance.
    analyzedWithTypes(`val v = Point.x`).shouldReport(DiagnosticCode.UnknownMember, At("Point", 2));
}

@("type checking doesn't read a field through an option")
unittest
{
    analyzed(`type Point(x: Int)
def f(maybe: Point?): Int => maybe.x
def main(): Unit => ()`).shouldReport(DiagnosticCode.UnknownMember, At("maybe", 2));
}

// Assigning to bindings and fields: the binding decides, not the type

private enum lineTypes = "type Point(x: Int)\ntype Line(start: Point)\n";

@("type checking accepts an assignment to a field through a mutable binding")
unittest
{
    analyzedWithTypes(`mutable val p = Point(1, 2)
    p.x = 3`).shouldHaveNoDiagnostics();
    analyzed(lineTypes ~ "def main(): Unit {\n    mutable val line = Line(Point(1))\n    line.start.x = 2\n}")
        .shouldHaveNoDiagnostics();
}

@("type checking reports an assignment to a field through an immutable binding")
unittest
{
    analyzedWithTypes(`val p = Point(1, 2)
    p.x = 3`).shouldReport(DiagnosticCode.AssignToImmutable, At("p", 2));
    analyzed(lineTypes ~ "def main(): Unit {\n    val line = Line(Point(1))\n    line.start.x = 2\n}")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("line", 2));
    analyzed(lineTypes ~ "def f(p: Point): Unit {\n    p.x = 2\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("p", 2));
}

@("type checking reports an assignment to an immutable binding")
unittest
{
    analyzedWithTypes(`val x = 1
    x = 2`).shouldReport(DiagnosticCode.AssignToImmutable, At("x", 3));
    analyzed("def f(n: Int): Unit {\n    n = 2\n}\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("n", 2));
}

@("type checking reports an assignment to a field of something that isn't a binding")
unittest
{
    analyzedWithTypes(`Point(1, 2).x = 3`).shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("Point", 2));
    analyzed(lineTypes ~ "def make(): Point => Point(1)\ndef main(): Unit {\n    make().x = 2\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("make", 2));
}

@("type checking checks the value assigned to a field against the field's type")
unittest
{
    analyzedWithTypes(`mutable val p = Point(1, 2)
    p.x = "a"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("type checking reports an assignment to a field the type doesn't have")
unittest
{
    analyzedWithTypes(`mutable val p = Point(1, 2)
    p.nope = 3`).shouldReport(DiagnosticCode.UnknownMember, At("p", 2));
}

@("type checking accepts rebinding a mutable binding to a new value")
unittest
{
    analyzedWithTypes(`mutable val p = Point(1, 2)
    p = Point(3, 4)`).shouldHaveNoDiagnostics();
}

@("type checking reports an assignment to something that isn't a binding at all")
unittest
{
    auto files = ["geo.ag": "module geo\ndef f(): Int => 1"];
    analyzed("def f(): Int => 1\ndef g(): Int => 2\ndef main(): Unit {\n    f = g\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("f", 2));
    analyzed("import geo\ndef main(): Unit {\n    geo.f = geo.f\n}", files)
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("geo", 2));
}

private Analyzed analyzedEquality(string declarations, string operands = "a: T, b: T")
{
    return analyzed(declarations ~ "\ndef same(" ~ operands ~ "): Bool => a == b\ndef main(): Unit => ()");
}

@("type checking accepts == on a type whose fields can all be compared")
unittest
{
    analyzedEquality("type T(i: Int, f: Float, s: String, b: Bool, u: Unit)").shouldHaveNoDiagnostics();
    analyzedEquality("type Inner(i: Int)\ntype T(inner: Inner, marker: Marker)\ntype Marker").shouldHaveNoDiagnostics();
    analyzedEquality("type T(maybe: Int?)").shouldHaveNoDiagnostics();
    analyzedEquality("type T", "a: T, b: T").shouldHaveNoDiagnostics();
}

@("type checking accepts == on a type that contains itself")
unittest
{
    analyzedEquality("type T(next: T?)").shouldHaveNoDiagnostics();
    analyzedEquality("type T(other: U?)\ntype U(back: T?)").shouldHaveNoDiagnostics();
}

@("type checking gives == on a declared type the type Bool")
unittest
{
    auto a = analyzed("type T(i: Int)\ndef main(): Unit {\n    val same = T(1) == T(1)\n    val differs = T(1) != T(2)\n}");
    a.shouldHaveType("T(1) == T(1)", "Bool");
    a.shouldHaveType("T(1) != T(2)", "Bool");
    a.shouldHaveNoDiagnostics();
}

@("type checking compares function values, and types with one anywhere inside")
unittest
{
    analyzed("def f(): Int => 1\ndef main(): Unit {\n    print(f == f)\n    print(f != f)\n}").shouldHaveNoDiagnostics();
    analyzed("type T(i: Int)\ndef main(): Unit {\n    print(T == T)\n}").shouldHaveNoDiagnostics();
    analyzedEquality("type T(f: (Int) -> Int)").shouldHaveNoDiagnostics();
    analyzedEquality("type T(f: ((Int) -> Int)?)").shouldHaveNoDiagnostics();
    analyzedEquality("type Inner(f: () -> Int)\ntype T(inner: Inner)").shouldHaveNoDiagnostics();
    analyzedEquality("type T(next: T?, f: () -> Int)").shouldHaveNoDiagnostics();
}

@("a lambda written in a comparison is an error, as is one in a value an operand builds")
unittest
{
    enum prefix = "def f(x: Int): Int => x\ntype Box(run: (Int) -> Int)\ndef main(): Unit {\n    val g: (Int) -> Int = f\n";
    void rejects(string body, string lambda)
    {
        analyzed(prefix ~ body ~ "\n}").shouldReport(DiagnosticCode.LambdaInComparison, At(lambda, 1));
    }

    rejects("    _ = g == (x => f(x))", "x => f(x)");
    rejects("    _ = ((x: Int) => x) != g", "(x: Int) => x");
    rejects("    _ = Box(g) == Box(x => x)", "x => x");
    rejects("    _ = (g, 1) == (x => x, 1)", "x => x");
    rejects("    _ = [g] == [x => x]", "x => x");
    rejects("    _ = Some(g) == Some(x => x)", "x => x");
    analyzed("type Bad\n" ~ prefix ~ "    val r: ((Int) -> Int) ! Bad = Ok(g)\n    _ = r == Ok(x => x)\n}")
        .shouldReport(DiagnosticCode.LambdaInComparison, At("x => x", 1));
    // A lambda passed to a call is used to work out the value compared, and isn't part of it.
    analyzed("def apply(run: (Int) -> Int): Int => run(1)\n" ~ prefix ~ "    _ = apply(x => x + 1) == 2\n}").shouldHaveNoDiagnostics();
}

@("type checking reports == between different declared types with the same fields")
unittest
{
    analyzedEquality("type T(i: Int)\ntype U(i: Int)", "a: T, b: U").shouldReport(DiagnosticCode.InvalidOperand, At("a", 2));
}

@("type checking reports ordering comparisons on a declared type")
unittest
{
    analyzed("type T(i: Int)\ndef f(a: T, b: T): Bool => a < b\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidOperand, At("a", 2));
}

// Integer types

@("type checking treats Int64 and UInt64 as Int and UInt")
unittest
{
    auto a = analyzed("def f(a: Int64, b: UInt64): Int => a\ndef g(b: UInt): UInt64 => b\ndef main(): Unit => ()");
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("a", 1), "Int");
    a.shouldDeclareType(At("b", 1), "UInt");
}

@("an integer literal takes the type expected of it, and is otherwise an Int")
unittest
{
    auto a = analyzedMain(`val x: UInt8 = 200
    val y = x + 1
    val z = 2 * x
    val w = 7
    mutable val v: Int16 = 0
    v = 9
    print(y)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("200", "UInt8");
    a.shouldHaveType("1", "UInt8");
    a.shouldHaveType("2", "UInt8");
    a.shouldHaveType("7", "Int");
    a.shouldHaveType("9", "Int16");
}

@("an integer literal adapts through if arms and block values")
unittest
{
    auto a = analyzed(`def f(c: Bool): UInt8 {
    if c { return 1 }
    if c => 2 else 3
}
def g(): Int8 {
    val unused = 0
    -4
}
def main(): Unit => ()`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("2", "UInt8");
    a.shouldHaveType("3", "UInt8");
    a.shouldHaveType("-4", "Int8");
}

@("type checking reports a literal that doesn't fit its type")
unittest
{
    analyzedMain("val x: UInt8 = 256").shouldReport(DiagnosticCode.LiteralOutOfRange, At("256", 1));
    analyzedMain("val x: Int8 = 128").shouldReport(DiagnosticCode.LiteralOutOfRange, At("128", 1));
    analyzedMain("val x: Int8 = -129").shouldReport(DiagnosticCode.LiteralOutOfRange, At("129", 1));
    analyzedMain("val x: UInt8 = -1").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1", 1));
    analyzedMain("val x: UInt8 = -0").shouldReport(DiagnosticCode.LiteralOutOfRange, At("0", 1));
    analyzedMain("val x = 9223372036854775808").shouldReport(DiagnosticCode.LiteralOutOfRange, At("9223372036854775808", 1));
    analyzedMain("val x = 0x8000000000000000").shouldReport(DiagnosticCode.LiteralOutOfRange, At("0x8000000000000000", 1));
    analyzedMain("val x: UInt = 18446744073709551616").shouldReport(DiagnosticCode.LiteralOutOfRange, At("18446744073709551616", 1));
    analyzedMain("val x: UInt8 = 200\nval y = x + 300").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedMain("print(UInt8(256))").shouldReport(DiagnosticCode.LiteralOutOfRange, At("256", 1));
    analyzedMain("print(UInt8(-1))").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1", 1));
}

@("the boundary literals of each type are accepted")
unittest
{
    analyzedMain(`val a: Int8 = -128
    val b: Int8 = 127
    val c: UInt8 = 255
    val d: Int = -9223372036854775808
    val e = 9223372036854775807
    val f: UInt = 18446744073709551615
    val g: Float = 18446744073709551615`).shouldHaveNoDiagnostics();
}

@("integers of different types don't mix without a conversion")
unittest
{
    analyzedMain("val a: UInt8 = 1\nval b: Int = 2\nprint(a + b)").shouldReport(DiagnosticCode.InvalidOperand, At("a + b", 1));
    analyzedMain("val a: UInt8 = 1\nval b: Int16 = 2\nprint(a < b)").shouldReport(DiagnosticCode.InvalidOperand, At("a < b", 1));
    analyzedMain("val a: UInt8 = 1\nval b: Int = 2\nprint(a == b)").shouldReport(DiagnosticCode.InvalidOperand, At("a == b", 1));
    analyzedMain("val a: UInt8 = 1\nval b: Int = a").shouldReport(DiagnosticCode.TypeMismatch, At("a", 2));
    analyzed("def f(x: UInt8): Unit => ()\ndef main(): Unit {\n    val n = 1\n    f(n)\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("n", 2));
    analyzedMain("val a: UInt8 = 1\nval b: Float = a").shouldReport(DiagnosticCode.TypeMismatch, At("a", 2));
}

@("bit and wrapping operators need integers of one type")
unittest
{
    analyzedMain("print(1.5 & 1)").shouldReport(DiagnosticCode.InvalidOperand, At("1.5", 1));
    analyzedMain("print(1 | 1.5)").shouldReport(DiagnosticCode.InvalidOperand, At("1.5", 1));
    analyzedMain("print(1.5 ^ 2.5)").shouldReport(DiagnosticCode.InvalidOperand, At("1.5", 1));
    analyzedMain("print(1.5 << 1)").shouldReport(DiagnosticCode.InvalidOperand, At("1.5", 1));
    analyzedMain("print(1.5 +% 1)").shouldReport(DiagnosticCode.InvalidOperand, At("1.5", 1));
    analyzedMain("print(true *% 1)").shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
    analyzedMain("print(~1.5)").shouldReport(DiagnosticCode.InvalidOperand, At("1.5", 1));
    analyzedMain("print(~true)").shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
    analyzedMain("val a: UInt8 = 1\nval b = 1\nprint(a & b)").shouldReport(DiagnosticCode.InvalidOperand, At("a & b", 1));
}

@("an unsigned value can't be negated")
unittest
{
    analyzedMain("val a: UInt8 = 1\nprint(-a)").shouldReport(DiagnosticCode.InvalidOperand, At("a", 2));
}

@("a Char is compared, ordered and converted to an integer, and isn't a number")
unittest
{
    auto a = analyzedMain(`val c = 'a'
    val n = Int(c)
    val u = UInt32(c)
    val s = String(c)
    print(c < 'b')
    print(c == 'a')
    print("{c}{n}{u}{s}")`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("'a'", "Char");

    analyzedMain(`print('a' + 1)`).shouldReport(DiagnosticCode.InvalidOperand, At("'a'", 1));
    analyzedMain(`print(-'a')`).shouldReport(DiagnosticCode.InvalidOperand, At("'a'", 1));
    analyzedMain(`print(Float('a'))`).shouldReport(DiagnosticCode.InvalidOperand, At("'a'", 1));
    analyzedMain(`val c: Char = 97`).shouldReport(DiagnosticCode.TypeMismatch, At("97", 1));
}

@("a constant can be a Char")
unittest
{
    auto a = analyzed("val mark: Char = 'x'\ndef main(): Unit {\n    print(mark)\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("mark", ConstChar('x'), "Char");
}

@("a conversion names any numeric type, and takes one number")
unittest
{
    auto a = analyzedMain(`val n = 1
    val b = UInt8(n)
    val c = Float(n)
    val d = Int(2.5)
    val e = UInt64(b)
    print(e)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("UInt8(n)", "UInt8");
    a.shouldHaveType("Float(n)", "Float");
    a.shouldHaveType("Int(2.5)", "Int");
    a.shouldHaveType("UInt64(b)", "UInt");

    analyzedMain(`print(Int("a"))`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a"`, 1));
    analyzedMain("print(Int(true))").shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
    analyzedMain("print(Int(1, 2))").shouldReport(DiagnosticCode.WrongArgumentCount, At("Int(1, 2)", 1));
    analyzedMain("print(Int())").shouldReport(DiagnosticCode.WrongArgumentCount, At("Int()", 1));
}

@("a conversion can't be used as a value, or built-in numeric types redeclared")
unittest
{
    analyzedMain("val f = Int").shouldReport(DiagnosticCode.UnknownName, At("Int", 1));
    analyzed("type UInt8(x: Int)\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("UInt8", 1));
}

// Top-level constants

/// The value and type sema gave the constant declared as the first occurrence of `name`.
private void shouldEvaluateTo(T)(const Analyzed a, string name, T expected, string type,
    string file = __FILE__, size_t line = __LINE__)
{
    auto symbol = occurrence(a.sources["main"], name, 1) in a.names["main"].declarations;
    if (symbol is null)
    {
        throw new AssertError(format("`%s` #1 isn't a declaration", name), file, line);
    }
    auto id = (*symbol).match!(
        (const Id!ConstDecl c) => c,
        (_) => Id!ConstDecl.init,
    );
    if (!id.isValid)
    {
        throw new AssertError(format("`%s` #1 isn't a constant", name), file, line);
    }
    auto actualType = a.analysis.types.describe(a.analysis.typeOf(id));
    if (actualType != type)
    {
        throw new AssertError(format("`%s` has type %s, expected %s", name, actualType, type), file, line);
    }
    auto value = a.analysis.valueOf(id);
    if (!value.has!(const T) || value.get!(const T) != expected)
    {
        throw new AssertError(format("`%s` is %s, expected %s", name, value, expected), file, line);
    }
}

private Analyzed analyzedConstants(string declarations)
{
    return analyzed(declarations ~ "\ndef main(): Unit => ()");
}

@("type checking gives a constant its annotated type, wherever it's used")
unittest
{
    auto a = analyzed("val limit: UInt8 = 255\ndef main(): Unit {\n    val x = limit\n    print(x)\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("limit", 2, "UInt8");
    a.shouldEvaluateTo("limit", ConstUInt(255), "UInt8");
}

@("a constant evaluates to the value of each primitive type")
unittest
{
    auto a = analyzedConstants(`val b: Bool = true
val i: Int = 1
val u: UInt = 18446744073709551615
val f: Float = 1.5
val s: String = "text"
val n: Unit = ()`);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("b", true, "Bool");
    a.shouldEvaluateTo("i", ConstInt(1), "Int");
    a.shouldEvaluateTo("u", ConstUInt(ulong.max), "UInt");
    a.shouldEvaluateTo("f", 1.5, "Float");
    a.shouldEvaluateTo("s", "text", "String");
    a.shouldEvaluateTo("n", ConstUnit(), "Unit");
}

@("a String constant can be built with `~`, keeping every byte")
unittest
{
    auto a = analyzedConstants(`val first: String = "sil"
val whole: String = first ~ "ver" ~ ""
val nul: String = "a\0" ~ "b"
val empty: String = "" ~ ""`);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("whole", "silver", "String");
    a.shouldEvaluateTo("nul", "a\0b", "String");
    a.shouldEvaluateTo("empty", "", "String");
}

@("String constants compare by unsigned bytes, then length")
unittest
{
    auto a = analyzedConstants(`val less: Bool = "a" < "b"
val notLess: Bool = "b" < "a"
val prefix: Bool = "app" < "apple"
val atMost: Bool = "a" <= "a"
val atLeast: Bool = "a" >= "b"
val greater: Bool = "é" > "z"
val nul: Bool = "a\0b" == "a\0c"`);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("less", true, "Bool");
    a.shouldEvaluateTo("notLess", false, "Bool");
    a.shouldEvaluateTo("prefix", true, "Bool");
    a.shouldEvaluateTo("atMost", true, "Bool");
    a.shouldEvaluateTo("atLeast", false, "Bool");
    a.shouldEvaluateTo("greater", true, "Bool");
    a.shouldEvaluateTo("nul", false, "Bool");
}

@("a literal initializer adapts to the constant's type, and is range-checked against it")
unittest
{
    auto a = analyzedConstants("val limit: UInt8 = 255\nval low: Int8 = -128\nval min: Int = -9223372036854775808\nval whole: Float = 3\nval signed: Float = -3");
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("limit", ConstUInt(255), "UInt8");
    a.shouldEvaluateTo("low", ConstInt(-128), "Int8");
    a.shouldEvaluateTo("min", ConstInt(long.min), "Int");
    a.shouldEvaluateTo("whole", 3.0, "Float");
    a.shouldEvaluateTo("signed", -3.0, "Float");

    analyzedConstants("val x: UInt8 = 256").shouldReport(DiagnosticCode.LiteralOutOfRange, At("256", 1));
    analyzedConstants("val x: Int8 = 128").shouldReport(DiagnosticCode.LiteralOutOfRange, At("128", 1));
    analyzedConstants("val x: Int8 = -129").shouldReport(DiagnosticCode.LiteralOutOfRange, At("129", 1));
    analyzedConstants("val x: UInt8 = -1").shouldReport(DiagnosticCode.LiteralOutOfRange, At("1", 1));
    analyzedConstants("val x: Int = 99999999999999999999").shouldReport(DiagnosticCode.LiteralOutOfRange, At("99999999999999999999", 1));
}

@("literal arithmetic adapts to a constant's type, and values never convert")
unittest
{
    auto adapted = analyzedConstants("val x: UInt8 = 1 + 2\nval y: Float = 7 / 2");
    adapted.shouldHaveNoDiagnostics();
    adapted.shouldHaveType("7", 1, "Float");
    analyzedConstants("val x: UInt8 = 200 + 100").shouldReport(DiagnosticCode.ConstantEvaluationFailed, At("200", 1));
    analyzedConstants("val a: Int = 1\nval b: UInt8 = a").shouldReport(DiagnosticCode.TypeMismatch, At("a", 2));
    analyzedConstants(`val x: Int = "text"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"text"`, 1));
    analyzedConstants("val x: Bool = !1").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

@("a literal beside a constant takes its type")
unittest
{
    auto a = analyzedConstants("val m: UInt8 = 200\nval sum: UInt8 = m + 55\nval d: Float = 1.0 / 4");
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("sum", ConstUInt(255), "UInt8");
    a.shouldEvaluateTo("d", 0.25, "Float");
}

@("a constant may name another, in any order, and across modules")
unittest
{
    auto a = analyzed("import lib.values\nval total: Int = doubled + lib.values.base\nval doubled: Int = base * 2\ndef main(): Unit => ()",
        ["lib/values.ag": "module lib.values\nval base: Int = 21"]);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("total", ConstInt(63), "Int");
}

@("an initializer must be a constant expression")
unittest
{
    void shouldBeNonConstant(string initializer, At at, string file = __FILE__, size_t line = __LINE__)
    {
        analyzed("type Point(x: Int)\ntype Marker\ndef f(): Int => 1\nval k: Int = 1\nval x: Int = "
                ~ initializer ~ "\ndef main(): Unit => ()")
            .shouldReport(DiagnosticCode.NonConstantInitializer, at, file, line);
    }

    shouldBeNonConstant("f()", At("f", 2));
    shouldBeNonConstant("f", At("f", 2));
    shouldBeNonConstant("Int8(1)", At("Int8", 1));
    shouldBeNonConstant("if true => 1 else 2", At("if", 1));
    shouldBeNonConstant("{ 1 }", At("{", 1));
    shouldBeNonConstant("{ val y = 1\ny }", At("{", 1));
    shouldBeNonConstant("{ return 1 }", At("{", 1));
    shouldBeNonConstant("while false { }", At("while", 1));
    shouldBeNonConstant("Point(1).x", At("Point", 2));
    shouldBeNonConstant("f().x", At("f", 2));
    shouldBeNonConstant("[1].length", At("[1]", 1));
    shouldBeNonConstant("Point(f()).x", At("Point", 2));
    shouldBeNonConstant("Point(1) with (x = 2)", At("Point(1) with", 1));
    shouldBeNonConstant("match k { _ => 1 }", At("match", 1));
    shouldBeNonConstant("1 + f()", At("f", 2));
    shouldBeNonConstant("-f()", At("f", 2));
}

@("a constant can be a product, marker, sum, tuple or option, and a field of one is a constant")
unittest
{
    auto a = analyzedConstants("type Point(x: Int, y: Int)\ntype Suit = Clubs | Hearts\n"
        ~ "val origin: Point = Point(3, 4)\nval trump: Suit = Hearts\nval pair: (Int, Point?) = (1, origin)\n"
        ~ "val doubled: Int = origin.y * 2\nval none: Point? = None\nval small: (UInt8, Float) = (200, 1)");
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("doubled", ConstInt(8), "Int");
}

@("what a constant can't be, or be built from, is reported where it's written")
unittest
{
    enum point = "type Point(x: Int, y: Int)\ndef opAdd(a: Point, b: Point): Point => a\nval origin: Point = Point(0, 0)\n";
    analyzedConstants(point ~ "val same: Bool = origin == origin")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("origin", 2));
    analyzedConstants(point ~ `val shown: String = "{origin}"`)
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("origin", 2));
    analyzedConstants(point ~ "val sum: Point = origin + origin")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("origin + origin", 1));
    analyzedConstants(point ~ "val x: Int = Point(1, 2).x")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("Point(1, 2)", 1));
    analyzedConstants(point ~ "val moved: Point = origin with (x = 1)")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("origin with", 1));
    analyzedConstants(point ~ "val first: Point = Point(second.x, 0)\nval second: Point = Point(first.y, 1)")
        .shouldReport(DiagnosticCode.ConstantCycle, At("first", 2));
    analyzedConstants(point ~ "val pair: (Bool, Bool) = (true, false)\nval same: Bool = pair == pair")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("pair", 2));
    analyzedConstants("type Poly(points: [Int])\nval p: (Int, Poly?) = (1, None)")
        .shouldReport(DiagnosticCode.InvalidConstantType, At("(Int, Poly?)", 1));
    analyzedConstants("type Shape = Poly(points: [Int]) | Circle(radius: Float)\nval c: Shape = Circle(1.0)")
        .shouldReport(DiagnosticCode.InvalidConstantType, At("Shape", 2));
    analyzedConstants("native type File\ntype Held(file: File)\nval h: Held? = None")
        .shouldReport(DiagnosticCode.InvalidConstantType, At("Held?", 1));
    analyzedConstants("private type Secret(code: Int)\nval s: Secret = Secret(1)")
        .shouldReport(DiagnosticCode.PrivateTypeExposed, At("Secret", 2));
    analyzedConstants("private type Secret(code: Int)\nprivate val s: Secret = Secret(1)").shouldHaveNoDiagnostics();
}

@("what a sum with shared fields refuses is reported where it's written, once")
unittest
{
    enum planet = "type Planet(mass: Float) = Mercury(3.3e23) | Earth(5.97e24)\n";
    analyzedConstants("type P(a: Int, b: Int) = A(1) | B(1, 2)").shouldReport(DiagnosticCode.WrongArgumentCount, At("A", 1));
    analyzedConstants("type P(a: Int) = A(1, 2) | B(1)").shouldReport(DiagnosticCode.WrongArgumentCount, At("A", 1));
    analyzedConstants("type P(a: Int) = A() | B(1)").shouldReport(DiagnosticCode.WrongArgumentCount, At("A", 1));
    analyzedConstants(`type P(a: Int) = A(1) | B("b")`).shouldReport(DiagnosticCode.TypeMismatch, At(`"b"`, 1));
    analyzedConstants("def f(): Int => 1\ntype P(a: Int) = A(1) | B(f())").shouldReport(DiagnosticCode.NonConstantInitializer, At("f()", 2));
    analyzedConstants("type P(a: Int) = A(1) | B").shouldReport(DiagnosticCode.InvalidSumMember, At("B", 1));
    analyzedConstants("type P = A(1) | B").shouldReport(DiagnosticCode.InvalidSumMember, At("A", 1));
    analyzedConstants("type P() = A | B").shouldReport(DiagnosticCode.TypeEmptyParens, At("P", 1));
    analyzedConstants("type P(a: Int, a: Int) = A(1, 2)").shouldReport(DiagnosticCode.DuplicateField, At("a", 2));
    analyzedConstants("type P<T>(a: Int) = A(1) | B(2)").shouldReport(DiagnosticCode.NotSupportedYet, At("P", 1));
    analyzedConstants("type P(a: Int) = A(1) | B(b: Int)").shouldReport(DiagnosticCode.InvalidSumMember, At("B", 1));
    analyzedConstants("type Q(a: Float)\ntype P(a: Int) = A(1) | :Q").shouldReport(DiagnosticCode.TypeMismatch, At("Q", 2));
    analyzedConstants("type Q(a: Int?)\ntype P(a: Int) = A(1) | :Q").shouldReport(DiagnosticCode.TypeMismatch, At("Q", 2));
    analyzedConstants("type Q(b: Int, c: Int)\ntype P(a: Int, d: Int) = A(1, 2) | :Q").shouldReport(DiagnosticCode.InvalidSumMember, At("Q", 2));
    analyzedConstants("type P(a: Int) = A(1) | :Int?").shouldReport(DiagnosticCode.InvalidSumMember, At("Int?", 1));
    analyzedConstants("type Q = X | Y\ntype P(a: Int) = A(1) | :Q").shouldReport(DiagnosticCode.InvalidSumMember, At("Q", 2));
    analyzedConstants("type Q\ntype P(a: Int) = A(1) | :Q").shouldReport(DiagnosticCode.InvalidSumMember, At("Q", 2));
    analyzedConstants("type P(xs: [Int]) = A([1])").shouldReport(DiagnosticCode.InvalidConstantType, At("[Int]", 1));
    analyzedConstants("type P(next: (Int, P?)) = A((1, None))").shouldReport(DiagnosticCode.InvalidConstantType, At("(Int, P?)", 1));
    analyzedConstants("type Q(n: Q?, a: Int)\ntype P(n: Q?) = A(None) | :Q").shouldReport(DiagnosticCode.InvalidConstantType, At("Q?", 2));
    analyzedConstants("type P(a: Float, b: Float) = A(B.a, 1.0) | B(A.b, 2.0)").shouldReport(DiagnosticCode.ConstantCycle, At("A", 2));
    analyzedConstants("type P(a: Int) = A(1) | B(1 / 0)").shouldReport(DiagnosticCode.ConstantEvaluationFailed, At("1 / 0", 1));
    analyzedConstants(planet ~ "val r: Float = Mercury.radius").shouldReport(DiagnosticCode.UnknownMember, At("Mercury.radius", 1));
    analyzed(planet ~ "def main(): Unit {\n    mutable val p: Planet = Earth\n    p.mass = 1.0\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("p.mass", 1));
    analyzed(planet ~ "def main(): Unit {\n    val p: Planet = Earth\n    print(p with (mass = 1.0))\n}")
        .shouldReport(DiagnosticCode.UnknownMember, At("mass = 1.0", 1));
    analyzed(planet ~ "def main(): Unit {\n    val p: Planet = Earth\n    print(p.radius)\n}")
        .shouldReport(DiagnosticCode.UnknownMember, At("p.radius", 1));
    analyzedConstants(planet ~ "val m: Float = Mercury.mass\nval home: Planet = Earth\nval n: Float = home.mass").shouldHaveNoDiagnostics();
    analyzedConstants("type Q(b: Int, a: Int)\ntype P(a: Int) = A(1) | :Q | C(c: Bool, a: Int)\nval q: P = Q(1, 2)\nval n: Int = q.a")
        .shouldHaveNoDiagnostics();
}

@("values on a member of a sum with no shared fields are refused once, without resolving them")
unittest
{
    analyzedConstants("type S = A(Int) | B").shouldReport(DiagnosticCode.InvalidSumMember, At("A", 1));
    analyzedConstants("type S = A(nothing) | B").shouldReport(DiagnosticCode.InvalidSumMember, At("A", 1));
}

@("a constant that names itself is a cycle, reported once at the use")
unittest
{
    analyzedConstants("val a: Int = a").shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));
    analyzedConstants("val a: Int = a + a").shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));
}

@("two constants naming each other are a cycle, reported once at the use that closes it")
unittest
{
    analyzedConstants("val a: Int = b\nval b: Int = a").shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));
    analyzedConstants("val a: Int = b + 1\nval b: Int = c\nval c: Int = a")
        .shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));

    // `c` closes two different cycles here, each of which needs fixing.
    assert(analyzedConstants("val a: Int = b\nval b: Int = c\nval c: Int = a + b").collector.diagnostics.length == 2);
}

@("a cycle can run through modules")
unittest
{
    analyzed("import a\ndef main(): Unit => ()", [
        "a.ag": "module a\nimport b\nval y: Int = b.z",
        "b.ag": "module b\nimport a\nval z: Int = a.y",
    ]).shouldReport(DiagnosticCode.ConstantCycle, At("a", 2, "b"));
}

@("a short-circuited operand can't hide a cycle, or a failure in a constant it names")
unittest
{
    analyzedConstants("val a: Bool = false && a").shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));
    analyzedConstants("val a: Bool = true || b\nval b: Bool = 1 / 0 == 0")
        .shouldReport(DiagnosticCode.ConstantEvaluationFailed, At("1", 1));
}

@("a short-circuited operand isn't evaluated, as at runtime")
unittest
{
    auto a = analyzedConstants("val p: Bool = false && 1 / 0 == 0\nval q: Bool = true || 1 / 0 == 0\nval r: Bool = true && false\nval s: Bool = false || true");
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("p", false, "Bool");
    a.shouldEvaluateTo("q", true, "Bool");
    a.shouldEvaluateTo("r", false, "Bool");
    a.shouldEvaluateTo("s", true, "Bool");
}

@("arithmetic in an initializer that would panic at runtime is a compile-time error")
unittest
{
    void shouldFail(string declarations, At at, string file = __FILE__, size_t line = __LINE__)
    {
        analyzedConstants(declarations).shouldReport(DiagnosticCode.ConstantEvaluationFailed, at, file, line);
    }

    shouldFail("val x: Int = 9223372036854775807 + 1", At("9223372036854775807", 1));
    shouldFail("val x: Int = 4611686018427387904 * 2", At("4611686018427387904", 1));
    shouldFail("val m: Int8 = 127\nval x: Int8 = m + 1", At("m", 2));
    shouldFail("val m: Int8 = 127\nval x: Int8 = m * 2", At("m", 2));
    shouldFail("val m: UInt8 = 0\nval x: UInt8 = m - 1", At("m", 2));
    shouldFail("val m: UInt = 18446744073709551615\nval x: UInt = m + 1", At("m", 2));
    shouldFail("val x: Int = 1 / 0", At("1", 1));
    shouldFail("val x: Int = 1 % 0", At("1", 1));
    shouldFail("val m: Int8 = -128\nval x: Int8 = m / -1", At("m", 2));
    shouldFail("val m: Int8 = -128\nval x: Int8 = m % -1", At("m", 2));
    shouldFail("val m: Int = -9223372036854775808\nval x: Int = m / -1", At("m", 2));
    shouldFail("val m: Int8 = -128\nval x: Int8 = -m", At("-m", 1));
    shouldFail("val x: Int = 1 << 64", At("1", 1));
    shouldFail("val x: Int = 1 >> 64", At("1", 1));
    shouldFail("val x: Int = 1 << -1", At("1", 1));
    shouldFail("val m: UInt8 = 1\nval x: UInt8 = m << 8", At("m", 2));
}

@("a constant that failed only reports where it failed, not where it's used")
unittest
{
    analyzedConstants("val a: Int = 1 / 0\nval b: Int = a + 1\nval c: Int = b").shouldReport(
        DiagnosticCode.ConstantEvaluationFailed, At("1", 1));
    analyzedConstants("val a: Int = nope\nval b: Int = a + 1").shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
}

@("a lambda's parameter types come from the annotation or the context")
unittest
{
    auto a = analyzedMain(`val f = (x: Int) => x + 1
    val g: (Int) -> Int = x => x + 1
    val h: ((Int) -> Int)? = x => x`);
    a.shouldHaveNoDiagnostics();
    a.shouldTypeEveryExpression();
    a.shouldDeclareType(At("f", 1), "(Int) -> Int");

    analyzedMain(`val f = x => x`).shouldReport(DiagnosticCode.UntypedLambdaParameter, At("x", 1));
    analyzedMain(`val f = (x, y: Int) => y`).shouldReport(DiagnosticCode.UntypedLambdaParameter, At("x", 1));
    analyzedMain(`val f = _ => 1`).shouldReport(DiagnosticCode.UntypedLambdaParameter, At("_", 1));
    analyzedMain(`val f: (Int) -> Int = (x, y) => x`).shouldReport(DiagnosticCode.TypeMismatch, At("(x, y) => x", 1));
    analyzedMain(`val f: (Int) -> Int = (x: String) => 1`).shouldReport(DiagnosticCode.TypeMismatch, At("(x: String) => 1", 1));
    analyzedMain(`val f: (mutable Int) -> Int = x => x`).shouldReport(DiagnosticCode.TypeMismatch, At("x => x", 1));
}

@("a lambda's return type is the common type of what it returns")
unittest
{
    auto a = analyzedMain(`val f = (x: Int) => {
        if x > 0 { return None }
        x
    }
    val g = (x: Int?) => x?`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("f", 1), "(Int) -> Int?");
    a.shouldDeclareType(At("g", 1), "(Int?) -> Int?");

    analyzedMain(`val f = (x: Int) => {
        if x > 0 { return "a" }
        x
    }`).shouldReport(DiagnosticCode.TypeMismatch, At("x", 3));
    analyzedMain(`val f = () => None`).shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain(`val f = (x: Int): String => x`).shouldReport(DiagnosticCode.TypeMismatch, At("x", 2));
    analyzedMain(`val f = (x: Int?): Int => x?`).shouldReport(DiagnosticCode.InvalidPropagation, At("x?", 1));
}

@("a lambda can't jump out to a loop around it")
unittest
{
    analyzedMain(`while true {
        val f = () => { break }
    }`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("break", 1));
}

@("a lambda can read a mutable local or parameter, and writing one in it is reported")
unittest
{
    analyzedMain(`val a = 1
    val f = () => a`).shouldHaveNoDiagnostics();
    analyzedMain(`mutable val a = 1
    val f = () => a`).shouldHaveNoDiagnostics();
    analyzedMain(`mutable val a = 1
    val f = () => () => a + 1`).shouldHaveNoDiagnostics();
    analyzedMain(`mutable val a = 1
    def f(): Int => a`).shouldHaveNoDiagnostics();
    analyzedMain(`val f = (mutable x: Int) => () => x`).shouldHaveNoDiagnostics();
    analyzedMain(`val f = () => {
        mutable val own = 1
        own += 1
        own
    }`).shouldHaveNoDiagnostics();
}

@("writing a mutable local from a lambda or nested def is reported, in each way a write is made")
unittest
{
    analyzedMain(`mutable val a = 1
    val f = () => { a = 2 }`).shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzedMain(`mutable val a = 1
    val f = () => { a += 2 }`).shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzedMain(`mutable val a = [1]
    val f = () => { a ~= [2] }`).shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzedMain(`mutable val a = [1]
    val f = () => { a[0] = 2 }`).shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzed("type P(x: Int)
def main(): Unit {
    mutable val a = P(1)
    val f = () => { a.x = 2 }
}")
        .shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzed("def bump(mutable n: Int): Unit { n += 1 }
def main(): Unit {
    mutable val a = 1
    val f = () => { bump(&a) }
}")
        .shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzed("def push(mutable xs: [Int], x: Int): Unit { xs ~= [x] }
def main(): Unit {
    mutable val a = [1]
    val f = () => { a&.push(2) }
}")
        .shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzedMain(`mutable val a = 1
    val f = () => () => { a = 2 }`).shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzedMain(`mutable val a = 1
    def f(): Unit { a = 2 }`).shouldReport(DiagnosticCode.CapturedMutable, At("a", 2));
    analyzedMain(`val f = (mutable x: Int) => () => { x = 2 }`).shouldReport(DiagnosticCode.CapturedMutable, At("x", 2));
}

@("a nested function sees itself and what's before it, follows the shadowing rules, and can't be native")
unittest
{
    analyzedMain(`def f(n: Int): Int => if n == 0 => 0 else f(n - 1)
    print(f(1))`).shouldHaveNoDiagnostics();
    analyzedMain(`print(g())
    def g(): Int => 1`).shouldReport(DiagnosticCode.UnknownName, At("g", 1));
    analyzedMain(`val x = 1
    val f = (x: Int) => x`).shouldReport(DiagnosticCode.ShadowedDeclaration, At("x", 2));
    analyzedMain(`val f = () => f()`).shouldReport(DiagnosticCode.UnknownName, At("f", 2));
    analyzedMain(`def f(): Int => 1
    def f(): Int => 2`).shouldReport(DiagnosticCode.DuplicateOverload, At("f", 2));
    analyzedMain(`val f = 1
    def f(): Int => 2`).shouldReport(DiagnosticCode.DuplicateDeclaration, At("f", 2));
    analyzedMain(`native def f(): Int`).shouldReport(DiagnosticCode.NativeNotTopLevel, At("f", 1));
}

@("a shift amount can be any integer type, and the result has the type of the value shifted")
unittest
{
    auto a = analyzedMain(`val n: UInt8 = 2
    val byte: UInt8 = 1
    val wide: Int64 = 1
    val literal = 1 << n
    val narrow = byte << wide
    val adapted = byte << 3`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("literal", 1), "Int");
    a.shouldDeclareType(At("narrow", 1), "UInt8");
    a.shouldDeclareType(At("adapted", 1), "UInt8");

    analyzedMain(`print(1 << 1.0)`).shouldReport(DiagnosticCode.InvalidOperand, At("1.0", 1));

    auto c = analyzedConstants(`val amount: UInt8 = 4
val shifted: Int = 1 << amount
val narrow: UInt8 = 0xF0
val back: UInt8 = narrow >> amount`);
    c.shouldHaveNoDiagnostics();
    c.shouldEvaluateTo("shifted", ConstInt(16), "Int");
    c.shouldEvaluateTo("back", ConstUInt(15), "UInt8");
}

@("wrapping operators and shifts in an initializer use the checked type's width and signedness")
unittest
{
    auto a = analyzedConstants(`val umax: UInt8 = 255
val imax: Int8 = 127
val imin: Int8 = -128
val addedU: UInt8 = umax +% 1
val addedI: Int8 = imax +% 1
val subbedU: UInt8 = 0 -% umax
val subbedI: Int8 = imin -% 1
val timesU: UInt8 = umax *% umax
val timesI: Int8 = imax *% 2
val leftU: UInt8 = umax << 4
val leftI: Int8 = imax << 1
val rightU: UInt8 = umax >> 4
val rightI: Int8 = imin >> 2
val notU: UInt8 = ~umax
val notI: Int8 = ~imax
val wide: Int = 9223372036854775807 +% 1`);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("addedU", ConstUInt(0), "UInt8");
    a.shouldEvaluateTo("addedI", ConstInt(-128), "Int8");
    a.shouldEvaluateTo("subbedU", ConstUInt(1), "UInt8");
    a.shouldEvaluateTo("subbedI", ConstInt(127), "Int8");
    a.shouldEvaluateTo("timesU", ConstUInt(1), "UInt8");
    a.shouldEvaluateTo("timesI", ConstInt(-2), "Int8");
    a.shouldEvaluateTo("leftU", ConstUInt(240), "UInt8");
    a.shouldEvaluateTo("leftI", ConstInt(-2), "Int8");
    a.shouldEvaluateTo("rightU", ConstUInt(15), "UInt8");
    a.shouldEvaluateTo("rightI", ConstInt(-32), "Int8");
    a.shouldEvaluateTo("notU", ConstUInt(0), "UInt8");
    a.shouldEvaluateTo("notI", ConstInt(-128), "Int8");
    a.shouldEvaluateTo("wide", ConstInt(long.min), "Int");
}

@("Float and comparison operators evaluate as they do at runtime")
unittest
{
    auto a = analyzedConstants(`val rest: Float = 5.5 % 2
val low: Bool = 1 < 2
val eq: Bool = "a" == "b"
val ne: Bool = "a" != "b"
val units: Bool = () == ()
val flags: Bool = true != false
val negated: Bool = !true
val nanEq: Bool = 0.0 / 0.0 == 0.0 / 0.0
val trunc: Int = -7 / 2
val rem: Int = -7 % 2`);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("rest", 1.5, "Float");
    a.shouldEvaluateTo("low", true, "Bool");
    a.shouldEvaluateTo("eq", false, "Bool");
    a.shouldEvaluateTo("ne", true, "Bool");
    a.shouldEvaluateTo("units", true, "Bool");
    a.shouldEvaluateTo("flags", true, "Bool");
    a.shouldEvaluateTo("negated", false, "Bool");
    a.shouldEvaluateTo("nanEq", false, "Bool");
    a.shouldEvaluateTo("trunc", ConstInt(-3), "Int");
    a.shouldEvaluateTo("rem", ConstInt(-1), "Int");

    // Dividing Floats by zero doesn't panic, and -0 keeps its sign.
    auto b = analyzed(`val up: Float = 1.0 / 0.0
val zero: Float = -0
def main(): Unit => ()`);
    b.shouldHaveNoDiagnostics();
    b.shouldEvaluateTo("zero", -0.0, "Float");
    b.shouldEvaluateTo("up", double.infinity, "Float");
}

@("a constant can't be assigned to")
unittest
{
    analyzed("val x: Int = 1\ndef main(): Unit {\n    x = 2\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("x", 2));
    analyzed("import a\ndef main(): Unit {\n    a.x = 2\n}", ["a.ag": "module a\nval x: Int = 1"])
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("a", 2));
}

// String interpolation and `String(x)`

@("an interpolated string is a String, whatever its holes hold")
unittest
{
    auto a = analyzedMain(`val n: UInt8 = 1
    val s = "a{n}b{"c"}{()}{1.5}{n > 0}"
    val t: String = "{s}"
    print(t)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType(`"{s}"`, "String");
    a.shouldHaveType("n > 0", "Bool");
}

@("a hole's expression is resolved and checked like any other")
unittest
{
    analyzedMain(`print("a{nope}")`).shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzedMain(`print("{1 + true}")`).shouldReport(DiagnosticCode.InvalidOperand, At("true", 1));
    analyzedMain(`val x: Int = "{1}"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"{1}"`, 1));
    analyzedMain(`print("{99999999999999999999}")`)
        .shouldReport(DiagnosticCode.LiteralOutOfRange, At("99999999999999999999", 1));
}

@("String(x) takes one value of any type")
unittest
{
    auto a = analyzedMain(`val n: UInt8 = 1
    val b = String(n)
    val c = String(1)
    val d = String("s")
    val e = String(())
    print(b ~ c ~ d ~ e)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("String(n)", "String");
    a.shouldHaveType("String(1)", "String");

    analyzedMain("print(String())").shouldReport(DiagnosticCode.WrongArgumentCount, At("String()", 1));
    analyzedMain("print(String(1, 2))").shouldReport(DiagnosticCode.WrongArgumentCount, At("String(1, 2)", 1));
    analyzedMain("val f = String").shouldReport(DiagnosticCode.UnknownName, At("String", 1));
}

@("a constant can interpolate other constants, formatted as the backends format them")
unittest
{
    auto a = analyzedConstants(`val major: UInt8 = 2
val ratio: Float = 1.5
val ok: Bool = true
val nothing: Unit = ()
val name: String = "silver"
val text: String = "{name} v{major}.{1 + 1} {ratio} {ok} {nothing} {-1}"`);
    a.shouldHaveNoDiagnostics();
    a.shouldEvaluateTo("text", "silver v2.2 1.5 true () -1", "String");

    analyzedConstants(`val a: String = "{b}"` ~ "\n" ~ `val b: String = "{a}"`)
        .shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));
    analyzedConstants(`val a: String = "{1 / 0}"`).shouldReport(DiagnosticCode.ConstantEvaluationFailed, At("1 / 0", 1));
    analyzed("def f(): Int => 1\n" ~ `val a: String = "{f()}"` ~ "\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("f", 2));
    analyzedConstants(`val a: String = String(1)`).shouldReport(DiagnosticCode.NonConstantInitializer, At("String", 2));
}

@("an array literal takes its element type from what it's checked against, or joins its elements")
unittest
{
    auto a = analyzedMain(`val bytes: [UInt8] = [1, 2]
    val some = [Some(1), None]
    val nested = [[], [1]]
    val wrapped: [UInt8]? = [1]
    val branch: [UInt8] = if true => [1] else []
    val mixed = [1, 2.0]`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("mixed", 1), "[Float]");
    a.shouldDeclareType(At("bytes", 1), "[UInt8]");
    a.shouldDeclareType(At("some", 1), "[Int?]");
    a.shouldDeclareType(At("nested", 1), "[[Int]]");
    a.shouldDeclareType(At("wrapped", 1), "[UInt8]?");

    analyzedMain(`val x: [UInt8] = [256]`).shouldReport(DiagnosticCode.LiteralOutOfRange, At("256", 1));
}

@("a [] or [None] with nothing to take a type from says to annotate")
unittest
{
    analyzedMain(`val x = []`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`print([])`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`print("{[]}")`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`print([] == [])`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`print([] ~ [])`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`print(length([]))`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`val x = Some([])`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`val x = [None]`).shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
}

@("an array index is an Int, and a slice keeps the array's type")
unittest
{
    auto a = analyzedMain(`val xs = ["a"]
    val one = xs[0]
    val some = xs[0..1]
    val rest = xs[1..]
    val start = xs[..1]`);
    a.shouldHaveNoDiagnostics();
    a.shouldTypeEveryExpression();
    a.shouldDeclareType(At("one", 1), "String");
    a.shouldDeclareType(At("some", 1), "[String]");
    a.shouldDeclareType(At("rest", 1), "[String]");
    a.shouldDeclareType(At("start", 1), "[String]");

    analyzedMain(`val i: UInt8 = 0
    print([1][i])`).shouldReport(DiagnosticCode.TypeMismatch, At("i", 2));
    analyzedMain(`val j: Int16 = 1
    print([1][0..j])`).shouldReport(DiagnosticCode.TypeMismatch, At("j", 2));
    analyzedMain(`print([1][0..2] ~ [1][..1] ~ [1][0..])`).shouldHaveNoDiagnostics();
    analyzedMain(`val f = 1.0
    print([1][f])`).shouldReport(DiagnosticCode.TypeMismatch, At("f", 2));
    analyzedMain(`print([1][0.."a"])`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`print([1]["a"..])`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`print([1][.."a"])`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`print("abc"[1..])`).shouldReport(DiagnosticCode.InvalidOperand, At(`"abc"`, 1));
    analyzedMain(`print("abc"[0])`).shouldReport(DiagnosticCode.InvalidOperand, At(`"abc"`, 1));
    analyzedMain(`print(length("abc"))`).shouldReport(DiagnosticCode.NoMatchingOverload, At("length", 1));
}

@("an element of a mutable val or mutable param can be assigned, checked against the element type")
unittest
{
    analyzedMain(`mutable val xs = [1]
    val i = 0
    xs[i] = 2
    xs[0] += 2`).shouldHaveNoDiagnostics();
    analyzedMain(`mutable val xs = [1]
    val i: UInt8 = 0
    xs[i] = 2`).shouldReport(DiagnosticCode.TypeMismatch, At("i", 2));
    analyzedMain(`mutable val xs: [Int?] = [None]
    xs[0] = 1
    mutable val ys = [[1]]
    ys[0] = []`).shouldHaveNoDiagnostics();
    analyzed("def f(mutable xs: [Int]): Unit { xs[0] = 1 }\ndef main(): Unit { }").shouldHaveNoDiagnostics();
    analyzedMain(`mutable val xs = [1]
    xs[0] = "a"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`mutable val xs = [1]
    xs[1.0] = 2`).shouldReport(DiagnosticCode.TypeMismatch, At("1.0", 1));
}

@("a val's or an immutable param's elements can't be assigned")
unittest
{
    analyzedMain(`val xs = [1]
    xs[0] = 2`).shouldReport(DiagnosticCode.AssignToImmutable, At("xs", 2));
    analyzed("def f(xs: [Int]): Unit { xs[0] = 1 }\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("xs", 2));
}

@("a tuple of targets is assigned the parts of a tuple, each checked as its own assignment")
unittest
{
    analyzed("type P(x: Int, y: Int)\ndef pair(): (Int, String) => (1, \"a\")\ndef main(): Unit {
    mutable val a = 1
    mutable val m: Int? = None
    mutable val s = \"\"
    mutable val xs = [1, 2]
    mutable val p = P(1, 2)
    (a, m) = (2, 3)
    (m, a) = (None, 4)
    (a, s) = pair()
    (_, s) = pair()
    ((a, _), p.x) = ((1, \"b\"), 2)
    (xs[0], xs[1]) = (xs[1], xs[0])
    (p.x, p.y) = (p.y, p.x)
}").shouldHaveNoDiagnostics();

    analyzedMain(`mutable val a = 1
    (a, b) = (1, 2)`).shouldReport(DiagnosticCode.UnknownName, At("b", 1));
    analyzedMain(`val a = 1
    mutable val b = 1
    (b, a) = (1, 2)`).shouldReport(DiagnosticCode.AssignToImmutable, At("a", 2));
    analyzedMain(`mutable val a = 1
    mutable val b = 1
    (a, b) = (1, "c")`).shouldReport(DiagnosticCode.TypeMismatch, At(`"c"`, 1));
}

@("a tuple of targets takes apart a value of the same shape, whose parts don't convert")
unittest
{
    enum decls = "def triple(): (Int, Int, Int) => (1, 2, 3)\ndef pair(): (Int, Int) => (1, 2)\n";
    analyzed(decls ~ "def main(): Unit {\n    mutable val a = 1\n    mutable val b = 1\n    (a, b) = 5\n}")
        .shouldReport(DiagnosticCode.PatternMismatch, At("(a, b)", 1));
    analyzed(decls ~ "def main(): Unit {\n    mutable val a = 1\n    mutable val b = 1\n    (a, b) = triple()\n}")
        .shouldReport(DiagnosticCode.PatternMismatch, At("(a, b)", 1));
    analyzed(decls ~ "def main(): Unit {\n    mutable val a = 1\n    mutable val b = 1\n    ((a, b), _) = pair()\n}")
        .shouldReport(DiagnosticCode.PatternMismatch, At("(a, b)", 1));
    analyzed(decls ~ "def main(): Unit {\n    mutable val a = 1\n    mutable val b: Int? = 1\n    (a, b) = pair()\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("b", 2));
}

@("targets assigned together can't overlap, except elements of one array")
unittest
{
    enum message = "type P(x: Int, y: Int)\ndef main(): Unit {\n    mutable val a = 1\n    mutable val p = P(1, 2)\n"
        ~ "    mutable val xs = [1]\n";
    analyzed(message ~ "    (a, a) = (1, 2)\n}").shouldReport(DiagnosticCode.OverlappingWrites, At("a", 3));
    analyzed(message ~ "    (p.x, p) = (1, p)\n}").shouldReport(DiagnosticCode.OverlappingWrites, At("p", 3));
    analyzed(message ~ "    (xs[0], xs) = (1, xs)\n}").shouldReport(DiagnosticCode.OverlappingWrites, At("xs", 3));
    analyzed(message ~ "    (xs[0], xs[0]) = (1, 2)\n    (p.x, p.y) = (1, 2)\n}").shouldHaveNoDiagnostics();
}

@("an element can be assigned through a path of elements and fields, but a slice can't be assigned")
unittest
{
    analyzedMain(`mutable val g = [[1]]
    g[0][0] = 2
    g[0][0] += 1`).shouldHaveNoDiagnostics();
    analyzed("type P(h: [Int])\ntype Q(p: P)\ndef main(): Unit {\n    mutable val ps = [P([1])]\n    ps[0].h = [2]\n"
        ~ "    ps[0].h ~= [2]\n    ps[0].h[0] = 3\n    mutable val q = Q(P([1]))\n    q.p.h[0] = 2\n}").shouldHaveNoDiagnostics();
    analyzedMain(`val g = [[1]]
    g[0][0] = 2`).shouldReport(DiagnosticCode.AssignToImmutable, At("g", 2));
    analyzedMain(`mutable val g = [[1]]
    g[0][0] = "a"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedMain(`mutable val xs = [1, 2]
    xs[0..1] = [3]`).shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("xs[0..1]", 1));
    analyzedMain(`[[1]][0][0] = 2`).shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("[[1]]", 1));
}

@("~ joins two of the same array or String, and never takes a bare element")
unittest
{
    auto a = analyzedMain(`val bytes: [UInt8] = [1]
    val left = bytes ~ [2]
    val right = [2] ~ bytes
    val chain = [1] ~ [2] ~ bytes
    val empty = bytes ~ []`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("left", 1), "[UInt8]");
    a.shouldDeclareType(At("right", 1), "[UInt8]");
    a.shouldDeclareType(At("chain", 1), "[UInt8]");
    a.shouldDeclareType(At("empty", 1), "[UInt8]");

    analyzedMain(`print([1] ~ 2)`).shouldReport(DiagnosticCode.InvalidOperand, At("2", 1));
    analyzedMain(`print([[1]] ~ [1])`).shouldReport(DiagnosticCode.InvalidOperand, At("[[1]] ~ [1]", 1));
    analyzedMain(`val a = [1]
    val b = ["a"]
    print(a ~ b)`).shouldReport(DiagnosticCode.InvalidOperand, At("a ~ b", 1));
    analyzedMain(`print("a" ~ [1])`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a" ~ [1]`, 1));
}

@("~= needs a mutable array or String, and the same type on the right")
unittest
{
    analyzedMain(`mutable val xs: [UInt8] = []
    xs ~= [255]
    mutable val s = "a"
    s ~= "b"`).shouldHaveNoDiagnostics();

    analyzedMain(`val xs = [1]
    xs ~= [2]`).shouldReport(DiagnosticCode.AssignToImmutable, At("xs", 2));
    analyzedMain(`mutable val xs = [1]
    xs ~= 2`).shouldReport(DiagnosticCode.InvalidOperand, At("2", 1));
    analyzedMain(`mutable val x = 1
    x ~= [2]`).shouldReport(DiagnosticCode.InvalidOperand, At("x", 2));
}

@("arrays compare when their elements do")
unittest
{
    analyzedMain(`val xs = [1]
    print(xs == [1])
    print([1] != xs)
    print(xs == [])`).shouldHaveNoDiagnostics();
    analyzed("def f(): Unit => ()\ndef main(): Unit => print([f] == [f])").shouldHaveNoDiagnostics();
}

@("while val needs an option, and its binding is only in scope in the body")
unittest
{
    auto a = analyzedMain(`val opt: String? = None
    while val line = opt {
        print(line)
    }
    while val line = opt { }`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("line", 2, "String");

    analyzedMain(`while val x = 1 { }`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`while val x = None { }`).shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain(`val o: Int? = None
    while val x = o { }
    print(x)`).shouldReport(DiagnosticCode.UnknownName, At("x", 2));
    analyzedMain(`val x: Int? = None
    while val x = x { }`).shouldReport(DiagnosticCode.ShadowedDeclaration, At("x", 2));
}

@("for takes an array, binding its elements, and its binding is only in scope in the body")
unittest
{
    auto a = analyzedMain(`val xs: [Int?] = [1, None]
    for x in xs {
        print(x)
    }
    for x in ["a"] {
        print(x)
    }
    for y in [[1]] {
        print(y)
    }
    val u = for z in xs { _ = z }
    print(u)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("x", 2, "Int?");
    a.shouldHaveType("x", 4, "String");
    a.shouldHaveType("y", 2, "[Int]");
    a.shouldHaveType("u", 2, "Unit");

    analyzedMain(`for x in 1 { }`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
    analyzedMain(`for c in "abc" { val d: Char = c }`).shouldHaveNoDiagnostics();
    analyzedMain(`val o: [Int]? = None
    for x in o { }`).shouldReport(DiagnosticCode.InvalidOperand, At("o", 2));
    analyzedMain(`for x in [] { }`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
    analyzedMain(`for x in [1] { }
    print(x)`).shouldReport(DiagnosticCode.UnknownName, At("x", 2));
    analyzedMain(`val x = [1]
    for x in x { }`).shouldReport(DiagnosticCode.ShadowedDeclaration, At("x", 2));
    analyzedMain(`for x in [1] {
        val x = 2
    }`).shouldReport(DiagnosticCode.ShadowedDeclaration, At("x", 2));
    analyzedMain(`for x in [1] {
        x = 2
    }`).shouldReport(DiagnosticCode.AssignToImmutable, At("x", 2));
    analyzedMain(`for _ in [1] { }
    for _ in [2] { }`).shouldHaveNoDiagnostics();
}

@("for steps anything else through its conformance to Range, yielding the element the conformance says")
unittest
{
    auto a = analyzed("type Down(n: Int)\n"
        ~ "def next(d: Down): (Int, Down)? => None\n"
        ~ "conform Down: Range<Int>\n"
        ~ "type Box<T>(items: [T])\n"
        ~ "def next<T>(b: Box<T>): (T, Box<T>)? => None\n"
        ~ "conform<T> Box<T>: Range<T>\n"
        ~ "def next(s: String): (Bool, String)? => None\n"
        ~ "def count<T>(b: Box<T>): Int {\n    mutable val n = 0\n    for item in b { n += length([item]) }\n    n\n}\n"
        ~ "def main(): Unit {\n    for down in Down(3) { print(down) }\n    for word in Box([\"a\"]) { print(word) }\n"
        ~ "    for letter in \"abc\" { print(letter) }\n    for _ in Down(1) { }\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("item", 2, "T");
    a.shouldHaveType("down", 2, "Int");
    a.shouldHaveType("word", 2, "String");
    // A String's conformance is the prelude's, whatever `next` this module declares.
    a.shouldHaveType("letter", 2, "Char");
}

@("an array is looped over by index, whatever next is in scope")
unittest
{
    auto a = analyzed("def next(xs: [Int]): (String, [Int])? => None\n"
        ~ "def main(): Unit {\n    for x in [1, 2] { print(x) }\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("x", 2, "Int");
}

@("a for needs a conformance to Range, and says when a conform line is all that's missing")
unittest
{
    enum loop = "\ndef main(): Unit {\n    for x in A(1) { }\n}";
    analyzed("type A(x: Int)" ~ loop).onlyMessage(DiagnosticCode.InvalidOperand)
        .should.equal("`for` loops over a `Range` or an `Iterable`, and `A` is neither: no conformance says so");
    analyzed("type A(x: Int)\ndef next(a: A): (Int, A)? => None" ~ loop).onlyMessage(DiagnosticCode.InvalidOperand)
        .should.equal("`for` loops over a `Range` or an `Iterable`, and `A` is neither: no conformance says so; it has the functions, "
            ~ "so `conform A: Range<Int>` is all that's missing");
    // A length and an opIndex don't make it one.
    analyzed("type A(x: Int)\ndef length(a: A): Int => 1\ndef opIndex(a: A, index: Int): Int => 1" ~ loop)
        .shouldReport(DiagnosticCode.InvalidOperand, At("A(1)", 1));
}

@("a range where an array, a matching branch or a range is wanted names array, seq or byIndex only when it would fit")
unittest
{
    Analyzed ranged(string source) => analyzed("import ranges\n" ~ source, rangeFiles());
    string inMain(string body) => "def main(): Unit {\n    val xs = [1, 2]\n    " ~ body ~ "\n}";
    ranged(inMain("val ys: [Int] = xs.map(x => x)")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Type `Mapped<[Int], Int, Int>` is not assignable to type `[Int]`; `.array()` collects it into one");
    ranged(inMain("val ys: [String] = xs.map(x => x)")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Type `Mapped<[Int], Int, Int>` is not assignable to type `[String]`");
    ranged(inMain("val ys: [Int] = 5")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Type `Int` is not assignable to type `[Int]`");
    ranged(inMain("val r = 0..2\n    val ys = if true => xs else r")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Branches have different types `[Int]` and `Interval<Int>`; `.seq()` on each makes both a `Seq<Int>`");
    ranged(inMain("val m = [\"a\"].map(s => s)\n    val ys = if true => xs else m")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Branches have different types `[Int]` and `Mapped<[String], String, String>`");
    // A branch that takes its type is reported against the one that has a type.
    ranged(inMain("val ys = if true => xs else 0..2")).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("Type `Interval<Int>` is not assignable to type `[Int]`; `.array()` collects it into one; "
            ~ "`.seq()` on each makes both a `Seq<Int>`");
    ranged("type A(x: Int)\ndef length(a: A): Int => 1\ndef opIndex(a: A, index: Int): Int => 1\n"
        ~ "def main(): Unit {\n    for x in A(1) { }\n}").onlyMessage(DiagnosticCode.InvalidOperand)
        .should.equal("`for` loops over a `Range` or an `Iterable`, and `A` is neither: no conformance says so; it has a `length` "
            ~ "and an `opIndex`, so `conform A: Sized & Indexed<Int>` lets `.byIndex()` step it");
}

@("the next a for uses is the one its conformance found where it's declared")
unittest
{
    auto files = [
        "one.ag": "module one\ntype A(x: Int)\ndef next(a: A): (String, A)? => None\nconform A: Range<String>",
        "two.ag": "module two\nimport one\ndef next(a: one.A): (Bool, one.A)? => None",
    ];
    auto own = analyzed("import one\nimport two\ndef next(a: one.A): (Int, one.A)? => None\n"
        ~ "def main(): Unit {\n    for x in one.A(1) { print(x) }\n}", files);
    own.shouldHaveNoDiagnostics();
    own.shouldHaveType("x", 2, "String");
}

@("a for range takes integers of one type, and a literal adapts to the number beside it")
unittest
{
    auto a = analyzedMain(`val small: UInt8 = 3
    for i in 0..small {
        print(i)
    }
    for j in small..10 {
        print(j)
    }
    for k in 0..3 {
        print(k)
    }`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("i", 2, "UInt8");
    a.shouldHaveType("j", 2, "UInt8");
    a.shouldHaveType("k", 2, "Int");
    a.shouldHaveType("0", 1, "UInt8");

    analyzedMain(`for i in 0.0..1.0 { }`).shouldReport(DiagnosticCode.InvalidOperand, At("0.0..1.0", 1));
    analyzedMain(`for i in "a".."b" { }`).shouldReport(DiagnosticCode.InvalidOperand, At(`"a".."b"`, 1));
    analyzedMain(`val a: Int8 = 1
    val b: Int16 = 2
    for i in a..b { }`).shouldReport(DiagnosticCode.TypeMismatch, At("a..b", 1));
    analyzedMain(`val a: UInt8 = 1
    for i in a..300 { }`).shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
}

@("a..b as a value is an Interval of its bounds' integer type, which a literal adapts to")
unittest
{
    auto a = analyzedMain(`val small: UInt8 = 3
    val r = 0..3
    val s = small..10
    val t: Interval<UInt16> = 1..2
    val u: Interval<Int>? = 0..1
    val v = { 0..3 }
    for i in v { print(i) }
    for j in s { print(j) }
    val n = length(r) + r[0]
    val m = r.contains(2) && s.contains(4) && r == 0..3`);
    a.shouldHaveNoDiagnostics();
    a.shouldTypeEveryExpression();
    a.shouldDeclareType(At("r", 1), "Interval<Int>");
    a.shouldDeclareType(At("s", 1), "Interval<UInt8>");
    a.shouldDeclareType(At("t", 1), "Interval<UInt16>");
    a.shouldHaveType("i", 2, "Int");
    a.shouldHaveType("j", 2, "UInt8");

    analyzedMain(`val r = 0.0..1.0`).shouldReport(DiagnosticCode.InvalidOperand, At("0.0..1.0", 1));
    analyzedMain(`val r = 'a'..'e'`).shouldReport(DiagnosticCode.InvalidOperand, At("'a'..'e'", 1));
    analyzedMain(`val a: Int8 = 1
    val b: Int16 = 2
    val r = a..b`).shouldReport(DiagnosticCode.TypeMismatch, At("a..b", 1));
    analyzedMain(`val r: Interval<UInt8> = 0..300`).shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedMain(`val r: Interval<UInt8> = 0..length([1])`).shouldReport(DiagnosticCode.TypeMismatch, At("length([1])", 1));
}

@("a method call written after a..b is on its end, and an error in it says to parenthesize the range")
unittest
{
    // lang's contains takes an Interval, and the generic one beside it any range: the error is the generic's.
    analyzed("import ranges\ndef main(): Unit {\nval r = 0..10.contains(3)\n}", rangeFiles())
        .onlyMessage(DiagnosticCode.UnsatisfiedBound).should.endWith("; `a..b.contains(...)` calls `contains` on `b`, so to call it on the range, write `(a..b).contains(...)`");
    analyzedMain(`for i in 0..10.missing() { }`).onlyMessage(DiagnosticCode.UnknownMember)
        .should.endWith("; `a..b.missing(...)` calls `missing` on `b`, so to call it on the range, write `(a..b).missing(...)`");
    analyzedMain(`val r = (0..10).contains(3)`).shouldHaveNoDiagnostics();
    analyzedMain(`val r = 0..[1, 2].length()`).shouldHaveNoDiagnostics();
}

@("an array indexed by an Interval<Int> calls the prelude's opIndex, and by anything else but an Int is an error")
unittest
{
    auto a = analyzedMain(`val xs = [1, 2, 3]
    val r = 0..2
    val some = xs[r]`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("some", 1), "[Int]");

    analyzedMain(`val small: UInt8 = 1
    val r = small..2
    print([1][r])`).onlyMessage(DiagnosticCode.TypeMismatch)
        .should.equal("An array index is an `Int`, not `Interval<UInt8>`; an array is sliced by an `Interval<Int>`");
}

@("assigning through an array indexed by an Interval<Int> is one error, without the slicing hint")
unittest
{
    import std.algorithm.searching : canFind;

    foreach (code; [`mutable val xs = [1, 2, 3]
    val r = 0..2
    xs[r] = [9, 9]`, `mutable val xs = [1, 2, 3]
    val r = 0..2
    xs[r] += [9]`])
    {
        auto diagnostics = analyzedMain(code).collector.diagnostics;
        assert(diagnostics.length == 1, format("%s", diagnostics));
        assert(!diagnostics[0].message.canFind("an array is sliced by an `Interval<Int>`"), diagnostics[0].message);
    }
}

@("the a..b method hint is only for an error in the call itself, not in its arguments")
unittest
{
    import std.algorithm.searching : canFind;

    auto message = analyzedMain(`val xs = [1, 2]
    val r = 0..xs.at(1 + true)`).collector.diagnostics[0].message;
    assert(!message.canFind("calls `at` on `b`"), message);
}

@("break and continue need the body of a loop, and have type Never")
unittest
{
    analyzedMain(`while true {
        break
        continue
    }
    for x in [1] {
        if x == 1 { continue }
        val y: Int = if x == 2 { 1 } else { break }
        print(y)
    }`).shouldHaveNoDiagnostics();

    analyzedMain(`break`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("break", 1));
    analyzedMain(`continue`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("continue", 1));
    analyzedMain(`if true { break }`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("break", 1));

    // A condition and what a `for` loops over are outside the loop's body.
    analyzedMain(`while { break
        true } { }`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("break", 1));
    analyzedMain(`for x in { continue
        [1] } { }`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("continue", 1));
    analyzedMain(`for i in 0..{ break
        3 } { }`).shouldReport(DiagnosticCode.JumpOutsideLoop, At("break", 1));
    analyzedMain(`while true {
        while { break
            true } { }
    }`).shouldHaveNoDiagnostics();
}

@("a non-final expression statement that isn't Unit is an error")
unittest
{
    analyzedMain(`1
    print(2)`).shouldReport(DiagnosticCode.UnusedValue, At("1", 1));
    analyzed("def f(): Int => 1\ndef main(): Unit {\n    f()\n    print(2)\n}")
        .shouldReport(DiagnosticCode.UnusedValue, At("f()", 2));
    analyzedMain(`None
    print(2)`).shouldReport(DiagnosticCode.UnusedValue, At("None", 1));
    analyzedMain(`if true => 1 else print(1)
    print(2)`).shouldReport(DiagnosticCode.UnusedValue, At("1", 1));
    auto twoArms = analyzedMain(`if true => 1 else 2
    print(2)`);
    assert(twoArms.collector.diagnostics.length == 2);
    foreach (i, arm; ["1", "2"])
    {
        assert(twoArms.collector.diagnostics[i].code == DiagnosticCode.UnusedValue);
        assert(twoArms.collector.diagnostics[i].span.start == At(arm, 1).offsetIn(twoArms));
    }
    analyzedMain(`val x = 2
    val y = x
    - 1
    print(y)`).shouldReport(DiagnosticCode.UnusedValue, At("- 1", 1));
}

@("a block's last expression is its value, and a Unit position drops one only with `_ =`")
unittest
{
    analyzed(`def f(): Int => 1
def g(): Unit { _ = f() }
def h(): Unit => ()
def main(): Unit {
    print(1)
    if true { _ = f() }
    if true => print(1) else print(2)
    while false { _ = f() }
    val a = { print(1); 1 }
    _ = f()
}`).shouldHaveNoDiagnostics();
    analyzed(`def f(): Int {
    return 1
}
def g(x: Int?): Unit? {
    { return None }
    ()
}
def main(): Unit => ()`).shouldHaveNoDiagnostics();
}

@("a discard evaluates its value and declares nothing")
unittest
{
    analyzedMain(`_ = 1
    _ = 2
    val _ = 3
    val _ = None
    _ = []
    val _: UInt8 = 255`).shouldHaveNoDiagnostics();

    // It still checks what's there.
    analyzedMain(`val _: UInt8 = 256`).shouldReport(DiagnosticCode.LiteralOutOfRange, At("256", 1));
    analyzedMain(`_ = nope`).shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzedMain(`_ = [None]`).shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain(`while val _ = 1 { }`).shouldReport(DiagnosticCode.InvalidOperand, At("1", 1));
}

@("a tuple literal synthesizes each element, and its type is the element types in order")
unittest
{
    auto a = analyzedMain(`val t = (1, "a")
    val n = ((1, 2.0), true, ())
    val s = (Some(1), [1])`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("t", 1), "(Int, String)");
    a.shouldDeclareType(At("n", 1), "((Int, Float), Bool, Unit)");
    a.shouldDeclareType(At("s", 1), "(Int?, [Int])");
}

@("a tuple literal takes its element types from what it's checked against")
unittest
{
    auto a = analyzed(`def pair(): (UInt8, Int?) => (1, None)
def main(): Unit {
    val t: (UInt8, Int?) = (2, 3)
    val o: (Int, Int)? = (4, 5)
    val ts: [(UInt8, Bool)] = [(6, true)]
    val c: (UInt8, Int?) = if true => (7, None) else { (8, 9) }
}`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("1", "UInt8");
    a.shouldHaveType("None", "None");
    a.shouldHaveType("(2, 3)", "(UInt8, Int?)");
    a.shouldHaveType("3", "Int");
    a.shouldHaveType("(4, 5)", "(Int, Int)");
    a.shouldHaveType("6", "UInt8");
    a.shouldHaveType("8", "UInt8");
}

@("a tuple of one type is the same type wherever it's written")
unittest
{
    analyzed(`def pair(): (Int, String) => (1, "a")
def first(p: (Int, String)): Int {
    val (n, _) = p
    n
}
def main(): Unit {
    val p: (Int, String) = pair()
    _ = first(p) + first((2, "b"))
}`).shouldHaveNoDiagnostics();
    analyzedMain(`val p: (Int, String) = (1, 2)`).shouldReport(DiagnosticCode.TypeMismatch, At("2", 1));
    analyzedMain(`val p: (Int, Int) = (1, 2, 3)`).shouldReport(DiagnosticCode.TypeMismatch, At("(1, 2, 3)", 1));
}

@("a tuple value never converts, though a literal's elements adapt and promote")
unittest
{
    analyzedMain(`val a = (1, 2)
    val b: (Int, Int?) = a`).shouldReport(DiagnosticCode.TypeMismatch, At("a", 2));
    analyzedMain(`val b: (Int, Int?) = (1, 2)`).shouldHaveNoDiagnostics();
}

@("a tuple element with nothing to take a type from says to annotate")
unittest
{
    analyzedMain(`val t = (1, None)`).shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
    analyzedMain(`val t = ([], 1)`).shouldReport(DiagnosticCode.UntypedEmptyArray, At("[]", 1));
}

@("tuples compare elementwise when every element can")
unittest
{
    auto a = analyzedMain(`val t: (UInt8, Int?) = (1, None)
    _ = t == (2, Some(3))
    _ = (2, 3) != t`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("2", 1, "UInt8");
    a.shouldHaveType("2", 2, "UInt8");
    analyzed(`def f(): Unit => ()
def main(): Unit {
    _ = (f, 1) == (f, 1)
}`).shouldHaveNoDiagnostics();
}

@("a tuple literal against an option is checked against its payload and promoted")
unittest
{
    auto a = analyzedMain(`val t: (UInt8, Bool)? = (1, true)
    val u: (UInt8, Bool)? = None
    val v = u ?? (2, false)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("(1, true)", "(UInt8, Bool)");
    a.shouldDeclareType(At("v", 1), "(UInt8, Bool)");
}

@("destructuring binds each part of a tuple, element by element for a literal")
unittest
{
    auto a = analyzed(`def pair(): (Int, String) => (1, "a")
def main(): Unit {
    val (x, y) = pair()
    val (b: UInt8, c, _) = (2, Some(3), None)
    val ((d, e), f) = ((true, 1.5), pair())
    mutable val (g, h: Int?) = (4, 5)
    g = 6
    h = None
}`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("x", 1), "Int");
    a.shouldDeclareType(At("y", 1), "String");
    a.shouldDeclareType(At("b", 1), "UInt8");
    a.shouldHaveType("2", "UInt8");
    a.shouldDeclareType(At("c", 1), "Int?");
    a.shouldDeclareType(At("d", 1), "Bool");
    a.shouldDeclareType(At("e", 1), "Float");
    a.shouldDeclareType(At("f", 1), "(Int, String)");
    a.shouldDeclareType(At("h", 1), "Int?");
}

@("a fully annotated pattern checks its value against the pattern's type")
unittest
{
    auto a = analyzedMain(`val (x: UInt8, y: Int?) = if true => (1, 2) else (3, None)`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("1", "UInt8");
    a.shouldHaveType("(1, 2)", "(UInt8, Int?)");
    analyzedMain(`val (x: Int, y: Int) = ("a", 1)`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("a part of a value that isn't a literal can only be annotated with its own type")
unittest
{
    analyzed(`def pair(): (Int, String) => (1, "a")
def main(): Unit {
    val (x: Int, y) = pair()
}`).shouldHaveNoDiagnostics();
    analyzed(`def pair(): (Int, String) => (1, "a")
def main(): Unit {
    val (x: Int?, y) = pair()
}`).shouldReport(DiagnosticCode.TypeMismatch, At("Int", 2));
}

@("a pattern has to fit the tuple it takes apart")
unittest
{
    analyzed(`def triple(): (Int, Int, Int) => (1, 2, 3)
def main(): Unit {
    val (x, y) = triple()
}`).shouldReport(DiagnosticCode.PatternMismatch, At("(x, y)", 1));
    analyzedMain(`val (x, y) = 1`).shouldReport(DiagnosticCode.PatternMismatch, At("(x, y)", 1));
    analyzedMain(`val ((x, y), z) = (1, 2)`).shouldReport(DiagnosticCode.PatternMismatch, At("(x, y)", 1));
    analyzedMain(`val (x, y) = (1, 2, 3)`).shouldReport(DiagnosticCode.PatternMismatch, At("(x, y)", 1));
    analyzedMain(`for (x, y) in [1] { }`).shouldReport(DiagnosticCode.PatternMismatch, At("(x, y)", 1));
    analyzedMain(`for (x, y) in [(1, 2, 3)] { }`).shouldReport(DiagnosticCode.PatternMismatch, At("(x, y)", 1));
}

@("a for's pattern binds only in its body, and follows the rules for locals")
unittest
{
    analyzedMain(`for (x, y) in [(1, 2)] { print(x + y) }`).shouldHaveNoDiagnostics();
    analyzedMain(`val x = 1
    for (x, y) in [(1, 2)] { }`).shouldReport(DiagnosticCode.ShadowedDeclaration, At("x", 2));
    analyzedMain(`for (x, x) in [(1, 2)] { }`).shouldReport(DiagnosticCode.DuplicateDeclaration, At("x", 2));
    analyzedMain(`for (x, y) in [(1, 2)] { }
    print(x)`).shouldReport(DiagnosticCode.UnknownName, At("x", 2));
}

@("a pattern's bindings follow the rules for locals")
unittest
{
    analyzedMain(`val (x, x) = (1, 2)`).shouldReport(DiagnosticCode.DuplicateDeclaration, At("x", 2));
    analyzedMain(`val x = 1
    val (x, y) = (1, 2)`).shouldReport(DiagnosticCode.DuplicateDeclaration, At("x", 2));
    analyzedMain(`val (x, y) = (1, x)`).shouldReport(DiagnosticCode.UnknownName, At("x", 2));
    analyzedMain(`val (x, y) = (1, 2)
    x = 3`).shouldReport(DiagnosticCode.AssignToImmutable, At("x", 2));
    analyzedMain(`val (_, _) = (None, [])`).shouldHaveNoDiagnostics();
}

@("a tuple is a constant")
unittest
{
    auto a = analyzed(`val t: (Int, Int) = (1, 2)
def main(): Unit => ()`);
    a.shouldHaveNoDiagnostics();
}

private enum stepper = `type Rng(state: Int)
type Game(rng: Rng, score: Int)
def advance(mutable rng: Rng): Int {
    rng.state += 1
    rng.state
}
def add(mutable a: Int, mutable b: Int): Unit { a += b }
`;

@("a mutable parameter can be assigned, and its fields too")
unittest
{
    analyzed(stepper ~ "def main(): Unit { }").shouldHaveNoDiagnostics();
    analyzed("def f(mutable x: Int): Unit { x = 2 }\ndef main(): Unit { }").shouldHaveNoDiagnostics();
    analyzed("def f(x: Int): Unit { x = 2 }\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("x", 2));
}

@("a mutable argument is a place")
unittest
{
    analyzed(stepper ~ `def main(): Unit {
    mutable val r = Rng(1)
    mutable val g = Game(r, 1)
    _ = advance(&r)
    _ = advance(&g.rng)
}`).shouldHaveNoDiagnostics();
    analyzed(stepper ~ "def pass(mutable r: Rng): Int => advance(&r)\ndef main(): Unit { }").shouldHaveNoDiagnostics();
    analyzed(stepper ~ "def main(): Unit {\n    val r = Rng(1)\n    _ = advance(&r)\n}")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("r", 2));
    analyzed(stepper ~ "def pass(r: Rng): Int => advance(&r)\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.AssignToImmutable, At("r", 2));
    analyzed(stepper ~ "def main(): Unit {\n    _ = advance(&Rng(1))\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("Rng(1)", 1));
    analyzed(stepper ~ "def main(): Unit {\n    mutable val rs = [Rng(1)]\n    _ = advance(&rs[0])\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("rs[0]", 1));
}

@("a call says which arguments are mutable, as the function does")
unittest
{
    analyzed(stepper ~ "def main(): Unit {\n    mutable val r = Rng(1)\n    _ = advance(r)\n}")
        .shouldReport(DiagnosticCode.MutabilityMismatch, At("r", 2));
    analyzed("def f(a: Int, x: Int): Int => x\ndef main(): Unit {\n    mutable val r = 1\n    _ = f(1, &r)\n}")
        .shouldReport(DiagnosticCode.MutabilityMismatch, At("r", 2));
    analyzed("def f(x: Int): Int => x\ndef main(): Unit {\n    mutable val r = 1\n    _ = f(&r)\n}")
        .shouldReport(DiagnosticCode.MutabilityMismatch, At("r", 2));
    analyzedMain("mutable val r = 1\n    _ = Int8(&r)").shouldReport(DiagnosticCode.MutabilityMismatch, At("r", 2));
    analyzedMain("mutable val r = [1]\n    _ = length(&r)").shouldReport(DiagnosticCode.NoMatchingOverload, At("length", 1));
    analyzedWithTypes("mutable val r = 1\n    _ = Point(&r, 2)").shouldReport(DiagnosticCode.MutabilityMismatch, At("r", 2));
}

@("a mutable argument has exactly the parameter's type")
unittest
{
    analyzed("def f(mutable x: Int?): Unit { }\ndef main(): Unit {\n    mutable val r = 1\n    f(&r)\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("r", 2));
    analyzed("def f(mutable x: UInt8): Unit { }\ndef main(): Unit {\n    mutable val r = 1\n    f(&r)\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("r", 2));
}

@("two mutable arguments of a call can't overlap")
unittest
{
    analyzed(stepper ~ "def main(): Unit {\n    mutable val a = 1\n    add(&a, &a)\n}")
        .shouldReport(DiagnosticCode.OverlappingWrites, At("a", 5));
    analyzed(stepper ~ `def both(mutable g: Game, mutable r: Rng): Unit { }
def main(): Unit {
    mutable val g = Game(Rng(1), 2)
    both(&g, &g.rng)
}`).shouldReport(DiagnosticCode.OverlappingWrites, At("g.rng", 1));
    analyzed(stepper ~ `def main(): Unit {
    mutable val g = Game(Rng(1), 2)
    add(&g.score, &g.rng.state)
}`).shouldHaveNoDiagnostics();
    analyzed(stepper ~ `def keep(snapshot: Int, mutable x: Int): Unit { }
def main(): Unit {
    mutable val a = 1
    keep(a, &a)
}`).shouldHaveNoDiagnostics();
}

@("the value of a compound assignment can't write the local its target starts at")
unittest
{
    auto start = "type Board(rows: [[Int]], turn: Int)
def reset(mutable rows: [[Int]]): Int => 1
def bump(mutable n: Int): Int => n
"
        ~ "def main(): Unit {
    mutable val grid = [[1, 2]]
    mutable val other = [[1]]
"
        ~ "    mutable val board = Board([[1]], 0)
    mutable val x = 1
    mutable val xs = [1]
";
    analyzed(start ~ "    grid[0][1] += { grid[0] = [3, 4]; 5 }
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("grid", 3));
    analyzed(start ~ "    grid[0] ~= { grid[0][0] = 7; [1] }
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("grid", 3));
    analyzed(start ~ "    grid[0][0] += { grid = [[7]]; 1 }
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("grid", 3));
    analyzed(start ~ "    grid[0][0] += reset(&grid)
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("grid", 3));
    analyzed(start ~ "    board.turn += { board.rows = []; 3 }
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("board", 3));
    analyzed(start ~ "    board.rows[0][0] += if x > 0 { (x, board.turn) = (2, 1); 3 } else 4
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("board", 3));
    // A local on its own is read before the value as well.
    analyzed(start ~ "    x += { x = 5; 1 }
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("x", 3));
    analyzed(start ~ "    xs ~= { xs = [9]; [3] }
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("xs", 3));
    analyzed(start ~ "    x += bump(&x)
}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("x", 3));
    // Reading the place, writing another local, writing it in an index and a plain assignment are allowed.
    analyzed(start ~ "    grid[0][1] *= grid[0][0]
    grid[0] ~= grid[0]
    grid[0][0] += { other[0][0] = 1; 2 }
"
        ~ "    grid[0][0] += reset(&other)
    grid[{ grid = [[5, 6]]; 0 }][1] += 1
    x += x + xs[0]
    grid[0][1] = { grid[0] = [1, 2]; 5 }
}")
        .shouldHaveNoDiagnostics();
}

@("mutability is part of a function's type")
unittest
{
    analyzed(stepper ~ `def main(): Unit {
    val f: (mutable Rng) -> Int = advance
    mutable val r = Rng(1)
    _ = f(&r)
}`).shouldHaveNoDiagnostics();
    analyzed(stepper ~ "def main(): Unit {\n    val f: (Rng) -> Int = advance\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("advance", 2));
}

@("a native or an intrinsic can't take a mutable parameter")
unittest
{
    analyzed("native def f(mutable x: Int): Unit\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.MutableNativeParameter, At("x", 1));
    inLang("intrinsic def print(mutable x: Int): Unit").should.equal([DiagnosticCode.MutableNativeParameter]);
}

@("a native's signature has only types with a C equivalent")
unittest
{
    enum point = "type Point(x: Int)\n";
    foreach (type; ["Int8", "Int16", "Int32", "Int", "UInt8", "UInt16", "UInt32", "UInt", "Float", "Bool"])
    {
        analyzed("native def f(x: " ~ type ~ "): " ~ type ~ "\ndef main(): Unit { }").shouldHaveNoDiagnostics();
    }
    analyzed("native def f(): Unit\nnative def g(): Never\ndef main(): Unit { }").shouldHaveNoDiagnostics();

    foreach (type; ["String", "Int?", "[Int]", "(Int, Bool)", "Point", "(Int) -> Int", "()", "Unit", "Never"])
    {
        analyzed(point ~ "native def f(x: " ~ type ~ "): Int\ndef main(): Unit { }")
            .shouldReport(DiagnosticCode.InvalidNativeType, At(type, type == "Point" ? 2 : 1));
    }
    foreach (type; ["String", "Float?", "[UInt8]", "Point"])
    {
        analyzed(point ~ "native def f(): " ~ type ~ "\ndef main(): Unit { }")
            .shouldReport(DiagnosticCode.InvalidNativeType, At(type, type == "Point" ? 2 : 1));
    }
}

@("a native type and an option of one cross into C, and nothing else made of one does")
unittest
{
    enum file = "native type File\nalias MaybeFile = File?\n";
    analyzed(file ~ "native def open(name: Int): File?\nnative def close(file: File, other: File?): File\ndef main(): Unit { }")
        .shouldHaveNoDiagnostics();
    foreach (type; ["[File]", "(File, File)", "MaybeFile?", "(File) -> Int"])
    {
        analyzed(file ~ "native def f(x: " ~ type ~ "): Int\ndef main(): Unit { }")
            .shouldReport(DiagnosticCode.InvalidNativeType, At(type, 1));
    }
}

@("a native type has no constructor, fields or patterns, and is compared only for equality")
unittest
{
    enum file = "native type File\nnative def open(): File\ntype Held(file: File)\ntype Source = :File | Path(text: String)\n";
    analyzed(file ~ `def main(): Unit {
    val f = open()
    val held = Held(f)
    val source: Source = f
    val ok = f == held.file && [f: 1][f] != None && Some(f) != None
    match source {
        g: File => print(g == f)
        Path(text) => print(text)
    }
}`).shouldHaveNoDiagnostics();
    analyzed(file ~ "def main(): Unit {\n    val f = File\n}").shouldReport(DiagnosticCode.InvalidOperand, At("File", 5));
    analyzed(file ~ "def main(): Unit {\n    val f = File()\n}").shouldReport(DiagnosticCode.InvalidOperand, At("File", 5));
    analyzed(file ~ "def main(): Unit {\n    val f = open().handle\n}")
        .shouldReport(DiagnosticCode.UnknownMember, At("open().handle", 1));
    analyzed(file ~ "def main(): Unit {\n    val f = open() < open()\n}")
        .shouldReport(DiagnosticCode.InvalidOperand, At("open() < open()", 1));
    analyzed(file ~ "def main(): Unit {\n    match open() {\n        File(x) => print(1)\n    }\n}")
        .shouldReport(DiagnosticCode.PatternMismatch, At("File(x)", 1));
}

@("a native type with fields is a structure: it crosses into C by value, and is an ordinary product otherwise")
unittest
{
    enum file = "native type File\nnative type Vector2(x: Float32, y: Float32)\n"
        ~ "native type Held(file: File, maybe: File?, on: Bool, at: Vector2, count: UInt8, size: Float)\n";
    analyzed(file ~ `native def add(a: Vector2, b: Vector2): Vector2
native def make(): Held
def opAdd(a: Vector2, b: Vector2): Vector2 => Vector2(a.x + b.x, a.y + b.y)
def main(): Unit {
    val v = add(Vector2(1.0, 2.0), Vector2(3.0, 4.0)) + Vector2(1.0, 1.0)
    val w = v with (x = 0.0)
    val same = v == w && [v: 1][w] != None && make().at.y == 2.0
    match v {
        Vector2(x, _) => print(x)
    }
}`).shouldHaveNoDiagnostics();
    foreach (type; ["String", "[Int32]", "(Int32, Int32)", "Vector2?", "Int32?", "(Int32) -> Int32"])
    {
        analyzed(file ~ "native type Bad(first: Int32, second: " ~ type ~ ")\ndef main(): Unit { }")
            .shouldReport(DiagnosticCode.InvalidNativeType, At(type, 1));
    }
    analyzed(file ~ "native def f(v: Vector2?): Unit\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.InvalidNativeType, At("Vector2?", 1));
    analyzed(file ~ "native type Loop(next: Loop)\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.UninhabitedType, At("Loop", 1));
    auto cycle = analyzed(file ~ "native type A(b: B)\nnative type B(a: A)\ndef main(): Unit { }");
    assert(cycle.collector.diagnostics.length == 2);
    foreach (d; cycle.collector.diagnostics) assert(d.code == DiagnosticCode.UninhabitedType);
}

@("an intrinsic is declared only in lang, and only for one the compiler implements")
unittest
{
    analyzed("import kit.extra\ndef main(): Unit { }", ["kit/extra.ag": "module kit.extra\nintrinsic def print<T>(value: T): Unit"])
        .shouldReport(DiagnosticCode.IntrinsicOutsideLang, At("print", 1, "kit.extra"));
    analyzed("import language\ndef main(): Unit { }", ["language.ag": "module language\nintrinsic alias CLong"])
        .shouldReport(DiagnosticCode.IntrinsicOutsideLang, At("CLong", 1, "language"));
    analyzed("intrinsic def print<T>(value: T): Unit\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.IntrinsicOutsideLang, At("print", 1));
    analyzed("intrinsic alias CLong\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.IntrinsicOutsideLang, At("CLong", 1));
    analyzed("import stdx\ndef main(): Unit { }", ["stdx.ag": "module stdx\nintrinsic def print<T>(value: T): Unit"])
        .shouldReport(DiagnosticCode.IntrinsicOutsideLang, At("print", 1, "stdx"));

    inLang("intrinsic def sin(x: Float): Float").should.equal([DiagnosticCode.UnknownIntrinsic]);
    inLang("intrinsic alias CWord").should.equal([DiagnosticCode.UnknownIntrinsic]);
    inLang("intrinsic def panic(message: String): Never").length.should.equal(0);
}

@("intrinsics of one name can be overloaded by their parameter types, but not repeated")
unittest
{
    inLang("intrinsic def min(a: Float, b: Float): Float
intrinsic def min(a: Float32, b: Float32): Float32").length
        .should.equal(0);
    inLang("intrinsic def min(a: Float, b: Float): Float
intrinsic def min(x: Float, y: Float): Float")
        .should.equal([DiagnosticCode.DuplicateOverload]);
}

@("assert takes a Bool and optionally a String message, and can only be called")
unittest
{
    analyzed("def main(): Unit {\n    assert(1 < 2)\n    assert(true, \"m\")\n    (1 == 1).assert()\n}")
        .shouldHaveNoDiagnostics();
    analyzed("def main(): Unit {\n    assert(7)\n}").shouldReport(DiagnosticCode.TypeMismatch, At("7", 1));
    analyzed("def main(): Unit {\n    assert(true, 7)\n}").shouldReport(DiagnosticCode.TypeMismatch, At("7", 1));
    analyzed("def main(): Unit {\n    val f: (Bool) -> Unit = assert\n}")
        .shouldReport(DiagnosticCode.InvalidOperand, At("assert", 1));
}

@("a native can't be called while a constant is evaluated")
unittest
{
    analyzed("native def f(): Int\nval c: Int = f()\ndef main(): Unit { }")
        .shouldReport(DiagnosticCode.NonConstantInitializer, At("f", 2));
}


@("with checks each value against its field, and has the object's type")
unittest
{
    analyzed(stepper ~ `type Limited(limit: UInt8?, game: Game)
def main(): Unit {
    val l = Limited(None, Game(Rng(1), 2))
    val m: Limited = l with (limit = 200, game.rng.state = 3)
}`).shouldHaveNoDiagnostics();
    analyzedWithTypes(`val p = Point(1, 2)
    val q = p with (x = "a")`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
}

@("with only reaches declared fields")
unittest
{
    analyzedWithTypes(`val p = Point(1, 2)
    val q = p with (z = 1)`).shouldReport(DiagnosticCode.UnknownMember, At("z", 1));
    analyzedWithTypes(`val p = Point(1, 2)
    val q = p with (x.y = 1)`).shouldReport(DiagnosticCode.UnknownMember, At("x.y", 1));
    analyzedMain(`val q = (1, 2) with (x = 1)`).shouldReport(DiagnosticCode.UnknownMember, At("x", 1));
}

@("two updates of one with can't overlap")
unittest
{
    analyzedWithTypes(`val p = Point(1, 2)
    val q = p with (x = 1, x = 2)`).shouldReport(DiagnosticCode.OverlappingWrites, At("x", 3));
    analyzed(stepper ~ `def main(): Unit {
    val g = Game(Rng(1), 2)
    val h = g with (rng = Rng(2), rng.state = 3)
}`).shouldReport(DiagnosticCode.OverlappingWrites, At("rng.state", 3));
}

@("with works on an immutable binding")
unittest
{
    analyzedWithTypes(`val p = Point(1, 2)
    val q = p with (x = 3)
    p.x = 1`).shouldReport(DiagnosticCode.AssignToImmutable, At("p", 3));
}

@("x.f() is f(x)")
unittest
{
    auto a = analyzed("def twice(n: Int): Int => n * 2\ndef main(): Unit {\n    val qq = 1\n    val r = qq.twice()\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("r", 1), "Int");
}

@("x&.f() changes x when f changes its first argument, and x is a place")
unittest
{
    enum bump = "def bump(mutable n: Int): Int => n\ndef main(): Unit {\n";
    analyzed(bump ~ "    mutable val qq = 1\n    val r = qq&.bump()\n}").shouldHaveNoDiagnostics();
    analyzed(bump ~ "    mutable val qq = 1\n    val r = qq.bump()\n}").shouldReport(DiagnosticCode.MutabilityMismatch, At("qq", 2));
    analyzed(bump ~ "    val r = 1.bump()\n}").shouldReport(DiagnosticCode.MutabilityMismatch, At("1", 1));
    analyzed(bump ~ "    val qq = 1\n    val r = qq&.bump()\n}").shouldReport(DiagnosticCode.AssignToImmutable, At("qq", 2));
    analyzed(bump ~ "    val r = 1&.bump()\n}").shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("1", 1));
    analyzed(bump ~ "    mutable val qq = [1]\n    val r = qq[0]&.bump()\n}")
        .shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("qq", 2));
    analyzed(bump ~ "    val qq: Int? = 1\n    val r = qq?.bump()\n}").shouldReport(DiagnosticCode.InvalidAssignmentTarget, At("qq", 2));
}

@("a receiver that x&.f() changes has to be exactly the parameter's type")
unittest
{
    analyzed("def bump(mutable n: Int?): Int => 1\ndef main(): Unit {\n    mutable val qq = 1\n    val r = qq&.bump()\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("qq", 2));
}

@("a receiver that x&.f() changes can't overlap another argument marked &")
unittest
{
    analyzed("def f(mutable a: Int, mutable b: Int): Unit => ()\ndef main(): Unit {\n    mutable val qq = 1\n    qq&.f(&qq)\n}")
        .shouldReport(DiagnosticCode.OverlappingWrites, At("qq", 3));
}

@("x&.f() writes x, for a compound assignment's value")
unittest
{
    analyzed("def bump(mutable n: [Int]): Int => 1\ndef main(): Unit {\n    mutable val qq = [1]\n    qq[0] += qq&.bump()\n}")
        .shouldReport(DiagnosticCode.CompoundValueWritesPlace, At("qq", 3));
}

@("an argument can't read a place before a later argument of the call changes it")
unittest
{
    enum decls = "type L(pos: Int)\ntype P(l: L, d: Int)\ndef get(mutable p: P): Int => 1\ndef lget(mutable l: L): Int => 1\n"
        ~ "def two(a: P, b: Int): Int => 1\ndef ints(a: Int, b: Int): Int => 1\ndef mut(mutable p: P, b: Int): Int => 1\n"
        ~ "def main(): Unit {\n    mutable val pp = P(L(0), 0)\n    mutable val qq = P(L(0), 0)\n";
    auto a = analyzed(decls ~ "    val r = two(pp, get(&pp))\n}");
    a.shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    import std.algorithm : canFind;

    assert(a.collector.diagnostics[0].message.canFind("`pp` is read here, in argument 1 of `two`, before `get` changes `pp` in argument 2"));
    analyzed(decls ~ "    val r = two(pp, pp&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = pp.two(pp&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = ints(ints(pp.d, 1), pp&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = ints(pp.l.pos, pp.l&.lget())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = two(pp, pp.l&.lget())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = ints(pp.l.pos, pp&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    def inner(mutable mm: P): Int => two(mm, mm&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("mm", 2));
    analyzed(decls ~ "    val f = (mutable mm: P) => two(mm, mm&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("mm", 2));
}

@("what may read a place in a call that changes it")
unittest
{
    enum decls = "type L(pos: Int)\ntype P(l: L, d: Int)\ndef get(mutable p: P): Int => 1\ndef lget(mutable l: L): Int => 1\n"
        ~ "def two(a: P, b: Int): Int => 1\ndef ints(a: Int, b: Int): Int => 1\ndef mut(mutable p: P, b: Int): Int => 1\n"
        ~ "def fn(f: (Int) -> Int, b: Int): Int => 1\n"
        ~ "def main(): Unit {\n    mutable val pp = P(L(0), 0)\n    mutable val qq = P(L(0), 0)\n";
    foreach (body; ["val r = two(pp, qq&.get())", "val r = ints(pp.d, pp.l&.lget())", "val r = mut(&pp, pp.d)",
        "val r = mut(&pp, pp&.get())", "val r = pp&.mut(pp.d)", "val r = ints(pp&.get(), pp.d)",
        "val r = fn(x => x + 1, pp&.get())", "val r = ints(get(&pp), get(&pp))", "val r = ints(pp&.get(), pp&.get())"])
    {
        analyzed(decls ~ "    " ~ body ~ "\n}").shouldHaveNoDiagnostics();
    }
}

@("a lambda in an argument reads the mutable place it captures where it's written")
unittest
{
    enum decls = "type P(d: Int)\ndef get(mutable p: P): Int => 1\ndef fn(f: (Int) -> Int, b: Int): Int => 1\n"
        ~ "def main(): Unit {\n    mutable val pp = P(0)\n";
    analyzed(decls ~ "    val r = fn(x => x + pp.d, pp&.get())\n}").shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = fn(x => (() => x + pp.d)(), get(&pp))\n}")
        .shouldReport(DiagnosticCode.ReadBeforeChange, At("pp", 2));
    analyzed(decls ~ "    val r = fn(x => { mutable val q = P(x); q.d }, pp&.get())\n}").shouldHaveNoDiagnostics();
}

@("x&.f() on a function that doesn't change x is x = x.f(), and on a field an error")
unittest
{
    enum decls = "type T(n: Int, g: () -> Int)\ndef twice(t: T): Int => t.n * 2\ndef same(t: T): T => t\ndef main(): Unit {\n    mutable val qq = T(1, () => 2)\n";
    analyzed(decls ~ "    val r = qq&.twice()\n}").shouldReport(DiagnosticCode.TypeMismatch, At("qq&.twice()", 1));
    auto a = analyzed(decls ~ "    val r = qq&.same()\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("qq&.same()", "Unit");
    analyzed(decls ~ "    val r = qq&.g()\n}").shouldReport(DiagnosticCode.MutabilityMismatch, At("qq", 2));
}

@("x&.f() on a receiver or function that's already an error reports only that error")
unittest
{
    enum decls = "def bump(mutable n: Int): Unit => ()\ndef show(n: Int): String => \"\"\ndef main(): Unit {\n    mutable val qq = 1\n";
    analyzed(decls ~ "    nope&.bump()\n}").shouldReport(DiagnosticCode.UnknownName, At("nope", 1));
    analyzed(decls ~ "    qq.nope()&.bump()\n}").shouldReport(DiagnosticCode.UnknownMember, At("qq", 2));
    analyzed(decls ~ "    qq&.nope()\n}").shouldReport(DiagnosticCode.UnknownMember, At("qq", 2));
    analyzed(decls ~ "    qq&.show()&.bump()\n}").shouldReport(DiagnosticCode.TypeMismatch, At("qq&.show()", 1));
}

@("a later mutable argument of x.f(...) is fine, and still has to be marked")
unittest
{
    enum f = "def f(a: Int, mutable b: Int): Int => a\ndef main(): Unit {\n    val qq = 1\n    mutable val zz = 2\n";
    analyzed(f ~ "    val r = qq.f(&zz)\n}").shouldHaveNoDiagnostics();
    analyzed(f ~ "    val r = qq.f(zz)\n}").shouldReport(DiagnosticCode.MutabilityMismatch, At("zz", 2));
}

@("a receiver is promoted as any first argument is, but a value doesn't convert")
unittest
{
    analyzed("def f(x: UInt8): Int => 1\ndef main(): Unit {\n    val qq = 1\n    val r = qq.f()\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("qq", 2));
    analyzed("def f(x: Int?): Int => 1\ndef main(): Unit {\n    val qq = 1\n    val r = qq.f()\n}").shouldHaveNoDiagnostics();
    analyzed("def f(x: Int): Int => 1\ndef main(): Unit {\n    val qq: Int? = 1\n    val r = qq.f()\n}")
        .shouldReport(DiagnosticCode.TypeMismatch, At("qq", 2));
}

@("a function with no parameters can't be called on a value")
unittest
{
    analyzed("def f(): Int => 1\ndef main(): Unit {\n    val qq = 1\n    val r = qq.f()\n}")
        .shouldReport(DiagnosticCode.WrongArgumentCount, At("qq.f", 1));
}

@("x.f() counts the receiver as an argument")
unittest
{
    analyzed("def f(a: Int, b: Int): Int => 1\ndef main(): Unit {\n    val qq = 1\n    val r = qq.f()\n}")
        .shouldReport(DiagnosticCode.WrongArgumentCount, At("qq.f()", 1));
}

@("only a function can be called on a value")
unittest
{
    analyzed("val k: Int = 1\ndef main(): Unit {\n    val qq = 1\n    val r = qq.k()\n}")
        .shouldReport(DiagnosticCode.UnknownMember, At("qq.k", 1));
    analyzed("type K(n: Int)\ndef main(): Unit {\n    val qq = 1\n    val r = qq.K()\n}")
        .shouldReport(DiagnosticCode.UnknownMember, At("qq.K", 1));
}

@("a field comes before a function of the same name, even one that can't be called")
unittest
{
    analyzed("type T(n: Int)\ndef n(t: T): Int => 1\ndef main(): Unit {\n    val qq = T(1)\n    val r = qq.n()\n}")
        .shouldReport(DiagnosticCode.NotCallable, At("qq.n()", 1));
}

@("a receiver with no type of its own is fitted by its shape, as a first argument is")
unittest
{
    analyzed("def f(x: Int?): Int => 1\ndef main(): Unit {\n    val r = None.f()\n}").shouldHaveNoDiagnostics();
    analyzed("def f<T>(x: T?): Int => 1\ndef main(): Unit {\n    val r = None.f()\n}")
        .shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
}

@("x.length() is the array length, and needs an array")
unittest
{
    analyzedMain("    val r = [1].length()").shouldHaveNoDiagnostics();
    analyzedMain("    val qq = 1\n    val r = qq.length()").shouldReport(DiagnosticCode.NoMatchingOverload, At("qq", 2));
}

private enum sums = "type Peg = Literal(text: String) | Sequence(parts: [Peg]) | Empty\n"
    ~ "type Color = Red | Green | Blue\n"
    ~ "type P2(x: Int)\ntype P3(x: Int, z: Int)\ntype Point = :P2 | :P3\n";

private Analyzed sumMain(string body)
{
    return analyzed(sums ~ "def main(): Unit {\n" ~ body ~ "\n}");
}

@("a constructor of an owned member is the sum, and of a referenced one is itself")
unittest
{
    auto a = sumMain("    val qa = Literal(\"a\")\n    val qr = Red\n    val qp = P2(1)\n    val qs = [Red, Green]");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType(`Literal("a")`, 1, "Peg");
    a.shouldHaveType("Red", 2, "Color");
    a.shouldHaveType("P2(1)", 1, "P2");
    a.shouldHaveType("[Red, Green]", 1, "[Color]");
}

@("a constructor checked against its member builds the member")
unittest
{
    auto a = sumMain("    val l: Literal = Literal(\"a\")\n    val t = l.text\n    val o: Literal? = Literal(\"b\")");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType(`Literal("a")`, 1, "Literal");
    sumMain("    val t = Literal(\"a\").text").shouldReport(DiagnosticCode.UnknownMember, At(`Literal("a").text`, 1));
}

@("join takes a member to its sum and never invents one")
unittest
{
    sumMain("    val l: Literal = Literal(\"a\")\n    val q = if true => l else Empty").shouldHaveNoDiagnostics();
    sumMain("    val q = if true => P2(1) else P3(1, 2)").shouldReport(DiagnosticCode.TypeMismatch, At("if true => P2(1) else P3(1, 2)", 1));
    analyzed("type P2\ntype P3\ntype A = :P2 | :P3\ndef f(): A => if true => P2 else P3\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
}

@("a literal goes into a sum as the number member that overloads taking each would be chosen by")
unittest
{
    import std.algorithm.searching : canFind;

    auto a = analyzed("type V = :Int8 | :String\ntype W = :Int8 | :Int\ntype M = :Int8 | :Float\ntype U = :UInt8 | :Int16\n"
        ~ "def main(): Unit {\n    val v: V = 1\n    val w: W = 2\n    val m: M = 3\n    val n: M = 300\n    val u: U = -4\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("1", "Int8");
    a.shouldHaveType("2", "Int");
    a.shouldHaveType("3", "Int8");
    a.shouldHaveType("300", "Float");
    a.shouldHaveType("4", "Int16");
    // Two integer members, and neither is the default.
    auto tied = analyzed("type P = :Int8 | :Int16\ndef main(): Unit {\n    val p: P = 1\n}");
    tied.shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    assert(tied.collector.diagnostics[0].message.canFind("`Int8` or `Int16`"), tied.collector.diagnostics[0].message);
    analyzed("type V = :Int? | :String\ndef main(): Unit {\n    val v: V = 1\n}").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    // Where its value fits no member, it's reported against the member a lone function would take.
    analyzed("type V = :Int8 | :String\ndef main(): Unit {\n    val v: V = 300\n}").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzed("type V = :Int8 | :Int16\ndef main(): Unit {\n    val v: V = 300\n}").shouldHaveNoDiagnostics();
}

@("an integer literal in a sum with no integer member is the float literal of its value, a Float before a Float32")
unittest
{
    auto a = analyzed("type N = :Float32 | :Float\ntype M = :Float32 | :String\ntype I = :Int8 | :Float\n"
        ~ "def main(): Unit {\n    val s: N = 1\n    val o: N? = -2\n    val m: M = 3\n    val i: I = 4\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("1", "Float");
    a.shouldPromoteTo("1", 1, "N");
    a.shouldHaveType("2", "Float");
    a.shouldHaveType("3", "Float32");
    a.shouldHaveType("4", "Int8");
}

@("an integer literal too large for 64 bits is the float literal of its value where only a float fits")
unittest
{
    auto a = analyzed("def f(x: Float32): Unit => ()\ndef main(): Unit {\n    val x: Float = 99999999999999999999\n"
        ~ "    val y: Float32? = -0x10000000000000000\n    f(100000000000000000000001)\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("99999999999999999999", "Float");
    analyzedMain("val x = 99999999999999999999").shouldReport(DiagnosticCode.LiteralOutOfRange, At("99999999999999999999", 1));
    analyzedMain("val x: Int = 99999999999999999999").shouldReport(DiagnosticCode.LiteralOutOfRange, At("99999999999999999999", 1));
    analyzedMain("val x: Float32 = 1000000000000000000000000000000000000000")
        .shouldReport(DiagnosticCode.LiteralOutOfRange, At("1000000000000000000000000000000000000000", 1));
    // An integer type it would have to fit in isn't a candidate.
    auto h = analyzed("def h(x: Int8): Unit => ()\ndef h(x: Float): Unit => ()\ndef main(): Unit => h(99999999999999999999)");
    h.shouldHaveNoDiagnostics();
    h.shouldCall(At("h", 3), At("h", 2));
}

@("promotion into a sum is one step, under any option and error-union layers")
unittest
{
    analyzed("type V = :Int? | :String\ndef f(x: Int): V => x\ndef main(): Unit => ()").shouldReport(DiagnosticCode.TypeMismatch, At("x", 2));
    analyzed("type V = :Int? | :String\ndef f(x: Int): V? => x\ndef main(): Unit => ()").shouldReport(DiagnosticCode.TypeMismatch, At("x", 2));
    analyzed("type A\ntype B = :A | :Int\ntype C = :B | :String\ndef f(a: A): C? => a\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.TypeMismatch, At("a", 2));
    analyzed("type V = :Int8 | :Int16\ndef main(): Unit {\n    val v: V? = 1\n}").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
    analyzed("type V = :Int? | :String\ndef main(): Unit {\n    val v: V? = 1\n}").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

/// Asserts that the `nth` expression spelled `text` is promoted to `expected` after it's evaluated.
void shouldPromoteTo(const Analyzed a, string text, size_t nth, string expected,
    string file = __FILE__, size_t line = __LINE__)
{
    auto start = occurrence(a.sources["main"], text, nth);
    size_t[2] span = [start, start + text.length];
    auto id = span in a.names["main"].exprs;
    if (id is null) throw new AssertError(format("No expression spans exactly `%s` #%s", text, nth), file, line);
    auto promoted = a.analysis.promotionOf(*id);
    auto actual = promoted is null ? "nothing" : a.analysis.types.describe(*promoted);
    if (actual != expected)
    {
        throw new AssertError(format("`%s` #%s is promoted to %s, expected %s", text, nth, actual, expected), file, line);
    }
}

@("injection into a sum goes on through option and error-union layers")
unittest
{
    enum decls = "type Box<T>(value: T)\ntype Held = :Box<Int> | :Box<String>\ntype Oops(code: Int)\ntype Mine = :Int | :String\n"
        ~ "type Small = :Int8 | :String\ntype Holder(h: Held?)\n"
        ~ "def take(h: Held?): Unit => ()\ndef give(): Held ! Oops => Box(\"g\")\ndef boxed(): Box<Int> ! Oops => Box(9)\n"
        ~ "def built(): Held ! Oops => Box(\"s\")\ndef small(): Small? ! Oops => 5\n"
        ~ "def passed(): Held? ! Oops {\n    val h: Held? = boxed()?\n    return h\n}\n";
    auto a = analyzed(decls ~ "def main(): Unit {\n    val h: Held? = Box(7)\n"
        ~ "    val i = 3\n    val m: Mine? = i\n    val n: (Mine?)? = \"n\"\n"
        ~ "    take(Box(1))\n    val held = Holder(Box(2))\n    val xs: [Held?] = [Box(4), None]\n}");
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("Box(7)", "Box<Int>");
    a.shouldPromoteTo("Box(7)", 1, "Held?");
    a.shouldPromoteTo(`Box("s")`, 1, "Held ! Oops");
    a.shouldPromoteTo(`Box("g")`, 1, "Held ! Oops");
    a.shouldPromoteTo("boxed()?", 1, "Held?");
    a.shouldPromoteTo("i", 2, "Mine?");
    a.shouldHaveType("5", "Int8");
    a.shouldPromoteTo("5", 1, "Small? ! Oops");
    a.shouldPromoteTo(`"n"`, 1, "(Mine?)?");
    a.shouldPromoteTo("Box(1)", 1, "Held?");
    a.shouldPromoteTo("Box(2)", 1, "Held?");
    a.shouldPromoteTo("Box(4)", 1, "Held?");
}

@("a sum's name isn't a value, and it has no fields")
unittest
{
    sumMain("    val q = Peg").shouldReport(DiagnosticCode.InvalidOperand, At("Peg", 3));
    sumMain("    val q = Peg(1)").shouldReport(DiagnosticCode.InvalidOperand, At("Peg", 3));
    sumMain("    mutable val p = Empty\n    p.text = \"a\"").shouldReport(DiagnosticCode.UnknownMember, At("p.text", 1));
}

@("sums are comparable, and aren't ordered")
unittest
{
    analyzed("type F(f: () -> Int)\ntype S = :F | :Int\ndef main(): Unit {\n    val a: S = 1\n    val q = a == a\n}")
        .shouldHaveNoDiagnostics();
    sumMain("    val q = Red < Green").shouldReport(DiagnosticCode.InvalidOperand, At("Red", 2));
}

@("sum members have to make sense")
unittest
{
    analyzed("type A = :Int | :Never\ndef main(): Unit => ()").shouldReport(DiagnosticCode.InvalidSumMember, At("Never", 1));
    analyzed("type A = :A | :Int\ndef main(): Unit => ()").shouldReport(DiagnosticCode.InvalidSumMember, At("A", 2));
    analyzed("type A = :Int | :Int64\ndef main(): Unit => ()").shouldReport(DiagnosticCode.InvalidSumMember, At("Int64", 1));
    analyzed("type A = B | B\ndef main(): Unit => ()").shouldReport(DiagnosticCode.InvalidSumMember, At("B", 2));
}

@("a bare name in a sum is declared once")
unittest
{
    analyzed("type A = X | Y\ntype B = X | Z\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("X", 2));
    analyzed("type X\ntype A = :X | Y\ntype B = :X | Z\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
    analyzed("type A = None | Y\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("None", 1));
    analyzed("type A = Some(x: Int) | Y\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("Some", 1));
}

@("a match has to cover its subject, naming what's missing")
unittest
{
    auto a = sumMain("    val q = match Red {\n        Red => 1\n    }");
    a.shouldReport(DiagnosticCode.NonExhaustiveMatch, At("match Red {\n        Red => 1\n    }", 1));
    sumMain("    val q = match Red {\n        Red => 1\n        _ => 2\n    }").shouldHaveNoDiagnostics();
    sumMain("    val q = match 1 {\n        1 => 1\n    }").shouldReport(DiagnosticCode.NonExhaustiveMatch, At("match 1 {\n        1 => 1\n    }", 1));
    sumMain("    val q = match true {\n        true => 1\n    }").shouldReport(DiagnosticCode.NonExhaustiveMatch, At("match true {\n        true => 1\n    }", 1));
    sumMain("    val q = match true {\n        true => 1\n        false => 2\n    }").shouldHaveNoDiagnostics();
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(1) => 1\n        None => 2\n    }")
        .shouldReport(DiagnosticCode.NonExhaustiveMatch, At("match o {\n        Some(1) => 1\n        None => 2\n    }", 1));
    sumMain("    val p: Point = P2(1)\n    val q = match (p, true) {\n        (P2(_), true) => 1\n        (P3(_, _), _) => 2\n        (_, false) => 3\n    }").shouldHaveNoDiagnostics();
}

@("an arm that can't run is an error")
unittest
{
    sumMain("    val q = match Red {\n        _ => 1\n        Red => 2\n    }").shouldReport(DiagnosticCode.UnreachableArm, At("Red", 3));
    sumMain("    val q = match 1 {\n        1 => 1\n        1 => 2\n        _ => 3\n    }").shouldReport(DiagnosticCode.UnreachableArm, At("1", 4));
    sumMain("    val q = match Red {\n        Red => 1\n        Green => 2\n        Blue => 3\n        _ => 4\n    }").shouldReport(DiagnosticCode.UnreachableArm, At("_", 1));
}

@("alternatives count towards covering the subject")
unittest
{
    sumMain("    val q = match Red {\n        Red | Green => 1\n        Blue => 2\n    }").shouldHaveNoDiagnostics();
    sumMain("    val q = match Red {\n        Red | Green => 1\n    }").shouldReport(DiagnosticCode.NonExhaustiveMatch,
        At("match Red {\n        Red | Green => 1\n    }", 1));
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(1 | 2) => 1\n        Some(_) | None => 2\n    }").shouldHaveNoDiagnostics();
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(1 | 2) => 1\n        None => 2\n    }").shouldReport(
        DiagnosticCode.NonExhaustiveMatch, At("match o {\n        Some(1 | 2) => 1\n        None => 2\n    }", 1));
    sumMain("    val p: Point = P2(1)\n    val q = match (p, true) {\n        (P2(_) | P3(_, _), true) => 1\n        (_, false) => 3\n    }")
        .shouldHaveNoDiagnostics();
    // Alternatives on both sides of a tuple.
    sumMain("    val q = match (Red, Green) {\n        (Red | Green, Red) => 1\n        (Blue, _) | (_, Blue) => 2\n    }")
        .shouldReport(DiagnosticCode.NonExhaustiveMatch, At("match (Red, Green) {\n        (Red | Green, Red) => 1\n        (Blue, _) | (_, Blue) => 2\n    }", 1));
    sumMain("    val q = match (Red, Green) {\n        (Red | Green, Red | Green) => 1\n        (Blue, _) | (_, Blue) => 2\n    }")
        .shouldHaveNoDiagnostics();
    sumMain("    val q = match (Red, Green) {\n        (Red | Green | Blue, Red | Green) => 1\n        (_, Blue) => 2\n    }")
        .shouldHaveNoDiagnostics();
}

@("an alternative that can't match is reported where it's written")
unittest
{
    sumMain("    val q = match 1 {\n        1 | 1 => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.UnreachableArm, At("1", 3));
    sumMain("    val q = match 1 {\n        _ | 1 => 1\n    }").shouldReport(DiagnosticCode.UnreachableArm, At("1", 2));
    sumMain("    val q = match Red {\n        Red => 1\n        Red | Green => 2\n        _ => 3\n    }")
        .shouldReport(DiagnosticCode.UnreachableArm, At("Red", 4));
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(1 | 2 | 1) => 1\n        _ => 2\n    }")
        .shouldReport(DiagnosticCode.UnreachableArm, At("1", 3));
    sumMain("    val q = match (Red, Green) {\n        (Red | Green, Red | Green) => 1\n        (Red, Green) | (Blue, _) => 2\n        _ => 3\n    }")
        .shouldReport(DiagnosticCode.UnreachableArm, At("(Red, Green)", 2));
    // An arm covered whole is reported once, as an arm.
    auto whole = sumMain("    val q = match Red {\n        Red | Green | Blue => 1\n        Red | Green => 2\n    }");
    whole.shouldReport(DiagnosticCode.UnreachableArm, At("Red | Green", 3));
    assert(whole.collector.diagnostics.length == 1);
}

@("an alternative inside another is reported when an earlier alternative around it covers it")
unittest
{
    // `Some(1)` before it covers the inner `1` of `Some(1 | 2)`.
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(1) | Some(1 | 2) => 1\n        _ => 2\n    }")
        .shouldReport(DiagnosticCode.UnreachableArm, At("1", 3));
    // `(1, _)` before it covers the `1` of `(1 | 2, 3)`.
    sumMain("    val q = match (1, 3) {\n        (1, _) | (1 | 2, 3) => 1\n        _ => 2\n    }")
        .shouldReport(DiagnosticCode.UnreachableArm, At("1", 3));
}

@("an if val alternative covered by an earlier one is reported")
unittest
{
    sumMain("    val q = if Green is Red | Red => 1 else 2").shouldReport(DiagnosticCode.UnreachableArm, At("Red", 3));
}

@("`!` before the value of an `is` is checked once however deep such tests nest")
unittest
{
    import core.time : MonoTime, seconds;

    // Each level types its operand twice, so 20 levels is a million checks of the innermost.
    auto test = "o is Some(_)";
    foreach (_; 0 .. 20) test = "!(" ~ test ~ ") is false";
    auto start = MonoTime.currTime;
    sumMain("    val o: Int? = 1
    val q = " ~ test).shouldHaveNoDiagnostics();
    assert(MonoTime.currTime - start < 3.seconds, "nested `!(...) is P` takes time exponential in its depth");
}

@("an alternative binds no names")
unittest
{
    sumMain("    val p: Point = P2(1)\n    val q = match p {\n        P2(a) | P3(_, _) => 1\n        _ => 2\n    }")
        .shouldReport(DiagnosticCode.AlternativeBinding, At("a", 1));
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(n | 2) => 1\n        _ => 2\n    }")
        .shouldReport(DiagnosticCode.AlternativeBinding, At("n", 1));
    sumMain("    val q = match Red {\n        x | Red => 1\n    }").shouldReport(DiagnosticCode.AlternativeBinding, At("x", 3));
    sumMain("    val o: Int? = 1\n    val q = match o {\n        Some(_) | None => 1\n    }").shouldHaveNoDiagnostics();
}

@("an alternative has to fit the subject")
unittest
{
    sumMain("    val q = match Red {\n        Red | Some(1) => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("Some(1)", 1));
}

@("patterns have to fit their subject")
unittest
{
    sumMain("    val q = match Red {\n        Literal(a) => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("Literal(a)", 1));
    sumMain("    val q = match Empty {\n        Literal(a, b) => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("Literal(a, b)", 1));
    sumMain("    val q = match Red {\n        Some(a) => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("Some(a)", 1));
    sumMain("    val q = match Red {\n        1 => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("1", 1));
    sumMain("    val q = match Red {\n        Color(a) => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("Color(a)", 1));
    sumMain("    val q = match Red {\n        x: Int => 1\n        _ => 2\n    }").shouldReport(DiagnosticCode.PatternMismatch, At("x: Int", 3));
}

@("pattern bindings follow the rules for locals and last for their arm")
unittest
{
    sumMain("    val p = Red\n    val q = match Red {\n        p => 1\n    }").shouldReport(DiagnosticCode.ShadowedDeclaration, At("p", 2));
    sumMain("    val q = match (1, 2) {\n        (a, a) => 1\n    }").shouldReport(DiagnosticCode.DuplicateDeclaration, At("a", 2));
    sumMain("    val q = match 1 {\n        a => a\n    }\n    val r = a").shouldReport(DiagnosticCode.UnknownName, At("a", 3));
    sumMain("    val q = match (1, 2) {\n        (_, _) => 1\n    }").shouldHaveNoDiagnostics();
}

@("panic never returns")
unittest
{
    analyzed("def f(): Int => panic(\"no\")\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
    analyzed("def f(): Int => panic(1)\ndef main(): Unit => ()").shouldReport(DiagnosticCode.TypeMismatch, At("1", 1));
}

unittest
{
    // Interchangeable with the type it names.
    auto a = analyzed(`alias Meters = Float
    alias Pair = (Int, Int)
    alias Later = Pair
    alias Fn = (Later) -> Meters
    type Node(next: Link)
    alias Link = Node?
    val limit: Meters = 1.5
    def add(a: Meters, b: Float): Float => a + b
    def first(p: Later): Int { val (a, _) = p; a }
    def main(): Unit {
        val f: Fn = p => Float(first(p))
        val m: Meters = Meters(1)
        val n = Node(None)
        val l: Link = Some(n)
        _ = add(m, f((1, 2))) + limit
        _ = l
    }`);
    assert(!a.collector.hasErrors);
}

unittest
{
    analyzed("alias A = A\ndef main(): Unit => ()").shouldReport(DiagnosticCode.RecursiveAlias, At("A", 1));
    analyzed("alias A = [A]\ndef main(): Unit => ()").shouldReport(DiagnosticCode.RecursiveAlias, At("A", 1));
    analyzed("alias A = B?\nalias B = (A, Int)\ndef main(): Unit => ()").shouldReport(DiagnosticCode.RecursiveAlias, At("A", 1));
    analyzed("alias A = Int\ntype A\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("A", 2));
    analyzed("alias Int = Float\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("Int", 1));
    analyzed("alias None = Int\ndef main(): Unit => ()").shouldReport(DiagnosticCode.DuplicateDeclaration, At("None", 1));
    analyzed("alias A = Missing\ndef main(): Unit => ()").shouldReport(DiagnosticCode.UnknownType, At("Missing", 1));
    analyzed("private type P\nalias A = [P]\ndef main(): Unit => ()").shouldReport(DiagnosticCode.PrivateTypeExposed, At("P", 2));
    analyzed("private alias A = Int\ndef f(a: A): Int => 1\ndef main(): Unit => ()").shouldReport(DiagnosticCode.PrivateTypeExposed, At("A", 2));
    analyzed("alias A = [Int]\nval a: A = []\ndef main(): Unit => ()").shouldReport(DiagnosticCode.InvalidConstantType, At("A", 2));
    analyzed("alias A = [Int]\ndef main(): Unit { _ = A(1) }").shouldReport(DiagnosticCode.AliasIsNotAValue, At("A", 2));
    analyzed("alias A = Float\ndef main(): Unit { _ = A }").shouldReport(DiagnosticCode.AliasIsNotAValue, At("A", 2));
    analyzed("alias A = Bool\ndef main(): Unit { _ = A(1) }").shouldReport(DiagnosticCode.AliasIsNotAValue, At("A", 2));
    analyzed("alias M = Float\ndef main(): Unit { val s: String = M(1) }").shouldReport(DiagnosticCode.TypeMismatch, At("M", 2));
}

unittest
{
    auto library = ["lib.ag": "module lib\nprivate alias Hidden = Int\nalias Shown = Int\n"];
    analyzed("import lib\ndef main(): Unit { val x: lib.Hidden = 1 }", library)
        .shouldReport(DiagnosticCode.PrivateMember, At("lib", 2));
    analyzed("import lib\ndef main(): Unit { val x: Hidden = 1 }", library)
        .shouldReport(DiagnosticCode.UnknownType, At("Hidden", 1));
    analyzed("import lib\ndef main(): Unit { _ = lib.Hidden(1) }", library)
        .shouldReport(DiagnosticCode.PrivateMember, At("lib", 2));
}

@("a starting file with no module line, named into lang by its file name, can't declare an intrinsic")
unittest
{
    import std.algorithm : canFind, map;
    import std.array : array;
    import silver.loader : load, Packages;
    import silver.sema.analysis : analyze;

    foreach (file; ["lang.ag", "lang.evil.ag"])
    {
        auto context = new SourceContext;
        auto program = load("intrinsic def panic(message: String): Never\ndef main(): Unit { }", file,
            Packages([]), null, context);
        if (!context.collector.hasErrors) analyze(program, context.collector, Target.host);
        auto codes = context.collector.errors.map!(e => e.code).array;
        assert(codes.canFind(DiagnosticCode.NotInLang),
            file ~ " was accepted as part of lang: " ~ "%s".format(codes));
    }
}

@("an error about a call's only function of that many arguments, when it's imported, says which others there are")
unittest
{
    analyzed("import ranges\ndef last(n: Int, m: Int): Int => m\ndef main(): Unit {\n    print(last(1))\n}", rangeFiles())
        .onlyMessage(DiagnosticCode.UnsatisfiedBound)
        .should.endWith("; there's also `main.last(Int, Int)`, which takes 2 arguments");
    analyzed("def find(name: String): Int => 1\ndef main(): Unit {\n    print(find(3))\n}")
        .onlyMessage(DiagnosticCode.TypeMismatch).should.endWith("type `String`");
}

@("a result type or a constant's type left out is worked out where it's needed, in any order")
unittest
{
    auto a = analyzed("def main() { }\ndef c() => b() + 1\ndef b() => a()\ndef a() => 3\n"
        ~ "def u(x: Int) { }\nval later = limit * 2\nval limit = 100\nval ratio = 1.5");
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("c", 1), "() -> Int");
    a.shouldDeclareType(At("u", 1), "(Int) -> Unit");
    a.shouldDeclareType(At("later", 1), "Int");
    a.shouldDeclareType(At("ratio", 1), "Float");
}

@("working out a long chain of left out result and constant types, declared callers first, doesn't nest")
unittest
{
    import std.range : iota;
    import std.algorithm : map;
    import std.array : join;

    enum depth = 4000;
    auto functions = iota(depth, 0, -1).map!(i => format("def f%s() => f%s() + 1", i, i - 1)).join("\n");
    auto constants = iota(depth, 0, -1).map!(i => format("val c%s = c%s + 1", i, i - 1)).join("\n");
    analyzed("def main() { }\n" ~ functions ~ "\ndef f0() => 1\n" ~ constants ~ "\nval c0 = 1").shouldHaveNoDiagnostics();
}

@("a constant whose type is left out takes its initializer's, and reports at its name what it can't be")
unittest
{
    analyzedConstants("private type H(x: Int)\nval h = H(1)").shouldReport(DiagnosticCode.PrivateTypeExposed, At("h", 1));
    analyzedConstants("val a = b\nval b = a").shouldReport(DiagnosticCode.ConstantCycle, At("a", 2));
    analyzedConstants("val n = None").shouldReport(DiagnosticCode.UntypedNone, At("None", 1));
}

// Fails until working out results before bodies keeps the errors in the order of the source, as
// they were before (on master, with an interface-named result too).
@("errors in a body whose result is worked out from it come after those earlier in the source")
unittest
{
    import std.algorithm : canFind, map;
    import std.array : array, join;

    foreach (result; ["", ": Range<Int>"])
    {
        auto a = analyzed("def main(): Unit {\n    val x: String = 1\n}\ndef f()" ~ result ~ " => {\n    val y: Bool = 2\n    1..3\n}");
        auto messages = a.collector.diagnostics.map!(d => d.message).array;
        assert(messages.length == 2, messages.join("\n"));
        assert(messages[0].canFind("`String`") && messages[1].canFind("`Bool`"), messages.join("\n"));
    }
}
