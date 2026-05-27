// Zuppa — WASM ABI entry point.
//
// Exports a WebAssembly interface for HTML → JSON conversion.
// The caller writes HTML into WASM memory, calls parse, and reads
// the JSON result back out.

const std = @import("std");
const Parser = @import("parser.zig").Parser;
const emitJson = @import("emitter.zig").emitJson;

const allocator = std.heap.wasm_allocator;

/// Last parse result — owned memory, freed on next parse or explicit free.
var g_result: ?[]u8 = null;

// ======================================================================
// Probe / lifecycle
// ======================================================================

export fn zuppa_version() u32 {
    return 1;
}

export fn zuppa_alloc(len: usize) ?[*]u8 {
    const memory = allocator.alloc(u8, len) catch return null;
    return memory.ptr;
}

export fn zuppa_free(ptr: [*]u8, len: usize) void {
    allocator.free(ptr[0..len]);
}

// ======================================================================
// Parse result accessors
// ======================================================================

export fn zuppa_result_ptr() u32 {
    if (g_result) |r| return @intCast(@intFromPtr(r.ptr));
    return 0;
}

export fn zuppa_result_len() u32 {
    if (g_result) |r| return @intCast(r.len);
    return 0;
}

export fn zuppa_result_free() void {
    if (g_result) |r| {
        allocator.free(r);
        g_result = null;
    }
}

// ======================================================================
// Parse entry points
// ======================================================================

/// Parse a full HTML document.
///
/// Returns 1 on success (result available via zuppa_result_ptr/len), 0 on error.
/// The caller must copy or consume the result before the next call to
/// zuppa_parse (which frees the previous result).
export fn zuppa_parse(
    html_ptr: [*]const u8,
    html_len: u32,
) u32 {
    return zuppa_parse_fragment(html_ptr, html_len, null, 0);
}

/// Parse an HTML fragment with a context element (e.g. innerHTML).
export fn zuppa_parse_fragment(
    html_ptr: [*]const u8,
    html_len: u32,
    ctx_ptr: ?[*]const u8,
    ctx_len: u32,
) u32 {
    // Free previous result.
    if (g_result) |r| {
        allocator.free(r);
        g_result = null;
    }

    const html = html_ptr[0..html_len];
    const context_tag = if (ctx_ptr) |ptr| ptr[0..ctx_len] else null;

    var parser = Parser.init(allocator, html, context_tag);
    defer parser.deinit();

    parser.parse() catch return 0;

    const json = emitJson(allocator, &parser, html) catch return 0;
    g_result = json;
    return 1;
}
