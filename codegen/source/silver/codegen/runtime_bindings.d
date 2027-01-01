module silver.codegen.runtime_bindings;

struct RuntimeFunction { string returnType; string[] params; string attributes; string returnAttributes; }

/// Where a function writes part of what it gives back, a slot of its caller's that it keeps no pointer to. LLVM
/// has to know: once a function's own memory may be known elsewhere, no later call in it is made a jump.
private enum slot = "ptr nocapture";

static immutable RuntimeFunction[string] runtime = [
    "silver_write": RuntimeFunction("void", ["ptr", "i64"]),
    "silver_print": RuntimeFunction("void", ["ptr", "i64"]),

    "silver_format_int":  RuntimeFunction("void", ["i64", slot, slot, slot]),
    "silver_format_uint": RuntimeFunction("void", ["i64", slot, slot, slot]),
    "silver_format_float": RuntimeFunction("void", ["double", slot, slot, slot]),
    "silver_format_float32": RuntimeFunction("void", ["float", slot, slot, slot]),
    "silver_format_bool": RuntimeFunction("void", ["i1 zeroext", slot, slot, slot]),
    "silver_format_char": RuntimeFunction("void", ["i32", slot, slot, slot]),
    "silver_format_address": RuntimeFunction("void", ["ptr", slot, slot, slot]),
    "silver_toCString":   RuntimeFunction("ptr", ["ptr", "i64"]),
    "silver_fromCString": RuntimeFunction("i1", ["ptr", slot, slot, slot]),

    "silver_readLine":    RuntimeFunction("i32", ["i1 zeroext", slot, slot, slot]),
    "silver_readCount":   RuntimeFunction("i32", ["i64", slot, slot, slot]),
    "silver_writeStandard": RuntimeFunction("i32", ["i1 zeroext", "ptr", "i64", slot, slot, slot]),
    "silver_flushStandard": RuntimeFunction("i32", ["i1 zeroext", slot, slot, slot]),
    "silver_arguments":   RuntimeFunction("void", [slot, slot, slot]),
    "silver_readWhole":   RuntimeFunction("i32", ["ptr", "i64", "i1 zeroext", slot, slot, slot]),
    "silver_writeWhole":  RuntimeFunction("i32", ["ptr", "i64", "ptr", "i64", "i1 zeroext", slot, slot, slot]),
    "silver_exists":      RuntimeFunction("i1", ["ptr", "i64"]),
    "silver_exit":        RuntimeFunction("void", ["i8 zeroext", "ptr", "i64"], "noreturn cold"),
    "silver_readEnvironment": RuntimeFunction("i32", ["ptr", "i64", slot, slot, slot]),
    // What lets LLVM drop an allocation nothing reads, and know a new object aliases nothing.
    "silver_alloc":       RuntimeFunction("ptr",  ["i64"],
        `allockind("alloc,uninitialized") allocsize(0) "alloc-family"="silver"`, "noalias "),
    "silver_array_append": RuntimeFunction("i1", ["ptr", "i64", "ptr", "ptr", "i64", "i64", "i1 zeroext", slot, slot, slot]),
    "silver_array_copy":   RuntimeFunction("ptr", ["ptr", "i64", "i64", "ptr", slot]),
    "silver_element_copies": RuntimeFunction("i64", []),

    "silver_string_compare": RuntimeFunction("i32", ["ptr", "i64", "ptr", "i64"]),
    "silver_hash_string": RuntimeFunction("i64", ["ptr", "i64"]),
    "silver_panic":       RuntimeFunction("void", ["ptr", "ptr"], "noreturn cold"),
    "silver_panic_message": RuntimeFunction("void", ["ptr", "ptr", "i64"], "noreturn cold"),
    "silver_exit_error":  RuntimeFunction("void", ["ptr", "i64"], "noreturn cold"),

    "silver_test_start":   RuntimeFunction("void", ["ptr"]),
    "silver_test_begin":   RuntimeFunction("i1", ["i64"]),
    "silver_test_end":     RuntimeFunction("void", []),
    "silver_test_failed":  RuntimeFunction("void", ["ptr", "i64"]),
    "silver_test_stopped": RuntimeFunction("void", ["ptr", "i64"], "noreturn"),
    "silver_panics_enter": RuntimeFunction("void", ["ptr"]),
    "silver_panics_leave": RuntimeFunction("void", ["ptr"]),
    "silver_panics_message": RuntimeFunction("void", [slot, slot, slot]),
];
