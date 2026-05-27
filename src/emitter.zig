// Zuppa — JSON emitter.
//
// Walks a parsed HTML tree and produces a clean JSON representation.
//
// Output shape:
//   {
//     "mode": "document" | "fragment",
//     "children": [
//       { "type": "element", "tag": "html", "attrs": { ... }, "children": [ ... ] },
//       { "type": "text", "content": "hello" },
//       { "type": "comment", "content": " a comment " }
//     ]
//   }
//
// Elements have: type, tag, attrs (object), children (array).
// Text nodes have: type, content.
// Comment nodes have: type, content.

const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("parser.zig");

// ======================================================================
// Public entry point
// ======================================================================

pub fn emitJson(
    allocator: Allocator,
    parser: *const p.Parser,
    original_html: []const u8,
) ![]u8 {
    _ = original_html;

    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();

    var ctx = EmitContext{
        .buf = &buf,
        .parser = parser,
        .allocator = allocator,
    };

    const is_fragment = parser.context_tag != null;

    try ctx.raw("{\"mode\":");
    try ctx.raw(if (is_fragment) "\"fragment\"" else "\"document\"");
    try ctx.raw(",\"children\":[");

    if (is_fragment) {
        const html_node = &parser.nodes.items[0];
        if (p.eqlIgnoreCase(parser.context_tag.?, "html")) {
            try ctx.emitChildren(html_node);
        } else {
            const ctx_idx = html_node.first_child;
            if (ctx_idx != p.NONE) {
                const ctx_node = &parser.nodes.items[ctx_idx];
                try ctx.emitChildren(ctx_node);
            }
        }
    } else {
        // Emit the <html> root element (always present due to the document shell).
        const html_root = findHtmlRoot(parser);
        if (html_root) |idx| {
            try ctx.emitNode(idx);
        }
    }

    try ctx.raw("]}");
    return buf.toOwnedSlice();
}

// ======================================================================
// Emit context
// ======================================================================

const EmitContext = struct {
    buf: *std.ArrayList(u8),
    parser: *const p.Parser,
    allocator: Allocator,

    // ------------------------------------------------------------------
    // Node dispatch
    // ------------------------------------------------------------------

    fn emitNode(self: *EmitContext, node_idx: u32) Allocator.Error!void {
        const node = &self.parser.nodes.items[node_idx];
        switch (node.kind) {
            .text => try self.emitText(node),
            .comment => try self.emitComment(node),
            .element => try self.emitElement(node),
        }
    }

    // ------------------------------------------------------------------
    // Text node
    // ------------------------------------------------------------------

    fn emitText(self: *EmitContext, node: *const p.Node) !void {
        try self.raw("{\"type\":\"text\",\"content\":");
        const is_raw = if (node.parent != p.NONE)
            p.isRawTextNoDecode(self.parser.nodes.items[node.parent].tag)
        else
            false;
        if (is_raw) {
            try self.jsonStr(node.content);
        } else {
            try self.jsonStrDecoded(node.content);
        }
        try self.raw("}");
    }

    // ------------------------------------------------------------------
    // Comment node
    // ------------------------------------------------------------------

    fn emitComment(self: *EmitContext, node: *const p.Node) !void {
        try self.raw("{\"type\":\"comment\",\"content\":");
        try self.jsonStr(node.content);
        try self.raw("}");
    }

    // ------------------------------------------------------------------
    // Element node
    // ------------------------------------------------------------------

    fn emitElement(self: *EmitContext, node: *const p.Node) !void {
        try self.raw("{\"type\":\"element\",\"tag\":");

        // Normalize tag name
        if (p.eqlIgnoreCase(node.tag, "image")) {
            try self.jsonStr("img");
        } else if (self.isSvgNode(node)) {
            if (knownMixedCaseSvgTag(node.tag)) |canonical| {
                try self.jsonStr(canonical);
            } else {
                try self.jsonStrLower(node.tag);
            }
        } else {
            try self.jsonStrLower(node.tag);
        }

        // Attributes
        try self.raw(",\"attrs\":");
        try self.emitAttrs(node);

        // Children
        try self.raw(",\"children\":[");
        try self.emitChildren(node);
        try self.raw("]}");
    }

    fn emitAttrs(self: *EmitContext, node: *const p.Node) !void {
        const attrs = self.parser.attrs.items[node.attrs_offset .. node.attrs_offset + node.attrs_len];
        try self.raw("{");
        var first = true;
        for (attrs) |attr| {
            if (!first) try self.raw(",");
            first = false;

            // Normalize attribute names for foreign content
            if (self.isForeignNode(node)) {
                if (foreignAttrName(attr.name)) |normalized| {
                    try self.jsonStr(normalized);
                } else if (knownMixedCaseSvgAttr(attr.name)) |canonical| {
                    try self.jsonStr(canonical);
                } else {
                    try self.jsonStr(attr.name);
                }
            } else {
                try self.jsonStr(attr.name);
            }
            try self.raw(":");
            try self.jsonStrDecodedAttr(attr.value);
        }
        try self.raw("}");
    }

    fn emitChildren(self: *EmitContext, node: *const p.Node) !void {
        var child_idx = node.first_child;
        var first = true;
        while (child_idx != p.NONE) {
            const child = &self.parser.nodes.items[child_idx];

            if (child.kind == .text) {
                // Coalesce adjacent text nodes
                var next = child.next_sibling;
                var has_consecutive = false;
                while (next != p.NONE and self.parser.nodes.items[next].kind == .text) {
                    has_consecutive = true;
                    next = self.parser.nodes.items[next].next_sibling;
                }

                if (!first) try self.raw(",");
                first = false;

                if (!has_consecutive) {
                    try self.emitNode(child_idx);
                } else {
                    // Merged text node
                    const is_raw = p.isRawTextNoDecode(node.tag);
                    try self.raw("{\"type\":\"text\",\"content\":\"");
                    var t = child_idx;
                    while (t != p.NONE and self.parser.nodes.items[t].kind == .text) {
                        if (is_raw) {
                            try self.writeJsonStr(self.parser.nodes.items[t].content);
                        } else {
                            try self.writeJsonStrDecoded(self.parser.nodes.items[t].content);
                        }
                        t = self.parser.nodes.items[t].next_sibling;
                    }
                    try self.raw("\"}");
                }
                child_idx = next;
            } else {
                if (!first) try self.raw(",");
                first = false;
                try self.emitNode(child_idx);
                child_idx = child.next_sibling;
            }
        }
    }

    // ------------------------------------------------------------------
    // Foreign content helpers
    // ------------------------------------------------------------------

    fn isForeignNode(self: *const EmitContext, node: *const p.Node) bool {
        var current = node;
        while (true) {
            if (p.eqlIgnoreCase(current.tag, "foreignObject")) return false;
            if (p.eqlIgnoreCase(current.tag, "svg") or p.eqlIgnoreCase(current.tag, "math")) return true;
            if (current.parent == p.NONE) return false;
            current = &self.parser.nodes.items[current.parent];
        }
    }

    fn isSvgNode(self: *const EmitContext, node: *const p.Node) bool {
        var current = node;
        var is_self = true;
        while (true) {
            if (!is_self and p.eqlIgnoreCase(current.tag, "foreignObject")) return false;
            if (p.eqlIgnoreCase(current.tag, "math")) return false;
            if (p.eqlIgnoreCase(current.tag, "svg")) return true;
            if (current.parent == p.NONE) return false;
            is_self = false;
            current = &self.parser.nodes.items[current.parent];
        }
    }

    // ------------------------------------------------------------------
    // JSON primitives
    // ------------------------------------------------------------------

    fn raw(self: *EmitContext, s: []const u8) !void {
        try self.buf.appendSlice(s);
    }

    /// Write a JSON string with quotes, no entity decoding.
    fn jsonStr(self: *EmitContext, s: []const u8) !void {
        try self.buf.append('"');
        try self.writeJsonStr(s);
        try self.buf.append('"');
    }

    /// Write a JSON string with quotes, lowercased.
    fn jsonStrLower(self: *EmitContext, s: []const u8) !void {
        try self.buf.append('"');
        for (s) |c| try writeJsonChar(self.buf, p.toLower(c));
        try self.buf.append('"');
    }

    /// Write JSON string content (no quotes).
    fn writeJsonStr(self: *EmitContext, s: []const u8) !void {
        for (s) |c| try writeJsonChar(self.buf, c);
    }

    /// Write a JSON string with quotes, decoding HTML entities (text mode).
    fn jsonStrDecoded(self: *EmitContext, s: []const u8) !void {
        try self.buf.append('"');
        try self.writeJsonStrDecoded(s);
        try self.buf.append('"');
    }

    /// Write a JSON string with quotes, decoding HTML entities (attribute mode).
    fn jsonStrDecodedAttr(self: *EmitContext, s: []const u8) !void {
        try self.buf.append('"');
        try self.writeJsonStrDecodedMode(s, .attribute);
        try self.buf.append('"');
    }

    /// Write entity-decoded, JSON-escaped text (no quotes).
    fn writeJsonStrDecoded(self: *EmitContext, s: []const u8) !void {
        try self.writeJsonStrDecodedMode(s, .text);
    }

    fn writeJsonStrDecodedMode(self: *EmitContext, s: []const u8, mode: EntityDecodeMode) !void {
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '&') {
                if (decodeMultiCodepointEntity(s[i..])) |result| {
                    try self.buf.appendSlice(result.utf8);
                    i += result.consumed;
                    continue;
                }
                const result = decodeEntity(s[i..], mode);
                if (result.codepoint) |cp| {
                    try writeUtf8JsonChar(self.buf, cp);
                    i += result.consumed;
                    continue;
                }
            }
            try writeJsonChar(self.buf, s[i]);
            i += 1;
        }
    }
};

// ======================================================================
// JSON character escaping
// ======================================================================

fn writeJsonChar(buf: *std.ArrayList(u8), c: u8) !void {
    switch (c) {
        '"' => try buf.appendSlice("\\\""),
        '\\' => try buf.appendSlice("\\\\"),
        '\n' => try buf.appendSlice("\\n"),
        '\r' => try buf.appendSlice("\\r"),
        '\t' => try buf.appendSlice("\\t"),
        0x08 => try buf.appendSlice("\\b"),
        0x0c => try buf.appendSlice("\\f"),
        else => {
            if (c < 0x20) {
                try buf.appendSlice("\\u00");
                const hi: u8 = c >> 4;
                const lo: u8 = c & 0x0f;
                try buf.append(hexDigit(hi));
                try buf.append(hexDigit(lo));
            } else {
                try buf.append(c);
            }
        },
    }
}

fn writeUtf8JsonChar(buf: *std.ArrayList(u8), cp: u21) !void {
    if (cp < 0x80) {
        try writeJsonChar(buf, @intCast(cp));
        return;
    }
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &utf8) catch return;
    for (utf8[0..len]) |b| try buf.append(b);
}

fn hexDigit(v: u8) u8 {
    return if (v < 10) '0' + v else 'a' + v - 10;
}

// ======================================================================
// HTML entity decoding
// ======================================================================

const EntityResult = struct {
    codepoint: ?u21,
    consumed: usize,
};

const EntityDecodeMode = enum {
    text,
    attribute,
};

const MultiCodepointEntityResult = struct {
    utf8: []const u8,
    consumed: usize,
};

fn decodeMultiCodepointEntity(s: []const u8) ?MultiCodepointEntityResult {
    const entries = [_]struct { name: []const u8, utf8: []const u8 }{
        .{ .name = "&NotEqualTilde;", .utf8 = "\u{2242}\u{0338}" },
        .{ .name = "&ThickSpace;", .utf8 = "\u{2009}\u{200A}" },
        .{ .name = "&NotSubset;", .utf8 = "\u{2282}\u{20D2}" },
        .{ .name = "&Gopf;", .utf8 = "\u{1D53E}" },
    };
    for (entries) |entry| {
        if (s.len >= entry.name.len and std.mem.eql(u8, s[0..entry.name.len], entry.name)) {
            return .{ .utf8 = entry.utf8, .consumed = entry.name.len };
        }
    }
    return null;
}

fn decodeEntity(s: []const u8, mode: EntityDecodeMode) EntityResult {
    if (s.len < 2) return .{ .codepoint = null, .consumed = 1 };

    if (s[1] == '#') {
        return decodeNumericEntity(s);
    }

    const after_amp = s[1..];

    // Exact match with semicolon
    for (NAMED_ENTITIES) |entry| {
        if (after_amp.len >= entry.name.len and
            std.mem.eql(u8, after_amp[0..entry.name.len], entry.name))
        {
            return .{ .codepoint = entry.cp, .consumed = 1 + entry.name.len };
        }
    }

    // Greedy longest-prefix match without semicolon
    var best: ?struct { cp: u21, consumed: usize } = null;
    for (NAMED_ENTITIES) |entry| {
        const bare = if (entry.name.len > 0 and entry.name[entry.name.len - 1] == ';')
            entry.name[0 .. entry.name.len - 1]
        else
            entry.name;
        if (bare.len == 0) continue;
        if (!isLegacySemicolonlessEntity(bare)) continue;
        if (after_amp.len >= bare.len and
            std.mem.eql(u8, after_amp[0..bare.len], bare))
        {
            const next_idx = bare.len;
            if (mode == .attribute and next_idx < after_amp.len and
                (isAlphaNum(after_amp[next_idx]) or after_amp[next_idx] == '='))
            {
                continue;
            }
            if (best == null or bare.len > best.?.consumed - 1) {
                best = .{ .cp = entry.cp, .consumed = 1 + bare.len };
            }
        }
    }
    if (best) |b| return .{ .codepoint = b.cp, .consumed = b.consumed };

    return .{ .codepoint = null, .consumed = 1 };
}

fn isAlphaNum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
}

fn isLegacySemicolonlessEntity(name: []const u8) bool {
    const legacy = [_][]const u8{
        "AElig",  "AMP",    "Aacute", "Acirc",  "Agrave", "Aring",  "Atilde", "Auml",
        "COPY",   "Ccedil", "ETH",    "Eacute", "Ecirc",  "Egrave", "Euml",   "GT",
        "Iacute", "Icirc",  "Igrave", "Iuml",   "LT",     "Ntilde", "Oacute", "Ocirc",
        "Ograve", "Oslash", "Otilde", "Ouml",   "QUOT",   "REG",    "THORN",  "Uacute",
        "Ucirc",  "Ugrave", "Uuml",   "Yacute", "aacute", "acirc",  "acute",  "aelig",
        "agrave", "amp",    "aring",  "atilde", "auml",   "brvbar", "ccedil", "cedil",
        "cent",   "copy",   "curren", "deg",    "divide", "eacute", "ecirc",  "egrave",
        "eth",    "euml",   "frac12", "frac14", "frac34", "gt",     "iacute", "icirc",
        "iexcl",  "igrave", "iquest", "iuml",   "laquo",  "lt",     "macr",   "micro",
        "middot", "nbsp",   "not",    "ntilde", "oacute", "ocirc",  "ograve", "ordf",
        "ordm",   "oslash", "otilde", "ouml",   "para",   "plusmn", "pound",  "quot",
        "raquo",  "reg",    "sect",   "shy",    "sup1",   "sup2",   "sup3",   "szlig",
        "thorn",  "times",  "uacute", "ucirc",  "ugrave", "uuml",   "yacute", "yen",
        "yuml",
    };
    for (legacy) |entry| {
        if (std.mem.eql(u8, name, entry)) return true;
    }
    return false;
}

fn decodeNumericEntity(s: []const u8) EntityResult {
    if (s.len < 3) return .{ .codepoint = null, .consumed = 1 };

    var i: usize = 2;
    var is_hex = false;
    if (s[i] == 'x' or s[i] == 'X') {
        is_hex = true;
        i += 1;
    }
    if (i >= s.len) return .{ .codepoint = null, .consumed = 1 };

    var val: u32 = 0;
    const start = i;
    while (i < s.len and s[i] != ';') {
        const c = s[i];
        const d: u32 = if (is_hex) blk: {
            if (c >= '0' and c <= '9') break :blk c - '0';
            if (c >= 'a' and c <= 'f') break :blk c - 'a' + 10;
            if (c >= 'A' and c <= 'F') break :blk c - 'A' + 10;
            break;
        } else blk: {
            if (c >= '0' and c <= '9') break :blk c - '0';
            break;
        };
        val = val *| (if (is_hex) @as(u32, 16) else 10) +| d;
        i += 1;
    }

    if (i == start) return .{ .codepoint = null, .consumed = 1 };
    const consumed = if (i < s.len and s[i] == ';') i + 1 else i;

    if (val == 0 or val > 0x10FFFF or (val >= 0xD800 and val <= 0xDFFF)) {
        return .{ .codepoint = 0xFFFD, .consumed = consumed };
    }
    if (mapC1Control(val)) |mapped| {
        return .{ .codepoint = mapped, .consumed = consumed };
    }
    return .{ .codepoint = @intCast(val), .consumed = consumed };
}

fn mapC1Control(value: u32) ?u21 {
    return switch (value) {
        0x80 => 0x20AC, 0x82 => 0x201A, 0x83 => 0x0192, 0x84 => 0x201E,
        0x85 => 0x2026, 0x86 => 0x2020, 0x87 => 0x2021, 0x88 => 0x02C6,
        0x89 => 0x2030, 0x8A => 0x0160, 0x8B => 0x2039, 0x8C => 0x0152,
        0x8E => 0x017D, 0x91 => 0x2018, 0x92 => 0x2019, 0x93 => 0x201C,
        0x94 => 0x201D, 0x95 => 0x2022, 0x96 => 0x2013, 0x97 => 0x2014,
        0x98 => 0x02DC, 0x99 => 0x2122, 0x9A => 0x0161, 0x9B => 0x203A,
        0x9C => 0x0153, 0x9E => 0x017E, 0x9F => 0x0178,
        else => null,
    };
}

// ======================================================================
// SVG / foreign content normalization
// ======================================================================

fn knownMixedCaseSvgTag(tag: []const u8) ?[]const u8 {
    const names = [_][]const u8{
        "altGlyph",          "altGlyphDef",      "altGlyphItem",
        "animateColor",      "animateMotion",    "animateTransform",
        "clipPath",          "feBlend",          "feColorMatrix",
        "feComponentTransfer", "feComposite",    "feConvolveMatrix",
        "feDiffuseLighting", "feDisplacementMap", "feDistantLight",
        "feDropShadow",      "feFlood",          "feFuncA",
        "feFuncB",           "feFuncG",          "feFuncR",
        "feGaussianBlur",    "feImage",          "feMerge",
        "feMergeNode",       "feMorphology",     "feOffset",
        "fePointLight",      "feSpecularLighting", "feSpotLight",
        "feTile",            "feTurbulence",     "foreignObject",
        "glyphRef",          "linearGradient",   "radialGradient",
        "textPath",
    };
    for (names) |name| {
        if (p.eqlIgnoreCase(tag, name)) return name;
    }
    return null;
}

fn foreignAttrName(name: []const u8) ?[]const u8 {
    if (p.eqlIgnoreCase(name, "xlink:href")) return "href";
    if (p.eqlIgnoreCase(name, "xml:lang")) return "lang";
    if (p.eqlIgnoreCase(name, "xml:space")) return "space";
    if (p.eqlIgnoreCase(name, "definitionurl")) return "definitionURL";
    return null;
}

fn knownMixedCaseSvgAttr(name: []const u8) ?[]const u8 {
    const names = [_][]const u8{
        "attributeName",       "attributeType",      "baseFrequency",
        "baseProfile",         "calcMode",           "clipPathUnits",
        "diffuseConstant",     "edgeMode",           "filterUnits",
        "glyphRef",            "gradientTransform",  "gradientUnits",
        "kernelMatrix",        "kernelUnitLength",   "keyPoints",
        "keySplines",          "keyTimes",           "lengthAdjust",
        "limitingConeAngle",   "markerHeight",       "markerUnits",
        "markerWidth",         "maskContentUnits",   "maskUnits",
        "numOctaves",          "pathLength",         "patternContentUnits",
        "patternTransform",    "patternUnits",       "pointsAtX",
        "pointsAtY",           "pointsAtZ",          "preserveAlpha",
        "preserveAspectRatio", "primitiveUnits",     "refX",
        "refY",                "repeatCount",        "repeatDur",
        "requiredExtensions",  "requiredFeatures",   "specularConstant",
        "specularExponent",    "spreadMethod",       "startOffset",
        "stdDeviation",        "stitchTiles",        "surfaceScale",
        "systemLanguage",      "tableValues",        "targetX",
        "targetY",             "textLength",         "viewBox",
        "viewTarget",          "xChannelSelector",   "yChannelSelector",
        "zoomAndPan",
    };
    for (names) |known| {
        if (p.eqlIgnoreCase(name, known)) return known;
    }
    return null;
}

// ======================================================================
// Root selection
// ======================================================================

fn findHtmlRoot(parser: *const p.Parser) ?u32 {
    for (parser.nodes.items, 0..) |node, i| {
        if (node.parent == p.NONE and node.kind == .element and p.eqlIgnoreCase(node.tag, "html")) {
            return @intCast(i);
        }
    }
    return null;
}

// ======================================================================
// Named entities table
// ======================================================================

const NAMED_ENTITIES = [_]struct { name: []const u8, cp: u21 }{
    .{ .name = "amp;", .cp = '&' },
    .{ .name = "AMP;", .cp = '&' },
    .{ .name = "lt;", .cp = '<' },
    .{ .name = "LT;", .cp = '<' },
    .{ .name = "gt;", .cp = '>' },
    .{ .name = "GT;", .cp = '>' },
    .{ .name = "quot;", .cp = '"' },
    .{ .name = "apos;", .cp = '\'' },
    .{ .name = "nbsp;", .cp = 0x00A0 },
    .{ .name = "iexcl;", .cp = 0x00A1 },
    .{ .name = "cent;", .cp = 0x00A2 },
    .{ .name = "pound;", .cp = 0x00A3 },
    .{ .name = "curren;", .cp = 0x00A4 },
    .{ .name = "yen;", .cp = 0x00A5 },
    .{ .name = "brvbar;", .cp = 0x00A6 },
    .{ .name = "sect;", .cp = 0x00A7 },
    .{ .name = "uml;", .cp = 0x00A8 },
    .{ .name = "copy;", .cp = 0x00A9 },
    .{ .name = "ordf;", .cp = 0x00AA },
    .{ .name = "laquo;", .cp = 0x00AB },
    .{ .name = "not;", .cp = 0x00AC },
    .{ .name = "shy;", .cp = 0x00AD },
    .{ .name = "reg;", .cp = 0x00AE },
    .{ .name = "macr;", .cp = 0x00AF },
    .{ .name = "deg;", .cp = 0x00B0 },
    .{ .name = "plusmn;", .cp = 0x00B1 },
    .{ .name = "sup2;", .cp = 0x00B2 },
    .{ .name = "sup3;", .cp = 0x00B3 },
    .{ .name = "acute;", .cp = 0x00B4 },
    .{ .name = "micro;", .cp = 0x00B5 },
    .{ .name = "para;", .cp = 0x00B6 },
    .{ .name = "middot;", .cp = 0x00B7 },
    .{ .name = "cedil;", .cp = 0x00B8 },
    .{ .name = "sup1;", .cp = 0x00B9 },
    .{ .name = "ordm;", .cp = 0x00BA },
    .{ .name = "raquo;", .cp = 0x00BB },
    .{ .name = "frac14;", .cp = 0x00BC },
    .{ .name = "frac12;", .cp = 0x00BD },
    .{ .name = "frac34;", .cp = 0x00BE },
    .{ .name = "iquest;", .cp = 0x00BF },
    .{ .name = "Agrave;", .cp = 0x00C0 },
    .{ .name = "Aacute;", .cp = 0x00C1 },
    .{ .name = "Acirc;", .cp = 0x00C2 },
    .{ .name = "Atilde;", .cp = 0x00C3 },
    .{ .name = "Auml;", .cp = 0x00C4 },
    .{ .name = "Aring;", .cp = 0x00C5 },
    .{ .name = "AElig;", .cp = 0x00C6 },
    .{ .name = "Ccedil;", .cp = 0x00C7 },
    .{ .name = "Egrave;", .cp = 0x00C8 },
    .{ .name = "Eacute;", .cp = 0x00C9 },
    .{ .name = "Ecirc;", .cp = 0x00CA },
    .{ .name = "Euml;", .cp = 0x00CB },
    .{ .name = "Igrave;", .cp = 0x00CC },
    .{ .name = "Iacute;", .cp = 0x00CD },
    .{ .name = "Icirc;", .cp = 0x00CE },
    .{ .name = "Iuml;", .cp = 0x00CF },
    .{ .name = "ETH;", .cp = 0x00D0 },
    .{ .name = "Ntilde;", .cp = 0x00D1 },
    .{ .name = "Ograve;", .cp = 0x00D2 },
    .{ .name = "Oacute;", .cp = 0x00D3 },
    .{ .name = "Ocirc;", .cp = 0x00D4 },
    .{ .name = "Otilde;", .cp = 0x00D5 },
    .{ .name = "Ouml;", .cp = 0x00D6 },
    .{ .name = "times;", .cp = 0x00D7 },
    .{ .name = "Oslash;", .cp = 0x00D8 },
    .{ .name = "Ugrave;", .cp = 0x00D9 },
    .{ .name = "Uacute;", .cp = 0x00DA },
    .{ .name = "Ucirc;", .cp = 0x00DB },
    .{ .name = "Uuml;", .cp = 0x00DC },
    .{ .name = "Yacute;", .cp = 0x00DD },
    .{ .name = "THORN;", .cp = 0x00DE },
    .{ .name = "szlig;", .cp = 0x00DF },
    .{ .name = "agrave;", .cp = 0x00E0 },
    .{ .name = "aacute;", .cp = 0x00E1 },
    .{ .name = "acirc;", .cp = 0x00E2 },
    .{ .name = "atilde;", .cp = 0x00E3 },
    .{ .name = "auml;", .cp = 0x00E4 },
    .{ .name = "aring;", .cp = 0x00E5 },
    .{ .name = "aelig;", .cp = 0x00E6 },
    .{ .name = "ccedil;", .cp = 0x00E7 },
    .{ .name = "egrave;", .cp = 0x00E8 },
    .{ .name = "eacute;", .cp = 0x00E9 },
    .{ .name = "ecirc;", .cp = 0x00EA },
    .{ .name = "euml;", .cp = 0x00EB },
    .{ .name = "igrave;", .cp = 0x00EC },
    .{ .name = "iacute;", .cp = 0x00ED },
    .{ .name = "icirc;", .cp = 0x00EE },
    .{ .name = "iuml;", .cp = 0x00EF },
    .{ .name = "eth;", .cp = 0x00F0 },
    .{ .name = "ntilde;", .cp = 0x00F1 },
    .{ .name = "ograve;", .cp = 0x00F2 },
    .{ .name = "oacute;", .cp = 0x00F3 },
    .{ .name = "ocirc;", .cp = 0x00F4 },
    .{ .name = "otilde;", .cp = 0x00F5 },
    .{ .name = "ouml;", .cp = 0x00F6 },
    .{ .name = "divide;", .cp = 0x00F7 },
    .{ .name = "oslash;", .cp = 0x00F8 },
    .{ .name = "ugrave;", .cp = 0x00F9 },
    .{ .name = "uacute;", .cp = 0x00FA },
    .{ .name = "ucirc;", .cp = 0x00FB },
    .{ .name = "uuml;", .cp = 0x00FC },
    .{ .name = "yacute;", .cp = 0x00FD },
    .{ .name = "thorn;", .cp = 0x00FE },
    .{ .name = "yuml;", .cp = 0x00FF },
    .{ .name = "fnof;", .cp = 0x0192 },
    .{ .name = "Alpha;", .cp = 0x0391 },
    .{ .name = "Beta;", .cp = 0x0392 },
    .{ .name = "Gamma;", .cp = 0x0393 },
    .{ .name = "Delta;", .cp = 0x0394 },
    .{ .name = "Epsilon;", .cp = 0x0395 },
    .{ .name = "Zeta;", .cp = 0x0396 },
    .{ .name = "Eta;", .cp = 0x0397 },
    .{ .name = "Theta;", .cp = 0x0398 },
    .{ .name = "Iota;", .cp = 0x0399 },
    .{ .name = "Kappa;", .cp = 0x039A },
    .{ .name = "Lambda;", .cp = 0x039B },
    .{ .name = "Mu;", .cp = 0x039C },
    .{ .name = "Nu;", .cp = 0x039D },
    .{ .name = "Xi;", .cp = 0x039E },
    .{ .name = "Omicron;", .cp = 0x039F },
    .{ .name = "Pi;", .cp = 0x03A0 },
    .{ .name = "Rho;", .cp = 0x03A1 },
    .{ .name = "Sigma;", .cp = 0x03A3 },
    .{ .name = "Tau;", .cp = 0x03A4 },
    .{ .name = "Upsilon;", .cp = 0x03A5 },
    .{ .name = "Phi;", .cp = 0x03A6 },
    .{ .name = "Chi;", .cp = 0x03A7 },
    .{ .name = "Psi;", .cp = 0x03A8 },
    .{ .name = "Omega;", .cp = 0x03A9 },
    .{ .name = "alpha;", .cp = 0x03B1 },
    .{ .name = "beta;", .cp = 0x03B2 },
    .{ .name = "gamma;", .cp = 0x03B3 },
    .{ .name = "delta;", .cp = 0x03B4 },
    .{ .name = "epsilon;", .cp = 0x03B5 },
    .{ .name = "zeta;", .cp = 0x03B6 },
    .{ .name = "eta;", .cp = 0x03B7 },
    .{ .name = "theta;", .cp = 0x03B8 },
    .{ .name = "iota;", .cp = 0x03B9 },
    .{ .name = "kappa;", .cp = 0x03BA },
    .{ .name = "lambda;", .cp = 0x03BB },
    .{ .name = "mu;", .cp = 0x03BC },
    .{ .name = "nu;", .cp = 0x03BD },
    .{ .name = "xi;", .cp = 0x03BE },
    .{ .name = "omicron;", .cp = 0x03BF },
    .{ .name = "pi;", .cp = 0x03C0 },
    .{ .name = "rho;", .cp = 0x03C1 },
    .{ .name = "sigmaf;", .cp = 0x03C2 },
    .{ .name = "sigma;", .cp = 0x03C3 },
    .{ .name = "tau;", .cp = 0x03C4 },
    .{ .name = "upsilon;", .cp = 0x03C5 },
    .{ .name = "phi;", .cp = 0x03C6 },
    .{ .name = "chi;", .cp = 0x03C7 },
    .{ .name = "psi;", .cp = 0x03C8 },
    .{ .name = "omega;", .cp = 0x03C9 },
    .{ .name = "thetasym;", .cp = 0x03D1 },
    .{ .name = "upsih;", .cp = 0x03D2 },
    .{ .name = "piv;", .cp = 0x03D6 },
    .{ .name = "ensp;", .cp = 0x2002 },
    .{ .name = "emsp;", .cp = 0x2003 },
    .{ .name = "thinsp;", .cp = 0x2009 },
    .{ .name = "zwnj;", .cp = 0x200C },
    .{ .name = "zwj;", .cp = 0x200D },
    .{ .name = "lrm;", .cp = 0x200E },
    .{ .name = "rlm;", .cp = 0x200F },
    .{ .name = "ndash;", .cp = 0x2013 },
    .{ .name = "mdash;", .cp = 0x2014 },
    .{ .name = "lsquo;", .cp = 0x2018 },
    .{ .name = "rsquo;", .cp = 0x2019 },
    .{ .name = "sbquo;", .cp = 0x201A },
    .{ .name = "ldquo;", .cp = 0x201C },
    .{ .name = "rdquo;", .cp = 0x201D },
    .{ .name = "bdquo;", .cp = 0x201E },
    .{ .name = "dagger;", .cp = 0x2020 },
    .{ .name = "Dagger;", .cp = 0x2021 },
    .{ .name = "bull;", .cp = 0x2022 },
    .{ .name = "hellip;", .cp = 0x2026 },
    .{ .name = "permil;", .cp = 0x2030 },
    .{ .name = "prime;", .cp = 0x2032 },
    .{ .name = "Prime;", .cp = 0x2033 },
    .{ .name = "lsaquo;", .cp = 0x2039 },
    .{ .name = "rsaquo;", .cp = 0x203A },
    .{ .name = "oline;", .cp = 0x203E },
    .{ .name = "frasl;", .cp = 0x2044 },
    .{ .name = "euro;", .cp = 0x20AC },
    .{ .name = "image;", .cp = 0x2111 },
    .{ .name = "weierp;", .cp = 0x2118 },
    .{ .name = "real;", .cp = 0x211C },
    .{ .name = "trade;", .cp = 0x2122 },
    .{ .name = "alefsym;", .cp = 0x2135 },
    .{ .name = "larr;", .cp = 0x2190 },
    .{ .name = "uarr;", .cp = 0x2191 },
    .{ .name = "rarr;", .cp = 0x2192 },
    .{ .name = "darr;", .cp = 0x2193 },
    .{ .name = "harr;", .cp = 0x2194 },
    .{ .name = "crarr;", .cp = 0x21B5 },
    .{ .name = "lArr;", .cp = 0x21D0 },
    .{ .name = "uArr;", .cp = 0x21D1 },
    .{ .name = "rArr;", .cp = 0x21D2 },
    .{ .name = "dArr;", .cp = 0x21D3 },
    .{ .name = "hArr;", .cp = 0x21D4 },
    .{ .name = "forall;", .cp = 0x2200 },
    .{ .name = "part;", .cp = 0x2202 },
    .{ .name = "exist;", .cp = 0x2203 },
    .{ .name = "empty;", .cp = 0x2205 },
    .{ .name = "nabla;", .cp = 0x2207 },
    .{ .name = "isin;", .cp = 0x2208 },
    .{ .name = "notin;", .cp = 0x2209 },
    .{ .name = "ni;", .cp = 0x220B },
    .{ .name = "prod;", .cp = 0x220F },
    .{ .name = "sum;", .cp = 0x2211 },
    .{ .name = "minus;", .cp = 0x2212 },
    .{ .name = "lowast;", .cp = 0x2217 },
    .{ .name = "radic;", .cp = 0x221A },
    .{ .name = "prop;", .cp = 0x221D },
    .{ .name = "infin;", .cp = 0x221E },
    .{ .name = "ang;", .cp = 0x2220 },
    .{ .name = "and;", .cp = 0x2227 },
    .{ .name = "or;", .cp = 0x2228 },
    .{ .name = "cap;", .cp = 0x2229 },
    .{ .name = "cup;", .cp = 0x222A },
    .{ .name = "int;", .cp = 0x222B },
    .{ .name = "there4;", .cp = 0x2234 },
    .{ .name = "sim;", .cp = 0x223C },
    .{ .name = "cong;", .cp = 0x2245 },
    .{ .name = "asymp;", .cp = 0x2248 },
    .{ .name = "ne;", .cp = 0x2260 },
    .{ .name = "equiv;", .cp = 0x2261 },
    .{ .name = "le;", .cp = 0x2264 },
    .{ .name = "ge;", .cp = 0x2265 },
    .{ .name = "sub;", .cp = 0x2282 },
    .{ .name = "sup;", .cp = 0x2283 },
    .{ .name = "nsub;", .cp = 0x2284 },
    .{ .name = "sube;", .cp = 0x2286 },
    .{ .name = "supe;", .cp = 0x2287 },
    .{ .name = "oplus;", .cp = 0x2295 },
    .{ .name = "otimes;", .cp = 0x2297 },
    .{ .name = "perp;", .cp = 0x22A5 },
    .{ .name = "sdot;", .cp = 0x22C5 },
    .{ .name = "lceil;", .cp = 0x2308 },
    .{ .name = "rceil;", .cp = 0x2309 },
    .{ .name = "lfloor;", .cp = 0x230A },
    .{ .name = "rfloor;", .cp = 0x230B },
    .{ .name = "lang;", .cp = 0x2329 },
    .{ .name = "rang;", .cp = 0x232A },
    .{ .name = "loz;", .cp = 0x25CA },
    .{ .name = "spades;", .cp = 0x2660 },
    .{ .name = "clubs;", .cp = 0x2663 },
    .{ .name = "hearts;", .cp = 0x2665 },
    .{ .name = "diams;", .cp = 0x2666 },
    .{ .name = "OElig;", .cp = 0x0152 },
    .{ .name = "oelig;", .cp = 0x0153 },
    .{ .name = "Scaron;", .cp = 0x0160 },
    .{ .name = "scaron;", .cp = 0x0161 },
    .{ .name = "Yuml;", .cp = 0x0178 },
    .{ .name = "circ;", .cp = 0x02C6 },
    .{ .name = "tilde;", .cp = 0x02DC },
};
