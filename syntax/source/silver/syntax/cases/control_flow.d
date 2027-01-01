module silver.syntax.cases.control_flow;

version (unittest):

import silver.syntax.cases.core;

immutable Case[] ifs = [
    parsesAs("if true {\n    print(1)\n}", "(if true (block => (call print 1)))"),
    parsesAs("if true {\n    print(1)\n} else {\n    print(2)\n}",
        "(if true (block => (call print 1)) (block => (call print 2)))"),
    parsesAs("if true {\n    print(1)\n} else if true {\n    print(2)\n}",
        "(if true (block => (call print 1)) (if true (block => (call print 2))))"),
    parsesAs("if true {\n    print(1)\n} else if true {\n    print(2)\n} else {\n    print(3)\n}",
        "(if true (block => (call print 1)) (if true (block => (call print 2)) (block => (call print 3))))"),
    parsesAs("if a => 1 else if b => 2 else if c { val x = 3 } else { 4 }",
        "(if a 1 (if b 2 (if c (block (val x 3)) (block => 4))))"),
    parsesAs("if true { print(1) }", "(if true (block => (call print 1)))"),
    parsesAs("if true { print(1) } else { print(2) }", "(if true (block => (call print 1)) (block => (call print 2)))"),
    parsesAs("if true => f() else g()", "(if true (call f) (call g))"),
    parsesAs("if a {}\nif a => b", ["(if a (block))", "(if a b)"]),

    // Binding an option's payload
    parsesAs("if val x = a => x else 0", "(if (val x a) x 0)"),
    parsesAs("if val x = f() { x }", "(if (val x (call f)) (block => x))"),
    parsesAs("if val x = a { x } else if val y = b { y }",
        "(if (val x a) (block => x) (if (val y b) (block => y)))"),
    parsesAs("if val x = a ?? b => x", "(if (val x (Coalesce a b)) x)"),
    parsesAs("if a is Some(x) && b is C(y) && x < y => x else y", "(if (And (And (is a Some(x)) (is b C(y))) (Less x y)) x y)"),
    parsesAs("if a is n: Int { n } else if a is _: String => 0", "(if (is a n: Int) (block => n) (if (is a _: String) 0))"),
    parsesAs("while next() is Some(x) && x > 0 { x }", "(while (And (is (call next) Some(x)) (Greater x 0)) (block => x))"),
    parsesAs("if a is x => x", "(if (is a x) x)"),
    rejects("if val x = a && b => x"),
    rejects("while val x = a && b { x }"),
    rejects("if mutable val x = a => 1"),

    // Asking whether a type conforms
    parsesAs("if type R: Sized => 1 else 2", "(if (type R Sized) 1 2)"),
    parsesAs("if type R: Sized & Indexed<T> { 1 }", "(if (type R Sized Indexed<T>) (block => 1))"),
    parsesAs("if type R:\n    Sized => 1", "(if (type R Sized) 1)"),
    parsesAs("val n = if type R: Sized => 1 else if type R: Indexed<Int> => 2 else 3",
        "(val n (if (type R Sized) 1 (if (type R Indexed<Int>) 2 3)))"),
    rejects("if type R: Sized && done => 1"),
    rejects("if type R => 1"),

    // As an expression
    parsesAs("a = if b => 1 else 2", "(assign a (if b 1 2))"),
    parsesAs("a = if b => 1 else if c => 2 else 3", "(assign a (if b 1 (if c 2 3)))"),
    parsesAs("a = if b { 1 } else { 2 }", "(assign a (if b (block => 1) (block => 2)))"),
    parsesAs("a = if b => 1 else { 2 }", "(assign a (if b 1 (block => 2)))"),
    parsesAs("a = if b { 1 } else 2", "(assign a (if b (block => 1) 2))"),
    parsesAs("a = if b =>\n    1\nelse 2", "(assign a (if b 1 2))"),
    parsesAs("\na =  if b {\n        val a = 1\n        a\n     }\n     else 2\n    ",
        "(assign a (if b (block (val a 1) => a) 2))"),
    parsesAs("val a = if b => 1 else 2", "(val a (if b 1 2))"),

    // Statements can follow an if expression
    parsesAs("a = if b => 1 else 2\nc = 3", ["(assign a (if b 1 2))", "(assign c 3)"]),
    parsesAs("a = if b {\n    1\n} else {\n    2\n}\nc = 3",
        ["(assign a (if b (block => 1) (block => 2)))", "(assign c 3)"]),

    // If binds loosest: the else branch extends as far right as it can,
    // and an if is only an operand inside parentheses or as an argument
    parsesAs("val x = if a => 1 else 2 + 3", "(val x (if a 1 (Add 2 3)))"),
    parsesAs("x = (if a => 1 else 2) + 3", "(assign x (Add (if a 1 2) 3))"),
    parsesAs("f(if a => 1 else 2)", "(call f (if a 1 2))"),
    rejects("x = 1 + if a => 2 else 3"),
    rejects("x = if a { 1 } else { 2 } + 3"), // a braced else branch ends at its brace

    // A dangling else binds to the nearest if
    parsesAs("if a => if b => 1 else 2", "(if a (if b 1 2))"),
];

immutable Case[] blocks = [
    // A block's value is its last statement only if that's an expression
    parsesAs("val a = {\n    val b = 1\n    b + 1\n}", "(val a (block (val b 1) => (Add b 1)))"),
    parsesAs("val a = { val x = 1\nx }\nval b = { x = 1 }\nval c = { f()\ng() }", [
        "(val a (block (val x 1) => x))",
        "(val b (block (assign x 1)))",
        "(val c (block (call f) => (call g)))",
    ]),
    parsesAs("{\n    val scoped = 1\n}", "(block (val scoped 1))"),
    rejects("{ import io }"),

    parsesAs("if true {}", "(if true (block))"),
    parsesAs("if true { } else {\n    }", "(if true (block) (block))"),
    declaresAs("def f(): Unit {}", "(def f (): Unit (block))"),
    parsesAs("val a = {}", "(val a (block))"),
];

immutable Case[] loops = [
    parsesAs("while val x = f() { x }", "(while (val x (call f)) (block => x))"),
    parsesAs("while true { 1 }", "(while true (block => 1))"),
    parsesAs("while a() { b(); c() }", "(while (call a) (block (call b) => (call c)))"),
    parsesAs("while a() {\n        b()\n        c()\n    }", "(while (call a) (block (call b) => (call c)))"),

    parsesAs("for x in xs { x }", "(for x xs (block => x))"),
    parsesAs("for _ in xs { }", "(for _ xs (block))"),
    parsesAs("for i in 0..n { i }", "(for i (.. 0 n) (block => i))"),
    parsesAs("for i in (0..n) { i }", "(for i (.. 0 n) (block => i))"),
    parsesAs("for i in { 0..n } { i }", "(for i (block => (.. 0 n)) (block => i))"),
    parsesAs("val a = { 0..n }", "(val a (block => (.. 0 n)))"),
    parsesAs("val c = { a ?? b }", "(val c (block => (Coalesce a b)))"),
    parsesAs("a ?? b", "(Coalesce a b)"),
    parsesAs("val c = { a?..b }", "(val c (block => (.. (? a) b)))"),
    parsesAs("for x in [1, 2] { x }", "(for x (array 1 2) (block => x))"),
    parsesAs("for x in f(a)[1..2] { x }", "(for x (index (call f a) (.. 1 2)) (block => x))"),
    parsesAs("val a = for x in xs { }", "(val a (for x xs (block)))"),
    parsesAs("for x in xs { for y in x { y } }", "(for x xs (block => (for y x (block => y))))"),
    rejects("for x in xs => x"),
    parsesAs("for (a, b) in xs { a }", "(for for.0 xs (block (val (a, b) for.0) => a))"),
    parsesAs("for (a, (_, c: Int)) in xs { }", "(for for.0 xs (block (val (a, (_, c: Int)) for.0)))"),
    parsesAs("for (a, b) in xs { for (c, d) in a { } }", "(for for.0 xs (block (val (a, b) for.0) => (for for.1 a (block (val (c, d) for.1)))))"),
    rejects("for (a) in xs { }"),
    rejects("for (a, b, ) in xs { }"),
    rejects("for X in xs { }"),
    rejects("for x xs { }"),
    rejects("for mutable val x in xs { }"),

    parsesAs("while a { break }", "(while a (block => (break)))"),
    parsesAs("while a { continue }", "(while a (block => (continue)))"),
    parsesAs("for x in xs {\n    if x { break }\n    continue\n}",
        "(for x xs (block (if x (block => (break))) => (continue)))"),
    parsesAs("breaking = continued", "(assign breaking continued)"),
    rejects("break 1"),
    parsesAs("val a = b ?? return c ?? d", "(val a (Coalesce b (return (Coalesce c d))))"),
    parsesAs("val a = b ?? return", "(val a (Coalesce b (return ())))"),
    parsesAs("f(a ?? return, b)", "(call f (Coalesce a (return ())) b)"),
    parsesAs("val a = b ?? break", "(val a (Coalesce b (break)))"),
    parsesAs("val a = b ?? continue", "(val a (Coalesce b (continue)))"),
    parsesAs("val a = if b => return c else d", "(val a (if b (return c) d))"),
    parsesAs("val a = match b {\n    None => return c\n    _ => d\n}", "(val a (match b (None (return c)) (_ d)))"),
    parsesAs("return a.b(c) + 1", "(return (Add (call (. a b) c) 1))"),
    parsesAs("val a = -return b", "(val a (Minus (return b)))"),
    rejects("val a = return b c"),
    parsesAs("fail a", "(fail a)"),
    parsesAs("val a = b ?? fail C(d) ?? e", "(val a (Coalesce b (fail (Coalesce (call C d) e))))"),
    parsesAs("val a = if b => fail c else d", "(val a (if b (fail c) d))"),
    parsesAs("fail
    a", "(fail a)"),
    rejects("val a = b ?? fail"),
    parsesAs("tail f(a, &b)", "(tail (call f a &b))"),
    parsesAs("tail a.b(c)?", "(tail (? (call (. a b) c)))"),
    parsesAs("val a = b ?? tail f(c)", "(val a (Coalesce b (tail (call f c))))"),
    parsesAs("val a = match b {\n    None => tail f(c)\n    _ => d\n}", "(val a (match b (None (tail (call f c))) (_ d)))"),
    parsesAs("if a { tail f() }\ntail\ng()", ["(if a (block => (tail (call f))))", "(tail (call g))"]),
    parsesAs("x.tail", "(. x tail)"),
    rejects("tail"),
    rejects("val a = b ?? tail"),
    rejects("val tail = 1"),
    rejects("val for = 1"),
    rejects("val break = 1"),
    rejects("val continue = 1"),
];
