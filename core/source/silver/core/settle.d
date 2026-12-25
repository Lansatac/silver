/// Taking out of the Core what an error that never happens left in it.
///
/// Where a type parameter used as an error is `Never`, a body written for a `T ! E` is lowered with
/// `TypeTable.unfailing` for it, so each form in it still sees the error union it's about. Nothing
/// is ever that type, so once every function is lowered, `settle` makes each type what it is: a
/// `T ! E` is then `T`, and testing which of the two it is, or taking its value out, is nothing.
module silver.core.settle;

import std.algorithm : canFind, countUntil, map;
import std.array : array;
import std.sumtype : match;

import silver.core.nodes;
import silver.sema : Intrinsic, Type, TypeTable;

/// Settles every function of `functions`. `settled` gives what a type is, and `membersOf` the
/// members of a declared sum.
void settle(Function[] functions, const TypeTable types, Type delegate(Type) settled, const(Type)[] delegate(Type) membersOf)
{
    auto settler = Settler(types, settled, membersOf);
    foreach (ref f; functions)
    {
        foreach (local; f.params ~ f.captures) local.type = settled(local.type);
        f.returnType = settled(f.returnType);
        f.body = settler.expr(f.body);
    }
}

private struct Settler
{
    const TypeTable types;
    Type delegate(Type) settled;
    const(Type)[] delegate(Type) membersOf;

    /// `e` made again rather than changed, since a tree can hold one part twice, and what a part is
    /// about is read from its type before it's settled. `binds` says it's a condition, or the end of
    /// one, so the locals of a `binding` block in it are read after it.
    Expr expr(Expr e, bool binds = false)
    {
        auto type = settled(e.type);
        Expr made(Kind)(Kind kind) => Expr(type, e.span, ExprKind(kind));
        Expr* at(Expr* part) => new Expr(expr(*part).tupleof);
        Expr[] all(Expr[] parts) => parts.map!(p => expr(p)).array;
        return e.kind.match!(
            (UnitLit k) => made(k),
            (BoolLit k) => made(k),
            (IntLit k) => made(k),
            (FloatLit k) => made(k),
            (StringLit k) => made(k),
            (LocalRef k) => made(k),
            (Break k) => made(k),
            (Continue k) => made(k),
            (Call k) => made(Call(k.target, all(k.args))),
            (CallClosure k) => made(CallClosure(at(k.callee), all(k.args))),
            (MakeClosure k) => made(MakeClosure(k.target, all(k.captures))),
            (ForeignCall k) => made(ForeignCall(k.native, all(k.args))),
            (IntrinsicCall k) => made(IntrinsicCall(k.intrinsic, all(k.args))),
            (Prim k) {
                auto args = all(k.args);
                auto known = k.op == PrimOp.Not ? args[0].kind.match!((BoolLit b) => [b.value], _ => null) : null;
                return known.length > 0 ? made(BoolLit(!known[0])) : made(Prim(k.op, args));
            },
            (Convert k) => made(Convert(at(k.value))),
            (If k) {
                auto condition = expr(*k.condition, true);
                Stmt[] before;
                bool binding, value;
                if (!isKnown(condition, value, before, binding))
                {
                    return made(If(new Expr(condition.tupleof), new Expr(expr(*k.trueBody, binds).tupleof), at(k.falseBody)));
                }
                // Only the branch taken is kept: the other can read what's never bound.
                auto taken = value ? expr(*k.trueBody, binds) : expr(*k.falseBody);
                return before.length == 0 ? taken
                    : Expr(taken.type, e.span, ExprKind(Block(before, new Expr(taken.tupleof), binds && binding)));
            },
            (Block k) {
                // One that only gives its result another name for its type.
                if (k.statements.length == 0 && k.result !is null && k.result.type != e.type)
                {
                    auto result = expr(*k.result);
                    if (result.type == type) return result;
                }
                auto result = k.result is null ? null : new Expr(expr(*k.result, binds && k.binding).tupleof);
                return made(Block(k.statements.map!(s => stmt(s)).array, result, k.binding));
            },
            (Loop k) => made(Loop(at(k.body), k.label)),
            (Return k) => made(Return(at(k.value))),
            (Construct k) => made(Construct(all(k.fields))),
            (Field k) => made(Field(at(k.object), k.index)),
            (Update k) => made(Update(at(k.object), k.index, at(k.value))),
            (Inject k) => k.payload is null ? made(k) : injected(e.type, k.member, expr(*k.payload), type),
            (IsMember k) => isMember(k.subject.type, expr(*k.subject), k.member, type),
            (Payload k) => payload(k.subject.type, expr(*k.subject), k.member, type),
            (ArrayLit k) => made(ArrayLit(all(k.elements))),
            (Index k) => made(Index(at(k.array), at(k.index))),
            (Slice k) => made(Slice(at(k.array), at(k.start), at(k.end))),
            (Length k) => made(Length(at(k.array))),
            (Cell k) => made(Cell(k.op, all(k.args))),
            (Capture k) => made(Capture(at(k.closure), k.target, k.index)),
            (TestFailure k) => made(TestFailure(at(k.message), k.ends)),
            (Dup k) => made(Dup(at(k.value))),
            (Move k) => made(Move(at(k.place))),
            (Share k) => made(Share(at(k.value))),
        );
    }

    private Stmt stmt(Stmt s)
    {
        return Stmt(s.span, s.kind.match!(
            (Let k) {
                k.local.type = settled(k.local.type);
                return StmtKind(Let(k.local, expr(k.value)));
            },
            (Assign k) => StmtKind(Assign(k.local, expr(k.value))),
            (AssignElement k) {
                k.index = expr(k.index);
                k.value = expr(k.value);
                return StmtKind(k);
            },
            (Eval k) => StmtKind(Eval(expr(k.expr))),
            (Drop k) => StmtKind(Drop(expr(k.value))),
        ));
    }

    /// Whether what the condition `e` gives is known, which is then `value`, once `before` has run.
    /// `binding` says a branch can read the locals of `before`.
    private static bool isKnown(Expr e, out bool value, ref Stmt[] before, ref bool binding)
    {
        bool found;
        auto known = e.kind.match!(
            (BoolLit b) {
                found = b.value;
                return true;
            },
            (Block b) {
                if (b.result is null) return false;
                auto statements = before ~ b.statements;
                auto binds = binding || b.binding;
                if (!isKnown(*b.result, found, statements, binds)) return false;
                before = statements;
                binding = binds;
                return true;
            },
            _ => false,
        );
        value = found;
        return known;
    }

    /// Where a member of a sum went when its type was settled.
    private struct Place
    {
        enum Kind
        {
            /// The sum is what it was.
            same,
            /// It can't happen.
            gone,
            /// It's all that's left.
            alone,
            /// It's the `index`th member now.
            moved,
            /// It's the `inner`th member of the sum that's the `index`th.
            inside,
        }
        Kind kind;
        size_t index;
        size_t inner;
    }

    private Place placeOf(Type sum, size_t member)
    {
        auto now = settled(sum);
        if (now == sum) return Place(Place.Kind.same);
        if (types.isErrorUnion(sum))
        {
            // What's left can be an error union itself, so `now` doesn't say whether this one is.
            if (settled(types.errorOf(sum)) != types.never) return Place(Place.Kind.same);
            return Place(member == 1 ? Place.Kind.alone : Place.Kind.gone);
        }
        if (!types.isErrorList(sum)) return Place(Place.Kind.same);
        auto type = settled(types.listed(sum)[member]);
        if (type == types.never) return Place(Place.Kind.gone);
        if (type == now) return Place(Place.Kind.alone);
        auto listed = types.listed(now);
        auto index = listed.countUntil(type);
        if (index >= 0) return Place(Place.Kind.moved, index);
        // One that settled to a member of a sum that's listed too.
        index = listed.countUntil!(l => membersOf(l).canFind(type));
        assert(index >= 0, "a list of errors keeps every one of them that can happen");
        return Place(Place.Kind.inside, index, membersOf(listed[index]).countUntil(type));
    }

    private Expr injected(Type sum, size_t member, Expr value, Type type)
    {
        Expr into(size_t index, Expr payload, Type to) => Expr(to, value.span, ExprKind(Inject(index, new Expr(payload.tupleof))));
        auto place = placeOf(sum, member);
        final switch (place.kind)
        {
            case Place.Kind.same: return into(member, value, type);
            case Place.Kind.gone, Place.Kind.alone: return value;
            case Place.Kind.moved: return into(place.index, value, type);
            case Place.Kind.inside:
                auto holder = types.isErrorList(type) ? types.listed(type)[place.index] : type;
                auto inner = into(place.inner, value, holder);
                return holder == type ? inner : into(place.index, inner, type);
        }
    }

    private Expr isMember(Type sum, Expr subject, size_t member, Type bool_)
    {
        Expr test(Expr of, size_t index) => Expr(bool_, of.span, ExprKind(IsMember(new Expr(of.tupleof), index)));
        auto place = placeOf(sum, member);
        final switch (place.kind)
        {
            case Place.Kind.same: return test(subject, member);
            case Place.Kind.gone: return after(subject, Expr(bool_, subject.span, ExprKind(BoolLit(false))));
            case Place.Kind.alone: return after(subject, Expr(bool_, subject.span, ExprKind(BoolLit(true))));
            case Place.Kind.moved: return test(subject, place.index);
            case Place.Kind.inside:
                auto holder = holderIn(subject, place.index);
                if (holder.type == subject.type) return test(subject, place.inner);
                return Expr(bool_, subject.span, ExprKind(If(new Expr(test(subject, place.index).tupleof),
                    new Expr(test(holder, place.inner).tupleof),
                    new Expr(bool_, subject.span, ExprKind(BoolLit(false))))));
        }
    }

    private Expr payload(Type sum, Expr subject, size_t member, Type type)
    {
        Expr held(Expr of, size_t index, Type t) => Expr(t, of.span, ExprKind(Payload(new Expr(of.tupleof), index)));
        auto place = placeOf(sum, member);
        final switch (place.kind)
        {
            case Place.Kind.same: return held(subject, member, type);
            case Place.Kind.gone: return after(subject, unreachable(subject));
            case Place.Kind.alone: return subject;
            case Place.Kind.moved: return held(subject, place.index, type);
            case Place.Kind.inside: return held(holderIn(subject, place.index), place.inner, type);
        }
    }

    /// The sum that's the `index`th member of `subject`, a list of errors, or `subject` when it's that.
    private Expr holderIn(Expr subject, size_t index)
    {
        if (!types.isErrorList(subject.type)) return subject;
        return Expr(types.listed(subject.type)[index], subject.span, ExprKind(Payload(new Expr(subject.tupleof), index)));
    }

    /// What reading an error that never happens is, which nothing reaches.
    private Expr unreachable(Expr subject)
    {
        auto message = Expr(types.string_, subject.span, ExprKind(StringLit("Read an error that's `Never`")));
        return Expr(types.never, subject.span, ExprKind(IntrinsicCall(Intrinsic.panic, [message])));
    }

    /// `result`, once `subject` has run if running it does anything.
    private Expr after(Expr subject, Expr result)
    {
        if (isRead(subject)) return result;
        return Expr(result.type, subject.span, ExprKind(Block([Stmt(subject.span, StmtKind(Eval(subject)))], new Expr(result.tupleof))));
    }

    private static bool isRead(const Expr e)
    {
        return e.kind.match!(
            (const LocalRef _) => true,
            (const Field f) => isRead(*f.object),
            (const Payload p) => isRead(*p.subject),
            (const Capture c) => isRead(*c.closure),
            _ => false,
        );
    }
}
