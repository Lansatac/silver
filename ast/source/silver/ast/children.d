/// Visiting the expressions directly inside an expression or statement.
module silver.ast.children;

import std.sumtype : match;

import silver.ast.nodes;

/// Calls `visit` for each expression directly inside `e`, in source order: a loop or `if`'s head
/// value (`binding.value`), a `with`'s update values, the body of a `match` or `catch` arm and a block's statements'
/// expressions. It doesn't go further, so the caller decides whether to recurse, to stop at a
/// lambda, or to change scope. Types and patterns aren't expressions. Every kind is listed, so a
/// new one can't be skipped by accident. What it hands out are the tree's own nodes.
void eachChild(ref const Expr e, scope void delegate(ref const Expr) visit)
{
    void maybe(const(Expr)* child)
    {
        if (child !is null) visit(*child);
    }

    void all(const Expr[] exprs)
    {
        foreach (ref expr; exprs) visit(expr);
    }

    e.kind.match!(
        (ref const BoolLiteral _) {},
        (ref const IntLiteral _) {},
        (ref const FloatLiteral _) {},
        (ref const StringLiteral _) {},
        (ref const CharLiteral _) {},
        (ref const UnitLiteral _) {},
        (ref const NoneLiteral _) {},
        (ref const Identifier _) {},
        (ref const BreakExpr _) {},
        (ref const ContinueExpr _) {},
        (ref const InterpolatedString s) => all(s.parts),
        (ref const UnaryExpr u) => maybe(u.operand),
        (ref const BinaryExpr b) {
            maybe(b.left);
            maybe(b.right);
        },
        (ref const CallExpr c) {
            maybe(c.callee);
            all(c.args);
        },
        (ref const MethodCall c) {
            maybe(c.callee);
            all(c.args);
        },
        (ref const MemberAccess m) => maybe(m.object),
        (ref const SafeMemberAccess m) => maybe(m.object),
        (ref const WhileExpr w) {
            if (w.binding !is null) visit(w.binding.value);
            maybe(w.condition);
            maybe(w.body);
        },
        (ref const ForExpr f) {
            if (f.binding !is null) visit(f.binding.value);
            maybe(f.body);
        },
        (ref const IfExpr i) {
            if (i.binding !is null) visit(i.binding.value);
            maybe(i.condition);
            maybe(i.trueBody);
            maybe(i.falseBody);
        },
        (ref const BlockExpr b) {
            foreach (ref statement; b.statements) eachChild(statement, visit);
            maybe(b.value);
        },
        (ref const SomeExpr s) => maybe(s.value),
        (ref const PropagateExpr p) => maybe(p.operand),
        (ref const OkExpr o) => maybe(o.value),
        (ref const ErrorExpr x) => maybe(x.value),
        (ref const AssertExpr a) => maybe(a.operand),
        (ref const ReturnExpr r) => maybe(r.value),
        (ref const ArrayLiteral a) => all(a.elements),
        (ref const MapLiteral m) {
            foreach (i, ref key; m.keys)
            {
                visit(key);
                visit(m.values[i]);
            }
        },
        (ref const IndexExpr i) {
            maybe(i.object);
            maybe(i.index);
        },
        (ref const RangeExpr r) {
            maybe(r.start);
            maybe(r.end);
        },
        (ref const TupleLiteral t) => all(t.elements),
        (ref const WithExpr w) {
            maybe(w.object);
            foreach (ref update; w.updates) visit(update.value);
        },
        (ref const MatchExpr m) {
            maybe(m.subject);
            foreach (ref arm; m.arms) visit(arm.body);
        },
        (ref const CatchExpr c) {
            maybe(c.value);
            foreach (ref arm; c.arms) visit(arm.body);
        },
        (ref const CaughtExpr c) => maybe(c.call),
        (ref const IsExpr i) => maybe(i.value),
        (ref const Lambda l) => maybe(l.body),
    );
}

/// Calls `visit` for each expression inside `e` that `e`'s value can be the value of, in source
/// order: the branches of an `if` with an `else`, the arms of a `match`, the value of a block, and
/// what a `catch` handles and its arms. There are none in any other expression.
void eachOutcome(ref const Expr e, scope void delegate(ref const Expr) visit)
{
    e.kind.match!(
        (ref const IfExpr i) {
            if (i.falseBody is null) return;
            visit(*i.trueBody);
            visit(*i.falseBody);
        },
        (ref const MatchExpr m) {
            foreach (ref arm; m.arms) visit(arm.body);
        },
        (ref const CatchExpr c) {
            visit(*c.value);
            foreach (ref arm; c.arms) visit(arm.body);
        },
        (ref const BlockExpr b) {
            if (b.value !is null) visit(*b.value);
        },
        (ref const _) {},
    );
}

/// As for an expression, with an assignment's target before its value. A nested function has no
/// body to visit here: it isn't an expression of the statement.
void eachChild(ref const Stmt s, scope void delegate(ref const Expr) visit)
{
    s.kind.match!(
        (ref const VarDecl v) => visit(v.value),
        (ref const AssignStmt a) {
            visit(a.target);
            visit(a.value);
        },
        (ref const ExprStmt x) => visit(x.expr),
        (ref const PatternDecl p) => visit(p.value),
        (ref const FunctionDecl _) {},
    );
}

/// Whether `test` holds for any expression directly inside `e`, stopping at the first.
bool anyChild(ref const Expr e, scope bool delegate(ref const Expr) test)
{
    bool found;
    eachChild(e, (ref const Expr child) {
        if (!found) found = test(child);
    });
    return found;
}

@("eachChild visits direct children only, in source order")
unittest
{
    import silver.ast.id;
    import silver.ast.span;

    Span span;
    auto ids = new NodeIds;
    auto a = new Expr(ids.next!Expr, span, ExprKind(Identifier("a")));
    auto b = new Expr(ids.next!Expr, span, ExprKind(Identifier("b")));
    auto two = new Expr(ids.next!Expr, span, ExprKind(IntLiteral(2)));
    auto product = new Expr(ids.next!Expr, span, ExprKind(BinaryExpr(BinaryOp.Multiply, b, two)));
    auto sum = Expr(ids.next!Expr, span, ExprKind(BinaryExpr(BinaryOp.Add, a, product)));

    string[] seen;
    eachChild(sum, (ref const Expr child) { seen ~= printExpr(child); });
    assert(seen == ["a", "(Multiply b 2)"]);

    seen = null;
    eachChild(*two, (ref const Expr child) { seen ~= printExpr(child); });
    assert(seen.length == 0);
}

@("eachChild visits a block's statements' expressions and its value")
unittest
{
    import silver.ast.id;
    import silver.ast.span;

    Span span;
    auto ids = new NodeIds;
    auto one = Expr(ids.next!Expr, span, ExprKind(IntLiteral(1)));
    auto two = Expr(ids.next!Expr, span, ExprKind(IntLiteral(2)));
    auto three = new Expr(ids.next!Expr, span, ExprKind(IntLiteral(3)));
    auto declared = VarDecl(Id!VarDecl.init, "x", span, one);
    auto statements = [Stmt(span, StmtKind(declared)), Stmt(span, StmtKind(ExprStmt(two)))];
    auto block = Expr(ids.next!Expr, span, ExprKind(BlockExpr(statements, three)));

    string[] seen;
    eachChild(block, (ref const Expr child) { seen ~= printExpr(child); });
    assert(seen == ["1", "2", "3"]);
}

@("eachChild visits a map's keys and values in turn, and an if's binding value before its bodies")
unittest
{
    import silver.ast.id;
    import silver.ast.span;

    Span span;
    auto ids = new NodeIds;
    Expr literal(ulong n) => Expr(ids.next!Expr, span, ExprKind(IntLiteral(n)));
    auto map = Expr(ids.next!Expr, span, ExprKind(MapLiteral([literal(1), literal(3)], [literal(2), literal(4)])));

    string[] seen;
    eachChild(map, (ref const Expr child) { seen ~= printExpr(child); });
    assert(seen == ["1", "2", "3", "4"]);

    auto binding = new VarDecl(Id!VarDecl.init, "x", span, literal(10));
    auto trueBody = new Expr(ids.next!Expr, span, ExprKind(IntLiteral(11)));
    auto branch = Expr(ids.next!Expr, span, ExprKind(IfExpr(null, trueBody, null, binding, null)));

    seen = null;
    eachChild(branch, (ref const Expr child) { seen ~= printExpr(child); });
    assert(seen == ["10", "11"]);
    assert(anyChild(branch, (ref const Expr child) => printExpr(child) == "11"));
    assert(!anyChild(branch, (ref const Expr child) => printExpr(child) == "12"));
}
