/// Lists what's left of the old form of errors, in which a `T ! E` is a value: `Ok` and `Error`, the type
/// anywhere but as a function's result, `?.` on one, and a call that can fail with nothing done about it.
/// It's a tool for moving code off that form, on only when the environment names a file for the list,
/// and each place it notes is one that's to become an error.
module silver.sema.olderrors;

import std.algorithm : any, min;
import std.sumtype : match;

import silver.ast;
import silver.sema.type;
import silver.sema.typing;

/// The environment variable that names the file the list is added to, a line for each place.
private enum listVariable = "SILVER_OLD_ERRORS";

package void listOldErrors(const ref Program program, const ref Typing typing)
{
    import std.process : environment;
    import std.stdio : File;

    auto list = environment.get(listVariable);
    if (list.length == 0) return;
    auto text = oldErrors(program, typing);
    // Written at once, since the tests' processes add to one file.
    if (text.length > 0) File(list, "ab").rawWrite(text);
}

private string oldErrors(const ref Program program, const ref Typing typing)
{
    import std.format : format;
    import std.string : splitLines, strip;

    string text;
    auto finder = Finder(program.sources, &typing, (Span span, string what) {
        auto source = program.sources.text(span).splitLines;
        auto at = program.sources.locate(span);
        text ~= "%s(%s,%s): %s: %s\n".format(span.file, at.line, at.column, what, source.length == 0 ? "" : source[0].strip);
    });
    foreach (mod; program.sortedModules)
    {
        foreach (ref decl; mod.declarations) finder.declaration(decl);
    }
    return text;
}

private struct Finder
{
    const SourceMap sources;
    const(Typing)* typing;
    void delegate(Span, string) found;
    size_t count;

    void note(Span span, string what)
    {
        count++;
        found(span, what);
    }

    void declaration(ref const Decl decl)
    {
        decl.kind.match!(
            (ref const ImportStmt _) {},
            (ref const FunctionDecl f) => function_(f),
            (ref const TypeDecl t) {
                foreach (ref field; t.fields) type(field.type);
                foreach (ref field; t.sharedFields) type(field.type);
                foreach (ref member; t.members)
                {
                    type(member.type);
                    foreach (ref value; member.values) expression(value);
                }
            },
            (ref const ConstDecl c) {
                if (c.type !is null) type(*c.type);
                expression(c.value);
            },
            (ref const AliasDecl a) => type(a.target),
            (ref const InterfaceDecl i) {
                types(i.requires);
                foreach (ref f; i.functions) function_(f);
            },
            (ref const ConformDecl c) {
                type(c.type);
                types(c.interfaces);
                foreach (ref param; c.when) types(param.bounds);
            },
        );
    }

    void function_(ref const FunctionDecl f)
    {
        foreach (ref param; f.typeParams) types(param.bounds);
        foreach (ref param; f.params) type(param.type);
        if (f.returnType !is null) result(*f.returnType);
        if (f.body !is null) expression(*f.body);
    }

    void types(const(TypeExpr)[] all)
    {
        foreach (ref t; all) type(t);
    }

    /// The result of a function, the one place a `T ! E` is written.
    void result(ref const TypeExpr t)
    {
        t.kind.match!(
            (ref const ErrorUnionType u) {
                type(*u.success);
                types(u.errors);
            },
            (ref const _) => type(t),
        );
    }

    void type(ref const TypeExpr t)
    {
        t.kind.match!(
            (ref const ErrorUnionType _) {
                note(t.span, "type");
                result(t);
            },
            (ref const OptionType o) => type(*o.inner),
            (ref const ArrayType a) => type(*a.element),
            (ref const DictionaryType d) {
                type(*d.key);
                type(*d.value);
            },
            (ref const NamedType n) => types(n.args),
            (ref const FunctionType f) {
                types(f.params);
                result(*f.returnType);
            },
            (ref const UnitType _) {},
            (ref const TupleType u) => types(u.elements),
            (ref const JoinedType j) => types(j.parts),
        );
    }

    void pattern(ref const Pattern p)
    {
        p.kind.match!(
            (ref const VarDecl v) { if (v.type !is null) type(*v.type); },
            (ref const TuplePattern t) { foreach (ref element; t.elements) pattern(element); },
            (ref const ConstructorPattern c) {
                type(c.type);
                foreach (ref argument; c.arguments) pattern(argument);
            },
            (ref const SomePattern s) => pattern(*s.inner),
            (ref const NonePattern _) {},
            (ref const LiteralPattern l) => expression(*l.value),
            (ref const OkPattern o) {
                note(p.span, "`Ok` pattern");
                pattern(*o.inner);
            },
            (ref const ErrorPattern e) {
                note(p.span, "`Error` pattern");
                pattern(*e.inner);
            },
            (ref const AlternativesPattern a) { foreach (ref alternative; a.alternatives) pattern(alternative); },
        );
    }

    void arms(const(MatchArm)[] all)
    {
        foreach (ref arm; all)
        {
            pattern(arm.pattern);
            expression(arm.body);
        }
    }

    /// `e`, whose error the expression around it does something about when it's `handled`. A callee's
    /// type arguments are only noted when nothing has been `since` its call began, as what makes one
    /// an error union has been then.
    void expression(ref const Expr e, bool handled = false, size_t since = size_t.max)
    {
        auto before = min(since, count);
        e.kind.match!(
            (ref const PropagateExpr p) => expression(*p.operand, true),
            (ref const AssertExpr a) => expression(*a.operand, true),
            (ref const CaughtExpr c) => expression(*c.call, true),
            (ref const CatchExpr c) {
                expression(*c.value);
                arms(c.arms);
            },
            (ref const BinaryExpr b) {
                expression(*b.left, b.op == BinaryOp.Coalesce);
                expression(*b.right);
            },
            (ref const IfExpr i) {
                if (i.binding !is null) bound(*i.binding, true);
                if (i.test !is null) types(i.test.bounds);
                if (i.condition !is null) expression(*i.condition);
                expression(*i.trueBody);
                if (i.falseBody !is null) expression(*i.falseBody);
            },
            (ref const BlockExpr b) {
                foreach (ref s; b.statements) statement(s);
                if (b.value !is null) expression(*b.value);
            },
            (ref const MatchExpr m) {
                expression(*m.subject);
                arms(m.arms);
            },
            (ref const IsExpr i) {
                expression(*i.value);
                pattern(*i.pattern);
            },
            (ref const Lambda l) {
                foreach (ref param; l.params) if (param.annotated) type(param.type);
                if (l.returnType !is null) result(*l.returnType);
                expression(*l.body);
            },
            (ref const OkExpr o) {
                note(e.span, "`Ok`");
                expression(*o.value);
            },
            (ref const ErrorExpr x) {
                note(e.span, "`Error`");
                expression(*x.value);
            },
            (ref const ReturnExpr r) {
                // `fail e` is the same tree as `return Error(e)`.
                auto failed = r.value.kind.match!((ref const ErrorExpr x) => x.value, _ => null);
                if (failed !is null && isFail(e.span)) expression(*failed);
                else expression(*r.value);
            },
            (ref const Identifier i) => types(i.typeArgs),
            (ref const MemberAccess m) {
                expression(*m.object);
                types(m.typeArgs);
            },
            (ref const SafeMemberAccess m) {
                expression(*m.object, true);
                types(m.typeArgs);
                if (isUnion(m.object.id)) note(e.span, "`?.` on an error");
            },
            (ref const CallExpr c) {
                foreach (ref arg; c.args) expression(arg);
                expression(*c.callee, false, before);
            },
            (ref const MethodCall c) {
                foreach (ref arg; c.args) expression(arg);
                expression(*c.callee, false, before);
            },
            (ref const _) => eachChild(e, (ref const Expr child) => expression(child)),
        );
        auto safe = e.id in typing.safeCalls;
        if (safe !is null)
        {
            // Through an error it's been noted already.
            if (count == before && typing.types.isErrorUnion(safe.called)) note(e.span, "`?.` to a call that can fail");
        }
        else if (!handled && isMade(e) && isUnion(e.id)) note(e.span, "call");
        auto given = e.id in typing.typeArguments;
        if (count == before && given !is null && (*given).any!(t => holdsUnion(t))) note(e.span, "type argument");
    }

    void bound(ref const VarDecl v, bool handled)
    {
        if (v.type !is null) type(*v.type);
        expression(v.value, handled);
    }

    void statement(ref const Stmt s)
    {
        s.kind.match!(
            (ref const VarDecl v) => bound(v, v.name == discardName),
            (ref const AssignStmt a) {
                expression(a.target);
                expression(a.value);
            },
            (ref const ExprStmt x) => expression(x.expr),
            (ref const FunctionDecl f) => function_(f),
            (ref const PatternDecl p) {
                pattern(p.pattern);
                expression(p.value);
            },
        );
    }

    bool isFail(Span span)
    {
        import std.algorithm : startsWith;
        return sources.text(span).startsWith("fail");
    }

    /// Whether `e` calls something, a function an operator or an index stands for among them.
    static bool isMade(ref const Expr e)
    {
        return e.kind.match!(
            (ref const CallExpr _) => true,
            (ref const MethodCall _) => true,
            (ref const UnaryExpr _) => true,
            (ref const BinaryExpr b) => b.op != BinaryOp.Coalesce,
            (ref const IndexExpr _) => true,
            (ref const _) => false,
        );
    }

    bool isUnion(Id!Expr e)
    {
        auto type = e in typing.exprTypes;
        return type !is null && typing.types.isErrorUnion(*type);
    }

    /// Whether `t` is or holds an error union anywhere but as a function's result.
    bool holdsUnion(Type t)
    {
        bool returned(Type r) => typing.types.isErrorUnion(r)
            ? holdsUnion(typing.types.successOf(r)) || holdsUnion(typing.types.errorOf(r)) : holdsUnion(r);
        return typing.types[t].match!(
            (const ErrorUnionData _) => true,
            (const OptionData o) => holdsUnion(o.inner),
            (const ArrayData a) => holdsUnion(a.element),
            (const TupleData u) => u.elements.any!(e => holdsUnion(e)),
            (const NominalData n) => n.args.any!(a => holdsUnion(a)),
            (const FunctionData f) => f.params.any!(p => holdsUnion(p)) || returned(f.ret),
            _ => false,
        );
    }
}

version (unittest)
{
    /// What the list has for `entry`, without the places.
    private string[] listed(string entry)
    {
        import std.algorithm : findSplitAfter, map;
        import std.array : array;
        import std.string : splitLines;

        import silver.loader : load, Packages;
        import silver.sema.resolve : resolveNames;
        import silver.sema.target : Target;
        import silver.sema.check : checkTypes;

        auto context = new SourceContext;
        auto program = load(entry, "main.ag", Packages(), null, context);
        auto made = new NodeIds(ModuleKey.analysis);
        auto resolution = resolveNames(program, context.collector, Target.host, made);
        auto typing = checkTypes(program, resolution, context.collector, made);
        assert(!context.collector.hasErrors, context.collector.diagnostics[0].message);
        return oldErrors(program, typing).splitLines.map!(line => line.findSplitAfter("): ")[1]).array;
    }

    private enum declarations = "type Bad(n: Int)\ntype Point(x: Int)\ndef f(n: Int): Int ! Bad => if n < 0 => fail Bad(n) else n\n"
        ~ "def at(): Point ! Bad => Point(1)\ndef run<T>(work: () -> T): T => work()\n"
        ~ "def tries<T, E>(work: () -> T ! E): T ! E => work()?\n";
}

@("the list has nothing for a call whose error is taken, passed on or left out where it's made")
unittest
{
    import fluent.asserts;

    listed(declarations ~ `def g(): Int ! Bad {
    val a = f(1)? + f(2)! + (f(3) ?? 0) + tries(() => f(4)?)!
    val b = if val n = f(5) => n else 0
    val c = f(6) catch { Bad(n) => n }
    _ = f(7)
    val work: () -> Int ! Bad = () => f(8)?
    work()? + a + b + c
}
def main(): Unit => ()`).should.equal(string[].init);
}

@("the list has each value, pattern and type of an error union, and each call nothing is done about")
unittest
{
    import fluent.asserts;

    listed(declarations ~ `def g(r: Int ! Bad): Int ! Bad {
    val made: Int ! Bad = Ok(1)
    val kept = f(2)
    if f(3) is Error(_) => print("bad")
    print(f(4))
    _ = at()?.x
    _ = run(() => f(5))
    f(6)
}
def main(): Unit => ()`).should.equal(["type: Int ! Bad", "type: Int ! Bad", "`Ok`: Ok(1)", "call: f(2)", "call: f(3)",
        "`Error` pattern: Error(_)", "call: f(4)", "`?.` on an error: at()?.x", "call: f(5)", "call: f(6)"]);
}
