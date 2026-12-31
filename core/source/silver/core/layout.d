/// What a value holds as part of itself and what it holds through a pointer, which lowering, the
/// counting pass and both backends have to agree on: a count is kept for each buffer a value holds
/// by value, a String's or an array's, and for none it reaches through a pointer.
module silver.core.layout;

import std.algorithm : all, any, canFind;

import silver.core.nodes : Program;
import silver.sema : Type, TypeTable;

/// The most scalars a part of a value is made of, in the compiled backend, to be laid out among its
/// holder's own and moved a scalar at a time. A wider part (a field, a tuple's element, an option's
/// or an error union's payload) is a struct of its own in its holder's layout, so it has an address
/// and is moved with one copy, and a wider value in memory is moved with one copy.
enum size_t narrowest = 16;

/// Whether a param that isn't `mutable`, of a type whose values are `width` scalars in the compiled
/// backend, is passed as the address of a place holding the value rather than a scalar at a time.
/// Every function, function value and thunk of a type passes it alike, since this depends on the
/// param's type alone; which place is passed is the caller's choice.
bool passedByAddress(size_t width) => width > narrowest;

final class ValueLayout
{
    private const TypeTable _types;
    private bool delegate(Type) _isRecord;
    private const(Type)[] delegate(Type) _recordFields;
    private bool[][Type] _boxed;
    private bool[Type] _holds;
    private bool[Type] _holdsPending;

    /// `isRecord` says whether a type is a declared type that isn't a sum, a `Ref` or a native type
    /// with no fields, and `recordFields` gives the field types of one.
    this(const TypeTable types, bool delegate(Type) isRecord, const(Type)[] delegate(Type) recordFields)
    {
        _types = types;
        _isRecord = isRecord;
        _recordFields = recordFields;
    }

    this(const Program program)
    {
        this(program.types, (Type type) => (type in program.recordFields) !is null,
            (Type type) => program.recordFields[type]);
    }

    /// Whether `type` is a tuple or a declared type with fields in order, a marker among them.
    bool isRecord(Type type)
    {
        return _types.isTuple(type) || _isRecord(type);
    }

    /// The types of a tuple's elements or a declared type's fields.
    const(Type)[] fieldTypes(Type type)
    {
        if (_types.isTuple(type)) return _types.tupleElements(type);
        assert(_isRecord(type), "only a tuple or a declared type that isn't a sum has fields");
        return _recordFields(type);
    }

    /// Whether field `index` of the record `type` is held through a pointer to its value on the
    /// heap, which never changes once written. A field is, exactly when its type can hold a value
    /// of `type` itself with nothing but records, options and error unions in between: that
    /// value's parts would otherwise never end.
    bool isBoxedField(Type type, size_t index)
    {
        if (_types.isTuple(type)) return false;
        if (auto known = type in _boxed) return (*known)[index];
        bool[] boxed;
        foreach (field; fieldTypes(type)) boxed ~= reaches(field, type);
        _boxed[type] = boxed;
        return boxed[index];
    }

    /// Whether a value of `from` holds a value of `type` as part of itself, were no field boxed.
    private bool reaches(Type from, Type type)
    {
        bool[Type] seen;
        bool search(Type at)
        {
            if (at == type) return true;
            if (at in seen) return false;
            seen[at] = true;
            return heldInline(at).canFind!(part => search(part));
        }

        return search(from);
    }

    /// The types whose values are part of a value of `type` itself, were no field boxed. An array,
    /// a function value, a `Ref` and a sum hold theirs through a pointer.
    private const(Type)[] heldInline(Type type)
    {
        if (_types.isTuple(type)) return _types.tupleElements(type);
        if (_types.isOption(type)) return [_types.optionInner(type)];
        if (_types.isErrorUnion(type)) return [_types.successOf(type), _types.errorOf(type)];
        if (_isRecord(type)) return _recordFields(type);
        return null;
    }

    /// Whether a value of `type` is made of nothing, so nothing is stored for it.
    bool isEmpty(Type type)
    {
        if (type == _types.unit || type == _types.never || type == _types.none || type == _types.emptyDictionary) return true;
        if (_types.isTuple(type)) return _types.tupleElements(type).all!(t => isEmpty(t));
        if (_isRecord(type))
        {
            foreach (i, field; _recordFields(type))
            {
                if (isBoxedField(type, i) || !isEmpty(field)) return false;
            }
            return true;
        }
        return false;
    }

    /// Whether a value of `type` is a slice of a buffer with a count: a String, or an array whose
    /// elements are stored.
    bool isCounted(Type type)
    {
        return type == _types.string_ || _types.isArray(type) && !isEmpty(_types.arrayElement(type));
    }

    /// Whether a value of `type` holds a String or a counted array by value: it is one, or a record,
    /// option or error union with one in a part that isn't boxed. What a sum's payload, a boxed
    /// field, a closure or a `Ref` holds isn't part of the value.
    bool holdsCounted(Type type)
    {
        if (auto known = type in _holds) return *known;
        // Boxing ends every cycle of types held by value, as it does for their layout.
        assert(type !in _holdsPending, "a type that holds itself by value");
        _holdsPending[type] = true;
        auto holds = holdsCountedNew(type);
        _holdsPending.remove(type);
        _holds[type] = holds;
        return holds;
    }

    private bool holdsCountedNew(Type type)
    {
        if (type == _types.string_ || _types.isArray(type)) return isCounted(type);
        if (_types.isOption(type)) return holdsCounted(_types.optionInner(type));
        if (_types.isErrorUnion(type)) return holdsCounted(_types.successOf(type)) || holdsCounted(_types.errorOf(type));
        if (!isRecord(type)) return false;
        foreach (i, field; fieldTypes(type))
        {
            if (!isBoxedField(type, i) && holdsCounted(field)) return true;
        }
        return false;
    }
}
