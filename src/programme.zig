const std = @import("std");
const lish = @import("lish");
const node_mod = @import("node.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const token_mod = @import("token.zig");

const Allocator = std.mem.Allocator;
const Script = node_mod.Script;
const Token = token_mod.Token;
const Node = node_mod.Node;

/// A compiled `{ }` block, and where its lish text starts in the .folio source, so a mistake it makes
/// while playing can be placed.
pub const ProgrammeBlock = struct {
    unit: lish.exec.Unit,
    start: usize,
};

pub const ProgrammeNode = union(enum) {
    text: []const u8,
    typewriter_string: []const u8,
    instant_string: []const u8,
    inline_lish: ProgrammeBlock,
    deferred_lish: ProgrammeBlock,
    instant_lish: ProgrammeBlock,
    typewriter_lish: ProgrammeBlock,
};

pub const ProgrammeBeat = []const ProgrammeNode;
pub const ProgrammeScene = []const ProgrammeBeat;

pub const Programme = struct {
    arena: std.heap.ArenaAllocator,
    /// The programme's own copy of the .folio text, which its blocks' `start`s point into.
    source: []const u8,
    scenes: std.StringHashMapUnmanaged(ProgrammeScene),

    pub fn getScene(self: *const Programme, name: []const u8) ?ProgrammeScene {
        return self.scenes.get(name);
    }

    pub fn deinit(self: *Programme) void {
        self.arena.deinit();
    }
};

/// A byte range in the .folio source.
pub const Span = struct {
    start: usize,
    end: usize,
};

pub const CompileError = struct {
    message: []const u8,
    /// null for a mistake with no one place, like a missing `::main`.
    span: ?Span,
};

/// Every mistake found before a script plays, with its own copy of the source to print them against.
pub const CompileErrors = struct {
    arena: std.heap.ArenaAllocator,
    source: []const u8,
    list: std.ArrayList(CompileError),

    pub fn init(allocator: Allocator, source: []const u8) Allocator.Error!CompileErrors {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const copy = try arena.allocator().dupe(u8, source);
        return .{ .arena = arena, .source = copy, .list = .empty };
    }

    pub fn deinit(self: *CompileErrors) void {
        self.arena.deinit();
    }

    pub fn add(self: *CompileErrors, span: ?Span, message: []const u8) Allocator.Error!void {
        const memory = self.arena.allocator();
        try self.list.append(memory, .{ .message = try memory.dupe(u8, message), .span = span });
    }

    pub fn addFormatted(self: *CompileErrors, span: ?Span, comptime format: []const u8, arguments: anytype) Allocator.Error!void {
        const memory = self.arena.allocator();
        try self.list.append(memory, .{ .message = try std.fmt.allocPrint(memory, format, arguments), .span = span });
    }

    pub fn items(self: *const CompileErrors) []const CompileError {
        return self.list.items;
    }

    /// In source order, with mistakes that have no place last.
    pub fn sort(self: *CompileErrors) void {
        std.mem.sort(CompileError, self.list.items, {}, startsBefore);
    }

    pub fn write(self: *const CompileErrors, writer: *std.Io.Writer, name: []const u8, color: bool) std.Io.Writer.Error!void {
        for (self.list.items) |problem| try writeCompileError(writer, name, self.source, problem, color);
    }
};

fn startsBefore(_: void, left: CompileError, right: CompileError) bool {
    const left_span = left.span orelse return false;
    const right_span = right.span orelse return true;
    return left_span.start < right_span.start;
}

pub fn writeCompileError(writer: *std.Io.Writer, name: []const u8, source: []const u8, problem: CompileError, color: bool) std.Io.Writer.Error!void {
    try lish.diagnostics.writeReport(writer, .{
        .name = name,
        .source = source,
        .span = if (problem.span) |span| reportSpan(span) else null,
        .message = problem.message,
    }, color);
}

fn reportSpan(span: Span) ?lish.exec.Position {
    // lish's report positions are u32; a place past that is reported without its line.
    return .{
        .start = std.math.cast(u32, span.start) orelse return null,
        .end = std.math.cast(u32, span.end) orelse return null,
    };
}

pub const CompileResult = union(enum) {
    ok: Programme,
    err: CompileErrors,
};

/// Every mistake in the script is a `CompileErrors` entry; the returned error is only ever out-of-memory.
pub fn compileSource(source: []const u8, allocator: Allocator) Allocator.Error!CompileResult {
    var lex_error_offset: usize = 0;
    const tokens = lexer.tokenizeReporting(source, allocator, &lex_error_offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |problem| {
            var errors = try CompileErrors.init(allocator, source);
            errdefer errors.deinit();
            try errors.add(.{ .start = lex_error_offset, .end = lex_error_offset + 1 }, lexer.lexErrorMessage(problem));
            return .{ .err = errors };
        },
    };
    defer allocator.free(tokens);

    return compileLexed(source, tokens, allocator);
}

/// For a caller that needs the tokens itself, so the document is lexed only once.
pub fn compileLexed(source: []const u8, tokens: []const Token, allocator: Allocator) Allocator.Error!CompileResult {
    var errors = try CompileErrors.init(allocator, source);
    errdefer errors.deinit();

    var script = try parser.parse(source, tokens, allocator, &errors);
    defer script.deinit();
    var compiled = try compile(&script, allocator, &errors);
    if (errors.items().len == 0) {
        errors.deinit();
        return .{ .ok = compiled };
    }

    compiled.deinit();
    errors.sort();
    return .{ .err = errors };
}

/// The Programme holds its own copies, so the Script and its source may go once this returns.
pub fn compile(script: *const Script, allocator: Allocator, errors: *CompileErrors) Allocator.Error!Programme {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const memory = arena.allocator();
    var syntax_trees = std.heap.ArenaAllocator.init(allocator);
    defer syntax_trees.deinit();

    const compiler: Compiler = .{
        .memory = memory,
        .syntax_trees = syntax_trees.allocator(),
        .script_source = script.source,
        .errors = errors,
    };

    var scenes: std.StringHashMapUnmanaged(ProgrammeScene) = .empty;
    var scene_iterator = script.scenes.iterator();
    while (scene_iterator.next()) |entry| {
        var beats: std.ArrayList(ProgrammeBeat) = .empty;
        for (entry.value_ptr.*) |source_beat| {
            var nodes: std.ArrayList(ProgrammeNode) = .empty;
            for (source_beat) |source_node| {
                if (try compiler.node(source_node)) |compiled| try nodes.append(memory, compiled);
            }
            try beats.append(memory, try nodes.toOwnedSlice(memory));
        }
        try scenes.put(memory, try memory.dupe(u8, entry.key_ptr.*), try beats.toOwnedSlice(memory));
    }

    for (script.unplayable) |beat| {
        for (beat) |source_node| _ = try compiler.node(source_node);
    }

    // Allocate before the arena is copied into the result: a block it adds afterwards would never be freed.
    const source = try memory.dupe(u8, script.source);
    return .{ .arena = arena, .source = source, .scenes = scenes };
}

const Compiler = struct {
    memory: Allocator,
    syntax_trees: Allocator,
    /// The Script's text, which its nodes slice.
    script_source: []const u8,
    errors: *CompileErrors,

    fn node(self: Compiler, source_node: Node) Allocator.Error!?ProgrammeNode {
        return switch (source_node) {
            .text => |text| .{ .text = try self.memory.dupe(u8, text) },
            .typewriter_string => |raw| .{ .typewriter_string = (try self.string(raw)) orelse return null },
            .instant_string => |raw| .{ .instant_string = (try self.string(raw)) orelse return null },
            .inline_lish => |text| .{ .inline_lish = (try self.block(text)) orelse return null },
            .deferred_lish => |text| .{ .deferred_lish = (try self.block(text)) orelse return null },
            .instant_lish => |text| .{ .instant_lish = (try self.block(text)) orelse return null },
            .typewriter_lish => |text| .{ .typewriter_lish = (try self.block(text)) orelse return null },
        };
    }

    fn string(self: Compiler, raw: []const u8) Allocator.Error!?[]const u8 {
        if (std.mem.findScalar(u8, raw, '\\') == null) return try self.memory.dupe(u8, raw);

        const raw_start = lexer.offsetOf(self.script_source, raw);
        var resolved = try std.ArrayList(u8).initCapacity(self.memory, raw.len);
        var found_unknown = false;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                if (lish.token.escapeSymbolToCharacter(raw[i + 1])) |character| {
                    try resolved.append(self.memory, character);
                } else {
                    try self.errors.addFormatted(.{ .start = raw_start + i, .end = raw_start + i + 2 }, "unknown escape sequence: \\{c}", .{raw[i + 1]});
                    found_unknown = true;
                }
                i += 2;
            } else {
                try resolved.append(self.memory, raw[i]);
                i += 1;
            }
        }
        if (found_unknown) return null;
        return try resolved.toOwnedSlice(self.memory);
    }

    fn block(self: Compiler, text: []const u8) Allocator.Error!?ProgrammeBlock {
        const start = lexer.offsetOf(self.script_source, text);
        const root = try lish.parser.parse(self.syntax_trees, text);
        switch (try lish.validation.validate(self.memory, root)) {
            .ok => |unit| return .{ .unit = unit, .start = start },
            .err => |problems| {
                for (problems) |problem| try self.errors.add(placeIn(start, text.len, problem), problem.message);
                return null;
            },
        }
    }
};

fn placeIn(block_start: usize, block_length: usize, problem: lish.validation.ValidationError) Span {
    const problem_start = problem.start orelse return .{ .start = block_start, .end = block_start + block_length };
    return .{ .start = block_start + problem_start, .end = block_start + (problem.end orelse problem_start) };
}

test "compile plain text" {
    var result = try compileSource("::main\nHello.", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const scene = programme.getScene("main").?;
            try std.testing.expectEqual(@as(usize, 1), scene.len);
            try std.testing.expectEqualStrings("Hello.", scene[0][0].text);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "compile instant string" {
    var result = try compileSource("::main\n#\"hello\"", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const beat = programme.getScene("main").?[0];
            try std.testing.expectEqualStrings("hello", beat[0].instant_string);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "compile valid lish expression" {
    var result = try compileSource("::main\n{ say \"hello\" }", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const beat = programme.getScene("main").?[0];
            try std.testing.expect(beat[0] == .inline_lish);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "invalid lish expression produces compile error" {
    var result = try compileSource("::main\n{}", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            programme.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |*errors| {
            defer errors.deinit();
            try std.testing.expectEqual(@as(usize, 1), errors.items().len);
            try std.testing.expectEqual(@as(?Span, .{ .start = 8, .end = 8 }), errors.items()[0].span);
        },
    }
}

test "multiple invalid lish nodes accumulate errors" {
    var result = try compileSource("::main\n{}\n{}", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            programme.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |*errors| {
            defer errors.deinit();
            try std.testing.expectEqual(@as(usize, 2), errors.items().len);
        },
    }
}

test "compile multiple scenes" {
    const source =
        \\::main
        \\Hello.
        \\::shop
        \\Welcome.
    ;
    var result = try compileSource(source, std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            try std.testing.expect(programme.getScene("main") != null);
            try std.testing.expect(programme.getScene("shop") != null);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "escape sequences in instant_string are processed" {
    var result = try compileSource("::main\n#\"hello\\nworld\"", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const beat = programme.getScene("main").?[0];
            try std.testing.expectEqualStrings("hello\nworld", beat[0].instant_string);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "escaped double quote in instant_string" {
    var result = try compileSource("::main\n#\"say \\\"hi\\\"\"", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const beat = programme.getScene("main").?[0];
            try std.testing.expectEqualStrings("say \"hi\"", beat[0].instant_string);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "escaped single quote in typewriter_string" {
    var result = try compileSource("::main\n@'it\\'s alive'", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const beat = programme.getScene("main").?[0];
            try std.testing.expectEqualStrings("it's alive", beat[0].typewriter_string);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "escaped backslash in instant_string" {
    var result = try compileSource("::main\n#\"path\\\\file\"", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const beat = programme.getScene("main").?[0];
            try std.testing.expectEqualStrings("path\\file", beat[0].instant_string);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "invalid escape in instant_string produces compile error" {
    const source = "::main\n#\"hello\\zworld\"";
    var result = try compileSource(source, std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            programme.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |*errors| {
            defer errors.deinit();
            try std.testing.expectEqual(@as(usize, 1), errors.items().len);
            try std.testing.expectEqualStrings("unknown escape sequence: \\z", errors.items()[0].message);
            const span = errors.items()[0].span.?;
            try std.testing.expectEqualStrings("\\z", source[span.start..span.end]);
        },
    }
}

test "invalid escape in typewriter_string produces compile error" {
    var result = try compileSource("::main\n@'bad\\qescape'", std.testing.allocator);
    switch (result) {
        .ok => |*programme| {
            programme.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |*errors| {
            defer errors.deinit();
            try std.testing.expectEqual(@as(usize, 1), errors.items().len);
            try std.testing.expectEqualStrings("unknown escape sequence: \\q", errors.items()[0].message);
        },
    }
}

test "compiled programme is independent from its source" {
    const source = try std.testing.allocator.dupe(u8, "::main\nHello.{ say \"hi\" }");
    var result = try compileSource(source, std.testing.allocator);
    @memset(source, 'x');
    std.testing.allocator.free(source);
    switch (result) {
        .ok => |*programme| {
            defer programme.deinit();
            const scene = programme.getScene("main").?;
            try std.testing.expectEqualStrings("Hello.", scene[0][0].text);
            try std.testing.expectEqualStrings("{ say \"hi\" }", programme.source[13..]);
        },
        .err => |*errors| {
            errors.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

fn reportFor(source: []const u8, allocator: Allocator) ![]const u8 {
    return reportResult(try compileSource(source, allocator), allocator);
}

fn reportLexedFor(source: []const u8, allocator: Allocator) ![]const u8 {
    const tokens = try lexer.tokenize(source, allocator);
    defer allocator.free(tokens);
    return reportResult(try compileLexed(source, tokens, allocator), allocator);
}

fn reportResult(compiled_result: CompileResult, allocator: Allocator) ![]const u8 {
    var result = compiled_result;
    switch (result) {
        .ok => |*compiled| {
            compiled.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |*errors| {
            defer errors.deinit();
            var output: std.Io.Writer.Allocating = .init(allocator);
            errdefer output.deinit();
            try errors.write(&output.writer, "story.folio", false);
            return output.toOwnedSlice();
        },
    }
}

test "a lex mistake is reported like any other, at its place" {
    const report = try reportFor("::main\nHi.\n;;\n\nYou see{ say 1", std.testing.allocator);
    defer std.testing.allocator.free(report);
    try std.testing.expectEqualStrings("story.folio:5:8: this block is never closed\n  You see{ say 1\n         ^\n", report);
}

test "every mistake is reported at once, in source order, with a missing main last, even in a scene that can never play" {
    const report = try reportFor("::shop\n#\"a\\q\"\n::shop\n{ (concat }\n", std.testing.allocator);
    defer std.testing.allocator.free(report);
    try std.testing.expectEqualStrings(
        "story.folio:2:4: unknown escape sequence: \\q\n  #\"a\\q\"\n     ^^\n" ++
            "story.folio:3:1: scene 'shop' is already defined at 1:1\n  ::shop\n  ^^^^^^\n" ++
            "story.folio:4:3: Missing closing parenthesis\n  { (concat }\n    ^\n" ++
            "story.folio: there is no '::main' scene, where the story starts\n",
        report,
    );
}

test "a lish mistake in a block is placed in the .folio file" {
    const report = try reportFor("::main\nHi.\n{ (concat \"a\" }\n", std.testing.allocator);
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.startsWith(u8, report, "story.folio:3:"));
    try std.testing.expect(std.mem.find(u8, report, "\n  { (concat \"a\" }\n") != null);
}

test "compileLexed reports the same mistakes as compileSource" {
    const source = "::shop\n#\"a\\q\"\n::shop\n{ (concat }\n";
    const from_source = try reportFor(source, std.testing.allocator);
    defer std.testing.allocator.free(from_source);
    const from_tokens = try reportLexedFor(source, std.testing.allocator);
    defer std.testing.allocator.free(from_tokens);
    try std.testing.expectEqualStrings(from_source, from_tokens);
}

test "compileLexed accepts the same clean source as compileSource" {
    const source = "::main\nHello.";
    var result = try compileLexedFor(source, std.testing.allocator);
    switch (result) {
        .ok => |*compiled| compiled.deinit(),
        .err => return error.TestUnexpectedResult,
    }
}

fn compileLexedFor(source: []const u8, allocator: Allocator) !CompileResult {
    const tokens = try lexer.tokenize(source, allocator);
    defer allocator.free(tokens);
    return compileLexed(source, tokens, allocator);
}

test "a programme gives back all its memory, however long the story" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "::main\n");

    for (0..300) |_| {
        try source.appendSlice(std.testing.allocator, "A line of dialogue that takes up some room.\n;;\n");
        var result = try compileSource(source.items, std.testing.allocator);
        switch (result) {
            .ok => |*compiled| compiled.deinit(),
            .err => |*errors| {
                errors.deinit();
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "a story with mistakes gives back all its memory, however much of it can never play" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "::main\nHello.\n::main\n");

    for (0..300) |_| {
        try source.appendSlice(std.testing.allocator, "A line under a repeated scene, which never plays.\n;;\n");
        const story = try std.mem.concat(std.testing.allocator, u8, &.{ source.items, "::after\nThe end.\n" });
        defer std.testing.allocator.free(story);
        var result = try compileSource(story, std.testing.allocator);
        switch (result) {
            .ok => |*compiled| {
                compiled.deinit();
                return error.TestUnexpectedResult;
            },
            .err => |*errors| errors.deinit(),
        }
    }
}
