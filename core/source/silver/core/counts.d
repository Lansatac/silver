/// Puts the counting of the buffers behind Strings and arrays into a lowered program, as `Dup` and
/// `Drop` nodes both backends run, so an element assignment can tell whether anything but its local
/// holds the buffer.
///
/// A buffer's count is never less than the number of places holding a pointer into it: a local, an
/// element of a buffer, or a field of something on the heap. A count that is too high costs a copy
/// and one that is too low lets a write be seen through another value, so every `Dup` here is
/// needed and every `Drop` could be left out.
///
/// - A value is *owned* when its buffers' counts include it (a call's result, a new array, a `Dup`)
///   and *borrowed* when it only reads a place that keeps holding them (a local, a field or element
///   of one, a payload). It is *uncounted* when it's in no buffer, as a String literal is: a `Dup`
///   or `Drop` of one does nothing, so none is put in.
/// - A String and the `[UInt8]` that `bytes` or `uncheckedString` makes of it, or it of, are one
///   slice of one buffer, so the one is held as the other is, and its bytes are written in place
///   only once nothing else holds either.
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
import silver.core.walk : isPathOf, rootOf, walk, writesAny;
import silver.sema : FunctionData, Intrinsic, Type;

/// Adds to `program` the `Dup`s and `Drop`s that keep its buffers' counts. It makes new
/// locals, so it runs before they're numbered.
void insertCounts(ref Program program)
{
    auto layout = new ValueLayout(program);
    foreach (ref func; program.functions)
    {
        auto counting = Counting(&program, layout);
        foreach (param; func.params) if (param.mutable) counting.places[param] = true;
        walk(func.body, (const Expr _) {}, (const Stmt s) {
            s.kind.match!((const Assign assign) { counting.assigned[assign.local] = true; }, (_) {});
        });
        func.body = counting.result(func.body);
    }
}

private enum Held
{
    /// Nothing in it is counted, or it never arrives.
    flat,
    borrowed,
    owned,
    /// In no buffer, so its count is one nothing changes.
    uncounted,
}

private struct Value
{
    Expr expr;
    Held held;
    /// The locals of the `binding` blocks in a condition that are still held when it's true, outermost
    /// first, which the `If`'s true branch drops.
    Local[] bound;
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
    /// The locals that aren't mutable and name an uncounted value.
    bool[const(Local)] uncounted;
    /// The locals a `Move` took out of the ones dropped, which a list of drops made before the
    /// `Move` was reached still names.
    bool[const(Local)] taken;
    /// What each local that only names part of another names.
    Expr[const(Local)] partNamed;
    /// The parts a `Move` has taken out of a local that is still dropped, which its drop leaves out.
    Step[][][const(Local)] partly;
    /// The mutable params, which the caller owns but whose old value an assignment drops.
    bool[const(Local)] places;
    /// The locals the function assigns.
    bool[const(Local)] assigned;

    /// A function's body, giving back an owned result.
    Expr result(Expr body)
    {
        auto leave = Leave(true, null);
        return visit(body, &leave).expr;
    }

    private bool holds(Type type)
    {
        return type != program.types.never && layout.holdsCounted(type);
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

    /// Takes the drop of all of `local` out of `drops`, and says whether there was one. A drop of
    /// a part of it, as `remaining` makes, isn't one.
    private static bool takeDrop(ref Stmt[] drops, const Local local)
    {
        foreach (i, ref s; drops)
        {
            if (s.kind.match!((ref Drop d) => localOf(d.value), (ref _) => cast(const(Local)) null) !is local) continue;
            drops = drops[0 .. i] ~ drops[i + 1 .. $];
            return true;
        }
        return false;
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

    /// The mutable locals holding counted buffers that `e` names, which is every local a borrowed value of
    /// it could have been read from and that can be written.
    private const(Local)[] writable(const Expr e)
    {
        const(Local)[] found;
        walk(e, (const Expr inner) {
            auto local = localOf(inner);
            if (local !is null && local.mutable && layout.holdsCounted(local.type) && !found.canFind!(l => l is local))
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
        if (value.held == Held.uncounted) held = Held.uncounted;
        // What `e` took out of a local with a `Move` is no longer the local's to drop.
        auto drops = stillOwed(leave.drops);
        // A local dropped as soon as its value has been read hands the value on instead.
        if (auto local = localOf(value.expr))
        {
            if (takeDrop(drops, local)) return Value(after(drops, value.expr), held);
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
                        if (named(local) == 1 && takeDrop(drops, local)) return *dup.value;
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
                    if (whole in partly || !takeDrop(drops, whole)) return part;
                    handed[whole] = [path];
                    partlyHanded ~= whole;
                    return *dup.value;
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
        auto condition = plain(*if_.condition);
        auto whenTrue = condition.bound.length == 0 ? visit(*if_.trueBody, leave)
            : visitBound(*if_.trueBody, condition.bound, leave);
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
                : arms.any!(arm => arrives(*arm)) ? Held.uncounted : Held.flat;
        }
        // Inside a condition, the true branch can be a `binding` block, whose locals this `If` passes on.
        return Value(Expr(e.type, e.span, ExprKind(If(boxed(condition.expr), boxed(whenTrue.expr), boxed(whenFalse.expr)))),
            held, whenTrue.bound);
    }

    /// `body`, the true branch of an `If` whose condition's `binding` blocks let `bound`, which are
    /// dropped once it's done, as a block's own locals are.
    private Value visitBound(Expr body, Local[] bound, Leave* leave)
    {
        scopes ~= Scope(bound);
        Stmt[] mine;
        foreach_reverse (local; bound) mine ~= dropsOf(local, body.span);
        auto inner = Leave(leave !is null && leave.tail, stillOwed(mine) ~ (leave is null ? null : stillOwed(leave.drops)));
        auto value = visit(body, &inner);
        scopes.length--;
        return value;
    }

    /// A `binding` block, which drops its locals only when its value is false: when it's true, the
    /// `If` it's in the condition of has them, given back as `bound`, in its true branch.
    private Value visitBinding(Expr e, ref Block block)
    {
        scopes ~= Scope();
        Stmt[] statements;
        foreach (ref statement; block.statements) statements ~= visitStmt(statement);
        auto inner = plain(*block.result);
        auto result = inner.expr;
        Stmt[] mine;
        foreach_reverse (local; scopes[$ - 1].owned) mine ~= dropsOf(local, e.span);
        mine = stillOwed(mine);
        auto bound = scopes[$ - 1].owned ~ inner.bound;
        scopes.length--;
        if (mine.length > 0)
        {
            auto failed = Expr(e.type, e.span, ExprKind(Block(mine, boxed(Expr(e.type, e.span, ExprKind(BoolLit(false)))))));
            auto passed = Expr(e.type, e.span, ExprKind(BoolLit(true)));
            result = Expr(e.type, e.span, ExprKind(If(boxed(result), boxed(passed), boxed(failed))));
        }
        return Value(Expr(e.type, e.span, ExprKind(Block(statements, boxed(result)))), Held.flat, bound);
    }

    private Value visitBlock(Expr e, ref Block block, Leave* leave)
    {
        if (block.binding)
        {
            assert(leave is null, "a binding block is only ever in a condition");
            return visitBinding(e, block);
        }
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
                    values[i] = Value(own(value), value.held == Held.uncounted ? Held.uncounted : Held.flat);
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
            (ref StringLit _) => Value(e, Held.uncounted),
            (ref LocalRef use) => Value(e, use.local in uncounted ? Held.uncounted : Held.borrowed),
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
                auto intrinsic = call.intrinsic;
                Expr make(Expr[] args) => node(IntrinsicCall(intrinsic, args));
                if (isView(call)) return together(e, call.args, [Mode.pass], &make, false, values => values[0].held);
                return reading(e, call.args, &make);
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
                auto payload = plain(*inject.payload);
                return Value(node(Inject(inject.member, boxed(own(payload)))),
                    payload.held == Held.uncounted ? Held.uncounted : Held.owned);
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
            (ref TestFailure failure) {
                auto ends = failure.ends;
                return reading(e, [*failure.message], args => node(TestFailure(boxed(args[0]), ends)));
            },
            (ref Dup dup) => Value(node(Dup(boxed(plain(*dup.value).expr))), Held.owned),
            (ref Move move) {
                auto local = localOf(*move.place);
                if (local is null || local in assigned)
                {
                    // What's taken out of a local is left out of what dropping the local takes, until
                    // the local is assigned, which puts it back.
                    Local whole;
                    Step[] path;
                    if (partOf(*move.place, whole, path) && (isRegistered(whole) || whole in places)) partly[whole] ~= path;
                    return Value(e, Held.owned);
                }
                // A local that owns nothing is only read.
                return unregister(local) ? Value(e, Held.owned) : Value(*move.place, Held.borrowed);
            },
        );
        value.held = heldAs(value.expr.type, value.held);
        return value;
    }

    /// A record is borrowed while every buffer it holds by value is, so that building one only to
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
        else if (values.any!(v => v.held == Held.uncounted)) held = Held.uncounted;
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
        else if (values.any!(v => v.held == Held.uncounted)) held = Held.uncounted;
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
                if (!let.local.mutable && value.held == Held.uncounted)
                {
                    uncounted[let.local] = true;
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

    /// Whether `call` gives the slice it's given as another type, a String's as a `[UInt8]` or back.
    private static bool isView(const IntrinsicCall call)
    {
        return call.intrinsic == Intrinsic.bytes || call.intrinsic == Intrinsic.uncheckedString;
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
            (const IntrinsicCall call) => isView(call) && isPartOfConstant(call.args[0]),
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
        // What the value took out of the local, as a `Move`, isn't dropped with it.
        auto value = own(plain(assign.value));
        return let(next, value) ~ dropsOf(local, s.span) ~ Stmt(s.span, StmtKind(Assign(local, use(next, s.span))));
    }


    /// Whether `e` is what `local` holds at `path` with fields replaced.
    private static bool isSelfUpdate(const Expr e, const Local local, const size_t[] path)
    {
        return e.kind.match!(
            (const Update update) => isPathOf(*update.object, local, path) || isSelfUpdate(*update.object, local, path),
            (_) => false,
        );
    }

    private Expr selfUpdate(Expr e, const Local local, const size_t[] path)
    {
        return e.kind.match!(
            (ref Update update) {
                auto object = isPathOf(*update.object, local, path) ? *update.object : selfUpdate(*update.object, local, path);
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
