module silver.syntax.cases.types;

version (unittest):

import silver.syntax.cases.core;

immutable Case[] typeDeclarations = [
    rejectsDeclaration("type Point(mutable x: Int)"),
    declaresAs("type Point(x: Int, y: Int)", "(type Point (x: Int, y: Int))"),
    declaresAs("type Wrapper(value: Int?, f: (Int) -> Int)", "(type Wrapper (value: Int?, f: (Int) -> Int))"),
    declaresAs("type Marker", "(type Marker)"),
    declaresAs("alias Meters = Float", "(alias Meters = Float)"),
    declaresAs("alias Grid = [[Int?]]", "(alias Grid = [[Int?]])"),
    declaresAs("alias F = (Int) -> geo.Point", "(alias F = (Int) -> geo.Point)"),
    declaresAs("alias\nA =\nB", "(alias A = B)"),
    declaresAs("private alias A = Int", "(private (alias A = Int))"),
    rejectsDeclaration("alias meters = Float"),
    rejectsDeclaration("alias A"),
    rejectsDeclaration("alias A == B"),
    rejects("alias A = Int"), // only at module level, like `type`
    declaresAs("type Marker()", "(type Marker ())"), // sema rejects the empty parens
    declaresAs("type Point(x: Int)\ndef f(): Int => 1", ["(type Point (x: Int))", "(def f (): Int 1)"]),
    rejectsDeclaration("type point(x: Int)"),
    rejectsDeclaration("type Point(X: Int)"),
    rejectsDeclaration("type Point(x)"),
    rejectsDeclaration("type Point(x: Int,)"),
    rejects("type Point(x: Int)"), // only at module level for now
    rejects("val type = 1"),
    declaresAs("type Key(privateKey: Int)", "(type Key (privateKey: Int))"),
    declaresAs("private type Detail(value: Int)", "(private (type Detail (value: Int)))"),
    declaresAs("private type S = A(x: Int) | B", ["(private (type A (x: Int)))", "(private (type S = A | B))", "(private (type B))"]),
    declaresAs("private def f(): Int => 1", "(private (def f (): Int 1))"),
    declaresAs("private\ndef f(): Int => 1", "(private (def f (): Int 1))"),
    declaresAs("private native def f(): Int", "(private (native def f (): Int))"),
    declaresAs("private val limit: Int = 10", "(private (val limit: Int 10))"),
    rejectsDeclaration("private import a"),
    rejects("private val a = 1"),
    rejects("val private = 1"),
];

/// Sema decides what an uppercase name means, so parsing treats it as a plain name.
immutable Case[] typeConstruction = [
    parsesAs("val p = Point(1, 2)", "(val p (call Point 1 2))"),
    parsesAs("val o = Origin", "(val o Origin)"),
    parsesAs("val l = Line(Point(1), Point(2))", "(val l (call Line (call Point 1) (call Point 2)))"),
    parsesAs("val p = geo.Point(1)", "(val p (call (. geo Point) 1))"),
    parsesAs("val o = geo.Origin", "(val o (. geo Origin))"),
    parsesAs("val v = Point(1, 2).x", "(val v (. (call Point 1 2) x))"),
    parsesAs("val v = line.start.x", "(val v (. (. line start) x))"),
    parsesAs("p.x = 1", "(assign (. p x) 1)"),
];

immutable Case[] tupleTypes = [
    parsesAs("val a: (mutable Int) -> Int = f", "(val a: (mutable Int) -> Int f)"),
    parsesAs("val a: (Int, mutable (Int, Int)?) -> Unit = f", "(val a: (Int, mutable (Int, Int)?) -> Unit f)"),
    rejects("val a: (mutable Int) = f"),
    parsesAs("val a: (Int, String) = b", "(val a: (Int, String) b)"),
    parsesAs("val a: ((Int, Int), Bool) = b", "(val a: ((Int, Int), Bool) b)"),
    parsesAs("val a: (Int, Int)? = b", "(val a: (Int, Int)? b)"),
    parsesAs("val a: (Int?, [Int]) = b", "(val a: (Int?, [Int]) b)"),
    parsesAs("val a: [(Int, Int)] = b", "(val a: [(Int, Int)] b)"),
    parsesAs("val a: (Int, Int) -> Int = f", "(val a: (Int, Int) -> Int f)"),
    parsesAs("val a: ((Int, Int)) -> Int = f", "(val a: ((Int, Int)) -> Int f)"),
    parsesAs("val a: () -> (Int, Int) = f", "(val a: () -> (Int, Int) f)"),
    parsesAs("val a: (Int,\n    Int) = b", "(val a: (Int, Int) b)"),
    parsesAs("val a: (Int) = b", "(val a: Int b)"),
    declaresAs("def f(p: (Int, Int)): (Int, Int) => p", "(def f (p: (Int, Int)): (Int, Int) p)"),
    declaresAs("type Pair(value: (Int, String))", "(type Pair (value: (Int, String)))"),
    rejects("val a: (Int,) = b"),
];

immutable Case[] sumDeclarations = [
    declaresAs("type Peg = Literal(text: String) | Sequence(parts: [Peg]) | Empty",
        ["(type Literal (text: String))", "(type Sequence (parts: [Peg]))", "(type Peg = Literal | Sequence | Empty)", "(type Empty)"]),
    declaresAs("type Color = Red | Green", ["(type Color = Red | Green)", "(type Red)", "(type Green)"]),
    declaresAs("type P2\ntype Point = :P2 | :geo.P3 | :Int8 | :[Int] | :Int?", ["(type P2)", "(type Point = P2 | geo.P3 | Int8 | [Int] | Int?)"]),
    declaresAs("type Peg =\n    Literal(text: String)\n    | Empty\n    | Other",
        ["(type Literal (text: String))", "(type Peg = Literal | Empty | Other)", "(type Empty)", "(type Other)"]),
    declaresAs("type A = B |\n    C", ["(type A = B | C)", "(type B)", "(type C)"]),
    rejectsDeclaration("type A ="),
    rejectsDeclaration("type A = B |"),
    rejectsDeclaration("type A = b"),
    declaresAs("type A(x: Int) = B", ["(type A (x: Int) = B)", "(type B)"]),
    declaresAs("type Planet(mass: Float, radius: Float) =
    Mercury(3.3e23, 2.44e6) | Earth(5.97e24, 6.37e6)",
        ["(type Planet (mass: Float, radius: Float) = Mercury(3.3e+23, 2.44e+06) | Earth(5.97e+24, 6.37e+06))",
            "(type Mercury)", "(type Earth)"]),
    declaresAs("type Suit(letter: String)
    = Clubs(\"C\")
    | Hearts(\"H\")",
        [`(type Suit (letter: String) = Clubs("C") | Hearts("H"))`, "(type Clubs)", "(type Hearts)"]),
    declaresAs("type K(code: Int, next: Int?) = A(-1, None) | B(limit, x.y) | C(Some(1 + 2), 3)",
        ["(type K (code: Int, next: Int?) = A((Minus 1), None) | B(limit, (. x y)) | C((Some (Add 1 2)), 3))",
            "(type A)", "(type B)", "(type C)"]),
    // Values are told from fields by what's written; sema refuses what doesn't fit the sum.
    declaresAs("type S = A(1) | B(x: Int)", ["(type B (x: Int))", "(type S = A(1) | B)", "(type A)"]),
    declaresAs("type S(a: Int) = A(x: Int) | B() | C", ["(type A (x: Int))", "(type S (a: Int) = A | B() | C)", "(type B)", "(type C)"]),
    declaresAs("type S() = A()", ["(type S () = A())", "(type A)"]),
    declaresAs("type S = A()", ["(type A ())", "(type S = A)"]),
    rejectsDeclaration("type S(a: Int) = A(1,)"),
    rejectsDeclaration("type S(a: Int) = A(1, x: Int)"),
    rejectsDeclaration("type S(a: Int) = Int(1)"),
];

immutable Case[] matches = [
    parsesAs("val r = match p {\n    Literal(text) => text\n    q: Point3D => q\n    Empty => 1\n    _ => 2\n}",
        "(val r (match p (Literal(text) text) (q: Point3D q) (Empty 1) (_ 2)))"),
    parsesAs("val r = match p { a => 1; b => 2 }", "(val r (match p (a 1) (b 2)))"),
    parsesAs("val r = match\n    p\n{\n\n    x =>\n        1\n\n}", "(val r (match p (x 1)))"),
    parsesAs("val r = match p { Some(x) => 1\n None => 2 }", "(val r (match p (Some(x) 1) (None 2)))"),
    parsesAs("val r = match p { (true, 1) => 1\n (\"a\", -1) => 2 }", `(val r (match p ((true, 1) 1) (("a", (Minus 1)) 2)))`),
    parsesAs("val r = match p { geo.Point(Inner(a), _) => { 1 } }", "(val r (match p (geo.Point(Inner(a), _) (block => 1))))"),
    parsesAs("val r = match f(x).y { a => a }", "(val r (match (. (call f x) y) (a a)))"),
    parsesAs("val r = if p is Literal(t) => t else 2", "(val r (if (is p Literal(t)) t 2))"),
    parsesAs("if p is None { 1 }", "(if (is p None) (block => 1))"),
    parsesAs("if val x = p => x", "(if (val x p) x)"),
    parsesAs("val r = match h {\n    Box<Int>(n) => n\n    Box<String>(s) => s\n}",
        "(val r (match h (Box<Int>(n) n) (Box<String>(s) s)))"),
    parsesAs("val r = match p { geo.Pair<Int, [String?]>(Done<Int>(a), _) => a\n Nil<Int> => 0 }",
        "(val r (match p (geo.Pair<Int, [String?]>(Done<Int>(a), _) a) (Nil<Int> 0)))"),
    parsesAs("val r = if b is Box<Int>(n) => n else 0", "(val r (if (is b Box<Int>(n)) n 0))"),
    parsesAs("val r = match p { Some<Int>(x) => x }", "(val r (match p (Some<Int>(x) x)))"),
    parsesAs("val r = match p { \"a\" | \"b\" => 1\n _ => 2 }", `(val r (match p ("a" | "b" 1) (_ 2)))`),
    parsesAs("val r = match p { Some(1 | 2) => 1 }", "(val r (match p (Some(1 | 2) 1)))"),
    parsesAs("val r = match p { (A | B, _) | (C, D) => 1 }", "(val r (match p ((A | B, _) | (C, D) 1)))"),
    parsesAs("val r = match p { a: Int | _: String => 1 }", "(val r (match p (a: Int | _: String 1)))"),
    parsesAs("val r = match p {\n    A |\n    B\n        | C => 1\n}", "(val r (match p (A | B | C 1)))"),
    parsesAs("val r = match p { C(1) | D(_) => 1 }", "(val r (match p (C(1) | D(_) 1)))"),
    parsesAs("val r = p is A | B", "(val r (is p A | B))"),
    parsesAs("if p is Some(1) | None && c { 1 }", "(if (And (is p Some(1) | None) c) (block => 1))"),
    rejects("val r = match p { A | => 1 }"),
    rejects("val r = match p { | A => 1 }"),
    rejects("val r = match p { (A | B) => 1 }"),
    rejects("val r = match p { Box<>(n) => n }"),
    rejects("val r = match p { a }"),
    rejects("val r = match p { a => }"),
    rejects("val r = match p { a + 1 => 2 }"),
    rejects("val match = 1"),
];

immutable Case[] generics = [
    declaresAs("def first<T>(values: [T]): T? => values[0]", "(def first<T> (values: [T]): T? (index values 0))"),
    declaresAs("def pair<A, B>(a: A, b: B): (A, B) => (a, b)", "(def pair<A, B> (a: A, b: B): (A, B) (tuple a b))"),
    declaresAs("intrinsic def length<T>(values: [T]): Int", "(intrinsic def length<T> (values: [T]): Int)"),
    declaresAs("type Box<T>(value: T)", "(type Box<T> (value: T))"),
    declaresAs("type Tag<T>", "(type Tag<T>)"),
    declaresAs("private type Box<T>(value: T)", "(private (type Box<T> (value: T)))"),
    declaresAs("type Result<T, E> = Good(value: T) | Bad(error: E)",
        ["(type Good<T> (value: T))", "(type Bad<E> (error: E))", "(type Result<T, E> = Good<T> | Bad<E>)"]),
    declaresAs("type List<T> = Cons(head: T, rest: List<T>) | Nil",
        ["(type Cons<T> (head: T, rest: List<T>))", "(type List<T> = Cons<T> | Nil)", "(type Nil)"]),
    declaresAs("type Pairs<A, B> = Both(b: B, a: [A?]) | Neither",
        ["(type Both<A, B> (b: B, a: [A?]))", "(type Pairs<A, B> = Both<A, B> | Neither)", "(type Neither)"]),
    // Sema reports a bare parameter as a member, which isn't a marker named `T`.
    declaresAs("type Maybe<T> = :T | Nothing", ["(type Maybe<T> = T | Nothing)", "(type Nothing)"]),
    declaresAs("def f(b: Box<Pair<Int, [String]>>): Box<Int> => g(b)", "(def f (b: Box<Pair<Int, [String]>>): Box<Int> (call g b))"),
    rejectsDeclaration("def f<t>(x: t): Int => 1"),
    rejectsDeclaration("def f<>(): Int => 1"),
    rejectsDeclaration("def f<T,>(): Int => 1"),
    // Sema reports a bound on a type's parameter.
    declaresAs("type Box<T: Eq>(value: T)", "(type Box<T: Eq> (value: T))"),
    rejectsDeclaration("native def f<T>(x: Int): Int"),
    rejectsDeclaration("alias Two<T> = (T, T)"),
    rejects("def f<T>(x: T): T => x"),

    declaresAs("interface Json { def toJson(value: Self): String }", "(interface Json (def toJson (value: Self): String))"),
    declaresAs("interface Range<T> {
    def next(range: Self): (T, Self)?
}", "(interface Range<T> (def next (range: Self): (T, Self)?))"),
    declaresAs("interface
Indexed<T>
{
    def length(value: Self): Int

    def opIndex(value: Self, index: Int): T
}",
        "(interface Indexed<T> (def length (value: Self): Int) (def opIndex (value: Self, index: Int): T))"),
    declaresAs("interface Pair { def a(x: Self): Int; def b(x: Self): Int }", "(interface Pair (def a (x: Self): Int) (def b (x: Self): Int))"),
    declaresAs("private interface Anything { }", "(private (interface Anything))"),
    declaresAs("def encode<T: Json>(item: T): String => f(item)", "(def encode<T: Json> (item: T): String (call f item))"),
    declaresAs("def f<T: A & B, U: lib.C<T, Int>>(x: T): T => x", "(def f<T: A & B, U: lib.C<T, Int>> (x: T): T x)"),
    declaresAs("def f<T:
    A &
    B>(x: T): T => x", "(def f<T: A & B> (x: T): T x)"),
    declaresAs("def total(range: Range<Int>): Int => 0", "(def total (range: Range<Int>): Int 0)"),
    declaresAs("def f(xs: [Int]): Range<Int> & Indexed<Int> => xs", "(def f (xs: [Int]): Range<Int> & Indexed<Int> xs)"),
    declaresAs("def f(xs: [Int]): (Int, (A & B)?) => xs", "(def f (xs: [Int]): (Int, (A & B)?) xs)"),
    declaresAs("def f(xs: [Int]): A
    & B
    & C => xs", "(def f (xs: [Int]): A & B & C xs)"),
    parsesAs("val xs: A & B = ys", "(val xs: A & B ys)"),
    rejectsDeclaration("def f(xs: [Int]): A & => xs"),
    declaresAs("def f(xs: [Int]): A & B ! E | F => xs", "(def f (xs: [Int]): A & B ! E | F xs)"),
    declaresAs("def f(xs: [Int]): A !
    E => xs", "(def f (xs: [Int]): A ! E xs)"),
    rejectsDeclaration("def f(xs: [Int]): A
    ! E => xs"),
    declaresAs("def f(xs: A & B): Int => 1", "(def f (xs: A & B): Int 1)"),
    rejectsDeclaration("def f(xs: [Int]): A ! E & F => xs"),
    rejectsDeclaration("interface json { }"),
    rejectsDeclaration("interface Json"),
    rejectsDeclaration("interface Json { def toJson(value: Self): String => \"\" }"),
    rejectsDeclaration("interface Json { def toJson(value: Self): String { \"\" } }"),
    rejectsDeclaration("interface Json { def toJson<T>(value: Self): T }"),
    rejectsDeclaration("interface Json { val x: Int = 1 }"),
    rejectsDeclaration("def f<T: [Int]>(x: T): T => x"),
    rejectsDeclaration("def f<T: A | B>(x: T): T => x"),
    rejectsDeclaration("def f<T: >(x: T): T => x"),
    rejects("interface Json { }"),
    rejects("val interface = 1"),

    declaresAs("interface Indexed<T>: Sized & Counted { def at(value: Self, i: Int): T }",
        "(interface Indexed<T>: Sized & Counted (def at (value: Self, i: Int): T))"),
    declaresAs("conform Point: Json", "(conform Point: Json)"),
    declaresAs("conform<T> [T]: Range<T> & Sized", "(conform<T> [T]: Range<T> & Sized)"),
    declaresAs("conform<R, T, U> Mapped<R, T, U>: Range<U> when R: Range<T>, T: Json & Named",
        "(conform<R, T, U> Mapped<R, T, U>: Range<U> when R: Range<T>, T: Json & Named)"),
    declaresAs("conform<T>
    T?:
    Json
    when T: Json", "(conform<T> T?: Json when T: Json)"),
    declaresAs("conform lib.Foo: lib.Range<Int>", "(conform lib.Foo: lib.Range<Int>)"),
    rejectsDeclaration("conform Point"),
    rejectsDeclaration("conform Point: [Int]"),
    rejectsDeclaration("conform Point: Json when"),
    rejectsDeclaration("private conform Point: Json"),
    declaresAs("conform<T: Json> Box<T>: Json", "(conform<T: Json> Box<T>: Json)"),
    rejectsDeclaration("conform<> Point: Json"),
    rejectsDeclaration("conform<T Box<T>: Json"),
    // `conform` and `when` are only words in those places.
    parsesAs("val conform = when", "(val conform when)"),
    declaresAs("def when(conform: Int): Int => conform", "(def when (conform: Int): Int conform)"),

    parsesAs("val e = empty<Int>()", "(val e (call empty<Int>))"),
    parsesAs("val e = std.x.empty<Int>()", "(val e (call (. (. std x) empty<Int>)))"),
    parsesAs("val b = Box<UInt8>(1)", "(val b (call Box<UInt8> 1))"),
    parsesAs("val w = Box<Int>", "(val w Box<Int>)"),
    parsesAs("val p = convert<Box<Int>, [String?]>(x)", "(val p (call convert<Box<Int>, [String?]> x))"),
    parsesAs("val f = apply<(Int) -> Int, ()>(g)", "(val f (call apply<(Int) -> Int, ()> g))"),
    parsesAs("val m = xs.map<Int>(f)", "(val m (call (. xs map<Int>) f))"),
    parsesAs("val n = Box<Int>(1).value", "(val n (. (call Box<Int> 1) value))"),
    rejects("val x = f(1)<Int>"),
    rejects("val x = 1<Int>"),
    rejects("val x = f<Int><Int>()"),

    // Values and constants are lowercase, so a comparison against a type name is never well typed.
    parsesAs("val x = a < b", "(val x (Less a b))"),
    parsesAs("val x = a < B", "(val x (Less a B))"),
    parsesAs("val x = a < B(1)", "(val x (Less a (call B 1)))"),
    parsesAs("val x = a <= B", "(val x (LessEqual a B))"),
    parsesAs("val x = x < y && z > w", "(val x (And (Less x y) (Greater z w)))"),
    parsesAs("val x = a << B", "(val x (ShiftLeft a B))"),
    parsesAs("f(a < b, c > (d))", "(call f (Less a b) (Greater c d))"),
    parsesAs("f(a < B, C > (d))", "(call f (call a<B, C> d))"),
    rejects("val x = a < b > c"),
];

immutable Case[] errorUnions = [
    declaresAs("def f(): Int ! ParseError => b", "(def f (): Int ! ParseError b)"),
    declaresAs("def f(): Int ! Negative | Overflow => b", "(def f (): Int ! Negative | Overflow b)"),
    declaresAs("def f(): Int ! A |\n    B => b", "(def f (): Int ! A | B b)"),
    declaresAs("def f(): Int ! A\n    | B => b", "(def f (): Int ! A | B b)"),
    declaresAs("def f(): String? ! IoError => b", "(def f (): String? ! IoError b)"),
    parsesAs("val a: (String) -> Int ! E = f", "(val a: (String) -> Int ! E f)"),
    declaresAs("def f(): ((String) -> Int) ! E => b", "(def f (): ((String) -> Int) ! E b)"),
    parsesAs("val a: (Int ! A) ! B = f", "(val a: (Int ! A) ! B f)"),
    parsesAs("val a: (Int ! A)? = f", "(val a: (Int ! A)? f)"),
    parsesAs("val a: [Int ! A | B] = f", "(val a: [Int ! A | B] f)"),
    declaresAs("def f(): Int !\n    E => b", "(def f (): Int ! E b)"),
    rejectsDeclaration("def f(): Int ! A ! B => b"),
    rejectsDeclaration("def f(): Int\n    ! A => b"),
    rejectsDeclaration("def f(): Int ! => b"),
    declaresAs("type R = Good(value: Int) | :Int ! A | B", ["(type Good (value: Int))", "(type R = Good | Int ! A | B)", "(type B)"]),
    declaresAs("type R = :(Int ! A | B) | C", ["(type R = Int ! A | B | C)", "(type C)"]),
    declaresAs("def f(n: Int): Int ! Negative | Overflow => n", "(def f (n: Int): Int ! Negative | Overflow n)"),
    parsesAs("a = Ok(1)", "(assign a (Ok 1))"),
    parsesAs("a = Error(Empty)", "(assign a (Error Empty))"),
    parsesAs("a = Error(BadDigit(2))", "(assign a (Error (call BadDigit 2)))"),
    parsesAs("a = Error", "(assign a Error)"),
    parsesAs("val r = match p { Ok(x) => 1\n Error(Empty) => 2 }", "(val r (match p (Ok(x) 1) (Error(Empty) 2)))"),
    parsesAs("if p is Error(e) => e", "(if (is p Error(e)) e)"),
];
