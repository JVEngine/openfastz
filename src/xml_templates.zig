//! Loader for FAST 1.1 XML template definitions (`<templates>` documents).
//!
//! Everything is allocated from the caller's arena, so the returned templates
//! have stable addresses and live as long as the arena.
//!
//! Supported: uInt32/uInt64/int32/int64, string (ascii/unicode), decimal (whole-value
//! operator only), byteVector, sequence, group, static/dynamic templateRef, the
//! operators constant/default/copy/increment/delta/tail, and the `dictionary`
//! attribute (global, template, or the name of a custom dictionary). As in the
//! FAST specification, fields without a `dictionary` attribute use the global
//! dictionary keyed by field name. Templates without an `id` can only be used
//! through `templateRef` (they get `fast.no_template_id`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const fast = @import("fast.zig");

pub const Error = error{
    MalformedXml,
    UnsupportedXml,
    InvalidTemplate,
    UnknownTemplateRef,
    InvalidInitialValue,
} || Allocator.Error;

const Attr = struct { name: []const u8, value: []const u8 };

const Node = struct {
    name: []const u8,
    attrs: []const Attr = &.{},
    children: []const Node = &.{},

    fn attr(self: Node, name: []const u8) ?[]const u8 {
        for (self.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
};

// -------------------------------------------------------------------- parser

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len and std.ascii.isWhitespace(self.src[self.pos])) self.pos += 1;
    }

    fn startsWith(self: *Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, self.src[self.pos..], s);
    }

    fn skipPast(self: *Parser, end: []const u8) Error!void {
        const i = std.mem.indexOfPos(u8, self.src, self.pos, end) orelse return error.MalformedXml;
        self.pos = i + end.len;
    }

    /// Skip text, comments, processing instructions and doctype up to the next tag.
    fn nextTag(self: *Parser) Error!void {
        while (true) {
            const i = std.mem.indexOfScalarPos(u8, self.src, self.pos, '<') orelse return error.MalformedXml;
            self.pos = i;
            if (self.startsWith("<!--")) {
                try self.skipPast("-->");
            } else if (self.startsWith("<?")) {
                try self.skipPast("?>");
            } else if (self.startsWith("<!")) {
                try self.skipPast(">");
            } else return;
        }
    }

    fn name(self: *Parser) Error![]const u8 {
        const start = self.pos;
        while (self.pos < self.src.len) : (self.pos += 1) {
            const c = self.src[self.pos];
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':')) break;
        }
        if (self.pos == start) return error.MalformedXml;
        const full = self.src[start..self.pos];
        // Drop any namespace prefix.
        return if (std.mem.lastIndexOfScalar(u8, full, ':')) |i| full[i + 1 ..] else full;
    }

    fn unescape(self: *Parser, raw: []const u8) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] != '&') {
                try out.append(self.arena, raw[i]);
                i += 1;
                continue;
            }
            const semi = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse return error.MalformedXml;
            const ent = raw[i + 1 .. semi];
            if (std.mem.eql(u8, ent, "amp")) {
                try out.append(self.arena, '&');
            } else if (std.mem.eql(u8, ent, "lt")) {
                try out.append(self.arena, '<');
            } else if (std.mem.eql(u8, ent, "gt")) {
                try out.append(self.arena, '>');
            } else if (std.mem.eql(u8, ent, "quot")) {
                try out.append(self.arena, '"');
            } else if (std.mem.eql(u8, ent, "apos")) {
                try out.append(self.arena, '\'');
            } else if (ent.len > 1 and ent[0] == '#') {
                const cp = (if (ent[1] == 'x')
                    std.fmt.parseInt(u21, ent[2..], 16)
                else
                    std.fmt.parseInt(u21, ent[1..], 10)) catch return error.MalformedXml;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return error.MalformedXml;
                try out.appendSlice(self.arena, buf[0..n]);
            } else return error.MalformedXml;
            i = semi + 1;
        }
        return out.items;
    }

    /// Parse one element; `self.pos` must be at its '<'.
    fn element(self: *Parser) Error!Node {
        self.pos += 1;
        const tag = try self.name();
        var attrs: std.ArrayList(Attr) = .empty;
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) return error.MalformedXml;
            const c = self.src[self.pos];
            if (c == '/') {
                if (!self.startsWith("/>")) return error.MalformedXml;
                self.pos += 2;
                return .{ .name = tag, .attrs = attrs.items };
            }
            if (c == '>') {
                self.pos += 1;
                break;
            }
            const an = try self.name();
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != '=') return error.MalformedXml;
            self.pos += 1;
            self.skipWs();
            if (self.pos >= self.src.len) return error.MalformedXml;
            const q = self.src[self.pos];
            if (q != '"' and q != '\'') return error.MalformedXml;
            const end = std.mem.indexOfScalarPos(u8, self.src, self.pos + 1, q) orelse return error.MalformedXml;
            const val = try self.unescape(self.src[self.pos + 1 .. end]);
            self.pos = end + 1;
            if (!std.mem.eql(u8, an, "xmlns")) try attrs.append(self.arena, .{ .name = an, .value = val });
        }
        var kids: std.ArrayList(Node) = .empty;
        while (true) {
            try self.nextTag();
            if (self.startsWith("</")) {
                self.pos += 2;
                const close = try self.name();
                if (!std.mem.eql(u8, close, tag)) return error.MalformedXml;
                self.skipWs();
                if (self.pos >= self.src.len or self.src[self.pos] != '>') return error.MalformedXml;
                self.pos += 1;
                return .{ .name = tag, .attrs = attrs.items, .children = kids.items };
            }
            try kids.append(self.arena, try self.element());
        }
    }
};

fn parseDocument(arena: Allocator, src: []const u8) Error!Node {
    var p: Parser = .{ .arena = arena, .src = src };
    try p.nextTag();
    return p.element();
}

// -------------------------------------------------------------------- mapper

const Loader = struct {
    arena: Allocator,
    templates: []fast.Template,

    fn findTemplate(self: *Loader, name: []const u8) ?*const fast.Template {
        for (self.templates) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    const Dict = struct {
        scope: fast.Scope = .global,
        name: []const u8 = "",
    };

    fn scope(attr: ?[]const u8, inherited: Dict) Dict {
        const a = attr orelse return inherited;
        if (std.mem.eql(u8, a, "global")) return .{};
        if (std.mem.eql(u8, a, "template")) return .{ .scope = .template };
        return .{ .scope = .named, .name = a };
    }

    fn fields(self: *Loader, parent: Node, dict: Dict) Error![]const fast.Field {
        var out: std.ArrayList(fast.Field) = .empty;
        for (parent.children) |n| {
            if (std.mem.eql(u8, n.name, "typeRef")) continue;
            try out.append(self.arena, try self.field(n, dict));
        }
        return out.items;
    }

    fn field(self: *Loader, n: Node, inherited: Dict) Error!fast.Field {
        const dict = scope(n.attr("dictionary"), inherited);
        const is_ref = std.mem.eql(u8, n.name, "templateRef");
        const fname = n.attr("name") orelse if (is_ref) "" else return error.InvalidTemplate;
        const optional = if (n.attr("presence")) |p| std.mem.eql(u8, p, "optional") else false;
        var f: fast.Field = .{ .name = fname, .kind = .uint, .optional = optional, .dictionary = dict.scope, .dict_name = dict.name };

        const Map = struct { tag: []const u8, kind: fast.Kind, bits: u7 = 64 };
        const simple = [_]Map{
            .{ .tag = "uInt32", .kind = .uint, .bits = 32 },
            .{ .tag = "uInt64", .kind = .uint },
            .{ .tag = "int32", .kind = .int, .bits = 32 },
            .{ .tag = "int64", .kind = .int },
            .{ .tag = "decimal", .kind = .decimal },
            .{ .tag = "byteVector", .kind = .bytes },
        };
        var matched = false;
        for (simple) |m| if (std.mem.eql(u8, n.name, m.tag)) {
            f.kind = m.kind;
            f.bits = m.bits;
            matched = true;
        };
        if (!matched) {
            if (std.mem.eql(u8, n.name, "string")) {
                const cs = n.attr("charset") orelse "ascii";
                f.kind = if (std.mem.eql(u8, cs, "unicode")) .unicode else .ascii;
            } else if (std.mem.eql(u8, n.name, "group")) {
                f.kind = .group;
                f.fields = try self.fields(n, dict);
                return f;
            } else if (std.mem.eql(u8, n.name, "sequence")) {
                f.kind = .sequence;
                f.bits = 32;
                var len_node: ?Node = null;
                var body: std.ArrayList(Node) = .empty;
                for (n.children) |c| {
                    if (std.mem.eql(u8, c.name, "length")) len_node = c else try body.append(self.arena, c);
                }
                f.fields = try self.fields(.{ .name = "body", .children = body.items }, dict);
                if (len_node) |l| {
                    if (l.attr("name")) |ln| f.key = ln;
                    try self.operator(&f, l, true);
                }
                return f;
            } else if (is_ref) {
                f.kind = .templateRef;
                if (n.attr("name")) |tn| {
                    f.ref = self.findTemplate(tn) orelse return error.UnknownTemplateRef;
                } else f.ref = null;
                return f;
            } else return error.UnsupportedXml;
        }
        try self.operator(&f, n, false);
        return f;
    }

    /// Apply the (single) operator child of `n` to `f`. For a sequence length
    /// node, an explicit `name` is ignored.
    fn operator(self: *Loader, f: *fast.Field, n: Node, is_length: bool) Error!void {
        var seen = false;
        for (n.children) |c| {
            if (std.mem.eql(u8, c.name, "length")) continue; // length preamble of byteVector/string
            if (f.kind == .decimal and (std.mem.eql(u8, c.name, "exponent") or std.mem.eql(u8, c.name, "mantissa")))
                return error.UnsupportedXml;
            const op: fast.Op = if (std.mem.eql(u8, c.name, "constant")) .constant
            else if (std.mem.eql(u8, c.name, "default")) .default
            else if (std.mem.eql(u8, c.name, "copy")) .copy
            else if (std.mem.eql(u8, c.name, "increment")) .increment
            else if (std.mem.eql(u8, c.name, "delta")) .delta
            else if (std.mem.eql(u8, c.name, "tail")) .tail
            else return error.UnsupportedXml;
            if (seen) return error.InvalidTemplate;
            seen = true;
            f.op = op;
            if (c.attr("dictionary")) |d| {
                const sc = scope(d, .{ .scope = f.dictionary, .name = f.dict_name });
                f.dictionary = sc.scope;
                f.dict_name = sc.name;
            }
            if (c.attr("key")) |k| f.key = k;
            if (c.attr("value")) |v| {
                f.initial = try self.initial(if (is_length) .uint else f.kind, v);
            } else if (op == .constant) return error.InvalidTemplate;
        }
    }

    fn initial(self: *Loader, kind: fast.Kind, text: []const u8) Error!fast.Value {
        const t = std.mem.trim(u8, text, " \t\r\n");
        return switch (kind) {
            .uint => .{ .uint = std.fmt.parseInt(u64, t, 10) catch return error.InvalidInitialValue },
            .int => .{ .int = std.fmt.parseInt(i64, t, 10) catch return error.InvalidInitialValue },
            .ascii, .unicode => .{ .str = try self.arena.dupe(u8, text) },
            .bytes => .{ .bytes = try hexBytes(self.arena, t) },
            .decimal => .{ .dec = try parseDecimal(t) },
            .sequence, .group, .templateRef => error.InvalidInitialValue,
        };
    }
};

fn hexBytes(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var hi: ?u8 = null;
    for (text) |c| {
        if (std.ascii.isWhitespace(c)) continue;
        const d = std.fmt.charToDigit(c, 16) catch return error.InvalidInitialValue;
        if (hi) |h| {
            try out.append(arena, h << 4 | d);
            hi = null;
        } else hi = d;
    }
    if (hi != null) return error.InvalidInitialValue;
    return out.items;
}

/// Parse "123.45", "-0.5", "1e3" or "12.5e-2" into exponent/mantissa.
fn parseDecimal(text: []const u8) Error!fast.Decimal {
    var s = text;
    var exp: i32 = 0;
    if (std.mem.indexOfAny(u8, s, "eE")) |i| {
        exp = std.fmt.parseInt(i32, s[i + 1 ..], 10) catch return error.InvalidInitialValue;
        s = s[0..i];
    }
    var digits: [24]u8 = undefined;
    var n: usize = 0;
    var neg = false;
    var seen_dot = false;
    for (s, 0..) |c, i| {
        if (c == '-' and i == 0) {
            neg = true;
        } else if (c == '+' and i == 0) {} else if (c == '.' and !seen_dot) {
            seen_dot = true;
        } else if (std.ascii.isDigit(c)) {
            if (n >= digits.len) return error.InvalidInitialValue;
            digits[n] = c;
            n += 1;
            if (seen_dot) exp -= 1;
        } else return error.InvalidInitialValue;
    }
    if (n == 0) return error.InvalidInitialValue;
    var m = std.fmt.parseInt(i64, digits[0..n], 10) catch return error.InvalidInitialValue;
    // Normalise trailing zeros of the mantissa into the exponent.
    while (m != 0 and @rem(m, 10) == 0) : (exp += 1) m = @divExact(m, 10);
    if (m == 0) exp = 0;
    return .{ .exponent = exp, .mantissa = if (neg) -m else m };
}

/// Parse an XML template document. Returned memory is owned by `arena`.
pub fn load(arena: Allocator, xml: []const u8) Error![]const fast.Template {
    const root = try parseDocument(arena, xml);
    if (!std.mem.eql(u8, root.name, "templates") and !std.mem.eql(u8, root.name, "template"))
        return error.InvalidTemplate;

    const nodes: []const Node = if (std.mem.eql(u8, root.name, "template")) (&[_]Node{root}) else root.children;
    var count: usize = 0;
    for (nodes) |n| {
        if (std.mem.eql(u8, n.name, "template")) count += 1;
    }
    var l: Loader = .{ .arena = arena, .templates = try arena.alloc(fast.Template, count) };

    // First pass registers names and ids so templateRefs may point forward.
    var i: usize = 0;
    for (nodes) |n| {
        if (!std.mem.eql(u8, n.name, "template")) continue;
        const name = n.attr("name") orelse return error.InvalidTemplate;
        const id = if (n.attr("id")) |t|
            std.fmt.parseInt(u64, t, 0) catch return error.InvalidTemplate
        else
            fast.no_template_id;
        l.templates[i] = .{ .id = id, .name = name, .fields = &.{} };
        i += 1;
    }
    const top = Loader.scope(root.attr("dictionary"), .{});
    i = 0;
    for (nodes) |n| {
        if (!std.mem.eql(u8, n.name, "template")) continue;
        const dict = Loader.scope(n.attr("dictionary"), top);
        l.templates[i].fields = try l.fields(n, dict);
        i += 1;
    }
    return l.templates;
}

// --------------------------------------------------------------------- tests

test "load templates and round trip" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!-- sample -->
        \\<templates xmlns="http://www.fixprotocol.org/ns/fast/td/1.1">
        \\  <template name="Quote" id="1">
        \\    <string name="Symbol" charset="ascii"><copy/></string>
        \\    <uInt32 name="Seq"><increment value="1"/></uInt32>
        \\    <decimal name="Px" presence="optional"/>
        \\    <string name="Note" charset="unicode" presence="optional"/>
        \\    <byteVector name="Raw"><length name="RawLen"/></byteVector>
        \\    <group name="Meta" presence="optional">
        \\      <int64 name="Flag"><default value="-3"/></int64>
        \\    </group>
        \\    <sequence name="Legs">
        \\      <length name="NoLegs"><copy/></length>
        \\      <uInt32 name="Qty"><delta/></uInt32>
        \\      <templateRef name="Side"/>
        \\    </sequence>
        \\    <templateRef/>
        \\  </template>
        \\  <template name="Side" id="2">
        \\    <string name="S"><constant value="B&amp;S"/></string>
        \\  </template>
        \\</templates>
    ;
    const tmpls = try load(arena, xml);
    try std.testing.expectEqual(@as(usize, 2), tmpls.len);
    const q = tmpls[0];
    try std.testing.expectEqual(@as(u64, 1), q.id);
    try std.testing.expectEqual(@as(usize, 8), q.fields.len);
    try std.testing.expectEqual(fast.Op.increment, q.fields[1].op);
    try std.testing.expectEqual(@as(u64, 1), q.fields[1].initial.?.uint);
    try std.testing.expect(q.fields[2].optional and q.fields[2].kind == .decimal);
    try std.testing.expectEqual(fast.Kind.unicode, q.fields[3].kind);
    try std.testing.expectEqual(@as(i64, -3), q.fields[5].fields[0].initial.?.int);
    try std.testing.expectEqual(fast.Op.copy, q.fields[6].op);
    try std.testing.expect(q.fields[6].fields[1].ref == &tmpls[1]);
    try std.testing.expect(q.fields[7].ref == null);
    try std.testing.expectEqualStrings("B&S", tmpls[1].fields[0].initial.?.str);

    const rec = try arena.dupe(?fast.Value, &.{
        .{ .str = "ES" },
        .{ .uint = 1 },
        .{ .dec = .{ .exponent = -2, .mantissa = 450025 } },
        null,
        .{ .bytes = "\x01\x02" },
        null,
        .{ .seq = try arena.dupe(fast.Record, &.{.{ .values = try arena.dupe(?fast.Value, &.{
            .{ .uint = 7 },
            .{ .group = .{ .values = try arena.dupe(?fast.Value, &.{.{ .str = "B&S" }}) } },
        }) }}) },
        .{ .dyn = .{ .template = &tmpls[1], .record = .{ .values = try arena.dupe(?fast.Value, &.{.{ .str = "B&S" }}) } } },
    });
    var enc = fast.Encoder.init(gpa);
    defer enc.deinit();
    var dec = fast.Decoder.init(gpa, tmpls);
    defer dec.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try enc.encode(&out, &tmpls[0], .{ .values = rec });
    const d = try dec.decode(arena, out.items);
    try std.testing.expectEqual(out.items.len, d.len);
    try std.testing.expect(d.record.values[2].?.dec.mantissa == 450025);
    try std.testing.expectEqualStrings("ES", d.record.values[0].?.str);
}

test "decimal literals" {
    try std.testing.expectEqual(fast.Decimal{ .exponent = -2, .mantissa = 12345 }, try parseDecimal("123.45"));
    try std.testing.expectEqual(fast.Decimal{ .exponent = 3, .mantissa = -1 }, try parseDecimal("-1e3"));
    try std.testing.expectEqual(fast.Decimal{ .exponent = -1, .mantissa = 5 }, try parseDecimal("0.50"));
}

test "malformed and unsupported documents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectError(error.MalformedXml, load(a, "<templates><template name='a' id='1'></templates>"));
    try std.testing.expectError(error.UnsupportedXml, load(a, "<templates><template name='a' id='1'><foo name='x'/></template></templates>"));
    try std.testing.expectError(error.UnknownTemplateRef, load(a, "<templates><template name='a' id='1'><templateRef name='zz'/></template></templates>"));
    try std.testing.expectError(error.UnsupportedXml, load(a, "<templates><template name='a' id='1'><decimal name='d'><exponent><copy/></exponent></decimal></template></templates>"));
}

test "id-less templates, named and default global dictionaries" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const xml =
        \\<templates>
        \\  <template name="Hdr"><string name="SendingTime"><tail/></string></template>
        \\  <template name="Entry" id="6" dictionary="Entry">
        \\    <typeRef name="Entry"/>
        \\    <string name="Type" presence="optional"><copy/></string>
        \\  </template>
        \\  <template name="Msg" id="7" dictionary="Msg">
        \\    <templateRef name="Hdr"/>
        \\    <sequence name="Entries" presence="optional">
        \\      <length name="NoEntries"><copy/></length>
        \\      <templateRef name="Entry"/>
        \\    </sequence>
        \\  </template>
        \\</templates>
    ;
    const tmpls = try load(arena, xml);
    try std.testing.expectEqual(fast.no_template_id, tmpls[0].id);
    try std.testing.expectEqual(fast.Scope.global, tmpls[0].fields[0].dictionary);
    try std.testing.expectEqual(fast.Scope.named, tmpls[1].fields[0].dictionary);
    try std.testing.expectEqualStrings("Entry", tmpls[1].fields[0].dict_name);
    try std.testing.expectEqualStrings("NoEntries", tmpls[2].fields[1].key);

    var enc = fast.Encoder.init(gpa);
    defer enc.deinit();
    var dec = fast.Decoder.init(gpa, tmpls);
    defer dec.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ends: [2]usize = undefined;
    for (&ends) |*e| {
        const entry = try arena.dupe(?fast.Value, &.{.{ .str = "0" }});
        const elem = try arena.dupe(?fast.Value, &.{.{ .group = .{ .values = entry } }});
        const seq = try arena.dupe(fast.Record, &.{.{ .values = elem }});
        const hdr = try arena.dupe(?fast.Value, &.{.{ .str = "20110909" }});
        const vals = try arena.dupe(?fast.Value, &.{ .{ .group = .{ .values = hdr } }, .{ .seq = seq } });
        try enc.encode(&out, &tmpls[2], .{ .values = vals });
        e.* = out.items.len;
    }
    // The second message reuses every previous value from the dictionaries.
    try std.testing.expect(ends[1] - ends[0] < ends[0]);
    var pos: usize = 0;
    for (ends) |_| {
        const d = try dec.decode(arena, out.items[pos..]);
        pos += d.len;
        try std.testing.expectEqualStrings("0", d.record.values[1].?.seq[0].values[0].?.group.values[0].?.str);
        try std.testing.expectEqualStrings("20110909", d.record.values[0].?.group.values[0].?.str);
    }
}
