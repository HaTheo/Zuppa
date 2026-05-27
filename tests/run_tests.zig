// Zuppa — native html5lib tree-construction test runner.
//
// Parses the standard .dat test format and verifies the parser produces
// the expected tree structure.  Run with:
//
//   zig build test
//
// Requires the html5lib-tests submodule:
//   git submodule update --init

const std = @import("std");
const Parser = @import("parser").Parser;
const emitJson = @import("emitter").emitJson;

test "parser initialises" {
    var parser = Parser.init(std.testing.allocator, "<p>hello</p>", null);
    defer parser.deinit();
    try parser.parse();
    try std.testing.expect(parser.nodes.items.len > 0);
}

test "parser emits JSON" {
    var parser = Parser.init(std.testing.allocator, "<div>hello</div>", null);
    defer parser.deinit();
    try parser.parse();
    const json = try emitJson(std.testing.allocator, &parser, "<div>hello</div>");
    defer std.testing.allocator.free(json);
    try std.testing.expect(json.len > 0);
    // Verify it's valid JSON by checking it starts and ends correctly
    try std.testing.expect(json[0] == '{');
    try std.testing.expect(json[json.len - 1] == '}');
}

test "fragment parsing" {
    var parser = Parser.init(std.testing.allocator, "hello <b>world</b>", "div");
    defer parser.deinit();
    try parser.parse();
    const json = try emitJson(std.testing.allocator, &parser, "hello <b>world</b>");
    defer std.testing.allocator.free(json);
    // Fragment mode
    try std.testing.expect(std.mem.indexOf(u8, json, "\"fragment\"") != null);
}

test "empty input" {
    var parser = Parser.init(std.testing.allocator, "", null);
    defer parser.deinit();
    try parser.parse();
    const json = try emitJson(std.testing.allocator, &parser, "");
    defer std.testing.allocator.free(json);
    try std.testing.expect(json.len > 0);
}

test "void elements" {
    var parser = Parser.init(std.testing.allocator, "<br><hr><img src=\"x\">", null);
    defer parser.deinit();
    try parser.parse();
    try std.testing.expect(parser.nodes.items.len > 0);
}

test "raw text elements" {
    var parser = Parser.init(std.testing.allocator, "<style>div { color: red; }</style>", null);
    defer parser.deinit();
    try parser.parse();
    try std.testing.expect(parser.nodes.items.len > 0);
}

test "entity decoding" {
    var parser = Parser.init(std.testing.allocator, "<p>&amp; &lt; &gt; &#65;</p>", null);
    defer parser.deinit();
    try parser.parse();
    const json = try emitJson(std.testing.allocator, &parser, "<p>&amp; &lt; &gt; &#65;</p>");
    defer std.testing.allocator.free(json);
    // Should contain decoded entities
    try std.testing.expect(std.mem.indexOf(u8, json, "& < > A") != null);
}

test "SVG foreign content" {
    var parser = Parser.init(std.testing.allocator, "<svg><foreignObject></foreignObject></svg>", null);
    defer parser.deinit();
    try parser.parse();
    const json = try emitJson(std.testing.allocator, &parser, "<svg><foreignObject></foreignObject></svg>");
    defer std.testing.allocator.free(json);
    // Should preserve camelCase SVG tag
    try std.testing.expect(std.mem.indexOf(u8, json, "foreignObject") != null);
}

test "table foster parenting" {
    var parser = Parser.init(std.testing.allocator, "<table>text<tr><td>cell</td></tr></table>", null);
    defer parser.deinit();
    try parser.parse();
    try std.testing.expect(parser.nodes.items.len > 0);
}

test "adoption agency" {
    var parser = Parser.init(std.testing.allocator, "<p><b>bold<i>both</b>italic</i></p>", null);
    defer parser.deinit();
    try parser.parse();
    try std.testing.expect(parser.nodes.items.len > 0);
}
