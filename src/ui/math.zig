//! Inline math as one line of Unicode, since a drawn box cannot sit inside
//! text (display equations are typeset: `math_view.zig`). Not all of TeX: an
//! unknown command is shown as written.
const std = @import("std");

const max_depth = 24;
/// Longer sources are shown as written.
const max_source = 4096;

const Class = enum { ord, bin, rel, open, close, punct, op };

const Node = union(enum) {
    sym: struct { s: []const u8, class: Class = .ord, large: bool = false, limits: bool = false, italic: bool = false },
    row: []const *Node,
    frac: struct { num: *Node, den: *Node, bar: bool = true },
    sqrt: struct { body: *Node, index: ?*Node },
    scripts: struct { base: *Node, sub: ?*Node, sup: ?*Node },
    fenced: struct { left: []const u8, right: []const u8, body: *Node },
    boxed: *Node,
    accent: struct { mark: []const u8, body: *Node },
    grid: struct { rows: []const []const *Node, aligned: bool },
    space: f32,
};

const symbols = std.StaticStringMap(struct { []const u8, Class }).initComptime(.{
    .{ "alpha", .{ "α", .ord } },
    .{ "beta", .{ "β", .ord } },
    .{ "gamma", .{ "γ", .ord } },
    .{ "delta", .{ "δ", .ord } },
    .{ "epsilon", .{ "ε", .ord } },
    .{ "varepsilon", .{ "ε", .ord } },
    .{ "zeta", .{ "ζ", .ord } },
    .{ "eta", .{ "η", .ord } },
    .{ "theta", .{ "θ", .ord } },
    .{ "iota", .{ "ι", .ord } },
    .{ "kappa", .{ "κ", .ord } },
    .{ "lambda", .{ "λ", .ord } },
    .{ "mu", .{ "μ", .ord } },
    .{ "nu", .{ "ν", .ord } },
    .{ "xi", .{ "ξ", .ord } },
    .{ "pi", .{ "π", .ord } },
    .{ "rho", .{ "ρ", .ord } },
    .{ "sigma", .{ "σ", .ord } },
    .{ "tau", .{ "τ", .ord } },
    .{ "upsilon", .{ "υ", .ord } },
    .{ "phi", .{ "φ", .ord } },
    .{ "varphi", .{ "φ", .ord } },
    .{ "chi", .{ "χ", .ord } },
    .{ "psi", .{ "ψ", .ord } },
    .{ "omega", .{ "ω", .ord } },
    .{ "Gamma", .{ "Γ", .ord } },
    .{ "Delta", .{ "Δ", .ord } },
    .{ "Theta", .{ "Θ", .ord } },
    .{ "Lambda", .{ "Λ", .ord } },
    .{ "Xi", .{ "Ξ", .ord } },
    .{ "Pi", .{ "Π", .ord } },
    .{ "Sigma", .{ "Σ", .ord } },
    .{ "Phi", .{ "Φ", .ord } },
    .{ "Psi", .{ "Ψ", .ord } },
    .{ "Omega", .{ "Ω", .ord } },
    .{ "infty", .{ "∞", .ord } },
    .{ "partial", .{ "∂", .ord } },
    .{ "nabla", .{ "∇", .ord } },
    .{ "forall", .{ "∀", .ord } },
    .{ "exists", .{ "∃", .ord } },
    .{ "emptyset", .{ "∅", .ord } },
    .{ "angle", .{ "∠", .ord } },
    .{ "degree", .{ "°", .ord } },
    .{ "prime", .{ "′", .ord } },
    .{ "ldots", .{ "…", .ord } },
    .{ "dots", .{ "…", .ord } },
    .{ "cdots", .{ "⋯", .ord } },
    .{ "vdots", .{ "⋮", .ord } },
    .{ "circ", .{ "∘", .bin } },
    .{ "cdot", .{ "⋅", .bin } },
    .{ "times", .{ "×", .bin } },
    .{ "div", .{ "÷", .bin } },
    .{ "pm", .{ "±", .bin } },
    .{ "mp", .{ "∓", .bin } },
    .{ "ast", .{ "∗", .bin } },
    .{ "cup", .{ "∪", .bin } },
    .{ "cap", .{ "∩", .bin } },
    .{ "wedge", .{ "∧", .bin } },
    .{ "vee", .{ "∨", .bin } },
    .{ "oplus", .{ "⊕", .bin } },
    .{ "otimes", .{ "⊗", .bin } },
    .{ "setminus", .{ "∖", .bin } },
    .{ "le", .{ "≤", .rel } },
    .{ "leq", .{ "≤", .rel } },
    .{ "ge", .{ "≥", .rel } },
    .{ "geq", .{ "≥", .rel } },
    .{ "ne", .{ "≠", .rel } },
    .{ "neq", .{ "≠", .rel } },
    .{ "approx", .{ "≈", .rel } },
    .{ "equiv", .{ "≡", .rel } },
    .{ "sim", .{ "∼", .rel } },
    .{ "cong", .{ "≅", .rel } },
    .{ "propto", .{ "∝", .rel } },
    .{ "in", .{ "∈", .rel } },
    .{ "notin", .{ "∉", .rel } },
    .{ "subset", .{ "⊂", .rel } },
    .{ "subseteq", .{ "⊆", .rel } },
    .{ "supset", .{ "⊃", .rel } },
    .{ "to", .{ "→", .rel } },
    .{ "rightarrow", .{ "→", .rel } },
    .{ "leftarrow", .{ "←", .rel } },
    .{ "Rightarrow", .{ "⇒", .rel } },
    .{ "Leftarrow", .{ "⇐", .rel } },
    .{ "implies", .{ "⟹", .rel } },
    .{ "iff", .{ "⟺", .rel } },
    .{ "Leftrightarrow", .{ "⇔", .rel } },
    .{ "mapsto", .{ "↦", .rel } },
    .{ "mid", .{ "∣", .rel } },
    .{ "perp", .{ "⊥", .rel } },
    .{ "parallel", .{ "∥", .rel } },
    .{ "ll", .{ "≪", .rel } },
    .{ "gg", .{ "≫", .rel } },
    .{ "colon", .{ ":", .punct } },
    .{ "{", .{ "{", .open } },
    .{ "}", .{ "}", .close } },
    .{ "langle", .{ "⟨", .open } },
    .{ "rangle", .{ "⟩", .close } },
    .{ "lfloor", .{ "⌊", .open } },
    .{ "rfloor", .{ "⌋", .close } },
    .{ "lceil", .{ "⌈", .open } },
    .{ "rceil", .{ "⌉", .close } },
    .{ "|", .{ "‖", .ord } },
    .{ "vert", .{ "|", .ord } },
    .{ "%", .{ "%", .ord } },
    .{ "$", .{ "$", .ord } },
    .{ "#", .{ "#", .ord } },
    .{ "&", .{ "&", .ord } },
    .{ "_", .{ "_", .ord } },
    .{ "backslash", .{ "\\", .ord } },
});

const functions = std.StaticStringMap(bool).initComptime(.{
    .{ "sin", false },  .{ "cos", false },    .{ "tan", false },    .{ "cot", false },    .{ "sec", false },
    .{ "csc", false },  .{ "arcsin", false }, .{ "arccos", false }, .{ "arctan", false }, .{ "sinh", false },
    .{ "cosh", false }, .{ "tanh", false },   .{ "log", false },    .{ "ln", false },     .{ "exp", false },
    .{ "arg", false },  .{ "deg", false },    .{ "dim", false },    .{ "ker", false },    .{ "lim", true },
    .{ "max", true },   .{ "min", true },     .{ "sup", true },     .{ "inf", true },     .{ "det", true },
    .{ "gcd", true },
});

const big = std.StaticStringMap(struct { []const u8, bool }).initComptime(.{
    .{ "sum", .{ "∑", true } },
    .{ "prod", .{ "∏", true } },
    .{ "bigcup", .{ "⋃", true } },
    .{ "bigcap", .{ "⋂", true } },
    .{ "int", .{ "∫", false } },
    .{ "iint", .{ "∬", false } },
    .{ "oint", .{ "∮", false } },
});

const accents = std.StaticStringMap([]const u8).initComptime(.{
    .{ "bar", "‾" },
    .{ "overline", "‾" },
    .{ "hat", "ˆ" },
    .{ "widehat", "ˆ" },
    .{ "vec", "→" },
    .{ "tilde", "˜" },
    .{ "dot", "˙" },
    .{ "ddot", "¨" },
});

const spaces = std.StaticStringMap(f32).initComptime(.{
    .{ ",", 0.17 }, .{ ":", 0.22 }, .{ ";", 0.28 }, .{ "!", -0.1 }, .{ " ", 0.28 }, .{ "quad", 1 }, .{ "qquad", 2 },
});

const Error = error{ OutOfMemory, TooDeep };

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,
    depth: u8 = 0,

    fn new(p: *Parser, n: Node) Error!*Node {
        const out = try p.a.create(Node);
        out.* = n;
        return out;
    }

    fn skipSpace(p: *Parser) void {
        while (p.i < p.s.len and std.ascii.isWhitespace(p.s[p.i])) p.i += 1;
    }

    /// The command at `i` (after its backslash): letters, or one character.
    fn command(p: *Parser) []const u8 {
        const from = p.i;
        while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
        if (p.i == from and p.i < p.s.len) p.i += std.unicode.utf8ByteSequenceLength(p.s[p.i]) catch 1;
        p.i = @min(p.i, p.s.len);
        return p.s[from..p.i];
    }

    fn peekIs(p: *Parser, what: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], what);
    }

    /// Whether `\name` comes next, and is not the start of a longer one.
    fn atCommand(p: *Parser, name: []const u8) bool {
        if (!p.peekIs("\\") or !std.mem.startsWith(u8, p.s[p.i + 1 ..], name)) return false;
        const after = p.i + 1 + name.len;
        return after >= p.s.len or !std.ascii.isAlphabetic(p.s[after]);
    }

    /// Rows of cells, split by `\\` and `&`, up to a closer or the end.
    fn grid(p: *Parser, aligned: bool) Error!*Node {
        var rows: std.ArrayList([]const *Node) = .empty;
        var cells: std.ArrayList(*Node) = .empty;
        while (true) {
            try cells.append(p.a, try p.list());
            if (p.peekIs("&")) {
                p.i += 1;
            } else if (p.peekIs("\\\\")) {
                p.i += 2;
                try rows.append(p.a, try cells.toOwnedSlice(p.a));
            } else if (p.atCommand("end")) {
                p.i += 4;
                _ = p.raw();
                break;
            } else if (p.i >= p.s.len) {
                break;
            } else p.i += 1; // a closer with no opener
        }
        // A trailing `\\` leaves one empty cell.
        const empty = cells.items.len == 1 and cells.items[0].row.len == 0;
        if (!empty) try rows.append(p.a, try cells.toOwnedSlice(p.a));
        if (rows.items.len == 1 and rows.items[0].len == 1) return rows.items[0][0];
        return p.new(.{ .grid = .{ .rows = rows.items, .aligned = aligned } });
    }

    fn list(p: *Parser) Error!*Node {
        var items: std.ArrayList(*Node) = .empty;
        while (true) {
            p.skipSpace();
            if (p.i >= p.s.len or p.peekIs("}") or p.peekIs("&") or p.peekIs("\\\\") or p.atCommand("right") or p.atCommand("end")) break;
            if (p.peekIs("^") or p.peekIs("_")) {
                const sup = p.s[p.i] == '^';
                p.i += 1;
                const arg = try p.argument();
                const base = items.pop() orelse try p.new(.{ .row = &.{} });
                if (base.* == .scripts and (if (sup) base.scripts.sup else base.scripts.sub) == null) {
                    if (sup) base.scripts.sup = arg else base.scripts.sub = arg;
                    try items.append(p.a, base);
                } else try items.append(p.a, try p.new(.{ .scripts = .{ .base = base, .sub = if (sup) null else arg, .sup = if (sup) arg else null } }));
                continue;
            }
            try items.append(p.a, try p.atom());
        }
        return p.new(.{ .row = items.items });
    }

    /// A `{…}` group, or the single atom a command or script takes.
    fn argument(p: *Parser) Error!*Node {
        p.skipSpace();
        if (p.i >= p.s.len) return p.new(.{ .row = &.{} });
        // `x^23` raises only the 2.
        if (std.ascii.isDigit(p.s[p.i])) {
            p.i += 1;
            return p.new(.{ .sym = .{ .s = p.s[p.i - 1 .. p.i] } });
        }
        if (p.peekIs("}") or p.peekIs("&")) return p.new(.{ .row = &.{} });
        return p.atom();
    }

    /// A group's source, unparsed (`\text{…}`, environment names).
    fn raw(p: *Parser) []const u8 {
        p.skipSpace();
        if (!p.peekIs("{")) return "";
        p.i += 1;
        const from = p.i;
        var open: usize = 1;
        while (p.i < p.s.len) : (p.i += 1) {
            if (p.s[p.i] == '{') open += 1;
            if (p.s[p.i] == '}') {
                open -= 1;
                if (open == 0) break;
            }
        }
        const out = p.s[from..p.i];
        p.i = @min(p.i + 1, p.s.len);
        return out;
    }

    fn delimiter(p: *Parser) []const u8 {
        p.skipSpace();
        if (p.i >= p.s.len) return "";
        if (p.s[p.i] == '\\') {
            p.i += 1;
            const name = p.command();
            return if (symbols.get(name)) |v| v[0] else "";
        }
        p.i += 1;
        const one = p.s[p.i - 1 .. p.i];
        return if (one[0] == '.') "" else one;
    }

    fn atom(p: *Parser) Error!*Node {
        if (p.depth >= max_depth) return error.TooDeep;
        p.depth += 1;
        defer p.depth -= 1;
        const ch = p.s[p.i];
        if (ch == '{') {
            p.i += 1;
            const inner = try p.list();
            if (p.peekIs("}")) p.i += 1;
            return inner;
        }
        if (ch == '\\') {
            p.i += 1;
            return p.macro(p.command());
        }
        if (std.ascii.isDigit(ch)) {
            const from = p.i;
            while (p.i < p.s.len and (std.ascii.isDigit(p.s[p.i]) or (p.s[p.i] == '.' and p.i + 1 < p.s.len and std.ascii.isDigit(p.s[p.i + 1])))) p.i += 1;
            return p.new(.{ .sym = .{ .s = p.s[from..p.i] } });
        }
        if (std.ascii.isAlphabetic(ch)) {
            p.i += 1;
            // Variables are italic. The font's own italic is asked for: the
            // Unicode math letters are missing from some renderers.
            return p.new(.{ .sym = .{ .s = p.s[p.i - 1 .. p.i], .italic = true } });
        }
        const n = @min(std.unicode.utf8ByteSequenceLength(ch) catch 1, p.s.len - p.i);
        const one = p.s[p.i..][0..n];
        p.i += n;
        return p.new(switch (ch) {
            '+' => .{ .sym = .{ .s = "+", .class = .bin } },
            '-' => .{ .sym = .{ .s = "−", .class = .bin } },
            '*' => .{ .sym = .{ .s = "∗", .class = .bin } },
            '=', '<', '>', ':' => .{ .sym = .{ .s = one, .class = .rel } },
            '(', '[' => .{ .sym = .{ .s = one, .class = .open } },
            ')', ']' => .{ .sym = .{ .s = one, .class = .close } },
            ',', ';' => .{ .sym = .{ .s = one, .class = .punct } },
            '\'' => .{ .sym = .{ .s = "′" } },
            '~' => .{ .space = 0.28 },
            else => .{ .sym = .{ .s = one } },
        });
    }

    fn macro(p: *Parser, name: []const u8) Error!*Node {
        if (symbols.get(name)) |v| return p.new(.{ .sym = .{ .s = v[0], .class = v[1] } });
        if (spaces.get(name)) |em| return p.new(.{ .space = em });
        if (functions.get(name)) |limits| return p.new(.{ .sym = .{ .s = name, .class = .op, .limits = limits } });
        if (big.get(name)) |v| return p.new(.{ .sym = .{ .s = v[0], .class = .op, .large = true, .limits = v[1] } });
        if (accents.get(name)) |mark| return p.new(.{ .accent = .{ .mark = mark, .body = try p.argument() } });
        const eql = std.mem.eql;
        if (eql(u8, name, "frac") or eql(u8, name, "dfrac") or eql(u8, name, "tfrac") or eql(u8, name, "cfrac")) {
            const num = try p.argument();
            return p.new(.{ .frac = .{ .num = num, .den = try p.argument() } });
        }
        if (eql(u8, name, "binom")) {
            const num = try p.argument();
            const stack = try p.new(.{ .frac = .{ .num = num, .den = try p.argument(), .bar = false } });
            return p.new(.{ .fenced = .{ .left = "(", .right = ")", .body = stack } });
        }
        if (eql(u8, name, "sqrt")) {
            p.skipSpace();
            var index: ?*Node = null;
            if (p.peekIs("[")) {
                const end = std.mem.indexOfScalarPos(u8, p.s, p.i, ']') orelse p.s.len;
                index = try p.new(.{ .sym = .{ .s = p.s[p.i + 1 .. end] } });
                p.i = @min(end + 1, p.s.len);
            }
            return p.new(.{ .sqrt = .{ .body = try p.argument(), .index = index } });
        }
        if (eql(u8, name, "left")) {
            const left = p.delimiter();
            const body = try p.list();
            var right: []const u8 = "";
            if (p.atCommand("right")) {
                p.i += 6;
                right = p.delimiter();
            }
            return p.new(.{ .fenced = .{ .left = left, .right = right, .body = body } });
        }
        if (eql(u8, name, "begin")) {
            const env = p.raw();
            if (eql(u8, env, "array")) _ = p.raw();
            const body = try p.grid(std.mem.startsWith(u8, env, "align") or eql(u8, env, "split") or eql(u8, env, "cases"));
            const fence: ?[2][]const u8 = if (eql(u8, env, "pmatrix")) .{ "(", ")" } else if (eql(u8, env, "bmatrix")) .{ "[", "]" } else if (eql(u8, env, "vmatrix")) .{ "|", "|" } else if (eql(u8, env, "cases")) .{ "{", "" } else null;
            return if (fence) |f| p.new(.{ .fenced = .{ .left = f[0], .right = f[1], .body = body } }) else body;
        }
        if (eql(u8, name, "boxed")) return p.new(.{ .boxed = try p.argument() });
        if (eql(u8, name, "text") or eql(u8, name, "textrm") or eql(u8, name, "mathrm") or eql(u8, name, "operatorname") or eql(u8, name, "textbf") or eql(u8, name, "mathbf"))
            return p.new(.{ .sym = .{ .s = p.raw() } });
        if (eql(u8, name, "mathbb")) {
            const set = p.rawOrOne();
            const doubled = std.StaticStringMap([]const u8).initComptime(.{ .{ "R", "ℝ" }, .{ "N", "ℕ" }, .{ "Z", "ℤ" }, .{ "Q", "ℚ" }, .{ "C", "ℂ" }, .{ "P", "ℙ" }, .{ "E", "𝔼" } });
            return p.new(.{ .sym = .{ .s = doubled.get(set) orelse set } });
        }
        if (eql(u8, name, "mathcal") or eql(u8, name, "boldsymbol")) return p.argument();
        // Sizing and style hints change nothing here.
        for ([_][]const u8{ "displaystyle", "textstyle", "limits", "nolimits", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr" }) |hint|
            if (eql(u8, name, hint)) return p.new(.{ .row = &.{} });
        return p.new(.{ .sym = .{ .s = try std.fmt.allocPrint(p.a, "\\{s}", .{name}) } });
    }

    /// `{R}` or a bare `R`, as `\mathbb` is written both ways.
    fn rawOrOne(p: *Parser) []const u8 {
        p.skipSpace();
        if (p.peekIs("{")) return p.raw();
        if (p.i >= p.s.len) return "";
        p.i += 1;
        return p.s[p.i - 1 .. p.i];
    }
};

fn parse(a: std.mem.Allocator, source: []const u8) Error!*Node {
    var p: Parser = .{ .a = a, .s = source };
    return p.grid(false);
}

/// `source` as plain text: `\frac{\pi}{3}` is `π/3`, `x^2` is `x²`.
pub fn plain(a: std.mem.Allocator, source: []const u8) error{OutOfMemory}![]const u8 {
    if (source.len > max_source) return source;
    const node = parse(a, source) catch |e| switch (e) {
        error.TooDeep => return source,
        error.OutOfMemory => return error.OutOfMemory,
    };
    var out: std.ArrayList(u8) = .empty;
    try write(a, &out, node);
    return std.mem.trim(u8, out.items, " ");
}

fn atomic(n: *const Node) bool {
    return switch (n.*) {
        .sym => true,
        .row => |r| r.len == 1 and atomic(r[0]),
        .sqrt => true,
        .scripts => |s| atomic(s.base),
        .fenced => true,
        else => false,
    };
}

fn group(a: std.mem.Allocator, out: *std.ArrayList(u8), n: *const Node) error{OutOfMemory}!void {
    if (atomic(n)) return write(a, out, n);
    try out.append(a, '(');
    try write(a, out, n);
    try out.append(a, ')');
}

const raised = std.StaticStringMap([]const u8).initComptime(.{ .{ "0", "⁰" }, .{ "1", "¹" }, .{ "2", "²" }, .{ "3", "³" }, .{ "4", "⁴" }, .{ "5", "⁵" }, .{ "6", "⁶" }, .{ "7", "⁷" }, .{ "8", "⁸" }, .{ "9", "⁹" }, .{ "n", "ⁿ" }, .{ "i", "ⁱ" }, .{ "+", "⁺" }, .{ "−", "⁻" } });
const lowered = std.StaticStringMap([]const u8).initComptime(.{ .{ "0", "₀" }, .{ "1", "₁" }, .{ "2", "₂" }, .{ "3", "₃" }, .{ "4", "₄" }, .{ "5", "₅" }, .{ "6", "₆" }, .{ "7", "₇" }, .{ "8", "₈" }, .{ "9", "₉" }, .{ "k", "ₖ" }, .{ "n", "ₙ" }, .{ "i", "ᵢ" }, .{ "+", "₊" }, .{ "−", "₋" } });

fn script(a: std.mem.Allocator, out: *std.ArrayList(u8), n: *const Node, mark: u8, map: anytype) error{OutOfMemory}!void {
    var text: std.ArrayList(u8) = .empty;
    try write(a, &text, n);
    const trimmed = std.mem.trim(u8, text.items, " ");
    if (map.get(trimmed)) |v| return out.appendSlice(a, v);
    try out.append(a, mark);
    try group(a, out, n);
}

fn write(a: std.mem.Allocator, out: *std.ArrayList(u8), n: *const Node) error{OutOfMemory}!void {
    switch (n.*) {
        .sym => |s| {
            // A named function stands apart from what is before it.
            if (s.class == .op and out.items.len > 0 and std.mem.indexOfScalar(u8, " ([{", out.items[out.items.len - 1]) == null) try out.append(a, ' ');
            const spaced = s.class == .rel or (s.class == .bin and out.items.len > 0 and std.mem.indexOfScalar(u8, " ([{", out.items[out.items.len - 1]) == null);
            if (spaced and out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(a, ' ');
            try out.appendSlice(a, s.s);
            if (spaced or s.class == .punct or s.class == .op) try out.append(a, ' ');
        },
        .row => |r| for (r) |child| try write(a, out, child),
        .frac => |f| {
            try group(a, out, f.num);
            try out.append(a, '/');
            try group(a, out, f.den);
        },
        .sqrt => |s| {
            if (s.index) |i| try script(a, out, i, '^', raised);
            try out.appendSlice(a, "√");
            try group(a, out, s.body);
        },
        .scripts => |s| {
            try write(a, out, s.base);
            while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
            if (s.sub) |v| try script(a, out, v, '_', lowered);
            if (s.sup) |v| try script(a, out, v, '^', raised);
        },
        .fenced => |f| {
            try out.appendSlice(a, f.left);
            try write(a, out, f.body);
            try out.appendSlice(a, f.right);
        },
        .boxed => |b| try write(a, out, b),
        .accent => |m| {
            try write(a, out, m.body);
            const combining = std.StaticStringMap([]const u8).initComptime(.{ .{ "‾", "\u{304}" }, .{ "ˆ", "\u{302}" }, .{ "→", "\u{20d7}" }, .{ "˜", "\u{303}" }, .{ "˙", "\u{307}" }, .{ "¨", "\u{308}" } });
            try out.appendSlice(a, combining.get(m.mark) orelse "");
        },
        .grid => |g| for (g.rows, 0..) |row, i| {
            if (i > 0) try out.appendSlice(a, "; ");
            for (row) |cell| try write(a, out, cell);
        },
        .space => |em| if (em > 0) try out.append(a, ' '),
    }
}

test "inline math reads as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "x^2 + y_0", "x² + y₀" },
        .{ "\\frac{\\pi}{3}", "π/3" },
        .{ "-8-8\\sqrt3\\,i", "−8 − 8√3 i" },
        .{ "r(\\cos\\theta+i\\sin\\theta)", "r(cos θ + i sin θ)" },
        .{ "m\\in\\mathbb Z", "m ∈ ℤ" },
        .{ "e^{i4\\phi}", "e^(i4φ)" },
        .{ "\\unknown{x}", "\\unknownx" },
    }) |case| try std.testing.expectEqualStrings(case[1], try plain(a, case[0]));
}

test "any prefix of a formula parses, and depth is bounded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = "\\boxed{z\\in\\left\\{1+i\\sqrt[3]{3},\\;\\sum_{k=0}^{n}\\binom{n}{k}\\right\\}} \\\\ \\begin{pmatrix}a&b\\\\c&d\\end{pmatrix} \\hat{x} \\text{if }} & \\mathbb R";
    for (0..whole.len + 1) |n| {
        _ = try plain(a, whole[0..n]);
        _ = parse(a, whole[0..n]) catch |e| try std.testing.expectEqual(error.TooDeep, e);
    }
    const deep: [200]u8 = @splat('{');
    try std.testing.expectError(error.TooDeep, parse(a, &deep));
}
