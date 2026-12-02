module silver.ast.idcheck;

import std.format : format;
import std.sumtype : match;

import silver.ast.id;
import silver.ast.nodes;
import silver.ast.span;

/// Every node in `modules` that has no ID or shares one with another node of its
/// kind, described for a test failure. Empty when every node's ID is unique.
string[] idProblems(const(Module)[] modules...)
{
    auto check = new IdCheck;
    foreach (m; modules)
    {
        check.visit(m);
    }
    return check.problems;
}

private final class IdCheck
{
    string[] problems;
    /// Where each ID was first seen, keyed by node kind and ID.
    private string[string] seen;

    void see(N)(const Id!N id, Span span)
    {
        auto where = format("%s@%s", span.file, span.start);
        if (!id.isValid)
        {
            problems ~= format("%s at %s has no ID", N.stringof, where);
            return;
        }
        auto key = format("%s %s %s", N.stringof, id.moduleKey.value, id);
        if (auto first = key in seen)
        {
            problems ~= format("%s at %s and %s share ID %s", N.stringof, *first, where, id);
            return;
        }
        seen[key] = where;
    }

    void visit(const Module m)
    {
        see(m.id, m.span);
        foreach (d; m.declarations)
        {
            d.kind.match!(k => visit(k, d.span));
        }
    }

    void visit(const ImportStmt i, Span span)
    {
        see(i.id, span);
    }

    void visit(const FunctionDecl f, Span span)
    {
        see(f.id, f.nameSpan);
        foreach (p; f.typeParams) visit(p);
        foreach (p; f.params)
        {
            see(p.id, p.nameSpan);
            visit(p.type);
        }
        visit(f.returnType);
        visit(f.body);
    }

    void visit(const TypeParam p)
    {
        see(p.id, p.span);
        foreach (bound; p.bounds) visit(bound);
    }

    void visit(const InterfaceDecl i, Span span)
    {
        see(i.id, i.nameSpan);
        see(i.self.id, i.nameSpan);
        foreach (p; i.typeParams) visit(p);
        foreach (f; i.functions) visit(f, span);
        foreach (r; i.requires) visit(r);
    }

    void visit(const ConformDecl c, Span span)
    {
        see(c.id, span);
        visit(c.type);
        foreach (i; c.interfaces) visit(i);
        foreach (p; c.when) visit(p);
    }

    void visit(const TypeDecl t, Span span)
    {
        see(t.id, t.nameSpan);
        if (!t.inheritsParams)
        {
            foreach (p; t.typeParams) see(p.id, p.span);
        }
        foreach (f; t.fields)
        {
            see(f.id, f.nameSpan);
            visit(f.type);
        }
        foreach (f; t.sharedFields)
        {
            see(f.id, f.nameSpan);
            visit(f.type);
        }
        foreach (member; t.members)
        {
            visit(member.type);
            foreach (value; member.values) visit(value);
        }
    }

    void visit(const AliasDecl a, Span span)
    {
        see(a.id, a.nameSpan);
        visit(a.target);
    }

    void visit(const ConstDecl c, Span span)
    {
        see(c.id, c.nameSpan);
        if (c.type !is null)
        {
            visit(*c.type);
        }
        visit(c.value);
    }

    void visit(const Stmt s)
    {
        s.kind.match!(k => visit(k, s.span));
    }

    void visit(const VarDecl v, Span span)
    {
        see(v.id, v.nameSpan);
        visit(v.value);
        if (v.type !is null)
        {
            visit(*v.type);
        }
    }

    void visit(const AssignStmt a, Span span)
    {
        visit(a.target);
        visit(a.value);
    }

    void visit(const ExprStmt e, Span span)
    {
        visit(e.expr);
    }

    void visit(const PatternDecl p, Span span)
    {
        visit(p.pattern);
        visit(p.value);
    }

    /// A binding's value is unused here, so it has no ID to check.
    void visit(const Pattern p)
    {
        see(p.id, p.span);
        p.kind.match!(
            (const VarDecl v) {
                see(v.id, v.nameSpan);
                if (v.type !is null) visit(*v.type);
            },
            (const TuplePattern t) {
                foreach (element; t.elements)
                {
                    visit(element);
                }
            },
            (const ConstructorPattern c) {
                visit(c.type);
                foreach (argument; c.arguments)
                {
                    visit(argument);
                }
            },
            (const SomePattern s) => visit(*s.inner),
            (const NonePattern _) {},
            (const OkPattern o) => visit(*o.inner),
            (const ErrorPattern e) => visit(*e.inner),
            (const LiteralPattern l) => visit(l.value),
        );
    }

    void visit(const(Expr)* e)
    {
        if (e !is null)
        {
            visit(*e);
        }
    }

    void visit(const Expr e)
    {
        see(e.id, e.span);
        e.kind.match!(
            (const InterpolatedString s) {
                foreach (part; s.parts)
                {
                    visit(part);
                }
            },
            (const UnaryExpr u) => visit(u.operand),
            (const BinaryExpr b) { visit(b.left); visit(b.right); },
            (const CallExpr c) {
                visit(c.callee);
                foreach (arg; c.args)
                {
                    visit(arg);
                }
            },
            (const MemberAccess m) {
                visit(m.object);
                foreach (arg; m.typeArgs) visit(arg);
            },
            (const Identifier i) {
                foreach (arg; i.typeArgs) visit(arg);
            },
            (const WhileExpr w) {
                if (w.binding !is null) visit(*w.binding, w.binding.nameSpan);
                visit(w.condition);
                visit(w.body);
            },
            (const ForExpr f) {
                visit(*f.binding, f.binding.nameSpan);
                visit(f.body);
            },
            (const IfExpr i) {
                if (i.binding !is null) visit(*i.binding, i.binding.nameSpan);
                if (i.test !is null) foreach (bound; i.test.bounds) visit(bound);
                visit(i.condition);
                visit(i.trueBody);
                visit(i.falseBody);
            },
            (const SomeExpr s) => visit(s.value),
            (const PropagateExpr p) => visit(p.operand),
            (const OkExpr o) => visit(o.value),
            (const ErrorExpr e) => visit(e.value),
            (const AssertExpr a) => visit(a.operand),
            (const ReturnExpr r) => visit(r.value),
            (const BreakExpr _) {},
            (const ContinueExpr _) {},
            (const SafeMemberAccess m) => visit(m.object),
            (const ArrayLiteral a) {
                foreach (element; a.elements)
                {
                    visit(element);
                }
            },
            (const MapLiteral m) {
                foreach (i, key; m.keys)
                {
                    visit(key);
                    visit(m.values[i]);
                }
            },
            (const IndexExpr i) { visit(i.object); visit(i.index); },
            (const RangeExpr r) { visit(r.start); visit(r.end); },
            (const TupleLiteral t) {
                foreach (element; t.elements)
                {
                    visit(element);
                }
            },
            (const WithExpr w) {
                visit(w.object);
                foreach (update; w.updates)
                {
                    visit(update.value);
                }
            },
            (const MatchExpr m) {
                visit(m.subject);
                foreach (arm; m.arms)
                {
                    visit(arm.pattern);
                    visit(arm.body);
                }
            },
            (const Lambda l) {
                foreach (p; l.params)
                {
                    see(p.id, p.nameSpan);
                    if (p.annotated) visit(p.type);
                }
                if (l.returnType !is null) visit(*l.returnType);
                visit(l.body);
            },
            (const BlockExpr b) {
                foreach (s; b.statements)
                {
                    visit(s);
                }
                visit(b.value);
            },
            (_) {},
        );
    }

    void visit(const TypeExpr t)
    {
        see(t.id, t.span);
        t.kind.match!(
            (const OptionType o) => visit(*o.inner),
            (const ErrorUnionType u) {
                visit(*u.success);
                foreach (error; u.errors) visit(error);
            },
            (const ArrayType a) => visit(*a.element),
            (const DictionaryType d) {
                visit(*d.key);
                visit(*d.value);
            },
            (const NamedType n) {
                foreach (arg; n.args)
                {
                    visit(arg);
                }
            },
            (const FunctionType f) {
                foreach (p; f.params)
                {
                    visit(p);
                }
                visit(*f.returnType);
            },
            (const UnitType _) {},
            (const TupleType t) {
                foreach (element; t.elements)
                {
                    visit(element);
                }
            },
            (const JoinedType j) {
                foreach (part; j.parts) visit(part);
            },
        );
    }
}

version (unittest)
{
    private Module moduleOf(Expr[] exprs, NodeIds ids)
    {
        Stmt[] statements;
        foreach (e; exprs)
        {
            statements ~= Stmt(Span.init, StmtKind(ExprStmt(e)));
        }
        auto body = new Expr(ids.next!Expr, Span.init, ExprKind(BlockExpr(statements, null)));
        auto unit = TypeExpr(ids.next!TypeExpr, Span.init, TypeExprKind(UnitType()));
        auto main = FunctionDecl(ids.next!FunctionDecl, "main", Span.init, [], body, unit);
        return Module(ids.next!Module, "test", Span.init, [Decl(Span.init, DeclKind(main))]);
    }
}

@("idProblems accepts nodes with distinct IDs")
unittest
{
    auto ids = new NodeIds;
    auto a = Expr(ids.next!Expr, Span.init, ExprKind(IntLiteral(1)));
    auto b = Expr(ids.next!Expr, Span.init, ExprKind(IntLiteral(2)));
    assert(idProblems(moduleOf([a, b], ids)) == []);
}

@("idProblems reports a node without an ID")
unittest
{
    auto ids = new NodeIds;
    auto missing = Expr(Id!Expr.init, Span("a.ag", 7, 8), ExprKind(IntLiteral(1)));
    assert(idProblems(moduleOf([missing], ids)) == ["Expr at a.ag@7 has no ID"]);
}

@("idProblems reports two nodes of a kind sharing an ID")
unittest
{
    auto ids = new NodeIds;
    auto a = Expr(ids.next!Expr, Span("a.ag", 1, 2), ExprKind(IntLiteral(1)));
    auto copy = a;
    copy.span = Span("a.ag", 5, 6);
    assert(idProblems(moduleOf([a, copy], ids)) == ["Expr at a.ag@1 and a.ag@5 share ID 1"]);
}

@("idProblems checks IDs across modules")
unittest
{
    auto first = new NodeIds;
    auto second = new NodeIds;
    auto a = Expr(first.next!Expr, Span.init, ExprKind(IntLiteral(1)));
    auto b = Expr(second.next!Expr, Span.init, ExprKind(IntLiteral(2)));
    assert(idProblems(moduleOf([a], first), moduleOf([b], second)).length > 0);
}
