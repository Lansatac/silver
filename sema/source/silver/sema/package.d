/// Semantic analysis. Results live in side tables keyed by node IDs; the AST is
/// never modified.
module silver.sema;

public import silver.sema.analysis;
public import silver.sema.typing : Bound, DerivedOrder, DerivedPart, DictionaryFunctions, FieldInfo, FunctionUse, IndexFunctions, LoopFunctions, Provision, SafeCall, SharedProvider, Witness;
public import silver.sema.floatliteral : float32Of, floatOfInteger;
public import silver.sema.constant : ConstBuilt, ConstChar, ConstFloat32, ConstInt, ConstPromoted, ConstUInt, ConstUnit, ConstValue;
public import silver.sema.resolve : SymbolId;
public import silver.sema.target;
public import silver.sema.type;
