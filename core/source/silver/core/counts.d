/// Puts the counting of array buffers into a lowered program, as `Dup` and `Drop` nodes both
/// backends run, so an element assignment can tell whether anything but its local holds the buffer.
///
/// A buffer's count is never less than the number of places holding a pointer into it: a local, an
/// element of a buffer, or a field of something on the heap. A count that is too high costs a copy
/// and one that is too low lets a write be seen through another value, so every `Dup` here is
/// needed and every `Drop` could be left out.
///
/// - A value is *owned* when its arrays' counts include it (a call's result, a new array, a `Dup`)
///   and *borrowed* when it only reads a place that keeps holding them (a local, a field or element
///   of one, a payload). It is *permanent* when its buffer is one a String can see (`bytes`'s
///   result and slices of it): such a buffer is never written in place, so nothing counts it.
/// - A param or capture is borrowed from the caller or the closure and never dropped. A `Let` owns
///   its value and is dropped where its scope ends and before a `Break`, `Continue` or `Return`
///   that leaves it, unless it only names part of a local that can't change (below).
/// - Whatever stores a value wants it owned, so a borrowed one is dupped there: a `Let`, an
///   assignment, an element or field of something built, a capture, a cell, a result.
/// - A borrowed value is only good while what it was read from isn't written. A mutable local can be
///   written between the read and the use by whatever is evaluated after it in the same node, so
///   the read is dupped when that can happen (`protect`).
module silver.core.counts;

import std.algorithm : any, canFind, map;
import std.array : array;
import std.sumtype : match;

import silver.ast : Span;
import silver.core.layout : ValueLayout;
import silver.core.nodes;
import silver.core.walk : rootOf, walk, writesAny;
import silver.sema : FunctionData, Type;

/// Adds to `program` the `Dup`s and `Drop`s that keep its array buffers' counts. It makes new
/// locals, so it runs before they're numbered.
void insertCounts(ref Program program)
{
    auto layout = new ValueLayout(program);
    foreach (ref func; program.functions)
    {
        auto counting = Counting(&program, layout);
        func.body = counting.result(func.body);
    }
}

private enum Held
{
    /// Nothing in it is counted, or it never arrives.
    flat,
    borrowed,
    owned,
    /// In a buffer that's shared for good, whose count nothing changes.
    permanent,
}

private struct Value
{
    Expr expr;
    Held held;
}

/// What a value is for when it's the last thing worked out before control leaves some scopes: it
/// has to be owned, and `drops` run once it has been worked out. With `tail`, it's what the
/// function returns, and a call there is left as the last thing the function does, with the drops
/// skipped: LLVM can only make a loop of a call nothing follows.
private struct Leave
{
    bool tail;
    Stmt[] drops;
}

/// How a node takes one of the operands it evaluates in order and uses together.
private enum Mode
{
    /// Read, and still its holder's afterwards.
    borrow,
    /// Stored, or taken over by the result.
    consume,
    /// What the result is a part of: the result is held as this is, owned or borrowed.
    pass,
    /// A mutable local passed to a mutable param, which stays a `LocalRef`.
    place,
}

/// One step into a value held by value: a record's field, or the payload of an option or error union.
private struct Step
{
    bool payload;
    size_t index;
}

private struct Scope
{
    Local[] owned;
    bool isLoop;
    size_t label;
}

private struct Counting
{
    Program* program;
    ValueLayout layout;
    Scope[] scopes;
    /// The locals that aren't mutable and name a permanent value.
    bool[const(Local)] permanent;
    /// The locals a `Move` took out of the ones dropped, which a list of drops made before the
    /// `Move` was reached still names.
    bool[const(Local)] taken;
    /// What each local that only names part of another names.
    Expr[const(Local)] partNamed;
    /// The parts a `Move` has taken out of a local that is still dropped, which its drop leaves out.
    Step[][][const(Local)] partly;

    /// A function's body, giving back an owned result.
    Expr result(Expr body)
    {
        auto leave = Leave(true, null);
        return visit(body, &leave).expr;
    }

    private bool holds(Type type)
    {
        return type != program.types.never && layout.holdsArrays(type);
    }

    private Held heldAs(Type type, Held held)
    {
        return holds(type) ? held : Held.flat;
    }

    private static Expr* boxed(Expr e)
    {
        auto box = new Expr;
        *box = e;
        return box;
    }

    private static Expr use(Local local, Span span)
    {
        return Expr(local.type, span, ExprKind(LocalRef(local)));
    }

    private static Expr dup(Expr e)
    {
        return Expr(e.type, e.span, ExprKind(Dup(boxed(e))));
    }

    private Expr own(Value value)
    {
        return value.held == Held.borrowed && holds(value.expr.type) ? dup(value.expr) : value.expr;
    }

    private static Stmt drop(Local local, Span span)
    {
        return Stmt(span, StmtKind(Drop(use(local, span))));
    }

    /// What dropping `local` takes: all of it, or what's left once parts have been taken out of it.
    private Stmt[] dropsOf(Local local, Span span)
    {
        auto parts = local in partly;
        return parts is null ? [drop(local, span)] : remaining(use(local, span), *parts);
    }

    /// The drops of `whole`, a place, without the parts at `gone`, each a path from it.
    private Stmt[] remaining(Expr whole, Step[][] gone)
    {
        if (gone.any!(path => path.length == 0) || !holds(whole.type)) return null;
        if (gone.length == 0) return [Stmt(whole.span, StmtKind(Drop(whole)))];
        auto types = program.types;
        auto type = whole.type;
        if (types.isOption(type) || types.isErrorUnion(type))
        {
            // A part was taken out of the member it is, so that is the one to look in.
            auto member = gone[0][0].index;
            auto held = types.isOption(type) ? types.optionInner(type) : member == 1 ? types.successOf(type) : types.errorOf(type);
            return remaining(Expr(held, whole.span, ExprKind(Payload(boxed(whole), member))), gone.map!(path => path[1 .. $]).array);
        }
        Stmt[] drops;
        foreach (i, field; layout.fieldTypes(type))
        {
            if (layout.isBoxedField(type, i)) continue;
            Step[][] inside;
            foreach (path; gone) if (path[0].index == i) inside ~= path[1 .. $];
            drops ~= remaining(Expr(field, whole.span, ExprKind(Field(boxed(whole), i))), inside);
        }
        return drops;
    }

    /// Whether `e` reads a part, held by value, of a local: `root`, and the `path` to the part from
    /// it. A local that names part of another is followed to what it names.
    private bool partOf(Expr e, out Local root, out Step[] path)
    {
        return e.kind.match!(
            (ref LocalRef use) {
                if (auto whole = use.local in partNamed) return partOf(*whole, root, path);
                root = use.local;
                return true;
            },
            (ref Field field) {
                if (layout.isBoxedField(field.object.type, field.index) || !partOf(*field.object, root, path)) return false;
                path ~= Step(false, field.index);
                return true;
            },
            (ref Payload payload) {
                auto type = payload.subject.type;
                if (!program.types.isOption(type) && !program.types.isErrorUnion(type)) return false;
                if (!partOf(*payload.subject, root, path)) return false;
                path ~= Step(true, payload.member);
                return true;
            },
            (ref Move move) => partOf(*move.place, root, path),
            (ref _) => false,
        );
    }

    /// Whether one of `paths` is `path`, holds it, or is inside it.
    private static bool overlaps(const Step[][] paths, const Step[] path)
    {
        import std.algorithm : min, startsWith;

        return paths.any!(other => other[0 .. min($, path.length)] == path[0 .. min($, other.length)]);
    }

    private bool isRegistered(const Local local)
    {
        return scopes.any!(scope_ => scope_.owned.canFind!(owned => owned is local));
    }

    /// `drops` without those of a local a `Move` has taken since they were listed.
    private Stmt[] stillOwed(Stmt[] drops)
    {
        Stmt[] owed;
        foreach (ref s; drops)
        {
            auto dropped = s.kind.match!((ref Drop d) => rootOf(d.value), (ref _) => cast(const(Local)) null);
            if (dropped is null || dropped !in taken) owed ~= s;
        }
        return owed;
    }

    private static Stmt let(Local local, Expr value)
    {
        return Stmt(value.span, StmtKind(Let(local, value)));
    }

    private static const(Local) localOf(const Expr e)
    {
        return e.kind.match!((const LocalRef use) => use.local, (_) => cast(const(Local)) null);
    }

    private static bool isLiteral(const Expr e)
    {
        return e.kind.match!(
            (const UnitLit _) => true,
            (const BoolLit _) => true,
            (const IntLit _) => true,
            (const FloatLit _) => true,
            (const StringLit _) => true,
            (_) => false,
        );
    }

    /// Whether `e` makes the buffer its value is in.
    private static bool isNew(const Expr e)
    {
        return e.kind.match!(
            (const ArrayLit _) => true,
            (const Prim prim) => prim.op == PrimOp.Concat,
            (_) => false,
        );
    }

    private static bool isCall(const Expr e)
    {
        return e.kind.match!((const Call _) => true, (const CallClosure _) => true, (_) => false);
    }

    private bool writes(const Expr e, const(Local)[] locals)
    {
        return writesAny(e, locals, (const Expr call, size_t i) => call.kind.match!(
            (const Call direct) => program.functions[direct.target].params[i].mutable,
            (const CallClosure through) => functionData(through.callee.type).isMutable(i),
            (_) => assert(0, "only a call has arguments"),
        ));
    }

    private FunctionData functionData(Type type)
    {
        return program.types[type].match!(
            (const FunctionData data) => data,
            (_) => assert(0, "only a function value can be called"),
        );
    }

    /// The mutable locals holding arrays that `e` names, which is every local a borrowed value of
    /// it could have been read from and that can be written.
    private const(Local)[] writable(const Expr e)
    {
        const(Local)[] found;
        walk(e, (const Expr inner) {
            auto local = localOf(inner);
            if (local !is null && local.mutable && layout.holdsArrays(local.type) && !found.canFind!(l => l is local))
            {
                found ~= local;
            }
        }, (const Stmt _) {});
        return found;
    }

    // Scopes

    private void register(Local local)
    {
        scopes[$ - 1].owned ~= local;
    }

    /// Takes `local` out of the locals dropped where their scope ends, since something else holds
    /// its value from here on. False when it wasn't one.
    private bool unregister(const Local local)
    {
        foreach_reverse (ref scope_; scopes)
        {
            foreach (i, owned; scope_.owned)
            {
                if (owned !is local) continue;
                scope_.owned = scope_.owned[0 .. i] ~ scope_.owned[i + 1 .. $];
                taken[local] = true;
                return true;
            }
        }
        return false;
    }

    /// The drops of every local in scope declared inside the loop `label`, or in the whole function
    /// without `inLoop`.
    private Stmt[] dropsLeaving(Span span, bool inLoop = false, size_t label = 0)
    {
        Stmt[] drops;
        foreach_reverse (ref scope_; scopes)
        {
            foreach_reverse (local; scope_.owned) drops ~= dropsOf(local, span);
            if (inLoop && scope_.isLoop && scope_.label == label) break;
        }
        return drops;
    }

    // Expressions

    /// `e` with its counting put in, and how its value is held. With `leave`, the value is owned
    /// and `leave`'s drops have run by the time it's used.
    private Value visit(Expr e, Leave* leave = null)
    {
        if (leave is null) return plain(e);
        return e.kind.match!(
            (ref If if_) => visitIf(e, if_, leave),
            (ref Block block) => visitBlock(e, block, leave),
            (ref _) => leaving(e, leave),
        );
    }

    /// `e`, anything but an `If` or a `Block`, as the last value before `leave`'s drops.
    private Value leaving(Expr e, Leave* leave)
    {
        if (e.type == program.types.never) return Value(plain(e).expr, Held.flat);
        auto held = heldAs(e.type, Held.owned);
        if (leave.tail && isCall(e)) return Value(plain(e, true).expr, held);

        auto value = plain(e);
        if (value.held == Held.permanent) held = Held.permanent;
        // What `e` took out of a local with a `Move` is no longer the local's to drop.
        auto drops = stillOwed(leave.drops);
        // A local dropped as soon as its value has been read hands the value on instead.
        if (auto local = localOf(value.expr))
        {
            foreach (i, ref s; drops)
            {
                auto dropped = s.kind.match!((ref Drop d) => localOf(d.value), (ref _) => cast(const(Local)) null);
                if (dropped !is local) continue;
                drops = drops[0 .. i] ~ drops[i + 1 .. $];
                return Value(after(drops, value.expr), held);
            }
        }
        auto owned = handingOn(own(value), drops);
        if (drops.length == 0) return Value(owned, held);
        if (isLiteral(owned)) return Value(after(drops, owned), held);
        if (e.type == program.types.unit)
        {
            return Value(Expr(e.type, e.span, ExprKind(Block(Stmt(e.span, StmtKind(Eval(owned))) ~ drops, null))), held);
        }
        auto kept = new Local("value", e.type);
        return Value(Expr(e.type, e.span, ExprKind(Block(let(kept, owned) ~ drops, boxed(use(kept, e.span))))), held);
    }

    /// `e`, the last value before `drops`, with each local it stores and `drops` then drops handing
    /// on what it holds instead: no `Dup` where it's stored, and its drop taken out of `drops`. Only
    /// where what's built stores it for certain, and only a local `e` names nowhere else, so
    /// nothing reads or writes it once it has been handed on. A part of a local that can't change
    /// is handed on the same way, and then the rest of the local is what's dropped.
    private Expr handingOn(Expr e, ref Stmt[] drops)
    {
        if (drops.length == 0) return e;
        Step[][][const(Local)] handed;
        Local[] partlyHanded;

        size_t named(const Local local)
        {
            size_t count;
            walk(e, (const Expr inner) {
                if (localOf(inner) is local) count++;
            }, (const Stmt s) {
                s.kind.match!(
                    (const Assign assign) {
                        if (assign.local is local) count++;
                    },
                    (const AssignElement assign) {
                        if (assign.local is local) count++;
                    },
                    (_) {},
                );
            });
            return count;
        }

        Expr stored(Expr part)
        {
            Expr node(K)(K kind) => Expr(part.type, part.span, ExprKind(kind));
            return part.kind.match!(
                (ref Dup dup) {
                    // A record that was only borrowed is owned field by field.
                    auto built = dup.value.kind.match!(
                        (ref Construct construct) => layout.isRecord(part.type),
                        (ref _) => false,
                    );
                    if (built)
                    {
                        return dup.value.kind.match!(
                            (ref Construct construct) {
                                Expr[] fields;
                                foreach (i, field; construct.fields)
                                {
                                    auto counted = holds(field.type) && !layout.isBoxedField(part.type, i);
                                    fields ~= counted ? stored(this.dup(field)) : field;
                                }
                                return node(Construct(fields));
                            },
                            (ref _) => assert(0),
                        );
                    }
                    if (auto local = localOf(*dup.value))
                    {
                        foreach (i, ref s; drops)
                        {
                            auto dropped = s.kind.match!((ref Drop d) => localOf(d.value), (ref _) => cast(const(Local)) null);
                            if (dropped !is local) continue;
                            if (named(local) != 1) break;
                            drops = drops[0 .. i] ~ drops[i + 1 .. $];
                            return *dup.value;
                        }
                    }
                    Local whole;
                    Step[] path;
                    if (!partOf(*dup.value, whole, path) || path.length == 0 || whole.mutable) return part;
                    if (auto before = whole in handed)
                    {
                        if (overlaps(*before, path)) return part;
                        *before ~= path;
                        return *dup.value;
                    }
                    if (whole in partly) return part;
                    foreach (i, ref s; drops)
                    {
                        auto dropped = s.kind.match!((ref Drop d) => localOf(d.value), (ref _) => cast(const(Local)) null);
                        if (dropped !is whole) continue;
                        drops = drops[0 .. i] ~ drops[i + 1 .. $];
                        handed[whole] = [path];
                        partlyHanded ~= whole;
                        return *dup.value;
                    }
                    return part;
                },
                (ref Construct construct) => node(Construct(construct.fields.map!(field => stored(field)).array)),
                (ref ArrayLit literal) => node(ArrayLit(literal.elements.map!(element => stored(element)).array)),
                (ref Inject inject) => inject.payload is null ? part : node(Inject(inject.member, boxed(stored(*inject.payload)))),
                (ref Update update) => node(Update(boxed(stored(*update.object)), update.index, boxed(stored(*update.value)))),
                (ref _) => part,
            );
        }

        auto result = stored(e);
        foreach (whole; partlyHanded) drops ~= remaining(use(whole, e.span), handed[whole]);
        return result;
    }

    /// `value`, worked out once `statements` have run.
    private static Expr after(Stmt[] statements, Expr value)
    {
        if (statements.length == 0) return value;
        return Expr(value.type, value.span, ExprKind(Block(statements, boxed(value))));
    }

    private Value visitIf(Expr e, ref If if_, Leave* leave)
    {
        auto condition = plain(*if_.condition).expr;
        auto whenTrue = visit(*if_.trueBody, leave);
        auto whenFalse = visit(*if_.falseBody, leave);
        auto held = Held.flat;
        if (holds(e.type))
        {
            bool arrives(ref Value arm) => arm.expr.type != program.types.never;
            auto arms = [&whenTrue, &whenFalse];
            if (arms.any!(arm => arrives(*arm) && arm.held == Held.owned))
            {
                foreach (arm; arms)
                {
                    if (arrives(*arm)) arm.expr = own(*arm);
                }
                held = Held.owned;
            }
            else held = arms.any!(arm => arrives(*arm) && arm.held == Held.borrowed) ? Held.borrowed
                : arms.any!(arm => arrives(*arm)) ? Held.permanent : Held.flat;
        }
        return Value(Expr(e.type, e.span, ExprKind(If(boxed(condition), boxed(whenTrue.expr), boxed(whenFalse.expr)))), held);
    }

    private Value visitBlock(Expr e, ref Block block, Leave* leave)
    {
        scopes ~= Scope();
        Stmt[] statements;
        foreach (ref statement; block.statements) statements ~= visitStmt(statement);
        Stmt[] mine;
        foreach_reverse (local; scopes[$ - 1].owned) mine ~= dropsOf(local, e.span);
        auto outer = leave is null ? null : stillOwed(leave.drops);

        Value value;
        if (block.result is null)
        {
            if (e.type != program.types.never) statements ~= mine ~ outer;
            value = Value(Expr(e.type, e.span, ExprKind(Block(statements, null))), Held.flat);
        }
        else if (leave is null && mine.length == 0)
        {
            auto last = plain(*block.result);
            value = Value(Expr(e.type, e.span, ExprKind(Block(statements, boxed(last.expr)))), last.held);
        }
        else
        {
            auto inner = Leave(leave !is null && leave.tail, mine ~ outer);
            auto last = visit(*block.result, &inner);
            value = Value(Expr(e.type, e.span, ExprKind(Block(statements, boxed(last.expr)))), last.held);
        }
        scopes.length--;
        return value;
    }

    /// The operands of one node, which evaluates them in order and then uses them together. A
    /// borrowed one that something evaluated after it could write is dupped; `passed` are the
    /// mutable locals the node itself passes on to be written.
    private void protect(ref Value[] values, const(Local)[] passed = null)
    {
        foreach (i, ref value; values)
        {
            if (value.held != Held.borrowed) continue;
            auto named = writable(value.expr);
            if (named.length == 0) continue;
            if (named.any!(l => passed.canFind!(p => p is l)) || values[i + 1 .. $].any!(later => writes(later.expr, named)))
            {
                value = Value(dup(value.expr), Held.owned);
            }
        }
    }

    /// The node `make` builds from `args`, which it evaluates in order and uses together, taking
    /// each as its `Mode` says. An owned operand that's only read is dropped once the node is done
    /// with it, unless the node is the call a function ends with (`tailCall`).
    private Value together(Expr e, Expr[] args, const Mode[] modes, Expr delegate(Expr[]) make, bool tailCall = false,
        Held delegate(Value[]) heldOf = null)
    {
        auto values = new Value[args.length];
        const(Local)[] passed;
        foreach (i, ref arg; args)
        {
            final switch (modes[i])
            {
                case Mode.place:
                    values[i] = Value(arg, Held.flat);
                    if (auto local = localOf(arg)) passed ~= local;
                    break;
                case Mode.borrow, Mode.pass:
                    values[i] = plain(arg);
                    break;
                case Mode.consume:
                    auto value = plain(arg);
                    values[i] = Value(own(value), value.held == Held.permanent ? Held.permanent : Held.flat);
                    break;
            }
        }
        protect(values, passed);

        auto held = heldAs(e.type, heldOf is null ? Held.owned : heldOf(values));
        // A buffer just made has no other holder, so nothing is gained by dropping it.
        bool temporary(size_t i) => modes[i] == Mode.borrow && values[i].held == Held.owned && holds(values[i].expr.type)
            && !isNew(values[i].expr);
        ptrdiff_t last = -1;
        if (!tailCall && e.type != program.types.never)
        {
            foreach (i; 0 .. args.length) if (temporary(i)) last = i;
        }
        if (last < 0) return Value(make(values.map!(v => v.expr).array), held);

        // Everything up to the last one dropped is evaluated first, in order, so the drops can follow
        // the node. What nothing evaluated after it can change stays where it is.
        bool settled(size_t i)
        {
            if (isLiteral(values[i].expr)) return true;
            auto local = localOf(values[i].expr);
            if (local is null) return false;
            if (!local.mutable) return true;
            return !passed.canFind!(p => p is local) && !values[i + 1 .. $].any!(later => writes(later.expr, [local]));
        }

        Stmt[] statements;
        Stmt[] drops;
        foreach (i; 0 .. last + 1)
        {
            if (modes[i] == Mode.place || settled(i)) continue;
            auto kept = new Local("kept", values[i].expr.type);
            statements ~= let(kept, values[i].expr);
            if (temporary(i)) drops ~= drop(kept, e.span);
            values[i].expr = use(kept, values[i].expr.span);
        }
        auto node = make(values.map!(v => v.expr).array);
        if (e.type == program.types.unit)
        {
            statements ~= Stmt(e.span, StmtKind(Eval(node)));
            return Value(Expr(e.type, e.span, ExprKind(Block(statements ~ drops, null))), held);
        }
        auto value = new Local("value", e.type);
        statements ~= let(value, node);
        return Value(Expr(e.type, e.span, ExprKind(Block(statements ~ drops, boxed(use(value, e.span))))), held);
    }

    private Value reading(Expr e, Expr[] args, Expr delegate(Expr[]) make, bool tailCall = false)
    {
        import std.range : repeat;

        return together(e, args, Mode.borrow.repeat(args.length).array, make, tailCall);
    }

    private Expr[] ownAll(Expr[] exprs)
    {
        Expr[] owned;
        foreach (ref expr; exprs) owned ~= own(plain(expr));
        return owned;
    }

    /// `e` where nothing is left after it. `tailCall` says it's the call a function ends with.
    private Value plain(Expr e, bool tailCall = false)
    {
        Expr node(K)(K kind) => Expr(e.type, e.span, ExprKind(kind));
        Value flat(K)(K kind) => Value(node(kind), Held.flat);

        auto value = e.kind.match!(
            (ref UnitLit _) => Value(e, Held.flat),
            (ref BoolLit _) => Value(e, Held.flat),
            (ref IntLit _) => Value(e, Held.flat),
            (ref FloatLit _) => Value(e, Held.flat),
            (ref StringLit _) => Value(e, Held.flat),
            (ref LocalRef use) => Value(e, use.local in permanent ? Held.permanent : Held.borrowed),
            (ref Call call) {
                auto target = call.target;
                auto modes = program.functions[target].params.map!(p => p.mutable ? Mode.place : Mode.borrow).array;
                return together(e, call.args, modes, args => node(Call(target, args)), tailCall);
            },
            (ref CallClosure call) {
                auto signature = functionData(call.callee.type);
                auto modes = [Mode.borrow];
                foreach (i; 0 .. call.args.length) modes ~= signature.isMutable(i) ? Mode.place : Mode.borrow;
                return together(e, *call.callee ~ call.args, modes, args => node(CallClosure(boxed(args[0]), args[1 .. $])),
                    tailCall);
            },
            (ref MakeClosure closure) => flat(MakeClosure(closure.target, ownAll(closure.captures))),
            (ref ForeignCall call) {
                auto native = call.native;
                return reading(e, call.args, args => node(ForeignCall(native, args)));
            },
            (ref IntrinsicCall call) {
                import silver.sema : Intrinsic;

                auto intrinsic = call.intrinsic;
                // A String's buffer is shared for good, and so is one a String is made to see.
                if (intrinsic == Intrinsic.bytes)
                {
                    return Value(node(IntrinsicCall(intrinsic, [plain(call.args[0]).expr])), Held.permanent);
                }
                if (intrinsic == Intrinsic.uncheckedString)
                {
                    auto viewed = plain(call.args[0]);
                    auto arg = viewed.held == Held.permanent || !holds(viewed.expr.type) ? viewed.expr
                        : Expr(viewed.expr.type, viewed.expr.span, ExprKind(Share(boxed(viewed.expr))));
                    return flat(IntrinsicCall(intrinsic, [arg]));
                }
                return reading(e, call.args, args => node(IntrinsicCall(intrinsic, args)));
            },
            (ref Prim prim) {
                auto op = prim.op;
                if (op != PrimOp.Append) return reading(e, prim.args, args => node(Prim(op, args)));
                // The result takes over what the left side holds. A literal's elements go straight
                // into the buffer.
                auto literal = prim.args[1].kind.match!((ref ArrayLit _) => true, (ref _) => false);
                return together(e, prim.args, [Mode.consume, literal ? Mode.consume : Mode.borrow], args => node(Prim(op, args)));
            },
            (ref Convert convert) => flat(Convert(boxed(plain(*convert.value).expr))),
            (ref If if_) => visitIf(e, if_, null),
            (ref Block block) => visitBlock(e, block, null),
            (ref Loop loop) {
                scopes ~= Scope(null, true, loop.label);
                auto body = plain(*loop.body).expr;
                scopes.length--;
                return flat(Loop(boxed(body), loop.label));
            },
            (ref Break jump) => Value(after(dropsLeaving(e.span, true, jump.label), e), Held.flat),
            (ref Continue jump) => Value(after(dropsLeaving(e.span, true, jump.label), e), Held.flat),
            (ref Return return_) {
                auto leave = Leave(true, dropsLeaving(e.span));
                return flat(Return(boxed(visit(*return_.value, &leave).expr)));
            },
            (ref Construct construct) => construction(e, construct),
            (ref Field field) {
                auto index = field.index;
                if (!holds(e.type)) return reading(e, [*field.object], args => node(Field(boxed(args[0]), index)));
                auto object = plain(*field.object);
                // What a box holds stays held by it, so reading it borrows whatever the record is.
                auto held = layout.isBoxedField(field.object.type, index) || object.held == Held.flat ? Held.borrowed : object.held;
                return Value(node(Field(boxed(object.expr), index)), held);
            },
            (ref Update update) => updating(e, update),
            (ref Inject inject) {
                if (inject.payload is null) return Value(e, Held.flat);
                return Value(node(Inject(inject.member, boxed(own(plain(*inject.payload))))), Held.owned);
            },
            (ref IsMember test) {
                auto member = test.member;
                return reading(e, [*test.subject], args => node(IsMember(boxed(args[0]), member)));
            },
            (ref Payload payload) {
                auto member = payload.member;
                if (!holds(e.type)) return reading(e, [*payload.subject], args => node(Payload(boxed(args[0]), member)));
                auto subject = plain(*payload.subject);
                // A sum's payload is on the heap, which keeps holding it.
                auto type = payload.subject.type;
                auto inline = program.types.isOption(type) || program.types.isErrorUnion(type);
                auto held = inline && subject.held != Held.flat ? subject.held : Held.borrowed;
                return Value(node(Payload(boxed(subject.expr), member)), held);
            },
            (ref ArrayLit literal) => Value(node(ArrayLit(ownAll(literal.elements))), Held.owned),
            (ref Index index) {
                Expr make(Expr[] args) => node(Index(boxed(args[0]), boxed(args[1])));
                if (!holds(e.type)) return reading(e, [*index.array, *index.index], &make);
                // An element stays in its buffer, which an owned array keeps held by never being dropped.
                auto values = [plain(*index.array), plain(*index.index)];
                protect(values);
                return Value(make([values[0].expr, values[1].expr]), Held.borrowed);
            },
            (ref Slice slice) {
                Expr make(Expr[] args) => node(Slice(boxed(args[0]), boxed(args[1]), boxed(args[2])));
                auto args = [*slice.array, *slice.start, *slice.end];
                // A slice is in its array's buffer, and held as the array is: one that's stored is
                // dupped there, as anything borrowed is.
                if (holds(e.type)) return together(e, args, [Mode.pass, Mode.borrow, Mode.borrow], &make, false, values => values[0].held);
                return reading(e, args, &make);
            },
            (ref Length length) => reading(e, [*length.array], args => node(Length(boxed(args[0])))),
            (ref Cell cell) {
                auto args = cell.args.dup;
                final switch (cell.op)
                {
                    case CellOp.New:
                        args[0] = own(plain(args[0]));
                        return flat(Cell(cell.op, args));
                    case CellOp.Get:
                        args[0] = plain(args[0]).expr;
                        // Dupped at once: the cell can be given something else while the value is in use.
                        auto read = node(Cell(cell.op, args));
                        return holds(e.type) ? Value(dup(read), Held.owned) : Value(read, Held.flat);
                    case CellOp.Take:
                        args[0] = plain(args[0]).expr;
                        return Value(node(Cell(cell.op, args)), Held.owned);
                    case CellOp.Set, CellOp.Fill:
                        args[0] = plain(args[0]).expr;
                        args[1] = own(plain(args[1]));
                        return flat(Cell(cell.op, args));
                }
            },
            (ref Capture capture) => Value(node(Capture(boxed(plain(*capture.closure).expr), capture.target, capture.index)),
                Held.borrowed),
            (ref TestFailure failure) => flat(TestFailure(boxed(plain(*failure.message).expr), failure.ends)),
            (ref Dup dup) => Value(node(Dup(boxed(plain(*dup.value).expr))), Held.owned),
            (ref Share share) => Value(node(Share(boxed(plain(*share.value).expr))), Held.permanent),
            (ref Move move) {
                auto local = localOf(*move.place);
                if (local is null)
                {
                    // A part taken out of a local is left out of what dropping the local takes, until
                    // the local is assigned, which puts it back.
                    Local whole;
                    Step[] path;
                    if (partOf(*move.place, whole, path) && path.length > 0 && isRegistered(whole)) partly[whole] ~= path;
                    return Value(e, Held.owned);
                }
                // A local that owns nothing is only read.
                return unregister(local) ? Value(e, Held.owned) : Value(*move.place, Held.borrowed);
            },
        );
        value.held = heldAs(value.expr.type, value.held);
        return value;
    }

    /// A record is borrowed while every array it holds by value is, so that building one only to
    /// take it apart costs nothing. What goes in a box is stored, and so owned.
    private Value construction(Expr e, ref Construct construct)
    {
        auto values = new Value[construct.fields.length];
        auto types = layout.isRecord(e.type) ? layout.fieldTypes(e.type) : null;
        bool boxedAt(size_t i) => types.length > 0 && layout.isBoxedField(e.type, i);
        foreach (i, ref field; construct.fields)
        {
            values[i] = plain(field);
            if (boxedAt(i)) values[i] = Value(own(values[i]), Held.flat);
        }
        protect(values);
        auto held = Held.flat;
        if (values.any!(v => v.held == Held.owned))
        {
            foreach (ref value; values) value = Value(own(value), Held.owned);
            held = Held.owned;
        }
        else if (values.any!(v => v.held == Held.borrowed)) held = Held.borrowed;
        else if (values.any!(v => v.held == Held.permanent)) held = Held.permanent;
        return Value(Expr(e.type, e.span, ExprKind(Construct(values.map!(v => v.expr).array))), held);
    }

    private Value updating(Expr e, ref Update update)
    {
        auto values = [plain(*update.object), plain(*update.value)];
        if (layout.isBoxedField(e.type, update.index)) values[1] = Value(own(values[1]), Held.flat);
        protect(values);
        auto held = Held.flat;
        if (values.any!(v => v.held == Held.owned))
        {
            // The field replaced is dupped with the rest and never dropped, which costs a copy at most.
            foreach (ref value; values) value = Value(own(value), Held.owned);
            held = Held.owned;
        }
        else if (values.any!(v => v.held == Held.borrowed)) held = Held.borrowed;
        else if (values.any!(v => v.held == Held.permanent)) held = Held.permanent;
        return Value(Expr(e.type, e.span, ExprKind(Update(boxed(values[0].expr), update.index, boxed(values[1].expr)))), held);
    }

    // Statements

    private Stmt[] visitStmt(ref Stmt s)
    {
        return s.kind.match!(
            (ref Let let) {
                auto value = plain(let.value);
                if (!holds(let.local.type) || let.value.type == program.types.never) return [Stmt(s.span, StmtKind(Let(let.local, value.expr)))];
                // A name for part of a local that can't change holds nothing of its own: the local
                // outlives it and nothing writes it meanwhile.
                if (!let.local.mutable && value.held == Held.borrowed && isPartOfConstant(let.value))
                {
                    partNamed[let.local] = let.value;
                    return [Stmt(s.span, StmtKind(Let(let.local, value.expr)))];
                }
                if (!let.local.mutable && value.held == Held.permanent)
                {
                    permanent[let.local] = true;
                    return [Stmt(s.span, StmtKind(Let(let.local, value.expr)))];
                }
                auto owned = Stmt(s.span, StmtKind(Let(let.local, own(value))));
                register(let.local);
                return [owned];
            },
            (ref Assign assign) => assigning(s, assign),
            (ref AssignElement assign) {
                auto index = plain(assign.index).expr;
                return [Stmt(s.span, StmtKind(AssignElement(assign.local, index, own(plain(assign.value)))))];
            },
            (ref Eval eval) {
                auto value = plain(eval.expr);
                if (value.held != Held.owned || isNew(value.expr)) return [Stmt(s.span, StmtKind(Eval(value.expr)))];
                auto unused = new Local("unused", value.expr.type);
                return [let(unused, value.expr), drop(unused, s.span)];
            },
            (ref Drop drop) => [Stmt(s.span, StmtKind(Drop(plain(drop.value).expr)))],
        );
    }

    /// Whether `e` reads a local that isn't mutable, or a field, payload, element or slice of one.
    private static bool isPartOfConstant(const Expr e)
    {
        return e.kind.match!(
            (const LocalRef use) => !use.local.mutable,
            (const Field field) => isPartOfConstant(*field.object),
            (const Payload payload) => isPartOfConstant(*payload.subject),
            (const Index index) => isPartOfConstant(*index.array),
            (const Slice slice) => isPartOfConstant(*slice.array),
            (_) => false,
        );
    }

    private Stmt[] assigning(ref Stmt s, ref Assign assign)
    {
        auto local = assign.local;
        Stmt[] plainly() => [Stmt(s.span, StmtKind(Assign(local, plain(assign.value).expr)))];
        if (!holds(local.type) || assign.value.type == program.types.never) return plainly();
        // Whatever was taken out of the local is back once it's assigned: lowering takes a part out
        // only to put it back, or from a local it never assigns.
        auto before = dropsOf(local, s.span);
        scope (exit) partly.remove(local);

        // `xs ~= ys`, where lowering took the left side out of the local: the result is what the
        // local held, extended, so nothing is dupped or dropped.
        auto appendsItself = assign.value.kind.match!(
            (ref Prim prim) => prim.op == PrimOp.Append && prim.args[0].kind.match!(
                (ref Move move) => localOf(*move.place) is local,
                (ref _) => false),
            (ref _) => false,
        );
        if (appendsItself)
        {
            auto appended = assign.value.kind.match!(
                (ref Prim prim) {
                    auto literal = prim.args[1].kind.match!((ref ArrayLit _) => true, (ref _) => false);
                    auto rhs = plain(prim.args[1]);
                    return Expr(assign.value.type, assign.value.span,
                        ExprKind(Prim(PrimOp.Append, [prim.args[0], literal ? own(rhs) : rhs.expr])));
                },
                (ref _) => assert(0),
            );
            return [Stmt(s.span, StmtKind(Assign(local, appended)))];
        }

        // The local with fields replaced keeps everything else it holds, so only what goes in is
        // owned. Whether what was there is dropped is lowering's to say, with a `Drop` before this.
        if (isSelfUpdate(assign.value, local, null))
        {
            return [Stmt(s.span, StmtKind(Assign(local, selfUpdate(assign.value, local, null))))];
        }
        auto wrapped = assign.value.kind.match!(
            (ref Block block) => block.result !is null && isSelfUpdate(*block.result, local, null),
            (ref _) => false,
        );
        if (wrapped)
        {
            return assign.value.kind.match!(
                (ref Block block) {
                    Stmt[] statements;
                    foreach (ref statement; block.statements) statements ~= visitStmt(statement);
                    return statements ~ Stmt(s.span, StmtKind(Assign(local, selfUpdate(*block.result, local, null))));
                },
                (ref _) => assert(0),
            );
        }

        // The new value is worked out first, since it can read the local.
        auto next = new Local("next", local.type);
        return let(next, own(plain(assign.value))) ~ before ~ Stmt(s.span, StmtKind(Assign(local, use(next, s.span))));
    }

    /// Whether `e` reads `local`, or its field at `path`.
    private static bool readsPath(const Expr e, const Local local, const size_t[] path)
    {
        return e.kind.match!(
            (const LocalRef use) => path.length == 0 && use.local is local,
            (const Field field) => path.length > 0 && field.index == path[$ - 1] && readsPath(*field.object, local, path[0 .. $ - 1]),
            (_) => false,
        );
    }

    /// Whether `e` is what `local` holds at `path` with fields replaced.
    private static bool isSelfUpdate(const Expr e, const Local local, const size_t[] path)
    {
        return e.kind.match!(
            (const Update update) => readsPath(*update.object, local, path) || isSelfUpdate(*update.object, local, path),
            (_) => false,
        );
    }

    private Expr selfUpdate(Expr e, const Local local, const size_t[] path)
    {
        return e.kind.match!(
            (ref Update update) {
                auto object = readsPath(*update.object, local, path) ? *update.object : selfUpdate(*update.object, local, path);
                auto inside = path ~ update.index;
                // A box is made anew, so what goes in it is built whole.
                auto value = !layout.isBoxedField(e.type, update.index) && isSelfUpdate(*update.value, local, inside)
                    ? selfUpdate(*update.value, local, inside) : own(plain(*update.value));
                return Expr(e.type, e.span, ExprKind(Update(boxed(object), update.index, boxed(value))));
            },
            (ref _) => assert(0, "only a record with a field replaced is a self-update"),
        );
    }
}

version (unittest)
{
    import fluent.asserts;
    import silver.core.lower : loweredFunction;
    import silver.core.print : print;

    /// The function `name` of `source` as Core, without what it calls.
    private string counted(string source, string name)
    {
        import std.string : indexOf;

        auto text = print(loweredFunction(source, name).program);
        auto end = text.indexOf("\n\ndef ");
        return end < 0 ? text : text[0 .. end];
    }
}

@("a local owns what it's given and is dropped where its scope ends, unless it names part of a local that can't change")
unittest
{
    counted(`
def f(xs: [Int], mutable ys: [Int], n: Int): [Int] {
    mutable val a = xs
    val b = xs
    val c = ys
    val d = b[1..n]
    a[0] = length(c) + length(d)
    a
}
`, "f").should.equal(
`def f(xs: [Int], mutable ys: [Int], n: Int): [Int] {
    let mutable a: [Int] = dup(xs)
    let b: [Int] = xs
    let c: [Int] = dup(ys)
    let d: [Int] = b[1..n]
    a[0] = Add(length(c), length(d))
    {
        drop(c)
        a
    }
}`);
}

@("break, continue and return drop the locals of the scopes they leave")
unittest
{
    counted(`
def f(rows: [[Int]]): Int {
    for row in rows {
        mutable val mine = row
        if mine[0] == 0 {
            continue
        }
        if mine[0] > 9 {
            return mine[0]
        }
        mine[0] = 1
    }
    0
}
`, "f").should.equal(
`def f(rows: [[Int]]): Int {
    {
        let array: [[Int]] = rows
        let count: Int = length(array)
        let mutable next: Int = 0
        loop {
            if (Not(Less(next, count))) break else ()
            let row: [Int] = array[next]
            next = Add(next, 1)
            let mutable mine: [Int] = dup(row)
            if (Equal(mine[0], 0)) {
                {
                    drop(mine)
                    continue
                }
            } else ()
            if (Greater(mine[0], 9)) {
                return {
                    let value: Int = mine[0]
                    drop(mine)
                    value
                }
            } else ()
            mine[0] = 1
            drop(mine)
        }
    }
    0
}`);
}

@("what's stored in a record, a box, a payload or a cell is owned, a cell's contents are dupped as they're read, and a local that's stored last hands on what it holds")
unittest
{
    counted(`
import std.ref
type Game(board: [Int], score: Int)
type Node(items: [Int], next: Node?)
type Shape = Dots(points: [Int]) | Line(from: Int, to: Int)
def f(xs: [Int], node: Node, cell: Ref<[Int]>): (Game, Node, Shape, [Int]) {
    val made = [1] ~ xs
    val once = [2] ~ xs
    cell.set(xs)
    (Game(made, 0), Node(once, node.next), Dots(made), cell.get())
}
`, "f").should.equal(
`def f(xs: [Int], node: Node, cell: Ref<[Int]>): (Game, Node, Shape, [Int]) {
    let made: [Int] = Concat([1], xs)
    let once: [Int] = Concat([2], xs)
    cell.Set(cell, dup(xs))
    {
        let value: (Game, Node, Shape, [Int]) = (Game, Node, Shape, [Int])(Game(dup(made), 0), Node(once, dup(node.1)), Shape#0(Dots(dup(made))), dup(cell.Get(cell)))
        drop(made)
        value
    }
}`);
}

@("an operand read from a mutable local is dupped when what's evaluated after it can write the local, and an owned operand is dropped after the node that read it")
unittest
{
    counted(`
def first(xs: [Int], _: Int): Int => xs[0]
def second(xs: [Int], mutable ys: [Int]): Int => xs[0]
def same(xs: [Int]): [Int] => xs
def f(mutable xs: [Int], ys: [Int]): Int {
    val a = length(same(ys))
    val b = first(xs, { xs[0] = 5; 0 })
    val c = second(xs, mutable xs)
    val d = xs[{ xs[0] = 6; 0 }]
    a + b + c + d + first(xs, 0) + length(xs[1..3] ~ ys)
}
`, "f").should.equal(
`def f(mutable xs: [Int], ys: [Int]): Int {
    let a: Int = {
        let kept: [Int] = same(ys)
        let value: Int = length(kept)
        drop(kept)
        value
    }
    let b: Int = {
        let kept.1: [Int] = dup(xs)
        let value.1: Int = first(kept.1, {
            xs[0] = 5
            0
        })
        drop(kept.1)
        value.1
    }
    let c: Int = {
        let kept.2: [Int] = dup(xs)
        let value.2: Int = second(kept.2, xs)
        drop(kept.2)
        value.2
    }
    let d: Int = {
        let kept.3: [Int] = dup(xs)
        let value.3: Int = kept.3[{
            xs[0] = 6
            0
        }]
        drop(kept.3)
        value.3
    }
    Add(Add(Add(Add(Add(a, b), c), d), first(xs, 0)), length(Concat(xs[1..3], ys)))
}`);
}

@("assigning a local drops what it held once the new value is worked out, and ~= takes it out instead unless the right side can write it")
unittest
{
    counted(`
type Game(board: [Int], score: Int)
def f(mutable xs: [Int], mutable game: Game, ys: [Int]): Unit {
    xs = ys
    xs ~= ys
    xs ~= { xs = ys; [1] }
    game.board = ys
    game.board ~= [2]
    game.score = 3
}
`, "f").should.equal(
`def f(mutable xs: [Int], mutable game: Game, ys: [Int]): Unit {
    let next: [Int] = dup(ys)
    drop(xs)
    xs = next
    xs = Append(move(xs), ys)
    let next.1: [Int] = {
        let kept: [Int] = dup(xs)
        let kept.1: [Int] = {
            let next.2: [Int] = dup(ys)
            drop(xs)
            xs = next.2
            [1]
        }
        let value: [Int] = Append(kept, kept.1)
        drop(kept.1)
        value
    }
    drop(xs)
    xs = next.1
    let value.1: [Int] = ys
    drop(game.0)
    game = game with .0 = dup(value.1)
    let value.2: [Int] = Append(move(game.0), [2])
    game = game with .0 = move(value.2)
    let value.3: Int = 3
    game = game with .1 = value.3
}`);
}

@("an element on the way to a place is taken out, written and put back, and a compound assignment reads it where it is unless its value can write the place")
unittest
{
    counted(`
type Game(board: [Int], score: Int)
def f(mutable game: Game, mutable grid: [[Int]], i: Int): Unit {
    game.board[i] = 1
    grid[i][0] += 2
    grid[i][0] += { grid[i] = [3]; 4 }
}
`, "f").should.equal(
`def f(mutable game: Game, mutable grid: [[Int]], i: Int): Unit {
    let index: Int = i
    let value: Int = 1
    let mutable elements: [Int] = move(game.0)
    elements[index] = value
    game = game with .0 = move(elements)
    let index.1: Int = i
    let index.2: Int = 0
    let value.1: Int = Add(grid[index.1][index.2], 2)
    let mutable element: [Int] = move(grid[index.1])
    element[index.2] = value.1
    grid[index.1] = move(element)
    let index.3: Int = i
    let index.4: Int = 0
    let held: [Int] = dup(grid[index.3])
    let value.2: Int = Add(grid[index.3][index.4], {
        grid[i] = [3]
        4
    })
    let mutable element.1: [Int] = move(held)
    element.1[index.4] = value.2
    grid[index.3] = move(element.1)
}`);
}

@("a function's last call stays its last, with the drops after it left out, and a String's bytes are never counted")
unittest
{
    counted(`
def f(xs: [Int], n: Int): [Int] {
    val more = xs ~ [n]
    if n == 0 => more else f(more, n - 1)
}
`, "f").should.equal(
`def f(xs: [Int], n: Int): [Int] {
    let more: [Int] = Concat(xs, [n])
    if (Equal(n, 0)) more else f(more, Subtract(n, 1))
}`);

    counted(`
import std.string
def text(data: [UInt8]): String => decode(data) ?? ""
def f(s: String, raw: [UInt8]): String {
    val data = bytes(s)
    val rest = data[1..3]
    mutable val mine = rest
    mine[0] = 65
    if length(rest) == 0 => text(raw) else text(mine)
}
`, "f").should.equal(
`def f(s: String, raw: [UInt8]): String {
    let data: [UInt8] = intrinsic bytes(s)
    let rest: [UInt8] = data[1..3]
    let mutable mine: [UInt8] = rest
    mine[0] = 65
    if (Equal(length(rest), 0)) text(raw) else text(mine)
}`);
}
