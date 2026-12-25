module silver.ast.idcheck;

import std.format : format;
import std.sumtype : match;

import silver.ast.children;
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
        if (f.returnType !is null) visit(*f.returnType);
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
        foreach (p; c.typeParams) visit(p);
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
            (const AlternativesPattern a) {
                foreach (alternative; a.alternatives)
                {
                    visit(alternative);
                }
            },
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
            (const MemberAccess m) {
                foreach (arg; m.typeArgs) visit(arg);
            },
            (const SafeMemberAccess m) {
                foreach (arg; m.typeArgs) visit(arg);
            },
            (const Identifier i) {
                foreach (arg; i.typeArgs) visit(arg);
            },
            (const WhileExpr w) {
                if (w.binding !is null) visitBinding(*w.binding);
            },
            (const ForExpr f) => visitBinding(*f.binding),
            (const IfExpr i) {
                if (i.binding !is null) visitBinding(*i.binding);
                if (i.test !is null) foreach (bound; i.test.bounds) visit(bound);
            },
            (const MatchExpr m) {
                foreach (arm; m.arms) visit(arm.pattern);
            },
            (const CatchExpr c) {
                foreach (arm; c.arms) visit(arm.pattern);
            },
            (const IsExpr i) => visit(*i.pattern),
            (const Lambda l) {
                foreach (p; l.params)
                {
                    see(p.id, p.nameSpan);
                    if (p.annotated) visit(p.type);
                }
                if (l.returnType !is null) visit(*l.returnType);
            },
            (const BlockExpr b) {
                foreach (s; b.statements) visitDeclared(s);
            },
            (_) {},
        );
        eachChild(e, (ref const Expr child) { visit(child); });
    }

    /// A loop or `if`'s binding, whose value is a child of the expression.
    void visitBinding(const VarDecl v)
    {
        see(v.id, v.nameSpan);
        if (v.type !is null) visit(*v.type);
    }

    /// What a statement declares, with its expressions left to `eachChild`.
    void visitDeclared(const Stmt s)
    {
        s.kind.match!(
            (const VarDecl v) => visitBinding(v),
            (const PatternDecl p) => visit(p.pattern),
            (const FunctionDecl f) => visit(f, s.span),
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
        auto unit = new TypeExpr(ids.next!TypeExpr, Span.init, TypeExprKind(UnitType()));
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
