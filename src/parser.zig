const std = @import("std");
const lish = @import("lish");
const tok = @import("token.zig");
const node = @import("node.zig");
const lexer = @import("lexer.zig");
const programme = @import("programme.zig");

const Token = tok.Token;
const TokenType = tok.TokenType;
const Node = node.Node;
const Beat = node.Beat;
const Scene = node.Scene;
const Script = node.Script;
const CompileErrors = programme.CompileErrors;
const Span = programme.Span;

const MAIN_SCENE = "main";

const Current = union(enum) {
    before_first_scene,
    scene: []const u8,
    repeated_scene,
};

/// Builds the scenes from `tokens` (lexed from `source`). A broken scene rule is added to `errors`, and
/// the script is still returned, so every mistake can be reported at once.
pub fn parse(source: []const u8, tokens: []const Token, allocator: std.mem.Allocator, errors: *CompileErrors) !Script {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const memory = arena.allocator();

    var scenes: std.StringHashMapUnmanaged(Scene) = .{};
    var scene_starts: std.StringHashMapUnmanaged(usize) = .empty;
    var current: Current = .before_first_scene;
    var current_beats: std.ArrayList(Beat) = .empty;
    var current_nodes: std.ArrayList(Node) = .empty;
    var unplayable: std.ArrayList(Beat) = .empty;
    var reported_text_before_scenes = false;

    for (tokens) |token| {
        const before_scenes = current == .before_first_scene and token.token_type != .scene_decl and token.token_type != .eof;
        if (before_scenes and !reported_text_before_scenes and !isBlank(token)) {
            try errors.add(tokenSpan(source, token), "this comes before the first scene, so it is never shown");
            reported_text_before_scenes = true;
        }

        switch (token.token_type) {
            .scene_decl => {
                try finishScene(memory, &scenes, &unplayable, current, &current_beats, &current_nodes);
                const first = try scene_starts.getOrPut(memory, token.value);
                if (first.found_existing) {
                    const where = lish.diagnostics.locate(source, first.value_ptr.*);
                    try errors.addFormatted(tokenSpan(source, token), "scene '{s}' is already defined at {d}:{d}", .{ token.value, where.line, where.column });
                    current = .repeated_scene;
                } else {
                    first.value_ptr.* = token.start;
                    current = .{ .scene = token.value };
                }
            },
            .beat_break => try current_beats.append(memory, try closeBeatNodes(memory, &current_nodes)),
            .text => try current_nodes.append(memory, .{ .text = token.value }),
            .char_string => try current_nodes.append(memory, .{ .char_string = token.value }),
            .instant_string => try current_nodes.append(memory, .{ .instant_string = token.value }),
            .lish_inline => try current_nodes.append(memory, .{ .lish_inline = token.value }),
            .lish_defer => try current_nodes.append(memory, .{ .lish_defer = token.value }),
            .instant_lish => try current_nodes.append(memory, .{ .instant_lish = token.value }),
            .char_lish => try current_nodes.append(memory, .{ .char_lish = token.value }),
            .eof => {
                try finishScene(memory, &scenes, &unplayable, current, &current_beats, &current_nodes);
                break;
            },
        }
    }

    if (!scenes.contains(MAIN_SCENE)) try errors.add(null, "there is no '::main' scene, where the story starts");

    return Script{
        .arena = arena,
        .source = source,
        .scenes = scenes,
        .unplayable = try unplayable.toOwnedSlice(memory),
    };
}

fn isBlank(token: Token) bool {
    return token.token_type == .text and std.mem.trim(u8, token.value, " \t\r\n").len == 0;
}

fn tokenSpan(source: []const u8, token: Token) Span {
    return .{ .start = token.start, .end = lexer.offsetOf(source, token.value) + token.value.len };
}

/// Close the current node list into a beat, trimming leading and trailing
/// newline-only text nodes. The returned beat may be empty.
fn closeBeatNodes(allocator: std.mem.Allocator, nodes: *std.ArrayList(Node)) !Beat {
    var start: usize = 0;
    var end: usize = nodes.items.len;
    while (start < end and isNewlineText(nodes.items[start])) start += 1;
    while (end > start and isNewlineText(nodes.items[end - 1])) end -= 1;
    const beat = try allocator.dupe(Node, nodes.items[start..end]);
    nodes.clearRetainingCapacity();
    return beat;
}

fn isNewlineText(n: Node) bool {
    return switch (n) {
        .text => |text| text.len == 1 and text[0] == tok.NEWLINE,
        else => false,
    };
}

fn finishScene(
    allocator: std.mem.Allocator,
    scenes: *std.StringHashMapUnmanaged(Scene),
    unplayable: *std.ArrayList(Beat),
    current: Current,
    beats: *std.ArrayList(Beat),
    nodes: *std.ArrayList(Node),
) !void {
    const beat = try closeBeatNodes(allocator, nodes);
    if (beat.len > 0) try beats.append(allocator, beat);

    switch (current) {
        .scene => |name| try scenes.put(allocator, name, try beats.toOwnedSlice(allocator)),
        .before_first_scene, .repeated_scene => {
            try unplayable.appendSlice(allocator, beats.items);
            beats.clearRetainingCapacity();
        },
    }
}

fn parseSource(source: []const u8, allocator: std.mem.Allocator) !Script {
    const tokens = try lexer.tokenize(source, allocator);
    defer allocator.free(tokens);
    var errors = try CompileErrors.init(allocator, source);
    defer errors.deinit();
    var script = try parse(source, tokens, allocator, &errors);
    if (errors.items().len == 0) return script;
    script.deinit();
    return error.TestUnexpectedResult;
}

fn parseErrors(source: []const u8, allocator: std.mem.Allocator) !CompileErrors {
    const tokens = try lexer.tokenize(source, allocator);
    defer allocator.free(tokens);
    var errors = try CompileErrors.init(allocator, source);
    errdefer errors.deinit();
    var script = try parse(source, tokens, allocator, &errors);
    script.deinit();
    errors.sort();
    return errors;
}

test "a script without a ::main scene says so, with no one place to point at" {
    var errors = try parseErrors("::intro\nHello.", std.testing.allocator);
    defer errors.deinit();
    try std.testing.expectEqual(@as(usize, 1), errors.items().len);
    try std.testing.expectEqualStrings("there is no '::main' scene, where the story starts", errors.items()[0].message);
    try std.testing.expectEqual(@as(?Span, null), errors.items()[0].span);
}

test "a repeated scene name is reported at the second one, naming where the first is, and the first is kept" {
    const source = "::main\nA\n::shop\nB\n::shop\nC\n";
    var errors = try parseErrors(source, std.testing.allocator);
    defer errors.deinit();
    try std.testing.expectEqual(@as(usize, 1), errors.items().len);
    try std.testing.expectEqualStrings("scene 'shop' is already defined at 3:1", errors.items()[0].message);
    const span = errors.items()[0].span.?;
    try std.testing.expectEqualStrings("::shop", source[span.start..span.end]);
    try std.testing.expectEqual(@as(usize, 18), span.start);

    const tokens = try lexer.tokenize(source, std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    var parse_errors = try CompileErrors.init(std.testing.allocator, source);
    defer parse_errors.deinit();
    var script = try parse(source, tokens, std.testing.allocator, &parse_errors);
    defer script.deinit();
    try std.testing.expectEqualStrings("B", script.getScene("shop").?[0][0].text);
}

test "text before the first scene is reported once, at the first of it" {
    const source = "// a note\n\nHello.\n{ say 1 }\n::main\nHi.";
    var errors = try parseErrors(source, std.testing.allocator);
    defer errors.deinit();
    try std.testing.expectEqual(@as(usize, 1), errors.items().len);
    try std.testing.expectEqualStrings("this comes before the first scene, so it is never shown", errors.items()[0].message);
    const span = errors.items()[0].span.?;
    try std.testing.expectEqualStrings("Hello.", source[span.start..span.end]);
}

test "a beat break before the first scene is reported at the break" {
    const source = "\n;;\n::main\nHi.";
    var errors = try parseErrors(source, std.testing.allocator);
    defer errors.deinit();
    try std.testing.expectEqual(@as(usize, 1), errors.items().len);
    const span = errors.items()[0].span.?;
    try std.testing.expectEqualStrings(";;", source[span.start..span.end]);
}

test "blank lines and comments before the first scene are fine" {
    var script = try parseSource("// a note\n\n   \n// another\n::main\nHi.", std.testing.allocator);
    defer script.deinit();
    try std.testing.expectEqualStrings("Hi.", script.getScene("main").?[0][0].text);
}

test "empty main scene" {
    var script = try parseSource("::main", std.testing.allocator);
    defer script.deinit();
    const scene = script.getScene("main").?;
    try std.testing.expectEqual(@as(usize, 0), scene.len);
}

test "single beat no beat break" {
    var script = try parseSource("::main\nHello.", std.testing.allocator);
    defer script.deinit();
    const scene = script.getScene("main").?;
    try std.testing.expectEqual(@as(usize, 1), scene.len);
    try std.testing.expectEqualStrings("Hello.", scene[0][0].text);
}

test "beat break creates two beats" {
    var script = try parseSource("::main\nHello.\n;;\nWorld.", std.testing.allocator);
    defer script.deinit();
    const scene = script.getScene("main").?;
    try std.testing.expectEqual(@as(usize, 2), scene.len);
    try std.testing.expectEqualStrings("Hello.", scene[0][0].text);
    try std.testing.expectEqualStrings("World.", scene[1][0].text);
}

test "trailing beat break is ignored" {
    var script = try parseSource("::main\nHello.\n;;", std.testing.allocator);
    defer script.deinit();
    const scene = script.getScene("main").?;
    try std.testing.expectEqual(@as(usize, 1), scene.len);
    try std.testing.expectEqualStrings("Hello.", scene[0][0].text);
}

test "multiple scenes" {
    const source =
        \\::main
        \\Hello.
        \\::shop
        \\Welcome.
    ;
    var script = try parseSource(source, std.testing.allocator);
    defer script.deinit();
    try std.testing.expect(script.getScene("main") != null);
    try std.testing.expect(script.getScene("shop") != null);
}

test "scene boundary implicitly ends previous scene" {
    const source =
        \\::main
        \\Hello.
        \\::other
        \\World.
    ;
    var script = try parseSource(source, std.testing.allocator);
    defer script.deinit();
    const main = script.getScene("main").?;
    try std.testing.expectEqual(@as(usize, 1), main.len);
    try std.testing.expectEqualStrings("Hello.", main[0][0].text);
    const other = script.getScene("other").?;
    try std.testing.expectEqualStrings("World.", other[0][0].text);
}

test "all node types parsed correctly" {
    // No spaces between nodes to avoid interleaved text tokens.
    const source = "::main\nplain@\"cstr\"{ lish }%{ defer }#\"instant\"#{ ilish }@{ clish }";
    var script = try parseSource(source, std.testing.allocator);
    defer script.deinit();
    const beat = script.getScene("main").?[0];
    try std.testing.expectEqual(@as(usize, 7), beat.len);
    try std.testing.expect(beat[0] == .text);
    try std.testing.expect(beat[1] == .char_string);
    try std.testing.expect(beat[2] == .lish_inline);
    try std.testing.expect(beat[3] == .lish_defer);
    try std.testing.expect(beat[4] == .instant_string);
    try std.testing.expect(beat[5] == .instant_lish);
    try std.testing.expect(beat[6] == .char_lish);
}

test "a block node holds the lish inside its braces, as a slice of the source" {
    const source = "::main\n{ color \"red\" }";
    var script = try parseSource(source, std.testing.allocator);
    defer script.deinit();
    const text = script.getScene("main").?[0][0].lish_inline;
    try std.testing.expectEqualStrings("color \"red\"", text);
    try std.testing.expectEqual(@as(usize, 9), lexer.offsetOf(source, text));
}

test "instant string value preserved" {
    var script = try parseSource("::main\n#\"hello\"", std.testing.allocator);
    defer script.deinit();
    const beat = script.getScene("main").?[0];
    try std.testing.expectEqualStrings("hello", beat[0].instant_string);
}

test "getScene returns null for unknown scene" {
    var script = try parseSource("::main\nHello.", std.testing.allocator);
    defer script.deinit();
    try std.testing.expect(script.getScene("unknown") == null);
}
