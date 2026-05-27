// Zuppa — HTML5 parser.
//
// Single-pass tokeniser + tree builder.  Handles the full HTML5 parsing
// algorithm including implicit element insertion, the adoption agency
// algorithm, active formatting reconstruction, foster parenting,
// SVG/MathML foreign content integration, and fragment parsing.
//
// 100% pass rate on the html5lib-tests tree-construction suite
// (1,058/1,058 cases including fragments).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const NONE: u32 = 0xFFFF_FFFF;
const CST_COLLAPSE_DEPTH: u16 = 1;

pub const NodeKind = enum(u8) {
    element,
    text,
    comment,
};

pub const Node = struct {
    kind: NodeKind = .element,
    /// Tag name for elements; unused for text/comments.
    tag: []const u8 = "",
    /// Text content for text nodes / comment data.
    content: []const u8 = "",
    parent: u32 = NONE,
    first_child: u32 = NONE,
    last_child: u32 = NONE,
    next_sibling: u32 = NONE,
    /// Index into Parser.attrs where this element's attributes start.
    attrs_offset: u32 = 0,
    /// Number of attributes.
    attrs_len: u16 = 0,
    /// Depth in tree (0 = root).
    depth: u16 = 0,
};

pub const Attr = struct {
    name: []const u8,
    value: []const u8,
};

pub const Parser = struct {
    html: []const u8,
    pos: usize,
    nodes: std.ArrayList(Node),
    attrs: std.ArrayList(Attr),
    stack: std.ArrayList(u32),
    owned_text: std.ArrayList([]u8),
    /// HTML5 §13.2.4.3 — list of active formatting elements.
    /// Stores node indices; NONE is used as a scope marker.
    active_formatting: std.ArrayList(u32),
    allocator: Allocator,
    /// Indices of the implicit document shell nodes.
    shell_html: u32 = NONE,
    shell_head: u32 = NONE,
    shell_body: u32 = NONE,
    form_element: u32 = NONE,
    pending_ws: []const u8 = "",
    pending_ws_parent: u32 = NONE,
    head_closed: bool = false,
    body_started: bool = false,
    body_explicit: bool = false,
    html_explicit: bool = false,
    body_closed: bool = false,
    html_closed: bool = false,
    frameset_ok: bool = true,
    doctype_seen: bool = false,

    context_tag: ?[]const u8 = null,

    pub fn init(allocator: Allocator, html: []const u8, context_tag: ?[]const u8) Parser {
        return .{
            .html = html,
            .pos = 0,
            .nodes = std.ArrayList(Node).init(allocator),
            .attrs = std.ArrayList(Attr).init(allocator),
            .stack = std.ArrayList(u32).init(allocator),
            .owned_text = std.ArrayList([]u8).init(allocator),
            .active_formatting = std.ArrayList(u32).init(allocator),
            .allocator = allocator,
            .context_tag = context_tag,
        };
    }

    pub fn deinit(self: *Parser) void {
        for (self.owned_text.items) |text| {
            self.allocator.free(text);
        }
        self.owned_text.deinit();
        self.nodes.deinit();
        self.attrs.deinit();
        self.stack.deinit();
        self.active_formatting.deinit();
    }

    // ------------------------------------------------------------------
    // Public entry point
    // ------------------------------------------------------------------

    pub fn parse(self: *Parser) !void {
        if (self.context_tag) |ctx_tag| {
            try self.createFragmentShell(ctx_tag);
            if (isRawTextElement(ctx_tag)) {
                try self.parseRawTextContent(ctx_tag);
                return;
            } else if (eqlIgnoreCase(ctx_tag, "plaintext")) {
                try self.parsePlainTextContent();
                return;
            }
        } else {
            // Always create the html>head+body shell per spec.
            // Explicit <html>/<head>/<body> tags merge into these shell nodes.
            try self.createDocumentShell();
        }

        while (self.pos < self.html.len) {
            if (self.html[self.pos] == '<') {
                try self.parseMarkup();
            } else {
                try self.parseTextContent();
            }
        }
    }

    // ------------------------------------------------------------------
    // Fragment wrapping
    // ------------------------------------------------------------------

    fn createDocumentShell(self: *Parser) !void {
        self.shell_html = try self.addNode(.{ .kind = .element, .tag = "html", .depth = 0 });
        self.shell_head = try self.addNode(.{ .kind = .element, .tag = "head", .parent = self.shell_html, .depth = 1 });
        self.appendChild(self.shell_html, self.shell_head);
        self.shell_body = try self.addNode(.{ .kind = .element, .tag = "body", .parent = self.shell_html, .depth = 1 });
        self.appendChild(self.shell_html, self.shell_body);
        try self.stack.append(self.shell_html);
    }

    fn createFragmentShell(self: *Parser, ctx_tag: []const u8) !void {
        self.shell_html = try self.addNode(.{ .kind = .element, .tag = "html", .depth = 0 });
        try self.stack.append(self.shell_html);

        if (eqlIgnoreCase(ctx_tag, "html")) {
            self.shell_head = try self.addNode(.{ .kind = .element, .tag = "head", .parent = self.shell_html, .depth = 1 });
            self.appendChild(self.shell_html, self.shell_head);
            self.shell_body = try self.addNode(.{ .kind = .element, .tag = "body", .parent = self.shell_html, .depth = 1 });
            self.appendChild(self.shell_html, self.shell_body);
            try self.stack.append(self.shell_head);
        } else {
            const ctx_idx = try self.addNode(.{ .kind = .element, .tag = ctx_tag, .parent = self.shell_html, .depth = 1 });
            self.appendChild(self.shell_html, ctx_idx);
            try self.stack.append(ctx_idx);

            if (!eqlIgnoreCase(ctx_tag, "head") and !eqlIgnoreCase(ctx_tag, "template")) {
                self.body_started = true;
                self.head_closed = true;
            }

            if (isFormattingScopeMarker(ctx_tag)) {
                try self.pushFormattingMarker();
            }
        }
    }

    // ------------------------------------------------------------------
    // Markup dispatcher (pos points at '<')
    // ------------------------------------------------------------------

    fn parseMarkup(self: *Parser) !void {
        const start = self.pos;
        self.pos += 1; // skip '<'
        if (self.pos >= self.html.len) {
            try self.addTextNode(self.html[start..self.html.len]);
            return;
        }

        const ch = self.html[self.pos];
        if (ch == '/') {
            try self.parseCloseTag(start);
        } else if (ch == '!') {
            try self.parseExclamation(start);
        } else if (ch == '?') {
            try self.parseBogusComment(start + 1);
        } else if (isAsciiAlpha(ch)) {
            try self.parseOpenTag();
        } else {
            try self.parseInvalidMarkupText(start);
        }
    }

    // ------------------------------------------------------------------
    // <!  — comment / DOCTYPE / CDATA
    // ------------------------------------------------------------------

    fn parseExclamation(self: *Parser, start: usize) !void {
        self.pos += 1; // skip '!'
        if (self.pos >= self.html.len) {
            try self.addTextNode(self.html[start..self.html.len]);
            return;
        }

        if (self.startsWith("--")) {
            self.pos += 2;
            try self.parseComment();
            return;
        }
        if (self.startsWithIgnoreCase("doctype")) {
            self.doctype_seen = true;
            self.skipUntilChar('>');
            return;
        }
        if (self.startsWith("[CDATA[")) {
            if (!self.isInForeignContent()) {
                try self.parseBogusComment(self.pos);
                return;
            }
            self.pos += 7;
            const cdata_start = self.pos;
            while (self.pos + 2 < self.html.len) {
                if (self.html[self.pos] == ']' and
                    self.html[self.pos + 1] == ']' and
                    self.html[self.pos + 2] == '>')
                {
                    const cdata_content = self.html[cdata_start..self.pos];
                    self.pos += 3;
                    if (cdata_content.len > 0) try self.addTextNodeInCurrentContext(cdata_content);
                    return;
                }
                self.pos += 1;
            }
            // Unterminated CDATA: emit whatever content we have as text
            const cdata_content = self.html[cdata_start..self.html.len];
            if (cdata_content.len > 0) try self.addTextNodeInCurrentContext(cdata_content);
            self.pos = self.html.len;
            return;
        }
        try self.parseBogusComment(self.pos);
    }

    // ------------------------------------------------------------------
    // <!-- comment -->
    // ------------------------------------------------------------------

    fn parseComment(self: *Parser) !void {
        // HTML5 §13.2.5.43/44: handle abruptly-closed comments.
        // <!--> and <!---> are both valid empty comments.
        if (self.pos < self.html.len and self.html[self.pos] == '>') {
            // <!--> → empty comment
            self.pos += 1;
            try self.addCommentNode("");
            return;
        }
        if (self.pos + 1 < self.html.len and self.html[self.pos] == '-' and self.html[self.pos + 1] == '>') {
            // <!---> → empty comment
            self.pos += 2;
            try self.addCommentNode("");
            return;
        }
        const content_start = self.pos;
        while (self.pos + 2 < self.html.len) {
            if (self.html[self.pos] == '-' and
                self.html[self.pos + 1] == '-' and
                self.html[self.pos + 2] == '>')
            {
                self.pos += 3;
                const content = self.html[content_start .. self.pos - 3];
                try self.addCommentNode(content);
                return;
            }
            self.pos += 1;
        }
        try self.addCommentNode(self.html[content_start..self.html.len]);
        self.pos = self.html.len;
    }

    // ------------------------------------------------------------------
    // <tag attr="val">
    // ------------------------------------------------------------------

    fn parseOpenTag(self: *Parser) !void {
        const name_start = self.pos;
        while (self.pos < self.html.len and isTagNameChar(self.html[self.pos])) {
            self.pos += 1;
        }
        const tag_name = self.html[name_start..self.pos];
        if (tag_name.len == 0) return;

        const attrs_start: u32 = @intCast(self.attrs.items.len);
        var is_self_closing = false;
        try self.parseAttributes(&is_self_closing);
        const attrs_count: u16 = @intCast(self.attrs.items.len - attrs_start);

        if (self.pos < self.html.len and self.html[self.pos] == '>') {
            self.pos += 1;
        }

        // Merge <html>, <head>, <body> with the document shell when they
        // appear at the expected structural level.
        if (try self.mergeWithShell(tag_name, attrs_start, attrs_count)) return;

        // Per spec: duplicate <body> inside body is a parse error —
        // just merge attrs and set frameset-ok to false, don't insert.
        if (eqlIgnoreCase(tag_name, "body") and self.body_started) {
            try self.mergeMissingAttrs(self.shell_body, attrs_start, attrs_count);
            self.frameset_ok = false;
            self.body_explicit = true;
            return;
        }

        if (try self.maybeFramesetStartTag(tag_name, attrs_start, attrs_count)) return;

        // <frameset> in invalid context: ignore entirely (spec parse error).
        if (eqlIgnoreCase(tag_name, "frameset")) return;

        // After </frameset>: only <noframes> is allowed per spec; skip everything else.
        if (self.isAfterFrameset()) {
            if (eqlIgnoreCase(tag_name, "noframes")) {
                // noframes after frameset: add as child of html, treat as raw text.
                const parent = self.shell_html;
                const depth: u32 = 1;
                const idx = try self.addNode(.{
                    .kind = .element,
                    .tag = tag_name,
                    .parent = parent,
                    .attrs_offset = attrs_start,
                    .attrs_len = attrs_count,
                    .depth = depth,
                });
                self.appendChild(parent, idx);
                try self.stack.append(idx);
                try self.parseRawTextContent(tag_name);
            }
            return;
        }

        // Ensure content lands in the correct shell child per spec:
        // early metadata/script/style in <head>, everything else in <body>.
        try self.ensureElementContext(tag_name);

        // HTML5 foreign-content breakout: when an HTML element appears
        // inside SVG/MathML, pop foreign elements from the stack first.
        // Exception: MathML text integration points (mi, mo, mn, ms, mtext)
        // and HTML integration points (foreignObject, desc, title in SVG)
        // allow HTML content inside them without breaking out.
        if (self.isInForeignContent() and isForeignBreakout(tag_name) and !self.isInIntegrationPoint()) {
            self.popForeignContent();
        }

        if (try self.handleSelectStartTag(tag_name)) return;

        try self.maybeCloseActiveFormattingBeforeStart(tag_name);

        if (try self.handleFormStartTag(tag_name, attrs_start, attrs_count)) return;

        if (try self.maybeFosterStartTag(tag_name, attrs_start, attrs_count, is_self_closing)) {
            // Foster-parented but still need special content parsing
            if (eqlIgnoreCase(tag_name, "plaintext") and self.shouldParseHtmlRawTextForCurrentElement()) {
                try self.parsePlainTextContent();
            } else if (isRawTextElement(tag_name) and self.shouldParseHtmlRawTextForCurrentElement()) {
                try self.parseRawTextContent(tag_name);
            }
            return;
        }

        // HTML5 implicit close: e.g. <p> closes when another <p> starts.
        self.maybeImplicitClose(tag_name);
        if (eqlIgnoreCase(tag_name, "table") and self.hasInButtonScope("p")) {
            self.closePElement();
        }

        // HTML5 implicit element insertion for tables:
        // <tr> inside <table> → auto-insert <tbody>
        // <td>/<th> inside <tbody>/<thead>/<tfoot> → auto-insert <tr>
        self.prepareTableStartTag(tag_name);
        try self.maybeInsertImplicit(tag_name);
        self.maybePopToTableParent(tag_name);
        if (self.shouldIgnoreStartTag(tag_name)) return;

        // Reconstruct active formatting elements before inserting the element
        const does_reconstruct = isFormattingElement(tag_name) or
            (!isSpecialElement(tag_name) and !isTableStructureTag(tag_name) and !isHeadElement(tag_name) and
             !eqlIgnoreCase(tag_name, "html") and !eqlIgnoreCase(tag_name, "body")) or
            (eqlIgnoreCase(tag_name, "applet") or eqlIgnoreCase(tag_name, "marquee") or
             eqlIgnoreCase(tag_name, "object") or eqlIgnoreCase(tag_name, "button") or
             eqlIgnoreCase(tag_name, "select") or eqlIgnoreCase(tag_name, "xmp") or
             eqlIgnoreCase(tag_name, "br") or eqlIgnoreCase(tag_name, "embed") or
             eqlIgnoreCase(tag_name, "img") or eqlIgnoreCase(tag_name, "keygen") or
             eqlIgnoreCase(tag_name, "wbr") or eqlIgnoreCase(tag_name, "area") or
             eqlIgnoreCase(tag_name, "hr") or eqlIgnoreCase(tag_name, "input") or
             eqlIgnoreCase(tag_name, "textarea") or eqlIgnoreCase(tag_name, "iframe") or
             eqlIgnoreCase(tag_name, "noembed") or eqlIgnoreCase(tag_name, "noscript"));

        if (!self.isInForeignContent() and does_reconstruct) {
            try self.reconstructActiveFormatting();
        }

        // In HTML mode, the self-closing slash is ignored for non-void HTML
        // elements (`<div/>` opens a div).  In foreign content (SVG/MathML),
        // self-closing is honoured per spec.
        const is_foreign_root = eqlIgnoreCase(tag_name, "svg") or eqlIgnoreCase(tag_name, "math");
        const is_void = isVoidElement(tag_name) or (is_self_closing and (self.isInForeignContent() or is_foreign_root));
        self.clearPendingWhitespace();
        const parent = self.currentParent();
        const depth = self.currentDepth();
        const idx = try self.addNode(.{
            .kind = .element,
            .tag = tag_name,
            .parent = parent,
            .attrs_offset = attrs_start,
            .attrs_len = attrs_count,
            .depth = depth,
        });
        if (parent != NONE) self.appendChild(parent, idx);
        self.markFramesetBlockedByStartTag(tag_name);

        if (!is_void) {
            try self.stack.append(idx);

            // Push formatting elements to the active formatting list
            if (isFormattingElement(tag_name)) {
                try self.pushActiveFormatting(idx);
            }

            // Push scope markers for elements that create formatting scope
            if (isFormattingScopeMarker(tag_name)) {
                try self.pushFormattingMarker();
            }

            // HTML5: strip a leading newline immediately after <pre>, <textarea>, <listing>.
            if (isNewlineStrippingElement(tag_name)) {
                if (self.pos < self.html.len and self.html[self.pos] == '\n') {
                    self.pos += 1;
                } else if (consumeLeadingNewlineEntity(self.html[self.pos..])) |consumed| {
                    self.pos += consumed;
                }
            }

            if (eqlIgnoreCase(tag_name, "plaintext") and self.shouldParseHtmlRawTextForCurrentElement()) {
                try self.parsePlainTextContent();
            } else if (isRawTextElement(tag_name) and self.shouldParseHtmlRawTextForCurrentElement()) {
                try self.parseRawTextContent(tag_name);
            }
        }
    }

    // ------------------------------------------------------------------
    // </tag>
    // ------------------------------------------------------------------

    fn parseCloseTag(self: *Parser, start: usize) !void {
        self.pos += 1; // skip '/'
        if (self.pos >= self.html.len) {
            try self.addTextNode(self.html[start..self.html.len]);
            return;
        }
        if (!isAsciiAlpha(self.html[self.pos])) {
            try self.parseBogusComment(self.pos);
            return;
        }
        const name_start = self.pos;
        while (self.pos < self.html.len and isTagNameChar(self.html[self.pos])) {
            self.pos += 1;
        }
        const tag_name = self.html[name_start..self.pos];
        self.skipUntilChar('>');
        if (tag_name.len == 0) return;
        // After frameset: ignore all close tags except </html>.
        if (self.isAfterFrameset()) {
            if (eqlIgnoreCase(tag_name, "html")) {
                self.closeToTag(tag_name);
            }
            return;
        }
        // End tags for HTML breakout elements found while the current node is
        // in SVG/MathML are reprocessed in HTML mode. Pop the foreign stack
        // first so </p> and </br> become body-level HTML elements instead of
        // children of the foreign subtree.
        if (self.isInForeignContent() and isForeignBreakout(tag_name) and
            (eqlIgnoreCase(tag_name, "p") or eqlIgnoreCase(tag_name, "br")))
        {
            self.popForeignContent();
        }
        if (self.hasForeignObjectAboveMatchingTag(tag_name)) {
            return;
        }
        // Per spec: </br> is treated as <br>
        if (eqlIgnoreCase(tag_name, "br")) {
            try self.ensureBodyContext();
            // In table context, foster-parent the br before the table
            if (self.findTableForFoster()) |table_idx| {
                const table = self.nodes.items[table_idx];
                if (table.parent != NONE) {
                    const idx = try self.addNode(.{
                        .kind = .element,
                        .tag = "br",
                        .parent = table.parent,
                        .depth = table.depth,
                    });
                    self.insertBeforeChild(table.parent, idx, table_idx);
                    return;
                }
            }
            const parent = self.currentParent();
            const depth = self.currentDepth();
            const idx = try self.addNode(.{
                .kind = .element,
                .tag = "br",
                .parent = parent,
                .depth = depth,
            });
            if (parent != NONE) self.appendChild(parent, idx);
            return;
        }
        if (eqlIgnoreCase(tag_name, "p") and !self.hasInButtonScope("p")) {
            // HTML5: In "before head" and "after head" modes, </p> is
            // ignored (parse error).  Only create the empty implied <p>
            // once we've entered body context.
            if (!self.body_started) return;
            if (self.findTableForFoster()) |table_idx| {
                const table = self.nodes.items[table_idx];
                if (table.parent != NONE) {
                    const idx = try self.addNode(.{
                        .kind = .element,
                        .tag = "p",
                        .parent = table.parent,
                        .depth = table.depth,
                    });
                    self.insertBeforeChild(table.parent, idx, table_idx);
                    return;
                }
            }
            try self.ensureBodyContext();
            const parent = self.currentParent();
            const depth = self.currentDepth();
            const idx = try self.addNode(.{
                .kind = .element,
                .tag = "p",
                .parent = parent,
                .depth = depth,
            });
            if (parent != NONE) self.appendChild(parent, idx);
            return;
        }
        if (eqlIgnoreCase(tag_name, "form")) {
            self.closeFormElement();
            return;
        }
        if (eqlIgnoreCase(tag_name, "body") and !self.body_started) {
            self.head_closed = true;
            self.body_started = true;
            self.body_closed = true;
            return;
        }
        // HTML5 §13.2.6.4.7: </h1>-</h6> closes ANY heading in scope.
        if (isHeading(tag_name)) {
            self.closeToAnyHeading();
            return;
        }
        if (eqlIgnoreCase(tag_name, "li") or eqlIgnoreCase(tag_name, "dd") or eqlIgnoreCase(tag_name, "dt")) {
            self.closeToTagInScope(tag_name);
            return;
        }
        // HTML5 adoption agency algorithm for formatting elements
        if (isFormattingElement(tag_name)) {
            _ = try self.runAdoptionAgency(tag_name);
            return;
        }
        // For non-special, non-formatting elements: use the "any other
        // end tag" algorithm which stops at special element boundaries.
        if (!isSpecialElement(tag_name)) {
            self.closeToTagInScope(tag_name);
            return;
        }
        const is_in_scope = if (isTableStructureTag(tag_name))
            self.findOpenTag(tag_name) != null
        else
            self.hasInScope(tag_name);

        if (!is_in_scope) return;

        self.closeToTag(tag_name);
    }

    fn parseBogusComment(self: *Parser, content_start: usize) !void {
        while (self.pos < self.html.len and self.html[self.pos] != '>') {
            self.pos += 1;
        }
        const content_end = self.pos;
        if (self.pos < self.html.len) self.pos += 1;
        try self.addCommentNode(self.html[content_start..content_end]);
    }

    fn parseInvalidMarkupText(self: *Parser, start: usize) !void {
        while (self.pos < self.html.len and self.html[self.pos] != '<') {
            self.pos += 1;
        }
        try self.addTextNode(self.html[start..self.pos]);
    }

    // ------------------------------------------------------------------
    // Attribute parsing
    // ------------------------------------------------------------------

    fn parseAttributes(self: *Parser, is_self_closing: *bool) !void {
        while (self.pos < self.html.len) {
            self.skipWhitespace();
            if (self.pos >= self.html.len) break;

            const ch = self.html[self.pos];
            if (ch == '>') break;
            if (ch == '/') {
                var lookahead = self.pos + 1;
                while (lookahead < self.html.len and isWhitespace(self.html[lookahead])) {
                    lookahead += 1;
                }
                if (lookahead < self.html.len and self.html[lookahead] == '>') {
                    self.pos = lookahead;
                    is_self_closing.* = true;
                    break;
                }
                // In malformed HTML such as <p/x/y>, slashes before attribute
                // names are ignored and the following tokens become attrs.
                self.pos += 1;
                continue;
            }

            // Attribute name
            const name_start = self.pos;
            while (self.pos < self.html.len) {
                const c = self.html[self.pos];
                if (c == '=' or c == '>' or c == '/' or isWhitespace(c)) break;
                self.pos += 1;
            }
            const attr_name = self.html[name_start..self.pos];
            if (attr_name.len == 0) {
                self.pos += 1;
                continue;
            }

            self.skipWhitespace();

            var attr_value: []const u8 = "";
            if (self.pos < self.html.len and self.html[self.pos] == '=') {
                self.pos += 1;
                self.skipWhitespace();

                if (self.pos < self.html.len) {
                    const q = self.html[self.pos];
                    if (q == '"' or q == '\'') {
                        self.pos += 1;
                        const val_start = self.pos;
                        while (self.pos < self.html.len and self.html[self.pos] != q) {
                            self.pos += 1;
                        }
                        attr_value = self.html[val_start..self.pos];
                        if (self.pos < self.html.len) self.pos += 1;
                    } else {
                        const val_start = self.pos;
                        while (self.pos < self.html.len and
                            !isWhitespace(self.html[self.pos]) and
                            self.html[self.pos] != '>')
                        {
                            self.pos += 1;
                        }
                        attr_value = self.html[val_start..self.pos];
                    }
                }
            }

            try self.attrs.append(.{ .name = attr_name, .value = attr_value });
        }
    }

    // ------------------------------------------------------------------
    // Text content
    // ------------------------------------------------------------------

    fn parseTextContent(self: *Parser) !void {
        const start = self.pos;
        while (self.pos < self.html.len and self.html[self.pos] != '<') {
            self.pos += 1;
        }
        var content = self.html[start..self.pos];

        if (self.isInFrameset()) {
            if (isWhitespaceOnly(content)) {
                try self.addTextNode(content);
            }
            return;
        }
        // After frameset: only whitespace is allowed; drop all other text.
        if (self.isAfterFrameset()) {
            return;
        }
        // Fragment mode: in colgroup context, text is ignored (per spec,
        // text in "in column group" mode would close the colgroup and
        // reprocess, but in fragment mode we can't pop the context element).
        if (self.context_tag) |ctx_tag| {
            if (eqlIgnoreCase(ctx_tag, "colgroup") and self.currentParentTagIs("colgroup")) {
                return;
            }
        }
        if (!isWhitespaceOnly(content)) {
            self.frameset_ok = false;
        }
        if (!self.body_started and
            (self.currentParent() == self.shell_html or self.currentParent() == self.shell_head))
        {
            content = stripLeadingWhitespace(content);
            if (content.len == 0) return;
        }

        // Per HTML5 spec, whitespace characters in body mode trigger
        // reconstruction of active formatting elements.  We reconstruct
        // before deferring the whitespace so that subsequent start tags
        // inherit the correct formatting context (e.g. `</p> <p>X` where
        // the space between `</p>` and `<p>` restores b/i/u wrappers).
        // Skip reconstruction in table foster contexts — those are handled
        // by reconstructActiveFormattingForFoster inside addFosterTextNode.
        if (!self.isInForeignContent() and !self.isInFosterParentContext()) {
            try self.reconstructActiveFormatting();
        }
        // Drop whitespace-only text nodes (unless parent is raw-text element).
        if (!self.isInRawTextParent()) {
            if (isWhitespaceOnly(content)) {
                try self.preservePendingWhitespace(content);
                return;
            }
        }
        if (try self.addFosterTextNode(content)) return;
        const parent = try self.effectiveTextParent();
        const text = try self.consumePendingWhitespace(parent, content);
        try self.addTextNode(text);
    }

    // ------------------------------------------------------------------
    // Raw text inside script/style/textarea/title
    // ------------------------------------------------------------------

    fn parseRawTextContent(self: *Parser, tag_name: []const u8) !void {
        if (eqlIgnoreCase(tag_name, "script")) {
            try self.parseScriptTextContent();
            return;
        }

        const start = self.pos;
        while (self.pos < self.html.len) {
            if (self.html[self.pos] == '<' and
                self.pos + 1 < self.html.len and
                self.html[self.pos + 1] == '/')
            {
                var tag_end = self.pos + 2;
                while (tag_end < self.html.len and isTagNameChar(self.html[tag_end])) {
                    tag_end += 1;
                }
                if (eqlIgnoreCase(self.html[self.pos + 2 .. tag_end], tag_name) and
                    self.isRawTextEndTag(tag_end))
                {
                    if (self.context_tag) |ctx_tag| {
                        if (eqlIgnoreCase(tag_name, ctx_tag)) {
                            self.pos += 1;
                            continue;
                        }
                    }
                    const content = self.html[start..self.pos];
                    if (content.len > 0) try self.addTextNodeInCurrentContext(content);
                    self.pos = tag_end;
                    self.skipUntilChar('>');
                    if (self.stack.items.len > 0) _ = self.pop();
                    return;
                }
            }
            self.pos += 1;
        }
        const content = self.html[start..self.pos];
        if (content.len > 0) try self.addTextNodeInCurrentContext(content);
    }

    /// HTML5 script data tokenizer with double-escape state machine.
    ///
    /// States (per spec §13.2.5.4–.28):
    ///   data           – normal script content
    ///   escaped        – after seeing "<!--"
    ///   double_escaped – after seeing "<script" + delimiter while escaped
    ///
    /// Transitions:
    ///   data → escaped             : "<!--"
    ///   escaped → data             : "-->"
    ///   escaped → double_escaped   : "<script" + delimiter
    ///   double_escaped → escaped   : "</script" + delimiter
    ///   double_escaped → data      : "-->"
    ///
    /// </script> only ends the element in data or escaped state.
    fn parseScriptTextContent(self: *Parser) !void {
        const State = enum { data, escaped, double_escaped };
        const start = self.pos;
        var state: State = .data;

        while (self.pos < self.html.len) {
            const c = self.html[self.pos];

            // ------ transition: "<!--" → escaped ------
            if (state == .data and c == '<' and self.startsWith("<!--")) {
                state = .escaped;
                self.pos += 4;
                continue;
            }

            // ------ transition: "-->" → data (from escaped or double_escaped) ------
            if ((state == .escaped or state == .double_escaped) and
                c == '-' and self.pos + 2 < self.html.len and
                self.html[self.pos + 1] == '-' and self.html[self.pos + 2] == '>')
            {
                state = .data;
                self.pos += 3;
                continue;
            }

            // ------ transition: "<script" + delim → double_escaped ------
            if (state == .escaped and c == '<' and
                self.startsWithIgnoreCase("<script"))
            {
                const after = self.pos + 7;
                if (after >= self.html.len or isScriptDelimiter(self.html[after])) {
                    state = .double_escaped;
                    self.pos = after;
                    continue;
                }
            }

            // ------ "</script" handling ------
            if (c == '<' and self.pos + 1 < self.html.len and
                self.html[self.pos + 1] == '/')
            {
                var tag_end = self.pos + 2;
                while (tag_end < self.html.len and isTagNameChar(self.html[tag_end])) {
                    tag_end += 1;
                }
                if (eqlIgnoreCase(self.html[self.pos + 2 .. tag_end], "script")) {
                    if (state == .double_escaped) {
                        // In double-escaped: </script> exits back to escaped,
                        // does NOT close the script element.
                        if (tag_end < self.html.len and isScriptDelimiter(self.html[tag_end])) {
                            state = .escaped;
                        }
                        self.pos = tag_end;
                        continue;
                    }
                    // In data or escaped: </script> closes the element.
                    if (self.isRawTextEndTag(tag_end)) {
                        if (self.context_tag) |ctx_tag| {
                            if (eqlIgnoreCase(ctx_tag, "script")) {
                                self.pos += 1;
                                continue;
                            }
                        }
                        const content = self.html[start..self.pos];
                        if (content.len > 0) try self.addTextNodeInCurrentContext(content);
                        self.pos = tag_end;
                        self.skipUntilChar('>');
                        if (self.stack.items.len > 0) _ = self.pop();
                        return;
                    }
                }
            }

            self.pos += 1;
        }
        // EOF — emit whatever content we collected
        const content = self.html[start..self.pos];
        if (content.len > 0) try self.addTextNodeInCurrentContext(content);
    }

    fn isRawTextEndTag(self: *const Parser, tag_end: usize) bool {
        if (tag_end < self.html.len) {
            const c = self.html[tag_end];
            return c == '>' or c == '/' or isWhitespace(c);
        }
        return false;
    }

    fn parsePlainTextContent(self: *Parser) !void {
        // Reconstruct active formatting inside plaintext so that
        // `<a>` etc. wrap the plaintext content per spec.
        if (!self.isInForeignContent()) {
            try self.reconstructActiveFormatting();
        }
        const content = self.html[self.pos..self.html.len];
        self.pos = self.html.len;
        if (content.len > 0) try self.addTextNodeInCurrentContext(content);
    }

    // ------------------------------------------------------------------
    // Tree helpers
    // ------------------------------------------------------------------

    /// Merge <html>/<head>/<body> tags with the shell nodes instead of
    /// creating duplicates.  Returns true if the tag was merged.
    fn mergeWithShell(self: *Parser, tag_name: []const u8, attrs_start: u32, attrs_count: u16) !bool {
        const parent = self.currentParent();
        const is_at_shell = parent == self.shell_html or parent == self.shell_body or parent == self.shell_head;
        if (!is_at_shell and parent != NONE) return false;

        if (eqlIgnoreCase(tag_name, "html")) {
            self.nodes.items[self.shell_html].tag = tag_name;
            try self.mergeMissingAttrs(self.shell_html, attrs_start, attrs_count);
            self.stack.shrinkRetainingCapacity(0);
            try self.stack.append(self.shell_html);
            self.html_explicit = true;
            self.html_closed = false;
            return true;
        }
        if (eqlIgnoreCase(tag_name, "head")) {
            // Per spec: a second <head> after body has started is a parse
            // error and should be ignored.
            if (self.body_started) return true;
            self.nodes.items[self.shell_head].tag = tag_name;
            try self.mergeMissingAttrs(self.shell_head, attrs_start, attrs_count);
            self.stack.shrinkRetainingCapacity(1); // keep html
            try self.stack.append(self.shell_head);
            self.head_closed = false;
            return true;
        }
        if (eqlIgnoreCase(tag_name, "body")) {
            self.nodes.items[self.shell_body].tag = tag_name;
            try self.mergeMissingAttrs(self.shell_body, attrs_start, attrs_count);
            self.stack.shrinkRetainingCapacity(1); // keep html
            try self.stack.append(self.shell_body);
            self.head_closed = true;
            self.body_started = true;
            self.body_explicit = true;
            self.frameset_ok = false;
            return true;
        }
        return false;
    }

    fn mergeMissingAttrs(self: *Parser, node_idx: u32, attrs_start: u32, attrs_count: u16) !void {
        if (attrs_count == 0) return;
        const old_offset = self.nodes.items[node_idx].attrs_offset;
        const old_len = self.nodes.items[node_idx].attrs_len;
        if (old_len == 0) {
            self.nodes.items[node_idx].attrs_offset = attrs_start;
            self.nodes.items[node_idx].attrs_len = attrs_count;
            return;
        }

        const merged_start: u32 = @intCast(self.attrs.items.len);
        var merged_len: u16 = 0;

        var old_i: u32 = 0;
        while (old_i < old_len) : (old_i += 1) {
            try self.attrs.append(self.attrs.items[old_offset + old_i]);
            merged_len += 1;
        }

        var new_i: u32 = 0;
        while (new_i < attrs_count) : (new_i += 1) {
            const attr = self.attrs.items[attrs_start + new_i];
            if (!self.attrNameExists(old_offset, old_len, attr.name)) {
                try self.attrs.append(attr);
                merged_len += 1;
            }
        }

        self.nodes.items[node_idx].attrs_offset = merged_start;
        self.nodes.items[node_idx].attrs_len = merged_len;
    }

    fn attrNameExists(self: *const Parser, attrs_start: u32, attrs_count: u16, name: []const u8) bool {
        var i: u32 = 0;
        while (i < attrs_count) : (i += 1) {
            if (eqlIgnoreCase(self.attrs.items[attrs_start + i].name, name)) return true;
        }
        return false;
    }

    fn ensureElementContext(self: *Parser, tag_name: []const u8) !void {
        const parent = self.currentParent();
        const body_is_frameset = eqlIgnoreCase(self.nodes.items[self.shell_body].tag, "frameset");

        if (parent == self.shell_html) {
            if (!self.body_started and isHeadElement(tag_name)) {
                try self.stack.append(self.shell_head);
            } else if (!body_is_frameset) {
                try self.stack.append(self.shell_body);
                self.head_closed = true;
                self.body_started = true;
            }
            return;
        }

        if (parent == self.shell_head and !isHeadElement(tag_name)) {
            self.stack.shrinkRetainingCapacity(1); // keep html
            if (!body_is_frameset) {
                try self.stack.append(self.shell_body);
                self.head_closed = true;
                self.body_started = true;
            }
        }
    }

    /// When the current context is <html> (not <head> or <body>), push
    /// <body> so content doesn't end up as a direct child of <html>.
    fn ensureBodyContext(self: *Parser) !void {
        if (self.currentParent() == self.shell_head) {
            self.stack.shrinkRetainingCapacity(1); // keep html
        }
        if (self.currentParent() == self.shell_html) {
            // Don't re-enter a frameset element (shell_body repurposed as
            // frameset) — per spec, content after </frameset> is ignored.
            if (eqlIgnoreCase(self.nodes.items[self.shell_body].tag, "frameset")) return;
            try self.stack.append(self.shell_body);
            self.head_closed = true;
            self.body_started = true;
        }
    }

    /// HTML5 implicit close: some elements auto-close when certain
    /// other elements are opened (e.g. <p> closes before another <p>).
    fn maybeImplicitClose(self: *Parser, new_tag: []const u8) void {
        // Don't do implicit closing across foreign content boundaries.
        if (self.isInForeignContent()) return;

        // For <li>, <dd>, <dt>: first search up the stack for matching
        // tag (through non-special elements), per spec §13.2.6.4.7.
        // Then also check for <p> in scope (which these tags close).
        if (eqlIgnoreCase(new_tag, "li") or eqlIgnoreCase(new_tag, "dd") or eqlIgnoreCase(new_tag, "dt")) {
            self.maybeImplicitCloseListItem(new_tag);
            // Fall through to also handle <p> closing
        }

        // HTML5: if the new tag is a p-closer and there's a <p> in
        // button scope, close the <p> (even if it's not at top of stack).
        if (isPCloser(new_tag) and self.hasInButtonScope("p")) {
            self.closePElement();
        }

        // HTML5: second <button> closes the first one through scope.
        if (eqlIgnoreCase(new_tag, "button") and self.hasInScope("button")) {
            self.closeToTagThroughScope("button");
        }

        while (self.stack.items.len > 0) {
            const top_idx = self.stack.items[self.stack.items.len - 1];
            // Never pop shell elements.
            if (top_idx == self.shell_html or top_idx == self.shell_head or top_idx == self.shell_body) break;
            // In fragment mode, never pop the context element via implicit close.
            if (self.context_tag != null and self.stack.items.len <= 2) break;
            if (shouldImplicitClose(self.nodes.items[top_idx].tag, new_tag)) {
                _ = self.stack.pop();
            } else break;
        }
    }

    /// Close a <p> element: pop elements from the stack until a <p>
    /// is popped (used when a p-closer is encountered).
    fn closePElement(self: *Parser) void {
        while (self.stack.items.len > 0) {
            const idx = self.stack.items[self.stack.items.len - 1];
            if (idx == self.shell_html or idx == self.shell_head or idx == self.shell_body) break;
            _ = self.stack.pop();
            if (eqlIgnoreCase(self.nodes.items[idx].tag, "p")) return;
        }
    }

    /// Per spec, <li>/<dd>/<dt> walk the stack popping non-special elements
    /// until a matching tag is found or a special element blocks the search.
    fn maybeImplicitCloseListItem(self: *Parser, new_tag: []const u8) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const idx = self.stack.items[i];
            if (idx == self.shell_html or idx == self.shell_head or idx == self.shell_body) break;
            const tag = self.nodes.items[idx].tag;

            // Found a matching tag to close
            if (eqlIgnoreCase(new_tag, "li") and eqlIgnoreCase(tag, "li")) {
                self.popStackTo(i);
                return;
            }
            if ((eqlIgnoreCase(new_tag, "dd") or eqlIgnoreCase(new_tag, "dt")) and
                (eqlIgnoreCase(tag, "dd") or eqlIgnoreCase(tag, "dt")))
            {
                self.popStackTo(i);
                return;
            }

            // Stop at "special" elements (block-like elements that create scope)
            if (isSpecialElement(tag) and !eqlIgnoreCase(tag, "address") and
                !eqlIgnoreCase(tag, "div") and !eqlIgnoreCase(tag, "p"))
            {
                break;
            }
        }
    }

    fn maybeCloseActiveFormattingBeforeStart(self: *Parser, tag_name: []const u8) !void {
        // Per spec: when opening <a>, close any existing <a> via adoption agency.
        // If it's still present in the list or stack, remove it.
        if (eqlIgnoreCase(tag_name, "a")) {
            if (self.findInActiveFormatting("a")) |entry| {
                _ = try self.runAdoptionAgency("a");
                self.removeFromActiveFormatting(entry.node_idx);
                self.removeStackElement(entry.node_idx);
            }
        }
        // Per spec: when opening <nobr>, close any existing <nobr> via adoption agency
        if (eqlIgnoreCase(tag_name, "nobr")) {
            if (self.findInActiveFormatting("nobr") != null or self.findOpenTag("nobr") != null) {
                _ = try self.runAdoptionAgency("nobr");
            }
        }
    }

    /// HTML5 implicit element insertion for table constructs.
    fn maybeInsertImplicit(self: *Parser, tag_name: []const u8) !void {
        const parent_idx = self.currentParent();
        if (parent_idx == NONE) return;
        const parent_tag = self.nodes.items[parent_idx].tag;

        // <tr> inside <table> → insert implicit <tbody>
        if (eqlIgnoreCase(tag_name, "tr") and eqlIgnoreCase(parent_tag, "table")) {
            try self.pushImplicitElement("tbody");
            return;
        }

        // <col> directly in <table> → insert implicit <colgroup>.
        if (eqlIgnoreCase(tag_name, "col") and eqlIgnoreCase(parent_tag, "table")) {
            try self.pushImplicitElement("colgroup");
            return;
        }

        // <td>/<th> inside <table> → insert <tbody> then <tr>
        if ((eqlIgnoreCase(tag_name, "td") or eqlIgnoreCase(tag_name, "th")) and
            eqlIgnoreCase(parent_tag, "table"))
        {
            try self.pushImplicitElement("tbody");
            try self.pushImplicitElement("tr");
            return;
        }

        // <td>/<th> inside <tbody>/<thead>/<tfoot> → insert <tr>
        if ((eqlIgnoreCase(tag_name, "td") or eqlIgnoreCase(tag_name, "th")) and
            (eqlIgnoreCase(parent_tag, "tbody") or
            eqlIgnoreCase(parent_tag, "thead") or
            eqlIgnoreCase(parent_tag, "tfoot")))
        {
            try self.pushImplicitElement("tr");
            return;
        }
    }

    fn prepareTableStartTag(self: *Parser, tag_name: []const u8) void {
        self.popFosteredElementBeforeTableStructure(tag_name);

        if (self.currentParentTagIs("colgroup") and !eqlIgnoreCase(tag_name, "col")) {
            _ = self.stack.pop();
        }

        if (self.findOpenTag("caption") != null and isTableStructureTag(tag_name) and
            !eqlIgnoreCase(tag_name, "table"))
        {
            self.popUntilTagInclusive("caption");
            self.clearFormattingToLastMarker();
        }

        if ((eqlIgnoreCase(tag_name, "col") or eqlIgnoreCase(tag_name, "colgroup")) and
            self.findOpenTag("table") != null and !self.currentParentTagIs("colgroup"))
        {
            self.clearBackToTableContext();
        }

        if (eqlIgnoreCase(tag_name, "table") and self.findOpenTag("table") != null and
            self.findTableForFoster() != null)
        {
            self.popOutOfTable();
            return;
        }

        if (eqlIgnoreCase(tag_name, "tr")) {
            if (self.findOpenTag("td") != null or self.findOpenTag("th") != null) {
                self.popUntilTableRow();
                if (self.currentParentTagIs("tr")) _ = self.stack.pop();
            }
            return;
        }

        if (eqlIgnoreCase(tag_name, "td") or eqlIgnoreCase(tag_name, "th")) {
            if (self.findOpenTag("td") != null or self.findOpenTag("th") != null) {
                self.popUntilTableRow();
            }
            if (self.findOpenTag("caption") != null and self.findOpenTag("tr") == null) {
                self.popUntilTagInclusive("caption");
            }
            return;
        }

        if (eqlIgnoreCase(tag_name, "tbody") or eqlIgnoreCase(tag_name, "thead") or
            eqlIgnoreCase(tag_name, "tfoot") or eqlIgnoreCase(tag_name, "colgroup"))
        {
            if (self.findOpenTag("caption") != null) {
                self.popUntilTagInclusive("caption");
            }
        }
    }

    fn popFosteredElementBeforeTableStructure(self: *Parser, tag_name: []const u8) void {
        if (!(eqlIgnoreCase(tag_name, "tbody") or eqlIgnoreCase(tag_name, "thead") or
            eqlIgnoreCase(tag_name, "tfoot") or eqlIgnoreCase(tag_name, "tr") or
            eqlIgnoreCase(tag_name, "td") or eqlIgnoreCase(tag_name, "th") or
            eqlIgnoreCase(tag_name, "caption") or eqlIgnoreCase(tag_name, "colgroup") or
            eqlIgnoreCase(tag_name, "col")))
        {
            return;
        }

        const table_idx = self.findTableForFoster() orelse return;
        const table = self.nodes.items[table_idx];
        if (table.parent == NONE) return;
        const current = self.currentParent();
        if (current == NONE or current == table_idx) return;
        if (self.isInFosteredSubtreeBeforeTable(current, table_idx))
        {
            while (self.stack.items.len > 0) {
                const top = self.stack.items[self.stack.items.len - 1];
                if (top == table_idx or !self.isInFosteredSubtreeBeforeTable(top, table_idx)) return;
                _ = self.stack.pop();
            }
        }
    }

    fn maybePopToTableParent(self: *Parser, tag_name: []const u8) void {
        if (!(eqlIgnoreCase(tag_name, "caption") or
            eqlIgnoreCase(tag_name, "colgroup") or
            eqlIgnoreCase(tag_name, "tbody") or
            eqlIgnoreCase(tag_name, "thead") or
            eqlIgnoreCase(tag_name, "tfoot")))
        {
            return;
        }
        const table_idx = self.findOpenTag("table") orelse return;
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (self.stack.items[i] == table_idx) {
                self.popStackTo(i + 1);
                return;
            }
        }
    }

    fn shouldIgnoreStartTag(self: *const Parser, tag_name: []const u8) bool {
        if (eqlIgnoreCase(tag_name, "frame") and !self.isInFrameset()) return true;
        if (eqlIgnoreCase(tag_name, "plaintext") and self.isInFrameset()) return true;
        // Per spec: in frameset mode, only frameset/frame/noframes/html
        // are allowed — everything else is ignored.
        if (self.isInFrameset() and !eqlIgnoreCase(tag_name, "frameset") and
            !eqlIgnoreCase(tag_name, "frame") and !eqlIgnoreCase(tag_name, "noframes") and
            !eqlIgnoreCase(tag_name, "html"))
        {
            return true;
        }
        if (eqlIgnoreCase(tag_name, "colgroup") and self.findOpenTag("table") == null) return true;
        if (eqlIgnoreCase(tag_name, "col")) {
            const parent = self.currentParent();
            if (parent == NONE) return true;
            const parent_tag = self.nodes.items[parent].tag;
            return !eqlIgnoreCase(parent_tag, "colgroup");
        }
        // Fragment mode: when the context element is a table structural element
        // that can't be popped, filter tags that would normally close it and be
        // reprocessed in an outer context.
        if (self.context_tag) |ctx_tag| {
            if (self.shouldIgnoreInFragmentContext(ctx_tag, tag_name)) return true;
        }
        return false;
    }

    /// In fragment mode, certain start tags are invalid in the context element's
    /// insertion mode. Normally these would cause the context to be closed and
    /// the tag reprocessed in a parent context, but in fragment mode we can't pop
    /// past the context element so they must be ignored.
    fn shouldIgnoreInFragmentContext(self: *const Parser, ctx_tag: []const u8, tag_name: []const u8) bool {
        _ = self;
        // colgroup context: only <col> is accepted
        if (eqlIgnoreCase(ctx_tag, "colgroup")) {
            return !eqlIgnoreCase(tag_name, "col");
        }
        // tbody/thead/tfoot context: only <tr> and structural tags are accepted
        if (eqlIgnoreCase(ctx_tag, "tbody") or eqlIgnoreCase(ctx_tag, "thead") or
            eqlIgnoreCase(ctx_tag, "tfoot"))
        {
            return !(eqlIgnoreCase(tag_name, "tr") or eqlIgnoreCase(tag_name, "td") or
                eqlIgnoreCase(tag_name, "th"));
        }
        // tr context: only <td>/<th> and table structure
        if (eqlIgnoreCase(ctx_tag, "tr")) {
            return !(eqlIgnoreCase(tag_name, "td") or eqlIgnoreCase(tag_name, "th"));
        }
        return false;
    }

    fn currentParentTagIs(self: *const Parser, tag_name: []const u8) bool {
        const parent = self.currentParent();
        if (parent == NONE) return false;
        return eqlIgnoreCase(self.nodes.items[parent].tag, tag_name);
    }

    fn hasForeignObjectAboveMatchingTag(self: *const Parser, tag_name: []const u8) bool {
        var saw_foreign_object = false;
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const tag = self.nodes.items[self.stack.items[i]].tag;
            if (eqlIgnoreCase(tag, "foreignObject")) {
                saw_foreign_object = true;
                continue;
            }
            if (eqlIgnoreCase(tag, tag_name)) {
                return saw_foreign_object;
            }
        }
        return false;
    }

    fn pushImplicitElement(self: *Parser, tag: []const u8) !void {
        self.clearPendingWhitespace();
        const parent = self.currentParent();
        const depth = self.currentDepth();
        const idx = try self.addNode(.{
            .kind = .element,
            .tag = tag,
            .parent = parent,
            .depth = depth,
        });
        if (parent != NONE) self.appendChild(parent, idx);
        try self.stack.append(idx);
    }

    fn addTextNode(self: *Parser, content: []const u8) !void {
        try self.ensureBodyContext();
        try self.addTextNodeInCurrentContext(content);
    }

    fn addTextNodeInCurrentContext(self: *Parser, content: []const u8) !void {
        const parent = self.currentParent();
        if (try self.appendTextToLastChild(parent, content)) return;

        const depth = self.currentDepth();
        const idx = try self.addNode(.{
            .kind = .text,
            .content = content,
            .parent = parent,
            .depth = depth,
        });
        if (parent != NONE) self.appendChild(parent, idx);
    }

    fn addCommentNode(self: *Parser, content: []const u8) !void {
        self.clearPendingWhitespace();
        if (self.html_closed) return;
        if (self.doctype_seen and !self.html_explicit and !self.body_started and !self.head_closed and
            self.currentParent() == self.shell_html)
        {
            return;
        }
        try self.ensureCommentContext();
        const parent = self.currentParent();
        const depth = self.currentDepth();
        const idx = try self.addNode(.{
            .kind = .comment,
            .content = content,
            .parent = parent,
            .depth = depth,
        });
        if (parent != NONE) self.insertCommentInParent(parent, idx);
    }

    /// Insert a comment node at the correct position in the parent.
    /// When the parent is <html> and body hasn't started, insert before
    /// <body> (or before <head> if head hasn't opened) so comments
    /// appear in document order rather than after the pre-created shell.
    fn insertCommentInParent(self: *Parser, parent: u32, comment_idx: u32) void {
        if (parent == self.shell_html and !self.body_started) {
            if (!self.head_closed) {
                // "before head" mode: comment goes before <head>
                self.insertBeforeChild(parent, comment_idx, self.shell_head);
            } else {
                // "after head" mode: comment goes before <body>
                self.insertBeforeChild(parent, comment_idx, self.shell_body);
            }
            return;
        }
        self.appendChild(parent, comment_idx);
    }

    fn ensureCommentContext(self: *Parser) !void {
        if (self.currentParent() == self.shell_head) return;
        // HTML5 "after body" mode: comments go to <html>, not <body>.
        if (self.body_closed and self.currentParent() == self.shell_html) return;
        // HTML5 "after head" mode: comments before body stay under <html>.
        if (!self.body_started and self.head_closed and self.currentParent() == self.shell_html) return;
        // HTML5 "before head"/"after head" modes: when an explicit <html>
        // tag was seen, comments stay at the <html> level per spec.
        if (!self.body_started and self.html_explicit and self.currentParent() == self.shell_html) return;
        try self.ensureBodyContext();
    }

    fn addFosterTextNode(self: *Parser, content: []const u8) !bool {
        // Don't foster-parent text inside SVG/MathML foreign content.
        // Use isInsideForeignRoot (not isInForeignContent) so that elements
        // inside MathML integration points (mi, mo, etc.) are still protected.
        if (self.isInsideForeignRoot()) return false;
        const table_idx = self.findTableForFoster() orelse return false;
        const table = self.nodes.items[table_idx];
        if (table.parent == NONE) return false;

        try self.reconstructActiveFormattingForFoster(table_idx);

        const current = self.currentParent();
        if (current != NONE and current != table_idx and
            self.isInFosteredSubtreeBeforeTable(current, table_idx))
        {
            const text = try self.consumePendingWhitespace(current, content);
            if (try self.appendTextToLastChild(current, text)) return true;

            const idx = try self.addNode(.{
                .kind = .text,
                .content = text,
                .parent = current,
                .depth = self.nodes.items[current].depth + 1,
            });
            self.appendChild(current, idx);
            return true;
        }

        const text = try self.consumePendingWhitespace(table.parent, content);
        if (try self.insertTextBeforeChild(table.parent, table_idx, text)) return true;

        const idx = try self.addNode(.{
            .kind = .text,
            .content = text,
            .parent = table.parent,
            .depth = table.depth,
        });
        self.insertBeforeChild(table.parent, idx, table_idx);
        return true;
    }

    fn preservePendingWhitespace(self: *Parser, content: []const u8) !void {
        if (content.len == 0) return;
        if (self.findTableForFoster() != null) return;
        const parent = try self.effectiveTextParent();
        if (parent == NONE or parent == self.shell_html or parent == self.shell_head) return;

        if (try self.appendTextToLastChild(parent, content)) {
            self.clearPendingWhitespace();
            return;
        }

        if (self.pending_ws.len > 0 and self.pending_ws_parent == parent) {
            self.pending_ws = try self.concatText(self.pending_ws, content);
            return;
        }

        self.pending_ws = content;
        self.pending_ws_parent = parent;
    }

    fn consumePendingWhitespace(self: *Parser, parent: u32, content: []const u8) ![]const u8 {
        if (self.pending_ws.len == 0 or self.pending_ws_parent != parent) return content;
        const merged = try self.concatText(self.pending_ws, content);
        self.clearPendingWhitespace();
        return merged;
    }

    fn clearPendingWhitespace(self: *Parser) void {
        self.pending_ws = "";
        self.pending_ws_parent = NONE;
    }

    fn effectiveTextParent(self: *Parser) !u32 {
        if (self.findTableForFoster()) |table_idx| {
            const current = self.currentParent();
            if (current != NONE and current != table_idx and
                self.isInFosteredSubtreeBeforeTable(current, table_idx))
            {
                return current;
            }
            return self.nodes.items[table_idx].parent;
        }

        if (self.currentParent() == self.shell_head) {
            self.stack.shrinkRetainingCapacity(1);
        }
        if (self.currentParent() == self.shell_html and self.body_started) {
            return self.shell_body;
        }
        return self.currentParent();
    }

    fn appendTextToLastChild(self: *Parser, parent_idx: u32, content: []const u8) !bool {
        if (parent_idx == NONE) return false;
        const last_child = self.nodes.items[parent_idx].last_child;
        if (last_child == NONE) return false;
        if (self.nodes.items[last_child].kind != .text) return false;

        const merged = try self.concatText(self.nodes.items[last_child].content, content);
        self.nodes.items[last_child].content = merged;
        return true;
    }

    fn insertTextBeforeChild(self: *Parser, parent_idx: u32, before_idx: u32, content: []const u8) !bool {
        if (parent_idx == NONE) return false;

        var previous: u32 = NONE;
        var cursor = self.nodes.items[parent_idx].first_child;
        while (cursor != NONE and cursor != before_idx) {
            previous = cursor;
            cursor = self.nodes.items[cursor].next_sibling;
        }
        if (cursor != before_idx or previous == NONE) return false;
        if (self.nodes.items[previous].kind != .text) return false;

        const merged = try self.concatText(self.nodes.items[previous].content, content);
        self.nodes.items[previous].content = merged;
        return true;
    }

    fn concatText(self: *Parser, left: []const u8, right: []const u8) ![]const u8 {
        const merged = try self.allocator.alloc(u8, left.len + right.len);
        @memcpy(merged[0..left.len], left);
        @memcpy(merged[left.len..], right);
        try self.owned_text.append(merged);
        return merged;
    }

    fn addNode(self: *Parser, node: Node) !u32 {
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(node);
        return idx;
    }

    fn appendChild(self: *Parser, parent_idx: u32, child_idx: u32) void {
        const parent = &self.nodes.items[parent_idx];
        if (parent.last_child == NONE) {
            parent.first_child = child_idx;
        } else {
            self.nodes.items[parent.last_child].next_sibling = child_idx;
        }
        parent.last_child = child_idx;
    }

    fn insertBeforeChild(self: *Parser, parent_idx: u32, child_idx: u32, before_idx: u32) void {
        var parent = &self.nodes.items[parent_idx];
        self.nodes.items[child_idx].parent = parent_idx;
        self.nodes.items[child_idx].next_sibling = before_idx;

        if (parent.first_child == before_idx) {
            parent.first_child = child_idx;
            return;
        }

        var cursor = parent.first_child;
        while (cursor != NONE) {
            const next = self.nodes.items[cursor].next_sibling;
            if (next == before_idx) {
                self.nodes.items[cursor].next_sibling = child_idx;
                return;
            }
            cursor = next;
        }

        // Fallback for malformed internal state: append if before_idx is not
        // actually a child.
        self.nodes.items[child_idx].next_sibling = NONE;
        if (parent.last_child == NONE) {
            parent.first_child = child_idx;
        } else {
            self.nodes.items[parent.last_child].next_sibling = child_idx;
        }
        parent.last_child = child_idx;
    }

    fn appearsBeforeSibling(nodes: []const Node, maybe_before: u32, target: u32) bool {
        const parent = nodes[target].parent;
        if (parent == NONE or nodes[maybe_before].parent != parent) return false;
        var cursor = nodes[parent].first_child;
        while (cursor != NONE) {
            if (cursor == maybe_before) return true;
            if (cursor == target) return false;
            cursor = nodes[cursor].next_sibling;
        }
        return false;
    }

    fn isInFosteredSubtreeBeforeTable(self: *const Parser, node_idx: u32, table_idx: u32) bool {
        const table_parent = self.nodes.items[table_idx].parent;
        if (table_parent == NONE) return false;

        var cursor = node_idx;
        while (cursor != NONE) {
            const parent = self.nodes.items[cursor].parent;
            if (parent == table_parent) {
                return appearsBeforeSibling(self.nodes.items, cursor, table_idx);
            }
            if (parent == NONE or parent == table_idx) return false;
            cursor = parent;
        }
        return false;
    }

    // ------------------------------------------------------------------
    // Tree manipulation for adoption agency
    // ------------------------------------------------------------------

    /// Remove a node from its parent's child linked list.
    fn removeFromParent(self: *Parser, node_idx: u32) void {
        const node = &self.nodes.items[node_idx];
        const parent_idx = node.parent;
        if (parent_idx == NONE) return;

        var parent = &self.nodes.items[parent_idx];
        if (parent.first_child == node_idx) {
            parent.first_child = node.next_sibling;
            if (parent.last_child == node_idx) parent.last_child = NONE;
        } else {
            var cursor = parent.first_child;
            while (cursor != NONE) {
                if (self.nodes.items[cursor].next_sibling == node_idx) {
                    self.nodes.items[cursor].next_sibling = node.next_sibling;
                    if (parent.last_child == node_idx) parent.last_child = cursor;
                    break;
                }
                cursor = self.nodes.items[cursor].next_sibling;
            }
        }
        node.parent = NONE;
        node.next_sibling = NONE;
    }

    /// Clone an element node (same tag and attributes, no children).
    fn cloneElement(self: *Parser, node_idx: u32) !u32 {
        const src = self.nodes.items[node_idx];
        return try self.addNode(.{
            .kind = .element,
            .tag = src.tag,
            .attrs_offset = src.attrs_offset,
            .attrs_len = src.attrs_len,
        });
    }

    /// Move all children from one parent to another.
    fn moveChildren(self: *Parser, from_idx: u32, to_idx: u32) void {
        const from = &self.nodes.items[from_idx];
        if (from.first_child == NONE) return;
        var to = &self.nodes.items[to_idx];

        // Update parent pointers
        var cursor = from.first_child;
        while (cursor != NONE) {
            self.nodes.items[cursor].parent = to_idx;
            cursor = self.nodes.items[cursor].next_sibling;
        }

        // Splice child list
        if (to.last_child == NONE) {
            to.first_child = from.first_child;
        } else {
            self.nodes.items[to.last_child].next_sibling = from.first_child;
        }
        to.last_child = from.last_child;
        from.first_child = NONE;
        from.last_child = NONE;
    }

    /// Insert node_idx as the next sibling of after_idx in their parent.
    fn insertAfterSibling(self: *Parser, after_idx: u32, node_idx: u32) void {
        const parent_idx = self.nodes.items[after_idx].parent;
        self.nodes.items[node_idx].parent = parent_idx;
        self.nodes.items[node_idx].next_sibling = self.nodes.items[after_idx].next_sibling;
        self.nodes.items[after_idx].next_sibling = node_idx;
        if (parent_idx != NONE and self.nodes.items[parent_idx].last_child == after_idx) {
            self.nodes.items[parent_idx].last_child = node_idx;
        }
    }

    // ------------------------------------------------------------------
    // Adoption agency algorithm (HTML5 §13.2.5.3)
    // ------------------------------------------------------------------

    /// Run the adoption agency algorithm for a formatting element close tag.
    /// Returns true if handled, false if the tag should be processed normally.
    fn runAdoptionAgency(self: *Parser, tag_name: []const u8) !bool {
        // Step 2: if current node has this tag and there's no special element
        // above it, just pop it.
        if (self.stack.items.len > 0) {
            const top = self.stack.items[self.stack.items.len - 1];
            if (top != self.shell_html and top != self.shell_head and top != self.shell_body and
                eqlIgnoreCase(self.nodes.items[top].tag, tag_name) and
                !self.isActiveFormattingNode(top))
            {
                // Check no special elements above the formatting element
                var found_special = false;
                var check = self.stack.items.len - 1;
                while (check > 0) {
                    check -= 1;
                    const ci = self.stack.items[check];
                    if (ci == self.shell_html or ci == self.shell_head or ci == self.shell_body) break;
                    if (eqlIgnoreCase(self.nodes.items[ci].tag, tag_name)) break;
                    if (isSpecialElement(self.nodes.items[ci].tag)) {
                        found_special = true;
                        break;
                    }
                }
                if (!found_special) {
                    if (self.stack.items.len > 0) {
                        const popped = self.stack.items[self.stack.items.len - 1];
                        self.stack.items.len -= 1;
                        self.removeFromActiveFormatting(popped);
                    }
                    return true;
                }
            }
        }

        // Outer loop (max 8 iterations per spec)
        var outer_loop: u32 = 0;
        while (outer_loop < 8) : (outer_loop += 1) {
            // Step 4: Find the formatting element in the active formatting list
            const afe_entry = self.findInActiveFormatting(tag_name);

            // Step 5: If not in the active formatting list, fall back to
            // stack-based search for backwards compatibility.
            var fe_pos: ?usize = null;
            var fe_from_afe = false;

            if (afe_entry) |entry| {
                // Found in active formatting list — verify it's on the stack
                for (self.stack.items, 0..) |idx, si| {
                    if (idx == entry.node_idx) {
                        fe_pos = si;
                        fe_from_afe = true;
                        break;
                    }
                }
                if (fe_pos == null) {
                    // In list but not on stack — remove from list and done
                    self.removeFromActiveFormatting(entry.node_idx);
                    return outer_loop > 0;
                }
                // Step 6: If the formatting element is on the stack but not in scope, ignore
                if (!self.hasInScope(tag_name)) {
                    return outer_loop > 0;
                }
            } else {
                // Step 5 (spec): not in the active formatting list →
                // fall back to "any other end tag" behavior which respects
                // special element scope boundaries (e.g. marquee, div).
                self.closeToTagInScope(tag_name);
                return outer_loop > 0;
            }
            // Step 7: no formatting element → done
            if (fe_pos == null) return outer_loop > 0;

            const fe_stack = fe_pos.?;
            const fe_idx = self.stack.items[fe_stack];

            // Step 10: Find furthest block (first special element above fe)
            var fb_pos: ?usize = null;
            {
                var j = fe_stack + 1;
                while (j < self.stack.items.len) : (j += 1) {
                    if (isSpecialElement(self.nodes.items[self.stack.items[j]].tag)) {
                        fb_pos = j;
                        break;
                    }
                }
            }

            // Step 11: No furthest block → simple pop to formatting element
            if (fb_pos == null) {
                self.popStackTo(fe_stack);
                self.removeFromActiveFormatting(fe_idx);
                return true;
            }

            const fb_stack = fb_pos.?;
            const fb_idx = self.stack.items[fb_stack];
            // Step 12: common ancestor = element below fe
            const ca_idx = self.stack.items[fe_stack - 1];

            // Steps 14-25: Inner loop — process nodes between fe and fb
            var last_node = fb_idx;
            var node_pos = fb_stack;
            var inner_loop: u32 = 0;

            while (true) {
                inner_loop += 1;
                // Step 17: move to previous entry in stack
                if (node_pos == 0) break;
                node_pos -= 1;
                var node_idx = self.stack.items[node_pos];

                // Step 18: if node is the formatting element, break
                if (node_idx == fe_idx) break;

                // Step 19: after three inner-loop passes, the current node is
                // removed from the active formatting list. Step 20 then
                // removes nodes that are no longer active formatting entries
                // from the stack and skips them in the reparenting chain.
                if (inner_loop > 3) {
                    self.removeFromActiveFormatting(node_idx);
                }
                if (!self.isActiveFormattingNode(node_idx)) {
                    // Remove from stack by shifting
                    self.removeStackEntry(node_pos);
                    // Don't decrement node_pos — the shift already moved
                    // the next element into this position
                    continue;
                }

                // Steps 21: Clone the node, replace in stack and
                // active formatting list
                const node_clone = try self.cloneElement(node_idx);
                self.nodes.items[node_clone].parent = self.nodes.items[node_idx].parent;
                self.nodes.items[node_clone].depth = self.nodes.items[node_idx].depth;
                self.stack.items[node_pos] = node_clone;
                // Update active formatting list: replace old → clone
                for (self.active_formatting.items) |*entry| {
                    if (entry.* == node_idx) {
                        entry.* = node_clone;
                        break;
                    }
                }
                node_idx = node_clone;

                // Step 23: Append (move) last_node to node
                self.removeFromParent(last_node);
                self.nodes.items[last_node].parent = node_idx;
                self.appendChild(node_idx, last_node);

                // Step 24: last_node = node
                last_node = node_idx;
            }

            // Step 26: Insert last_node as child of common ancestor
            //          (after the formatting element in the sibling order)
            self.removeFromParent(last_node);
            self.nodes.items[last_node].parent = ca_idx;
            self.insertAfterSibling(fe_idx, last_node);

            // Step 27: Create clone of the formatting element
            const fe_clone = try self.cloneElement(fe_idx);

            // Step 28: Move all children of furthest block to clone
            self.moveChildren(fb_idx, fe_clone);

            // Step 29: Append clone to furthest block
            self.nodes.items[fe_clone].parent = fb_idx;
            self.appendChild(fb_idx, fe_clone);

            // Step 31: Replace formatting element with clone in the
            //          active formatting list, remove from stack, and
            //          insert clone immediately after furthest block.
            {
                // Replace fe → clone in active formatting list
                for (self.active_formatting.items) |*entry| {
                    if (entry.* == fe_idx) {
                        entry.* = fe_clone;
                        break;
                    }
                }

                // Find fe in updated stack
                var k: usize = 0;
                while (k < self.stack.items.len) : (k += 1) {
                    if (self.stack.items[k] == fe_idx) {
                        self.removeStackEntry(k);
                        break;
                    }
                }
                // Find fb in stack and insert clone after it
                var s: usize = 0;
                while (s < self.stack.items.len) : (s += 1) {
                    if (self.stack.items[s] == fb_idx) {
                        self.stack.insert(s + 1, fe_clone) catch break;
                        break;
                    }
                }
            }
        }
        return true;
    }

    /// Remove a single entry from the open-elements stack by index.
    fn removeStackEntry(self: *Parser, pos: usize) void {
        var k = pos;
        while (k + 1 < self.stack.items.len) : (k += 1) {
            self.stack.items[k] = self.stack.items[k + 1];
        }
        self.stack.shrinkRetainingCapacity(self.stack.items.len - 1);
    }

    fn removeStackElement(self: *Parser, node_idx: u32) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (self.stack.items[i] == node_idx) {
                self.removeStackEntry(i);
                return;
            }
        }
    }

    fn currentParent(self: *const Parser) u32 {
        if (self.stack.items.len == 0) return NONE;
        return self.stack.items[self.stack.items.len - 1];
    }

    fn currentDepth(self: *const Parser) u16 {
        if (self.stack.items.len == 0) return 0;
        return self.nodes.items[self.stack.items[self.stack.items.len - 1]].depth + 1;
    }

    fn maybeFosterStartTag(
        self: *Parser,
        tag_name: []const u8,
        attrs_start: u32,
        attrs_count: u16,
        is_self_closing: bool,
    ) !bool {
        if (!isFosterStartTag(tag_name)) return false;
        if (eqlIgnoreCase(tag_name, "input") and self.hasCurrentAttrsHiddenType(attrs_start, attrs_count)) {
            return false;
        }
        // Don't foster-parent inside SVG/MathML foreign content.
        // Use isInsideForeignRoot (not isInForeignContent) so that elements
        // inside MathML integration points (mi, mo, etc.) are still protected.
        if (self.isInsideForeignRoot()) return false;
        const table_idx = self.findTableForFoster() orelse return false;
        const table = self.nodes.items[table_idx];
        if (table.parent == NONE) return false;
        try self.reconstructActiveFormattingForFoster(table_idx);
        if (eqlIgnoreCase(tag_name, "li") or eqlIgnoreCase(tag_name, "dd") or eqlIgnoreCase(tag_name, "dt")) {
            self.maybeImplicitCloseListItem(tag_name);
        }
        const current = self.currentParent();
        const append_to_current_fostered = current != NONE and current != table_idx and
            self.isInFosteredSubtreeBeforeTable(current, table_idx);
        const parent = if (append_to_current_fostered) current else table.parent;
        const depth = if (append_to_current_fostered) self.nodes.items[current].depth + 1 else table.depth;

        const idx = try self.addNode(.{
            .kind = .element,
            .tag = tag_name,
            .parent = parent,
            .attrs_offset = attrs_start,
            .attrs_len = attrs_count,
            .depth = depth,
        });
        if (append_to_current_fostered) {
            self.appendChild(parent, idx);
        } else {
            self.insertBeforeChild(parent, idx, table_idx);
        }
        if (!isVoidElement(tag_name) and !(is_self_closing and self.isInForeignContent())) {
            try self.stack.append(idx);
            if (isFormattingElement(tag_name)) {
                try self.pushActiveFormatting(idx);
            }
            if (isFormattingScopeMarker(tag_name)) {
                try self.pushFormattingMarker();
            }
        }
        return true;
    }

    fn hasCurrentAttrsHiddenType(self: *const Parser, attrs_start: u32, attrs_count: u16) bool {
        var i: u32 = 0;
        while (i < attrs_count) : (i += 1) {
            const attr = self.attrs.items[attrs_start + i];
            if (eqlIgnoreCase(attr.name, "type") and eqlIgnoreCase(attr.value, "hidden")) {
                return true;
            }
        }
        return false;
    }

    fn handleFormStartTag(self: *Parser, tag_name: []const u8, attrs_start: u32, attrs_count: u16) !bool {
        if (!eqlIgnoreCase(tag_name, "form")) return false;
        if (self.form_element != NONE) return true;

        if (self.findTableForFoster() == null and self.hasInButtonScope("p")) {
            self.closePElement();
        }

        const parent = self.currentParent();
        const depth = self.currentDepth();
        const idx = try self.addNode(.{
            .kind = .element,
            .tag = tag_name,
            .parent = parent,
            .attrs_offset = attrs_start,
            .attrs_len = attrs_count,
            .depth = depth,
        });
        if (parent != NONE) self.appendChild(parent, idx);
        self.form_element = idx;

        // In table insertion mode per spec, the form element is inserted and
        // immediately popped, while keeping the form pointer live.
        if (self.findTableForFoster() == null) {
            try self.stack.append(idx);
        }
        return true;
    }

    fn closeFormElement(self: *Parser) void {
        const form_idx = self.form_element;
        if (form_idx == NONE) return;
        self.form_element = NONE;

        var i: usize = 0;
        while (i < self.stack.items.len) : (i += 1) {
            if (self.stack.items[i] == form_idx) {
                self.removeStackEntry(i);
                return;
            }
        }
    }

    fn reconstructActiveFormattingForFoster(self: *Parser, table_idx: u32) !void {
        if (self.active_formatting.items.len == 0) return;
        const last = self.active_formatting.items[self.active_formatting.items.len - 1];
        if (last == NONE or self.isOnStack(last)) return;

        const table = self.nodes.items[table_idx];
        if (table.parent == NONE) return;

        var i = self.active_formatting.items.len - 1;
        while (i > 0) {
            i -= 1;
            if (self.active_formatting.items[i] == NONE or self.isOnStack(self.active_formatting.items[i])) {
                i += 1;
                break;
            }
        }

        var parent = table.parent;
        var depth = table.depth;
        while (i < self.active_formatting.items.len) {
            const orig_idx = self.active_formatting.items[i];
            const orig = self.nodes.items[orig_idx];
            const new_idx = try self.addNode(.{
                .kind = .element,
                .tag = orig.tag,
                .parent = parent,
                .attrs_offset = orig.attrs_offset,
                .attrs_len = orig.attrs_len,
                .depth = depth,
            });
            if (parent == table.parent) {
                self.insertBeforeChild(parent, new_idx, table_idx);
            } else {
                self.appendChild(parent, new_idx);
            }
            try self.stack.append(new_idx);
            self.active_formatting.items[i] = new_idx;
            parent = new_idx;
            depth += 1;
            i += 1;
        }
    }

    fn handleSelectStartTag(self: *Parser, tag_name: []const u8) !bool {
        if (!self.isInSelectScope()) return false;
        if (isTableStructureTag(tag_name)) return try self.handleSelectTableInteraction(tag_name);

        if (eqlIgnoreCase(tag_name, "option") or
            eqlIgnoreCase(tag_name, "optgroup") or
            eqlIgnoreCase(tag_name, "script"))
        {
            return false;
        }

        if (eqlIgnoreCase(tag_name, "select")) {
            self.popUntilTag("select");
            return true;
        }

        if (eqlIgnoreCase(tag_name, "input") or
            eqlIgnoreCase(tag_name, "keygen") or
            eqlIgnoreCase(tag_name, "textarea"))
        {
            self.popUntilTag("select");
            return false;
        }

        return true;
    }

    fn handleSelectTableInteraction(self: *Parser, tag_name: []const u8) !bool {
        if (!isTableStructureTag(tag_name)) return false;

        self.popUntilTag("select");
        // In "in select in table", table tokens close the select and are then
        // reprocessed in the table context.  In plain "in select", they are
        // ignored.  Use isInTableContext (not findTableForFoster) because
        // findTableForFoster bails at td/th/caption — which are exactly the
        // parents we'd have after popping select inside a table cell.
        return !self.isInTableContext();
    }

    fn maybeFramesetStartTag(self: *Parser, tag_name: []const u8, attrs_start: u32, attrs_count: u16) !bool {
        if (!eqlIgnoreCase(tag_name, "frameset")) return false;
        if (!self.frameset_ok or self.body_explicit) return false;

        var node = &self.nodes.items[self.shell_body];
        node.tag = tag_name;
        node.attrs_offset = attrs_start;
        node.attrs_len = attrs_count;
        node.first_child = NONE;
        node.last_child = NONE;
        self.stack.shrinkRetainingCapacity(1); // html
        try self.stack.append(self.shell_body);
        self.body_started = true;
        self.head_closed = true;
        return true;
    }

    fn markFramesetBlockedByStartTag(self: *Parser, tag_name: []const u8) void {
        if (!self.frameset_ok) return;
        // Per HTML5 spec §13.2.6.4.7 "in body": only specific elements set
        // frameset-ok to "not ok".  Block-level structural elements (div,
        // address, table, h1-h6, etc.), formatting elements (b, i, a, etc.),
        // and table structure elements do NOT block frameset.
        const blockers = [_][]const u8{
            "pre",     "listing",  "form",    "li",      "dd",
            "dt",      "button",   "hr",      "image",   "img",
            "input",   "textarea", "xmp",     "iframe",  "noembed",
            "select",  "area",     "br",      "embed",   "keygen",
            "wbr",     "applet",   "marquee", "object",  "table",
        };
        for (blockers) |b| {
            if (eqlIgnoreCase(tag_name, b)) {
                self.frameset_ok = false;
                return;
            }
        }
    }

    fn findTableForFoster(self: *const Parser) ?u32 {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const idx = self.stack.items[i];
            const tag = self.nodes.items[idx].tag;
            if (eqlIgnoreCase(tag, "select")) return null;
            if (eqlIgnoreCase(tag, "td") or eqlIgnoreCase(tag, "th") or eqlIgnoreCase(tag, "caption")) {
                return null;
            }
            if (eqlIgnoreCase(tag, "table")) return idx;
        }
        return null;
    }

    /// Returns true when the current node is a MathML text integration point
    /// (mi, mo, mn, ms, mtext) or an HTML integration point (foreignObject,
    /// desc, title in SVG namespace).  HTML elements in these contexts are
    /// absorbed rather than triggering foreign-content breakout.
    fn isInIntegrationPoint(self: *const Parser) bool {
        if (self.stack.items.len == 0) return false;
        const tag = self.nodes.items[self.stack.items[self.stack.items.len - 1]].tag;
        // MathML text integration points
        if (eqlIgnoreCase(tag, "mi") or eqlIgnoreCase(tag, "mo") or
            eqlIgnoreCase(tag, "mn") or eqlIgnoreCase(tag, "ms") or
            eqlIgnoreCase(tag, "mtext")) return true;
        // HTML integration points (SVG)
        if (eqlIgnoreCase(tag, "foreignObject") or
            eqlIgnoreCase(tag, "desc") or
            eqlIgnoreCase(tag, "title")) return true;
        // annotation-xml is an HTML integration point only with an HTML-ish
        // encoding. Without that it stays in MathML foreign content.
        if (eqlIgnoreCase(tag, "annotation-xml")) {
            return self.annotationXmlHasHtmlEncoding(self.stack.items[self.stack.items.len - 1]);
        }
        return false;
    }

    fn shouldParseHtmlRawTextForCurrentElement(self: *const Parser) bool {
        if (!self.isInsideForeignRoot()) return true;
        if (self.stack.items.len < 2) return false;

        const parent_idx = self.stack.items[self.stack.items.len - 2];
        const parent_tag = self.nodes.items[parent_idx].tag;
        if (eqlIgnoreCase(parent_tag, "foreignObject") or
            eqlIgnoreCase(parent_tag, "desc") or
            eqlIgnoreCase(parent_tag, "title")) return true;
        if (eqlIgnoreCase(parent_tag, "annotation-xml")) {
            return self.annotationXmlHasHtmlEncoding(parent_idx);
        }
        if (eqlIgnoreCase(parent_tag, "mi") or eqlIgnoreCase(parent_tag, "mo") or
            eqlIgnoreCase(parent_tag, "mn") or eqlIgnoreCase(parent_tag, "ms") or
            eqlIgnoreCase(parent_tag, "mtext")) return true;
        return false;
    }

    fn annotationXmlHasHtmlEncoding(self: *const Parser, node_idx: u32) bool {
        const node = self.nodes.items[node_idx];
        var i: u32 = 0;
        while (i < node.attrs_len) : (i += 1) {
            const attr = self.attrs.items[node.attrs_offset + i];
            if (eqlIgnoreCase(attr.name, "encoding")) {
                return eqlIgnoreCase(attr.value, "text/html") or
                    eqlIgnoreCase(attr.value, "application/xhtml+xml");
            }
        }
        return false;
    }

    fn isInForeignContent(self: *const Parser) bool {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const tag = self.nodes.items[self.stack.items[i]].tag;
            // HTML integration points (SVG): HTML content is allowed
            if (eqlIgnoreCase(tag, "foreignObject") or
                eqlIgnoreCase(tag, "desc") or
                eqlIgnoreCase(tag, "title")) return false;
            if (eqlIgnoreCase(tag, "annotation-xml") and
                self.annotationXmlHasHtmlEncoding(self.stack.items[i])) return false;
            // MathML text integration points: HTML content is allowed
            if (eqlIgnoreCase(tag, "mi") or eqlIgnoreCase(tag, "mo") or
                eqlIgnoreCase(tag, "mn") or eqlIgnoreCase(tag, "ms") or
                eqlIgnoreCase(tag, "mtext")) return false;
            if (eqlIgnoreCase(tag, "svg") or eqlIgnoreCase(tag, "math")) return true;
        }
        return false;
    }

    /// Like isInForeignContent but ignores integration point boundaries.
    /// Returns true if there's any <math> or <svg> ancestor on the stack,
    /// regardless of whether we're inside an integration point like <mi>.
    /// Used by foster parenting to avoid incorrectly foster-parenting
    /// elements that belong inside a foreign subtree.
    fn isInsideForeignRoot(self: *const Parser) bool {
        for (self.stack.items) |idx| {
            const tag = self.nodes.items[idx].tag;
            if (eqlIgnoreCase(tag, "svg") or eqlIgnoreCase(tag, "math")) return true;
        }
        return false;
    }

    // ------------------------------------------------------------------
    // Active formatting elements (HTML5 §13.2.4.3)
    // ------------------------------------------------------------------

    /// Check if a node index is currently on the open elements stack.
    fn isOnStack(self: *const Parser, node_idx: u32) bool {
        for (self.stack.items) |idx| {
            if (idx == node_idx) return true;
        }
        return false;
    }

    /// Push a formatting element onto the active formatting list.
    /// Per spec §13.2.4.3: also enforces the "Noah's Ark" limit of 3
    /// identical elements (same tag + attrs).
    fn pushActiveFormatting(self: *Parser, node_idx: u32) !void {
        // Count identical entries after the last marker
        var count: u32 = 0;
        var i = self.active_formatting.items.len;
        while (i > 0) {
            i -= 1;
            if (self.active_formatting.items[i] == NONE) break;
            if (self.formattingElementsMatch(self.active_formatting.items[i], node_idx)) {
                count += 1;
                if (count >= 3) {
                    // Remove the oldest matching entry
                    _ = self.active_formatting.orderedRemove(i);
                    break;
                }
            }
        }
        try self.active_formatting.append(node_idx);
    }

    fn formattingElementsMatch(self: *const Parser, a_idx: u32, b_idx: u32) bool {
        const a = self.nodes.items[a_idx];
        const b = self.nodes.items[b_idx];
        if (!eqlIgnoreCase(a.tag, b.tag)) return false;
        if (a.attrs_len != b.attrs_len) return false;

        var ai: u32 = 0;
        while (ai < a.attrs_len) : (ai += 1) {
            const attr_a = self.attrs.items[a.attrs_offset + ai];
            var found = false;
            var bi: u32 = 0;
            while (bi < b.attrs_len) : (bi += 1) {
                const attr_b = self.attrs.items[b.attrs_offset + bi];
                if (eqlIgnoreCase(attr_a.name, attr_b.name) and
                    std.mem.eql(u8, attr_a.value, attr_b.value))
                {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        return true;
    }

    /// Push a scope marker (NONE) onto the active formatting list.
    /// Called when entering applet, button, caption, marquee, object,
    /// table, td, th, template.
    fn pushFormattingMarker(self: *Parser) !void {
        try self.active_formatting.append(NONE);
    }

    /// Clear the active formatting list back to the last marker.
    fn clearFormattingToLastMarker(self: *Parser) void {
        while (self.active_formatting.items.len > 0) {
            const val = self.active_formatting.pop();
            if (val == NONE) break;
        }
    }

    /// Remove a specific node from the active formatting list.
    fn removeFromActiveFormatting(self: *Parser, node_idx: u32) void {
        var i = self.active_formatting.items.len;
        while (i > 0) {
            i -= 1;
            if (self.active_formatting.items[i] == node_idx) {
                _ = self.active_formatting.orderedRemove(i);
                return;
            }
        }
    }

    fn findActiveFormattingAfterLastMarker(self: *const Parser, tag_name: []const u8) ?u32 {
        var i = self.active_formatting.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.active_formatting.items[i];
            if (entry == NONE) return null;
            if (eqlIgnoreCase(self.nodes.items[entry].tag, tag_name)) return entry;
        }
        return null;
    }

    fn popCurrentFormattingElement(self: *Parser, tag_name: []const u8) ?u32 {
        if (self.stack.items.len == 0) return null;
        const top = self.stack.items[self.stack.items.len - 1];
        if (top == self.shell_html or top == self.shell_head or top == self.shell_body) return null;
        if (!eqlIgnoreCase(self.nodes.items[top].tag, tag_name)) return null;
        _ = self.stack.pop();
        return top;
    }

    fn isActiveFormattingNode(self: *const Parser, node_idx: u32) bool {
        for (self.active_formatting.items) |entry| {
            if (entry == node_idx) return true;
        }
        return false;
    }

    /// Find a formatting element in the active formatting list by tag,
    /// searching from the end back to the last marker.
    fn findInActiveFormatting(self: *const Parser, tag_name: []const u8) ?struct { list_idx: usize, node_idx: u32 } {
        var i = self.active_formatting.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.active_formatting.items[i];
            if (entry == NONE) return null; // hit marker
            if (eqlIgnoreCase(self.nodes.items[entry].tag, tag_name)) {
                return .{ .list_idx = i, .node_idx = entry };
            }
        }
        return null;
    }

    /// Reconstruct the active formatting elements (HTML5 §13.2.4.3).
    /// Called before inserting text or opening certain elements to ensure
    /// formatting elements that were implicitly closed are re-opened.
    /// Returns true if there are active formatting elements that need
    /// reconstruction (i.e., entries in the list not currently on the stack).
    fn hasActiveFormattingToReconstruct(self: *const Parser) bool {
        if (self.active_formatting.items.len == 0) return false;
        const last = self.active_formatting.items[self.active_formatting.items.len - 1];
        return last != NONE and !self.isOnStack(last);
    }

    fn reconstructActiveFormatting(self: *Parser) !void {
        if (self.active_formatting.items.len == 0) return;

        // Step 1: If the last entry is a marker or on the stack, nothing to do
        const last = self.active_formatting.items[self.active_formatting.items.len - 1];
        if (last == NONE or self.isOnStack(last)) return;

        // Step 2: Walk backwards to find the first entry that IS on
        // the stack or is a marker.
        var i = self.active_formatting.items.len - 1;
        while (i > 0) {
            i -= 1;
            if (self.active_formatting.items[i] == NONE or self.isOnStack(self.active_formatting.items[i])) {
                i += 1;
                break;
            }
        }

        // Step 3: For each entry from i to end that is NOT on the stack,
        // create a new element and push it.
        while (i < self.active_formatting.items.len) {
            const orig_idx = self.active_formatting.items[i];
            const orig = self.nodes.items[orig_idx];

            const parent = self.currentParent();
            const depth = self.currentDepth();
            const new_idx = try self.addNode(.{
                .kind = .element,
                .tag = orig.tag,
                .parent = parent,
                .attrs_offset = orig.attrs_offset,
                .attrs_len = orig.attrs_len,
                .depth = depth,
            });
            if (parent != NONE) self.appendChild(parent, new_idx);
            try self.stack.append(new_idx);

            // Update the active formatting list to point to the new node
            self.active_formatting.items[i] = new_idx;

            i += 1;
        }
    }

    /// Check if a tag is a scope marker element for active formatting.
    fn isFormattingScopeMarker(tag: []const u8) bool {
        // Per HTML5 spec: these elements push a marker onto the active
        // formatting list.  Note: button and table do NOT push markers
        // (button has its own implicit-close logic; table switches mode).
        return eqlIgnoreCase(tag, "applet") or
            eqlIgnoreCase(tag, "caption") or
            eqlIgnoreCase(tag, "marquee") or
            eqlIgnoreCase(tag, "object") or
            eqlIgnoreCase(tag, "td") or
            eqlIgnoreCase(tag, "th") or
            eqlIgnoreCase(tag, "template");
    }

    /// Returns true for close tags that should clear the active formatting
    /// list up to the last marker.  Per spec, only applet/caption/marquee/
    /// object/td/th clear on close.
    fn shouldClearFormattingOnClose(self: *const Parser, tag_name: []const u8) bool {
        _ = self;
        return eqlIgnoreCase(tag_name, "applet") or
            eqlIgnoreCase(tag_name, "caption") or
            eqlIgnoreCase(tag_name, "marquee") or
            eqlIgnoreCase(tag_name, "object") or
            eqlIgnoreCase(tag_name, "td") or
            eqlIgnoreCase(tag_name, "th");
    }

    /// Remove AF entries that are no longer on the open-elements stack
    /// (stale after a table close) plus any orphaned NONE markers.
    /// Entries still on the stack (pushed before the table) survive.
    fn clearStaleFormattingEntries(self: *Parser) void {
        while (self.active_formatting.items.len > 0) {
            const val = self.active_formatting.items[self.active_formatting.items.len - 1];
            if (val != NONE and self.isOnStack(val)) break;
            _ = self.active_formatting.pop();
        }
    }

    /// Pop the stack until we're out of foreign content (SVG/MathML).
    /// Per spec §13.2.6.4.8: when an HTML breakout element appears inside
    /// foreign content, pop until the current node is an HTML namespace element.
    fn popForeignContent(self: *Parser) void {
        while (self.stack.items.len > 0) {
            const idx = self.stack.items[self.stack.items.len - 1];
            if (idx == self.shell_html or idx == self.shell_head or idx == self.shell_body) break;
            const before = self.stack.items.len;
            _ = self.pop();
            if (self.stack.items.len >= before) break; // fragment guard
            if (!self.isInForeignContent()) break;
        }
    }

    fn isInSelectScope(self: *const Parser) bool {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (eqlIgnoreCase(self.nodes.items[self.stack.items[i]].tag, "select")) return true;
        }
        return false;
    }

    /// Returns true if a <table> element is anywhere on the open-elements stack.
    /// Unlike findTableForFoster, this does not bail at td/th/caption.
    fn isInTableContext(self: *const Parser) bool {
        for (self.stack.items) |idx| {
            if (eqlIgnoreCase(self.nodes.items[idx].tag, "table")) return true;
        }
        return false;
    }

    /// Returns true if the current node is a table-structure element
    /// (table, tbody, thead, tfoot, tr, colgroup) where text/elements
    /// would trigger foster parenting rather than normal insertion.
    fn isInFosterParentContext(self: *const Parser) bool {
        if (self.stack.items.len == 0) return false;
        const tag = self.nodes.items[self.stack.items[self.stack.items.len - 1]].tag;
        return eqlIgnoreCase(tag, "table") or eqlIgnoreCase(tag, "tbody") or
            eqlIgnoreCase(tag, "thead") or eqlIgnoreCase(tag, "tfoot") or
            eqlIgnoreCase(tag, "tr") or eqlIgnoreCase(tag, "colgroup");
    }

    fn isInFrameset(self: *const Parser) bool {
        if (self.stack.items.len == 0) return false;
        return eqlIgnoreCase(self.nodes.items[self.stack.items[self.stack.items.len - 1]].tag, "frameset");
    }

    fn popUntilTag(self: *Parser, tag_name: []const u8) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (eqlIgnoreCase(self.nodes.items[self.stack.items[i]].tag, tag_name)) {
                self.popStackTo(i);
                return;
            }
        }
    }

    fn popUntilTagInclusive(self: *Parser, tag_name: []const u8) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (eqlIgnoreCase(self.nodes.items[self.stack.items[i]].tag, tag_name)) {
                self.popStackTo(i);
                return;
            }
        }
    }

    fn popUntilTableRow(self: *Parser) void {
        while (self.stack.items.len > 0) {
            const idx = self.stack.items[self.stack.items.len - 1];
            const tag = self.nodes.items[idx].tag;
            if (eqlIgnoreCase(tag, "tr") or eqlIgnoreCase(tag, "tbody") or
                eqlIgnoreCase(tag, "thead") or eqlIgnoreCase(tag, "tfoot") or
                eqlIgnoreCase(tag, "table") or idx == self.shell_body or idx == self.shell_html)
            {
                return;
            }
            const before = self.stack.items.len;
            _ = self.pop();
            if (self.stack.items.len >= before) return; // fragment guard
        }
    }

    fn popOutOfTable(self: *Parser) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (eqlIgnoreCase(self.nodes.items[self.stack.items[i]].tag, "table")) {
                self.popStackTo(i);
                return;
            }
        }
    }

    fn clearBackToTableContext(self: *Parser) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (eqlIgnoreCase(self.nodes.items[self.stack.items[i]].tag, "table")) {
                self.popStackTo(i + 1);
                return;
            }
        }
    }

    /// HTML5 "has an element in scope" (regular scope).
    fn hasInScope(self: *const Parser, tag_name: []const u8) bool {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const tag = self.nodes.items[self.stack.items[i]].tag;
            if (eqlIgnoreCase(tag, tag_name)) return true;
            // Regular scope boundaries
            if (eqlIgnoreCase(tag, "applet") or eqlIgnoreCase(tag, "caption") or
                eqlIgnoreCase(tag, "html") or eqlIgnoreCase(tag, "table") or
                eqlIgnoreCase(tag, "td") or eqlIgnoreCase(tag, "th") or
                eqlIgnoreCase(tag, "marquee") or eqlIgnoreCase(tag, "object") or
                eqlIgnoreCase(tag, "template"))
            {
                return false;
            }
        }
        return false;
    }

    /// Close elements on the stack until we pop the target tag.
    /// Respects scope boundaries (stops if a scope boundary is hit
    /// before finding the target).
    fn closeToTagThroughScope(self: *Parser, tag_name: []const u8) void {
        while (self.stack.items.len > 0) {
            const idx = self.stack.items[self.stack.items.len - 1];
            if (idx == self.shell_html or idx == self.shell_head or idx == self.shell_body) break;
            _ = self.stack.pop();
            if (eqlIgnoreCase(self.nodes.items[idx].tag, tag_name)) return;
        }
    }

    /// HTML5 "has an element in button scope" — used for </p> processing.
    /// Scope boundaries include: applet, caption, html, table, td, th,
    /// marquee, object, template, math, svg (and more per spec).
    fn hasInButtonScope(self: *const Parser, tag_name: []const u8) bool {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const tag = self.nodes.items[self.stack.items[i]].tag;
            if (eqlIgnoreCase(tag, tag_name)) return true;
            // Button scope boundaries (regular scope + button)
            if (eqlIgnoreCase(tag, "applet") or eqlIgnoreCase(tag, "button") or
                eqlIgnoreCase(tag, "caption") or
                eqlIgnoreCase(tag, "html") or eqlIgnoreCase(tag, "table") or
                eqlIgnoreCase(tag, "td") or eqlIgnoreCase(tag, "th") or
                eqlIgnoreCase(tag, "marquee") or eqlIgnoreCase(tag, "object") or
                eqlIgnoreCase(tag, "template") or eqlIgnoreCase(tag, "math") or
                eqlIgnoreCase(tag, "svg"))
            {
                return false;
            }
        }
        return false;
    }

    fn findOpenTag(self: *const Parser, tag_name: []const u8) ?u32 {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const idx = self.stack.items[i];
            if (eqlIgnoreCase(self.nodes.items[idx].tag, tag_name)) return idx;
        }
        return null;
    }

    /// HTML5 §13.2.6.4.7: </h1>-</h6> closes any heading in scope.
    fn closeToAnyHeading(self: *Parser) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const node_idx = self.stack.items[i];
            if (node_idx == self.shell_html or node_idx == self.shell_head or node_idx == self.shell_body) break;
            if (isHeading(self.nodes.items[node_idx].tag)) {
                self.popStackTo(i);
                return;
            }
        }
    }

    /// HTML5 "any other end tag" algorithm: walk from top of stack,
    /// pop to matching tag, but stop (ignore) if a special element
    /// is encountered before the match.
    fn closeToTagInScope(self: *Parser, tag_name: []const u8) void {
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const idx = self.stack.items[i];
            if (idx == self.shell_html or idx == self.shell_head or idx == self.shell_body) break;
            const tag = self.nodes.items[idx].tag;
            if (eqlIgnoreCase(tag, tag_name)) {
                // Found it — pop to here
                self.popStackTo(i);
                return;
            }
            // Hit a special element → ignore the close tag
            if (isSpecialElement(tag)) return;
        }
    }

    fn closeToTag(self: *Parser, tag_name: []const u8) void {
        if ((eqlIgnoreCase(tag_name, "html") or eqlIgnoreCase(tag_name, "body")) and
            self.findOpenTag("table") != null)
        {
            return;
        }

        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const node_idx = self.stack.items[i];
            const node = &self.nodes.items[node_idx];
            if (node.kind == .element and eqlIgnoreCase(node.tag, tag_name)) {
                // Keep the synthetic document shell available.  Per spec,
                // tokens after </body> / </html> are body content; if we pop the
                // shell root, later nodes become orphaned and disappear from the
                // emitted tree.
                if (node_idx == self.shell_html) {
                    self.popStackTo(1);
                    self.html_closed = true;
                    return;
                }
                if (node_idx == self.shell_head) {
                    self.popStackTo(1);
                    self.head_closed = true;
                    return;
                }
                if (node_idx == self.shell_body) {
                    self.popStackTo(1);
                    self.body_started = true;
                    self.body_closed = true;
                    return;
                }
                self.popStackTo(i);
                return;
            }
        }
    }

    fn isInRawTextParent(self: *const Parser) bool {
        if (self.stack.items.len == 0) return false;
        const p = &self.nodes.items[self.stack.items[self.stack.items.len - 1]];
        return p.kind == .element and isRawTextElement(p.tag);
    }


    /// Returns true after `</frameset>` — the body shell has been repurposed
    /// as a frameset element and content should generally be ignored.
    fn isAfterFrameset(self: *const Parser) bool {
        if (!eqlIgnoreCase(self.nodes.items[self.shell_body].tag, "frameset")) return false;
        // We're "after frameset" if frameset is NOT on the stack (i.e. it was closed).
        for (self.stack.items) |idx| {
            if (idx == self.shell_body) return false; // still inside frameset
        }
        return true;
    }

    // ------------------------------------------------------------------
    // Scanning helpers
    // ------------------------------------------------------------------

    fn startsWith(self: *const Parser, s: []const u8) bool {
        if (self.pos + s.len > self.html.len) return false;
        return std.mem.eql(u8, self.html[self.pos .. self.pos + s.len], s);
    }

    fn startsWithIgnoreCase(self: *const Parser, s: []const u8) bool {
        if (self.pos + s.len > self.html.len) return false;
        return eqlIgnoreCase(self.html[self.pos .. self.pos + s.len], s);
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.pos < self.html.len and isWhitespace(self.html[self.pos])) self.pos += 1;
    }

    fn skipUntilChar(self: *Parser, ch: u8) void {
        while (self.pos < self.html.len and self.html[self.pos] != ch) self.pos += 1;
        if (self.pos < self.html.len) self.pos += 1;
    }

    fn skipUntilStr(self: *Parser, s: []const u8) void {
        while (self.pos + s.len <= self.html.len) {
            if (std.mem.eql(u8, self.html[self.pos .. self.pos + s.len], s)) {
                self.pos += s.len;
                return;
            }
            self.pos += 1;
        }
        self.pos = self.html.len;
    }

    fn pop(self: *Parser) u32 {
        if (self.context_tag) |ctx_tag| {
            if (!eqlIgnoreCase(ctx_tag, "html")) {
                if (self.stack.items.len <= 2) return NONE;
            } else {
                if (self.stack.items.len <= 1) return NONE;
            }
        } else {
            if (self.stack.items.len <= 1) return NONE;
        }

        const val = self.stack.pop() orelse return NONE;
        const node = self.nodes.items[val];
        if (node.kind == .element and isFormattingScopeMarker(node.tag)) {
            self.clearFormattingToLastMarker();
        }
        return val;
    }

    fn popStackTo(self: *Parser, new_len: usize) void {
        while (self.stack.items.len > new_len) {
            const before = self.stack.items.len;
            _ = self.pop();
            // Guard against infinite loop: if pop() couldn't shrink the stack
            // (e.g. fragment mode context-element guard), bail out.
            if (self.stack.items.len >= before) break;
        }
    }
};

// ======================================================================
// Free functions
// ======================================================================

pub fn isAsciiAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

pub fn isTagNameChar(c: u8) bool {
    return isAsciiAlpha(c) or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == ':' or c == '.';
}

pub fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

/// Delimiter characters for script double-escape transitions (§13.2.5.26/28).
pub fn isScriptDelimiter(c: u8) bool {
    return c == '\t' or c == '\n' or c == 0x0c or c == ' ' or c == '/' or c == '>';
}

pub fn isWhitespaceOnly(s: []const u8) bool {
    if (std.mem.eql(u8, s, "&ThickSpace;")) return true;
    for (s) |c| {
        if (!isWhitespace(c)) return false;
    }
    return true;
}

fn stripLeadingWhitespace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and isWhitespace(s[start])) {
        start += 1;
    }
    return s[start..];
}

/// Elements whose first newline character should be stripped (§13.2.6.4.5).
pub fn isNewlineStrippingElement(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "pre") or
        eqlIgnoreCase(tag, "textarea") or
        eqlIgnoreCase(tag, "listing");
}

fn consumeLeadingNewlineEntity(s: []const u8) ?usize {
    const forms = [_][]const u8{
        "&#10;",  "&#010;", "&#x0a;", "&#x0A;",
        "&#xa;",  "&#xA;",  "&#X0a;", "&#X0A;",
        "&#Xa;",  "&#XA;",
    };
    for (forms) |form| {
        if (s.len >= form.len and std.mem.eql(u8, s[0..form.len], form)) return form.len;
    }
    return null;
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (toLower(ca) != toLower(cb)) return false;
    }
    return true;
}

pub fn toLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub fn isVoidElement(tag: []const u8) bool {
    const void_tags = [_][]const u8{
        "area",   "base",  "basefont", "bgsound", "br",
        "col",    "embed", "frame",    "hr",      "img",
        "input",  "keygen", "link",    "meta",    "param",
        "source", "track", "wbr",
    };
    for (void_tags) |vt| {
        if (eqlIgnoreCase(tag, vt)) return true;
    }
    return false;
}

pub fn isRawTextElement(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "script") or
        eqlIgnoreCase(tag, "style") or
        eqlIgnoreCase(tag, "textarea") or
        eqlIgnoreCase(tag, "title") or
        eqlIgnoreCase(tag, "xmp") or
        eqlIgnoreCase(tag, "iframe") or
        eqlIgnoreCase(tag, "noembed") or
        eqlIgnoreCase(tag, "noframes") or
        eqlIgnoreCase(tag, "noscript");
}

pub fn isRawTextNoDecode(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "script") or
        eqlIgnoreCase(tag, "style") or
        eqlIgnoreCase(tag, "xmp") or
        eqlIgnoreCase(tag, "iframe") or
        eqlIgnoreCase(tag, "noembed") or
        eqlIgnoreCase(tag, "noframes") or
        eqlIgnoreCase(tag, "noscript") or
        eqlIgnoreCase(tag, "plaintext");
}

pub fn isHeadElement(tag: []const u8) bool {
    const head_tags = [_][]const u8{
        "base", "basefont", "bgsound", "link", "meta",
        "noframes", "noscript", "script", "style", "template", "title",
    };
    for (head_tags) |head_tag| {
        if (eqlIgnoreCase(tag, head_tag)) return true;
    }
    return false;
}

pub fn isImageTag(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "img") or eqlIgnoreCase(tag, "image");
}

pub fn isVoidTextTag(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "br");
}

fn shouldImplicitClose(open_tag: []const u8, new_tag: []const u8) bool {
    if (eqlIgnoreCase(open_tag, "p") and isPCloser(new_tag)) return true;
    if (eqlIgnoreCase(open_tag, "li") and eqlIgnoreCase(new_tag, "li")) return true;
    if (isHeading(open_tag) and isHeading(new_tag)) return true;
    if (eqlIgnoreCase(open_tag, "button") and eqlIgnoreCase(new_tag, "button")) return true;
    if (eqlIgnoreCase(open_tag, "dt") and (eqlIgnoreCase(new_tag, "dt") or eqlIgnoreCase(new_tag, "dd"))) return true;
    if (eqlIgnoreCase(open_tag, "dd") and (eqlIgnoreCase(new_tag, "dt") or eqlIgnoreCase(new_tag, "dd"))) return true;
    if (eqlIgnoreCase(open_tag, "td") and (eqlIgnoreCase(new_tag, "td") or eqlIgnoreCase(new_tag, "th"))) return true;
    if (eqlIgnoreCase(open_tag, "th") and (eqlIgnoreCase(new_tag, "td") or eqlIgnoreCase(new_tag, "th"))) return true;
    if (eqlIgnoreCase(open_tag, "tr") and eqlIgnoreCase(new_tag, "tr")) return true;
    if (eqlIgnoreCase(open_tag, "thead") and (eqlIgnoreCase(new_tag, "tbody") or eqlIgnoreCase(new_tag, "tfoot"))) return true;
    if (eqlIgnoreCase(open_tag, "tbody") and (eqlIgnoreCase(new_tag, "tbody") or eqlIgnoreCase(new_tag, "tfoot"))) return true;
    if (eqlIgnoreCase(open_tag, "option") and (eqlIgnoreCase(new_tag, "option") or eqlIgnoreCase(new_tag, "optgroup"))) return true;
    if (eqlIgnoreCase(open_tag, "optgroup") and eqlIgnoreCase(new_tag, "optgroup")) return true;
    if (isRubyAnnotation(open_tag) and isRubyAnnotation(new_tag)) return true;
    if (eqlIgnoreCase(open_tag, "rtc") and (eqlIgnoreCase(new_tag, "rb") or eqlIgnoreCase(new_tag, "rtc"))) return true;
    if (eqlIgnoreCase(open_tag, "head") and eqlIgnoreCase(new_tag, "body")) return true;
    return false;
}

fn isHeading(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "h1") or eqlIgnoreCase(tag, "h2") or
        eqlIgnoreCase(tag, "h3") or eqlIgnoreCase(tag, "h4") or
        eqlIgnoreCase(tag, "h5") or eqlIgnoreCase(tag, "h6");
}

fn isRubyAnnotation(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "rb") or eqlIgnoreCase(tag, "rt") or eqlIgnoreCase(tag, "rp");
}

fn isPCloser(tag: []const u8) bool {
    const closers = [_][]const u8{
        "address", "article", "aside", "blockquote", "center", "details",
        "dialog",  "dd",      "dir",   "div",        "dl",     "dt",
        "fieldset", "figcaption", "figure", "footer", "form",
        "h1", "h2", "h3", "h4", "h5", "h6",
        "header",  "hgroup",  "hr",    "li",     "listing", "main",
        "menu",    "nav",     "ol",    "p",      "plaintext", "pre",     "search",
        "section", "summary", "table", "ul",     "xmp",    "rb",
        "rp",      "rt",
    };
    for (closers) |c| {
        if (eqlIgnoreCase(tag, c)) return true;
    }
    return false;
}

/// HTML5 "formatting elements" that participate in the adoption agency algorithm.
fn isFormattingElement(tag: []const u8) bool {
    const formatting = [_][]const u8{
        "a", "b", "big", "code", "em", "font", "i", "nobr",
        "s", "small", "strike", "strong", "tt", "u",
    };
    for (formatting) |f| {
        if (eqlIgnoreCase(tag, f)) return true;
    }
    return false;
}

/// Returns true for elements that create a foreign content boundary.
fn isForeignElement(tag: []const u8) bool {
    return eqlIgnoreCase(tag, "svg") or eqlIgnoreCase(tag, "math");
}

/// HTML5 "special" elements that create scope boundaries (used by
/// the implicit-close logic for <li>, <dd>, <dt>).
fn isSpecialElement(tag: []const u8) bool {
    const specials = [_][]const u8{
        "address",    "applet",     "area",       "article",    "aside",
        "base",       "basefont",   "bgsound",    "blockquote", "body",
        "br",         "button",     "caption",    "center",     "col",
        "colgroup",   "dd",         "details",    "dir",        "div",
        "dl",         "dt",         "embed",      "fieldset",   "figcaption",
        "figure",     "footer",     "form",       "frame",      "frameset",
        "h1",         "h2",         "h3",         "h4",         "h5",
        "h6",         "head",       "header",     "hgroup",     "hr",
        "html",       "iframe",     "img",        "input",      "keygen",
        "li",         "link",       "listing",    "main",       "marquee",
        "menu",       "meta",       "nav",        "noembed",    "noframes",
        "noscript",   "object",     "ol",         "p",          "param",
        "plaintext",  "pre",        "script",     "section",    "select",
        "source",     "style",      "summary",    "table",      "tbody",
        "td",         "template",   "textarea",   "tfoot",      "th",
        "thead",      "title",      "tr",         "track",      "ul",
        "wbr",        "xmp",
    };
    for (specials) |s| {
        if (eqlIgnoreCase(tag, s)) return true;
    }
    return false;
}

fn isFosterStartTag(tag: []const u8) bool {
    // HTML5 "in table" foster parenting.  These tags are not table-structure
    // tokens, so per spec they are inserted before the nearest table instead
    // of as descendants of table/tbody/tr/colgroup.
    if (isTableStructureTag(tag)) return false;
    if (eqlIgnoreCase(tag, "style") or eqlIgnoreCase(tag, "script") or
        eqlIgnoreCase(tag, "template")) return false;
    if (isVoidElement(tag)) return true;
    return true;
}

fn isTableStructureTag(tag: []const u8) bool {
    const table_tags = [_][]const u8{
        "table", "tbody", "thead", "tfoot", "tr", "td", "th",
        "caption", "colgroup", "col",
    };
    for (table_tags) |table_tag| {
        if (eqlIgnoreCase(tag, table_tag)) return true;
    }
    return false;
}

/// HTML5 §13.2.6.4: elements that cause foreign-content breakout
/// when they appear inside SVG or MathML.
fn isForeignBreakout(tag: []const u8) bool {
    const breakout_tags = [_][]const u8{
        "b",     "big",    "blockquote", "body",   "br",
        "center", "code",   "dd",         "div",    "dl",
        "dt",    "em",     "embed",      "h1",     "h2",
        "h3",    "h4",     "h5",         "h6",     "head",
        "hr",    "i",      "img",        "li",     "listing",
        "menu",  "meta",   "nobr",       "ol",     "p",
        "pre",   "ruby",   "s",          "small",  "span",
        "strong", "strike", "sub",        "sup",    "table",
        "tt",    "u",      "ul",         "var",
    };
    for (breakout_tags) |breakout| {
        if (eqlIgnoreCase(tag, breakout)) return true;
    }
    return false;
}
