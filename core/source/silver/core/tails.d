/// Calls that take the place of the function making them, `TailCall`s, and what has to be so of the whole
/// program for one to leave nothing behind.
module silver.core.tails;

import std.sumtype : match;

import silver.core.nodes;
import silver.core.walk : walk;
import silver.sema : Type;

/// The types of the function values that `TailCall`s in `program` call, any of which can be any function
/// used as a value of its type.
bool[Type] tailCalledTypes(const ref Program program)
{
    bool[Type] types;
    foreach (ref func; program.functions)
    {
        walk(func.body, (const Expr e) {
            e.kind.match!(
                (const TailCall tail) => tail.call.kind.match!(
                    (const CallClosure call) { types[call.callee.type] = true; },
                    (_) {},
                ),
                (_) {},
            );
        }, (const Stmt _) {});
    }
    return types;
}

/// Makes each function that lowering wrote only to call another, where that one is used as a value whose
/// params are of other types, end with a `TailCall` if its own caller can have made one.
void passTailCallsOn(ref Program program)
{
    auto types = tailCalledTypes(program);
    if (types.length == 0) return;
    bool[size_t] reached;
    foreach (ref func; program.functions)
    {
        walk(func.body, (const Expr e) {
            e.kind.match!(
                (const MakeClosure closure) {
                    if (e.type in types) reached[closure.target] = true;
                },
                (_) {},
            );
        }, (const Stmt _) {});
    }
    foreach (index; reached.byKey)
    {
        auto func = &program.functions[index];
        if (func.origin != FunctionOrigin.derived || func.body.type != func.returnType) continue;
        auto calls = func.body.kind.match!((ref Call _) => true, (ref _) => false);
        if (!calls) continue;
        auto call = new Expr;
        *call = func.body;
        func.body = Expr(program.types.never, call.span, ExprKind(TailCall(call)));
    }
}
