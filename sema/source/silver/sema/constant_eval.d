/// Evaluating top-level constants, once every body is checked, since a literal's type isn't
/// final until then. What would panic at runtime is reported here instead.
module silver.sema.constant_eval;

import std.format : format;
import std.sumtype;

import silver.ast;
import silver.sema.constant;
import silver.sema.floatliteral : float32Of, floatOfInteger;
import silver.sema.resolve;
import silver.sema.type;
import silver.sema.typing : Provision, SharedProvider, Typing;

/// The value of each constant in `modules` that has one, and in `markerValues` the values of each
/// marker that gives its sum's shared fields some, from what checking recorded in `typing`.
/// `unevaluable` are the constants whose initializers already have errors, and `negatedLiterals`
/// the integer literals under a `-`.
package SideTable!(Id!ConstDecl, ConstValue) evaluateConstants(M)(M modules, TypeTable types, const ref Typing typing,
    const Resolution resolutions, const bool[Id!ConstDecl] unevaluable, const bool[Id!Expr] negatedLiterals,
    Collector collector, out SideTable!(Id!TypeDecl, ConstValue[]) markerValues)
{
    auto evaluator = ConstantEvaluator(types, &typing, resolutions, unevaluable, negatedLiterals, collector);
    foreach (mod; modules)
    {
        foreach (decl; mod.declarations)
        {
            decl.kind.match!(
                (const ConstDecl c) => evaluator.evaluateConstant(c.id),
                (const TypeDecl t) {
                    foreach (member; t.members)
                    {
                        if (auto symbol = member.type.id in resolutions.typeResolutions)
                        {
                            (*symbol).match!((const Id!TypeDecl marker) => evaluator.evaluateMarker(marker, member.type.span), (_) {});
                        }
                    }
                },
                (_) {},
            );
        }
    }
    markerValues = evaluator._markerValues;
    return evaluator._constants;
}

private struct ConstantEvaluator
{
    private TypeTable _types;
    private const(Typing)* _typing;
    private const Resolution _resolutions;
    private const bool[Id!ConstDecl] _unevaluable;
    private const bool[Id!Expr] _negatedLiterals;
    private Collector _collector;
    private SideTable!(Id!ConstDecl, ConstValue) _constants;
    /// True while a constant's dependencies are being evaluated, and false once they're done.
    private bool[Id!ConstDecl] _evaluating;
    private bool[Id!ConstDecl] _cycleReported;
    private SideTable!(Id!TypeDecl, ConstValue[]) _markerValues;
    /// As `_evaluating`, for the values a marker gives its sum's shared fields.
    private bool[Id!TypeDecl] _evaluatingMarkers;
    private bool[Id!TypeDecl] _markerCycleReported;

    /// Evaluates a constant's initializer once, after the constants it names, so that any of
    /// them being unusable is settled first. That goes for a short-circuited operand as well,
    /// which is never evaluated but is still a reference, so `false && a` can't define `a`.
    private void evaluateConstant(Id!ConstDecl id)
    {
        if (id in _evaluating || id in _unevaluable) return;

        auto value = _resolutions.declarations.constants[id].value;
        _evaluating[id] = true;
        evaluateNamedConstants(value);
        _evaluating[id] = false;
        if (auto result = constantValue(value))
        {
            _constants[id] = *result;
        }
    }

    /// Evaluates the values `marker` gives its sum's shared fields once, after the constants and
    /// markers they need. A marker needed again while its values are being evaluated is in a
    /// cycle, reported at `use`.
    private void evaluateMarker(Id!TypeDecl marker, Span use)
    {
        auto values = marker in _typing.markerValueExprs;
        if (values is null) return;
        if (auto evaluating = marker in _evaluatingMarkers)
        {
            if (!*evaluating || marker in _markerCycleReported) return;
            _markerCycleReported[marker] = true;
            _collector.reportError(DiagnosticCode.ConstantCycle, use,
                "`%s`'s values are defined in terms of themselves".format(_resolutions.declarations.types[marker].name));
            return;
        }

        _evaluatingMarkers[marker] = true;
        foreach (value; *values) evaluateNamedConstants(value);
        ConstValue[] results;
        foreach (value; *values)
        {
            if (auto result = constantValue(value)) results ~= *result;
        }
        _evaluatingMarkers[marker] = false;
        if (results.length == values.length) _markerValues[marker] = results;
    }

    /// The member `value` is, or holds as a sum, or null if it isn't a construction.
    private const(ConstBuilt)* builtMember(ref const ConstValue value)
    {
        return value.match!(
            (const ConstPromoted promoted) => builtMember(promoted.value[0]),
            (const ref ConstBuilt built) => &built,
            _ => null,
        );
    }

    /// How the member `value` is provides the shared fields of `object`'s sum, with that member,
    /// or null for a member that doesn't, which is already reported.
    private const(SharedProvider)* providerOf(const Expr object, ref const ConstValue value, out const(ConstBuilt)* member)
    {
        import std.algorithm : countUntil;

        member = builtMember(value);
        if (member is null) return null;
        auto sum = _types[_typing.exprTypes[object.id]].match!((const NominalData n) => n.decl, _ => Id!TypeDecl.init);
        if (auto owner = sum in _typing.markerSums) sum = *owner;
        auto providers = sum in _typing.sharedProviders;
        if (providers is null) return null;
        auto index = _typing.members.get(sum, null).countUntil(member.type);
        return index < 0 ? null : &(*providers)[index];
    }

    /// The declaration of the member `built` is.
    private Id!TypeDecl declOf(const ConstBuilt built)
    {
        return _types[built.type].match!((const NominalData n) => n.decl, _ => Id!TypeDecl.init);
    }

    private void evaluateNamedConstants(const Expr expr)
    {
        expr.kind.match!(
            (const UnaryExpr unary) => evaluateNamedConstants(*unary.operand),
            (const BinaryExpr binary) {
                evaluateNamedConstants(*binary.left);
                evaluateNamedConstants(*binary.right);
            },
            (const InterpolatedString interpolated) {
                foreach (part; interpolated.parts)
                {
                    evaluateNamedConstants(part);
                }
            },
            (const CallExpr call) {
                foreach (arg; call.args) evaluateNamedConstants(arg);
            },
            (const TupleLiteral tuple) {
                foreach (element; tuple.elements) evaluateNamedConstants(element);
            },
            (const SomeExpr some) => evaluateNamedConstants(*some.value),
            (const Identifier _) => evaluateNamedConstant(expr),
            (const MemberAccess access) {
                if (expr.id in _typing.fieldIndexes) evaluateNamedConstants(*access.object);
                else if (expr.id in _typing.sharedFieldReads) evaluateSharedField(*access.object);
                else evaluateNamedConstant(expr);
            },
            (_) {},
        );
    }

    /// Evaluates what reading a shared field of `object` needs: what `object` names, and then the
    /// values of the marker it turns out to be.
    private void evaluateSharedField(const Expr object)
    {
        evaluateNamedConstants(object);
        if (auto value = constantValue(object))
        {
            const(ConstBuilt)* member;
            auto provider = providerOf(object, *value, member);
            if (provider is null) return;
            final switch (provider.provision)
            {
                case Provision.none:
                    break;
                case Provision.markerValues:
                    evaluateMarker(declOf(*member), object.span);
                    break;
                case Provision.ownFields:
                    break;
            }
        }
    }

    private void evaluateNamedConstant(const Expr name)
    {
        auto id = constantNamedBy(name);
        if (!id.isValid) return;

        if (!_evaluating.get(id, false))
        {
            evaluateConstant(id);
        }
        else if (id !in _cycleReported)
        {
            _cycleReported[id] = true;
            _collector.reportError(DiagnosticCode.ConstantCycle, name.span,
                "`%s` is defined in terms of itself".format(_resolutions.declarations.constants[id].name));
        }
    }

    /// The constant `name` refers to, or an invalid ID if it isn't one.
    private Id!ConstDecl constantNamedBy(const Expr name)
    {
        if (auto symbol = name.id in _resolutions.resolutions)
        {
            return (*symbol).match!(
                (const Id!ConstDecl id) => id,
                _ => Id!ConstDecl.init,
            );
        }
        return Id!ConstDecl.init;
    }

    /// The value of a constant expression, or null if it has none, which is already reported. It's
    /// of the type the expression lands in: the member a constructor builds becomes its sum, and a
    /// promotion sema records is made, as lowering does them.
    private const(ConstValue)* constantValue(const Expr expr)
    {
        auto value = builtValue(expr);
        if (value is null) return null;
        auto type = _typing.exprTypes[expr.id];
        auto member = expr.id in _typing.constructedMembers;
        auto promotion = expr.id in _typing.promotions;
        if (member is null && promotion is null) return value;

        ConstValue result = *value;
        if (member !is null) result = ConstValue(ConstPromoted(*member, type, [result]));
        if (promotion !is null) result = ConstValue(ConstPromoted(type, *promotion, [result]));
        return boxedConstant(result);
    }

    /// The value of `expr` before what `constantValue` adds to it.
    private const(ConstValue)* builtValue(const Expr expr)
    {
        return expr.kind.match!(
            (const BoolLiteral literal) => boxedConstant(ConstValue(bool(literal.value))),
            (const FloatLiteral literal) => floatLiteralValue(expr, literal),
            (const StringLiteral literal) {
                string text = literal.value;
                return boxedConstant(ConstValue(text));
            },
            (const InterpolatedString interpolated) => interpolatedConstantValue(interpolated),
            (const UnitLiteral _) => boxedConstant(ConstValue(ConstUnit())),
            (const CharLiteral literal) => boxedConstant(ConstValue(ConstChar(literal.value))),
            (const IntLiteral literal) => integerLiteralValue(expr, literal),
            (const Identifier _) => namedConstantValue(expr),
            (const MemberAccess access) => expr.id in _typing.fieldIndexes ? fieldValue(expr, access)
                : expr.id in _typing.sharedFieldReads ? sharedFieldValue(expr, access) : namedConstantValue(expr),
            (const UnaryExpr unary) => unaryConstantValue(expr, unary),
            (const BinaryExpr binary) => binaryConstantValue(expr, binary),
            (const CallExpr call) => builtFrom(expr, call.args),
            (const TupleLiteral tuple) => builtFrom(expr, tuple.elements),
            (const SomeExpr some) => builtFrom(expr, some.value[0 .. 1]),
            (const NoneLiteral _) => builtFrom(expr, null),
            (_) => assert(0, "requireConstantExpr rejected everything else"),
        );
    }

    /// A construction, tuple, `Some` or `None` made of the values of `parts`, of the type that
    /// lowering builds it at: a constructor of a member its sum owns builds the member.
    private const(ConstValue)* builtFrom(const Expr expr, const(Expr)[] parts)
    {
        ConstValue[] values;
        foreach (part; parts)
        {
            auto value = constantValue(part);
            if (value is null) return null;
            values ~= *value;
        }
        auto member = expr.id in _typing.constructedMembers;
        auto type = member is null ? _typing.exprTypes[expr.id] : *member;
        return boxedConstant(ConstValue(ConstBuilt(type, values)));
    }

    /// The field `access` reads, of a value sema has checked is built with fields.
    private const(ConstValue)* fieldValue(const Expr expr, const MemberAccess access)
    {
        auto object = constantValue(*access.object);
        if (object is null) return null;
        auto index = _typing.fieldIndexes[expr.id];
        return (*object).match!(
            (const ConstBuilt built) => &built.parts[index],
            (_) => assert(0, "sema only reads a field of a product or tuple"),
        );
    }

    /// The shared field `access` reads, which the marker its object is gives.
    private const(ConstValue)* sharedFieldValue(const Expr expr, const MemberAccess access)
    {
        auto object = constantValue(*access.object);
        if (object is null) return null;
        const(ConstBuilt)* member;
        auto provider = providerOf(*access.object, *object, member);
        if (provider is null) return null;
        final switch (provider.provision)
        {
            case Provision.none:
                return null;
            case Provision.markerValues:
                auto marker = declOf(*member);
                evaluateMarker(marker, access.object.span);
                auto values = marker in _markerValues;
                return values is null ? null : &(*values)[_typing.sharedFieldReads[expr.id]];
            case Provision.ownFields:
                return &member.parts[provider.fields[_typing.sharedFieldReads[expr.id]]];
        }
    }

    private const(ConstValue)* interpolatedConstantValue(const InterpolatedString interpolated)
    {
        string text;
        foreach (part; interpolated.parts)
        {
            auto value = constantValue(part);
            if (value is null) return null;
            text ~= formatValue(*value);
        }
        return boxedConstant(ConstValue(text));
    }

    private static const(ConstValue)* boxedConstant(ConstValue value)
    {
        auto box = new ConstValue;
        *box = value;
        return box;
    }

    /// A constant's value, or a marker's.
    private const(ConstValue)* namedConstantValue(const Expr name)
    {
        auto symbol = name.id in _resolutions.resolutions;
        auto marker = symbol !is null && (*symbol).match!((const Id!TypeDecl _) => true, _ => false);
        return marker ? builtFrom(name, null) : constantNamedBy(name) in _constants;
    }

    /// A float literal that adapted to `Float32` is rounded to one.
    private const(ConstValue)* floatLiteralValue(const Expr expr, const FloatLiteral literal)
    {
        if (_typing.exprTypes[expr.id] == _types.float32) return boxedConstant(ConstValue(ConstFloat32(float32Of(literal))));
        return boxedConstant(ConstValue(double(literal.value)));
    }

    /// Takes in the sign of a negated literal, so that `-128` is a value even where `128` isn't.
    private const(ConstValue)* integerLiteralValue(const Expr expr, const IntLiteral literal)
    {
        auto type = _typing.exprTypes[expr.id];
        auto negated = (expr.id in _negatedLiterals) !is null;
        if (literal.tooLarge && _types.isFloat(type))
        {
            auto asFloat = floatOfInteger(literal);
            if (type == _types.float32)
            {
                float single = float32Of(asFloat);
                return boxedConstant(ConstValue(ConstFloat32(negated ? -single : single)));
            }
            return boxedConstant(ConstValue(negated ? -asFloat.value : asFloat.value));
        }
        if (literal.tooLarge) return null;
        if (!_types.isInteger(type))
        {
            double value = cast(double) literal.value;
            if (type == _types.float32)
            {
                float single = cast(float) literal.value;
                return boxedConstant(ConstValue(ConstFloat32(negated ? -single : single)));
            }
            return boxedConstant(ConstValue(negated ? -value : value));
        }

        auto info = _types.integerOf(type);
        // checkLiteralRange has reported one that doesn't fit.
        auto limit = negated ? info.minMagnitude : info.maxValue;
        if ((negated && !info.signed) || literal.value > limit) return null;
        if (!info.signed) return boxedConstant(ConstValue(ConstUInt(literal.value)));
        return boxedConstant(ConstValue(ConstInt(cast(long)(negated ? 0 - literal.value : literal.value))));
    }

    private const(ConstValue)* unaryConstantValue(const Expr expr, const UnaryExpr unary)
    {
        auto operand = constantValue(*unary.operand);
        if (operand is null || unary.operand.id in _negatedLiterals) return operand;

        try
        {
            return boxedConstant(unaryValue(unary.op, *operand, integerInfoOf(*unary.operand)));
        }
        catch (ConstantFailure failure)
        {
            return reportConstantFailure(expr, failure);
        }
    }

    private const(ConstValue)* binaryConstantValue(const Expr expr, const BinaryExpr binary)
    {
        auto left = constantValue(*binary.left);
        if (left is null) return null;

        if (binary.op == BinaryOp.And || binary.op == BinaryOp.Or)
        {
            auto decided = (*left).get!(const bool) == (binary.op == BinaryOp.Or);
            return decided ? left : constantValue(*binary.right);
        }

        auto right = constantValue(*binary.right);
        if (right is null) return null;

        try
        {
            return boxedConstant(binaryValue(binary.op, *left, *right, integerInfoOf(*binary.left)));
        }
        catch (ConstantFailure failure)
        {
            return reportConstantFailure(expr, failure);
        }
    }

    /// What's known about `expr`'s type as an integer, which is nothing for any other type.
    private IntegerInfo integerInfoOf(const Expr expr)
    {
        auto type = _typing.exprTypes[expr.id];
        return _types.isInteger(type) ? _types.integerOf(type) : IntegerInfo.init;
    }

    private const(ConstValue)* reportConstantFailure(const Expr expr, ConstantFailure failure)
    {
        _collector.reportError(DiagnosticCode.ConstantEvaluationFailed, expr.span, failure.msg);
        return null;
    }

}
