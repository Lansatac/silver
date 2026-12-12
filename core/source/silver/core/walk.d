/// Visiting every node of a Core tree.
module silver.core.walk;

import std.sumtype : match;

import silver.core.nodes;

/// Calls `onExpr` for `e` and every expression in it, and `onStmt` for every statement in it, each
/// before what it holds. Every node is listed, so a new kind can't be skipped by accident.
void walk(const Expr e, scope void delegate(const Expr) onExpr, scope void delegate(const Stmt) onStmt)
{
    void visit(const Expr e)
    {
        void all(const Expr[] exprs)
        {
            foreach (ref expr; exprs) visit(expr);
        }

        onExpr(e);
        e.kind.match!(
            (const UnitLit _) {},
            (const BoolLit _) {},
            (const IntLit _) {},
            (const FloatLit _) {},
            (const StringLit _) {},
            (const LocalRef _) {},
            (const Break _) {},
            (const Continue _) {},
            (const Call call) => all(call.args),
            (const CallClosure call) {
                visit(*call.callee);
                all(call.args);
            },
            (const MakeClosure closure) => all(closure.captures),
            (const ForeignCall call) => all(call.args),
            (const IntrinsicCall call) => all(call.args),
            (const Prim prim) => all(prim.args),
            (const Convert convert) => visit(*convert.value),
            (const If if_) {
                visit(*if_.condition);
                visit(*if_.trueBody);
                visit(*if_.falseBody);
            },
            (const Block block) {
                foreach (ref statement; block.statements)
                {
                    onStmt(statement);
                    statement.kind.match!(
                        (const Let let) => visit(let.value),
                        (const Assign assign) => visit(assign.value),
                        (const AssignElement assign) {
                            visit(assign.index);
                            visit(assign.value);
                        },
                        (const Eval eval) => visit(eval.expr),
                        (const Drop drop) => visit(drop.value),
                    );
                }
                if (block.result !is null) visit(*block.result);
            },
            (const Loop loop) => visit(*loop.body),
            (const Return return_) => visit(*return_.value),
            (const Construct construct) => all(construct.fields),
            (const Field field) => visit(*field.object),
            (const Update update) {
                visit(*update.object);
                visit(*update.value);
            },
            (const Inject inject) {
                if (inject.payload !is null) visit(*inject.payload);
            },
            (const IsMember test) => visit(*test.subject),
            (const Payload payload) => visit(*payload.subject),
            (const ArrayLit literal) => all(literal.elements),
            (const Index index) {
                visit(*index.array);
                visit(*index.index);
            },
            (const Slice slice) {
                visit(*slice.array);
                visit(*slice.start);
                visit(*slice.end);
            },
            (const Length length) => visit(*length.array),
            (const Cell cell) => all(cell.args),
            (const Capture capture) => visit(*capture.closure),
            (const TestFailure failure) => visit(*failure.message),
            (const Dup dup) => visit(*dup.value),
            (const Move move) => visit(*move.place),
            (const Share share) => visit(*share.value),
        );
    }

    visit(e);
}

/// The local a place starts at: `xs` for `xs`, `xs.a.b` and `xs[i].a`. Null when `place` doesn't
/// start at a local.
const(Local) rootOf(const Expr place)
{
    return place.kind.match!(
        (const LocalRef use) => use.local,
        (const Field field) => rootOf(*field.object),
        (const Index index) => rootOf(*index.array),
        (const Payload payload) => rootOf(*payload.subject),
        (const Move move) => rootOf(*move.place),
        (_) => cast(const(Local)) null,
    );
}

/// Whether `e` is what `local` holds at `path`: the local itself, or its fields one inside another,
/// `path` giving each field's index from the outside in.
bool isPathOf(const Expr e, const Local local, const size_t[] path)
{
    return e.kind.match!(
        (const LocalRef use) => path.length == 0 && use.local is local,
        (const Field field) => path.length > 0 && field.index == path[$ - 1] && isPathOf(*field.object, local, path[0 .. $ - 1]),
        (_) => false,
    );
}

/// Whether evaluating `e` can change what one of `locals`, mutable locals of the function `e` is
/// in, holds: it assigns one, assigns an element of one, takes something out of one, or passes one
/// to a mutable param. `isMutableArgument` says whether argument `index` of a `Call` or
/// `CallClosure` is for one.
bool writesAny(const Expr e, const(Local)[] locals, scope bool delegate(const Expr call, size_t index) isMutableArgument)
{
    import std.algorithm : canFind;

    if (locals.length == 0) return false;
    auto found = false;

    void arguments(const Expr call, const Expr[] args)
    {
        foreach (i, ref arg; args)
        {
            auto named = arg.kind.match!((const LocalRef use) => locals.canFind!(l => l is use.local), _ => false);
            if (named && isMutableArgument(call, i)) found = true;
        }
    }

    walk(e, (const Expr inner) {
        if (found) return;
        inner.kind.match!(
            (const Call call) => arguments(inner, call.args),
            (const CallClosure call) => arguments(inner, call.args),
            (const Move move) {
                auto root = rootOf(*move.place);
                if (root !is null && locals.canFind!(l => l is root)) found = true;
            },
            (_) {},
        );
    }, (const Stmt s) {
        if (found) return;
        s.kind.match!(
            (const Assign assign) {
                if (locals.canFind!(l => l is assign.local)) found = true;
            },
            (const AssignElement assign) {
                if (locals.canFind!(l => l is assign.local)) found = true;
            },
            (_) {},
        );
    });
    return found;
}
