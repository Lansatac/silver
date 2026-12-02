/// Visiting the expressions directly inside an expression or statement.
module silver.ast.children;

import std.sumtype : match;

import silver.ast.nodes;

/// Calls `visit` for each expression directly inside `e`, in source order: a loop or `if`'s head
/// value (`binding.value`), a `with`'s update values, a match arm's body and a block's statements'
/// expressions. It doesn't go further, so the caller decides whether to recurse, to stop at a
/// lambda, or to change scope. Types and patterns aren't expressions. Every kind is listed, so a
/// new one can't be skipped by accident.
void eachChild(const Expr e, scope void delegate(const Expr) visit)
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
        (const BoolLiteral _) {},
        (const IntLiteral _) {},
        (const FloatLiteral _) {},
        (const StringLiteral _) {},
        (const CharLiteral _) {},
        (const UnitLiteral _) {},
        (const NoneLiteral _) {},
        (const Identifier _) {},
        (const BreakExpr _) {},
        (const ContinueExpr _) {},
        (const InterpolatedString s) => all(s.parts),
        (const UnaryExpr u) => maybe(u.operand),
        (const BinaryExpr b) {
            maybe(b.left);
            maybe(b.right);
        },
        (const CallExpr c) {
            maybe(c.callee);
            all(c.args);
        },
        (const MemberAccess m) => maybe(m.object),
        (const SafeMemberAccess m) => maybe(m.object),
        (const WhileExpr w) {
            if (w.binding !is null) visit(w.binding.value);
            maybe(w.condition);
            maybe(w.body);
        },
        (const ForExpr f) {
            if (f.binding !is null) visit(f.binding.value);
            maybe(f.body);
        },
        (const IfExpr i) {
            if (i.binding !is null) visit(i.binding.value);
            maybe(i.condition);
            maybe(i.trueBody);
            maybe(i.falseBody);
        },
        (const BlockExpr b) {
            foreach (ref statement; b.statements) eachChild(statement, visit);
            maybe(b.value);
        },
        (const SomeExpr s) => maybe(s.value),
        (const PropagateExpr p) => maybe(p.operand),
        (const OkExpr o) => maybe(o.value),
        (const ErrorExpr x) => maybe(x.value),
        (const AssertExpr a) => maybe(a.operand),
        (const ReturnExpr r) => maybe(r.value),
        (const ArrayLiteral a) => all(a.elements),
        (const MapLiteral m) {
            foreach (i, ref key; m.keys)
            {
                visit(key);
                visit(m.values[i]);
            }
        },
        (const IndexExpr i) {
            maybe(i.object);
            maybe(i.index);
        },
        (const RangeExpr r) {
            maybe(r.start);
            maybe(r.end);
        },
        (const TupleLiteral t) => all(t.elements),
        (const WithExpr w) {
            maybe(w.object);
            foreach (ref update; w.updates) visit(update.value);
        },
        (const MatchExpr m) {
            maybe(m.subject);
            foreach (ref arm; m.arms) visit(arm.body);
        },
        (const Lambda l) => maybe(l.body),
    );
}

/// As for an expression, with an assignment's target before its value. A nested function has no
/// body to visit here: it isn't an expression of the statement.
void eachChild(const Stmt s, scope void delegate(const Expr) visit)
{
    s.kind.match!(
        (const VarDecl v) => visit(v.value),
        (const AssignStmt a) {
            visit(a.target);
            visit(a.value);
        },
        (const ExprStmt x) => visit(x.expr),
        (const PatternDecl p) => visit(p.value),
        (const FunctionDecl _) {},
    );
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
    eachChild(sum, (const Expr child) { seen ~= printExpr(child); });
    assert(seen == ["a", "(Multiply b 2)"]);

    seen = null;
    eachChild(*two, (const Expr child) { seen ~= printExpr(child); });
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
    eachChild(block, (const Expr child) { seen ~= printExpr(child); });
    assert(seen == ["1", "2", "3"]);
}
