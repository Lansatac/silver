module silver.codegen.runtime_bindings;

struct RuntimeFunction { string returnType; string[] params; string attributes; string returnAttributes; }
static immutable RuntimeFunction[string] runtime = [
    "silver_write": RuntimeFunction("void", ["ptr", "i64"]),
    "silver_print": RuntimeFunction("void", ["ptr", "i64"]),
    "silver_eprint": RuntimeFunction("void", ["ptr", "i64"]),
    "silver_eprintl": RuntimeFunction("void", ["ptr", "i64"]),

    "silver_format_int":  RuntimeFunction("void", ["i64", "ptr", "ptr"]),
    "silver_format_uint": RuntimeFunction("void", ["i64", "ptr", "ptr"]),
    "silver_format_float": RuntimeFunction("void", ["double", "ptr", "ptr"]),
    "silver_format_float32": RuntimeFunction("void", ["float", "ptr", "ptr"]),
    "silver_format_bool": RuntimeFunction("void", ["i1 zeroext", "ptr", "ptr"]),
    "silver_format_char": RuntimeFunction("void", ["i32", "ptr", "ptr"]),
    "silver_format_address": RuntimeFunction("void", ["ptr", "ptr", "ptr"]),
    "silver_toCString":   RuntimeFunction("ptr", ["ptr", "i64"]),
    "silver_fromCString": RuntimeFunction("i1", ["ptr", "ptr", "ptr"]),

    "silver_readLine":    RuntimeFunction("i32", ["i1 zeroext", "ptr", "ptr"]),
    "silver_readCount":   RuntimeFunction("i32", ["i64", "ptr", "ptr"]),
    "silver_writeStandard": RuntimeFunction("i32", ["i1 zeroext", "ptr", "i64", "ptr", "ptr"]),
    "silver_flushStandard": RuntimeFunction("i32", ["i1 zeroext", "ptr", "ptr"]),
    "silver_arguments":   RuntimeFunction("void", ["ptr", "ptr"]),
    "silver_readWhole":   RuntimeFunction("i32", ["ptr", "i64", "i1 zeroext", "ptr", "ptr"]),
    "silver_writeWhole":  RuntimeFunction("i32", ["ptr", "i64", "ptr", "i64", "i1 zeroext", "ptr", "ptr"]),
    "silver_exists":      RuntimeFunction("i1", ["ptr", "i64"]),
    "silver_exit":        RuntimeFunction("void", ["i8 zeroext", "ptr", "i64"], "noreturn cold"),
    "silver_readEnvironment": RuntimeFunction("i32", ["ptr", "i64", "ptr", "ptr"]),
    // What lets LLVM drop an allocation nothing reads, and know a new object aliases nothing.
    "silver_alloc":       RuntimeFunction("ptr",  ["i64"],
        `allockind("alloc,uninitialized") allocsize(0) "alloc-family"="silver"`, "noalias "),
    "silver_array_append": RuntimeFunction("i1", ["ptr", "i64", "ptr", "ptr", "i64", "i64", "i32", "ptr", "ptr", "ptr"]),
    "silver_string_append": RuntimeFunction("void", ["ptr", "i64", "ptr", "i64", "i1 zeroext", "ptr", "ptr"]),
    "silver_array_copy":   RuntimeFunction("ptr", ["ptr", "i64", "i64", "ptr", "ptr"]),
    "silver_element_copies": RuntimeFunction("i64", []),
    "silver_array_format": RuntimeFunction("void", ["ptr", "i64", "ptr", "ptr"]),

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
    "silver_panics_message": RuntimeFunction("void", ["ptr", "ptr"]),
];
