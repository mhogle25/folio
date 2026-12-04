const std = @import("std");
const lish = @import("lish");
const tok = @import("token.zig");
const Token = tok.Token;
const TokenType = tok.TokenType;

pub const LexError = error{
    UnclosedBrace,
    UnclosedString,
    EmptySceneName,
};

pub fn lexErrorMessage(problem: LexError) []const u8 {
    return switch (problem) {
        error.UnclosedBrace => "this block is never closed",
        error.UnclosedString => "this string is never closed",
        error.EmptySceneName => "'::' needs a scene name",
    };
}

/// Where `part`, a slice of `source` such as a token's `value`, begins in `source`.
pub fn offsetOf(source: []const u8, part: []const u8) usize {
    return @intFromPtr(part.ptr) - @intFromPtr(source.ptr);
}

pub fn tokenize(source: []const u8, allocator: std.mem.Allocator) ![]Token {
    var lexer = Lexer.init(source);
    return lexer.scan(allocator);
}

/// Like `tokenize`, but on a `LexError` sets `error_offset` to where the offending token starts.
pub fn tokenizeReporting(source: []const u8, allocator: std.mem.Allocator, error_offset: *usize) ![]Token {
    var lexer = Lexer.init(source);
    return lexer.scan(allocator) catch |err| {
        error_offset.* = lexer.error_offset;
        return err;
    };
}

const Lexer = struct {
    source: []const u8,
    position: usize,
    at_line_start: bool,
    /// Byte offset of the token being scanned, so a lex error can report where.
    error_offset: usize = 0,

    fn init(source: []const u8) Lexer {
        return .{
            .source = source,
            .position = 0,
            .at_line_start = true,
        };
    }

    fn scan(self: *Lexer, allocator: std.mem.Allocator) ![]Token {
        var tokens: std.ArrayList(Token) = .empty;
        errdefer tokens.deinit(allocator);
        while (true) {
            const next_token = try self.next();
            try tokens.append(allocator, next_token);
            if (next_token.token_type == .eof) break;
        }
        return tokens.toOwnedSlice(allocator);
    }

    fn next(self: *Lexer) LexError!Token {
        while (true) {
            if (self.at_line_start) self.skipSpaces();

            if (self.position >= self.source.len) {
                return Token{ .token_type = .eof, .value = self.source[self.position..], .start = self.position };
            }

            const start = self.position;
            const character = self.source[self.position];
            self.error_offset = start;

            if (self.at_line_start) {
                // // comment: consume the line (including its newline) and retry.
                if (character == tok.COMMENT[0] and self.peekAt(1) == tok.COMMENT[1]) {
                    self.position += tok.COMMENT.len;
                    self.skipToNewline();
                    if (self.position < self.source.len and self.source[self.position] == tok.NEWLINE) {
                        self.position += 1;
                    }
                    self.at_line_start = true;
                    continue;
                }
                if (character == tok.SCENE_SIGIL and self.peekAt(1) == tok.SCENE_SIGIL) {
                    return self.scanSceneDeclaration();
                }
                if (character == tok.BEAT_SIGIL and self.peekAt(1) == tok.BEAT_SIGIL) {
                    self.position += 2;
                    self.skipToNewline();
                    return Token{ .token_type = .beat_break, .value = self.source[start .. start + 2], .start = start };
                }
            }

            self.at_line_start = false;

            if (character == tok.NEWLINE) {
                self.position += 1;
                self.at_line_start = true;
                return Token{ .token_type = .text, .value = self.source[start..self.position], .start = start };
            }

            if (character == tok.BLOCK_OPEN) {
                self.position += 1;
                const content = try self.scanBraceContent();
                return Token{ .token_type = .inline_lish, .value = content, .start = start };
            }

            if (character == tok.DEFERRED_SIGIL and self.peekAt(1) == tok.BLOCK_OPEN) {
                self.position += 2;
                const content = try self.scanBraceContent();
                return Token{ .token_type = .deferred_lish, .value = content, .start = start };
            }

            if (character == tok.INSTANT_SIGIL) {
                if (self.peekAt(1) == tok.QUOTE_DOUBLE or self.peekAt(1) == tok.QUOTE_SINGLE) {
                    const quote = self.source[self.position + 1];
                    self.position += 2;
                    const content = try self.scanQuotedString(quote);
                    return Token{ .token_type = .instant_string, .value = content, .start = start };
                }
                if (self.peekAt(1) == tok.BLOCK_OPEN) {
                    self.position += 2;
                    const content = try self.scanBraceContent();
                    return Token{ .token_type = .instant_lish, .value = content, .start = start };
                }
            }

            if (character == tok.TYPEWRITER_SIGIL) {
                if (self.peekAt(1) == tok.QUOTE_DOUBLE or self.peekAt(1) == tok.QUOTE_SINGLE) {
                    const quote = self.source[self.position + 1];
                    self.position += 2;
                    const content = try self.scanQuotedString(quote);
                    return Token{ .token_type = .typewriter_string, .value = content, .start = start };
                }
                if (self.peekAt(1) == tok.BLOCK_OPEN) {
                    self.position += 2;
                    const content = try self.scanBraceContent();
                    return Token{ .token_type = .typewriter_lish, .value = content, .start = start };
                }
            }

            return self.scanPlainText();
        } // while (true)
    }

    fn scanSceneDeclaration(self: *Lexer) LexError!Token {
        const start = self.position;
        self.position += 2;
        self.skipSpaces();
        const name_start = self.position;
        while (self.position < self.source.len and self.source[self.position] != tok.NEWLINE) {
            self.position += 1;
        }
        const name = std.mem.trimEnd(u8, self.source[name_start..self.position], " \t\r");
        if (name.len == 0) return error.EmptySceneName;
        if (self.position < self.source.len and self.source[self.position] == tok.NEWLINE) {
            self.position += 1;
            self.at_line_start = true;
        }
        return Token{ .token_type = .scene_decl, .value = name, .start = start };
    }

    fn scanPlainText(self: *Lexer) Token {
        const start = self.position;
        while (self.position < self.source.len) {
            switch (self.source[self.position]) {
                tok.NEWLINE, tok.BLOCK_OPEN => break,
                tok.DEFERRED_SIGIL => if (self.peekAt(1) == tok.BLOCK_OPEN) break,
                tok.INSTANT_SIGIL => if (self.peekAt(1) == tok.BLOCK_OPEN or
                    self.peekAt(1) == tok.QUOTE_DOUBLE or
                    self.peekAt(1) == tok.QUOTE_SINGLE) break,
                tok.TYPEWRITER_SIGIL => if (self.peekAt(1) == tok.BLOCK_OPEN or
                    self.peekAt(1) == tok.QUOTE_DOUBLE or
                    self.peekAt(1) == tok.QUOTE_SINGLE) break,
                else => {},
            }
            self.position += 1;
        }
        return Token{ .token_type = .text, .value = self.source[start..self.position], .start = start };
    }

    // Scans a lish expression embedded in a folio sigil region (`{...}`,
    // `%{...}`, etc.) up to its closing brace, skipping any `}` inside a lish
    // string, comment, or nested `{...}`.
    //
    // The boundary logic lives in lish (`lish.findExpressionBoundary`), so
    // folio no longer mirrors lish's string/comment rules: when lish gains a
    // new lexical form, the shared function learns it once and every embedder
    // follows. lish's scanner corpus pins that function to lish's lexer.
    fn scanBraceContent(self: *Lexer) LexError![]const u8 {
        const rest = self.source[self.position..];
        const boundary = lish.findExpressionBoundary(rest, tok.BLOCK_OPEN, tok.BLOCK_CLOSE) orelse
            return error.UnclosedBrace;

        self.position += boundary + 1;

        return std.mem.trim(u8, rest[0..boundary], " \t\r\n");
    }

    fn scanQuotedString(self: *Lexer, quote: u8) LexError![]const u8 {
        const start = self.position;
        while (self.position < self.source.len) {
            if (self.source[self.position] == tok.BACKSLASH) {
                self.position += 2;
            } else if (self.source[self.position] == quote) {
                const content = self.source[start..self.position];
                self.position += 1;
                return content;
            } else {
                self.position += 1;
            }
        }
        return error.UnclosedString;
    }

    fn peekAt(self: *Lexer, offset: usize) ?u8 {
        const index = self.position + offset;
        if (index >= self.source.len) return null;
        return self.source[index];
    }

    fn skipSpaces(self: *Lexer) void {
        while (self.position < self.source.len) {
            const character = self.source[self.position];
            if (character != ' ' and character != '\t' and character != '\r') break;
            self.position += 1;
        }
    }

    fn skipToNewline(self: *Lexer) void {
        while (self.position < self.source.len and self.source[self.position] != tok.NEWLINE) {
            self.position += 1;
        }
    }
};

test "empty source" {
    const tokens = try tokenize("", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(@as(usize, 1), tokens.len);
    try std.testing.expectEqual(TokenType.eof, tokens[0].token_type);
}

test "scene declaration" {
    const tokens = try tokenize("::main", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.scene_decl, tokens[0].token_type);
    try std.testing.expectEqualStrings("main", tokens[0].value);
}

test "scene declaration trims trailing whitespace" {
    const tokens = try tokenize("::main   ", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqualStrings("main", tokens[0].value);
}

test "scene declaration with leading spaces before name" {
    const tokens = try tokenize("::   my-scene", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqualStrings("my-scene", tokens[0].value);
}

test "empty scene name is an error" {
    try std.testing.expectError(error.EmptySceneName, tokenize("::", std.testing.allocator));
}

test "beat break" {
    const tokens = try tokenize("::main\n;;", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.scene_decl, tokens[0].token_type);
    try std.testing.expectEqual(TokenType.beat_break, tokens[1].token_type);
}

test "beat break ignores trailing content on same line" {
    const tokens = try tokenize("::main\n;;   ignored", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.beat_break, tokens[1].token_type);
}

test "plain text" {
    const tokens = try tokenize("::main\nhello world", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.text, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello world", tokens[1].value);
}

test "newline emitted as text" {
    const tokens = try tokenize("::main\nhello\nworld", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.text, tokens[2].token_type);
    try std.testing.expectEqualStrings("\n", tokens[2].value);
}

test "inline lish" {
    const tokens = try tokenize("::main\n{ say \"hi\" }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("say \"hi\"", tokens[1].value);
}

test "inline lish trims whitespace from content" {
    const tokens = try tokenize("::main\n{   color \"red\"   }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqualStrings("color \"red\"", tokens[1].value);
}

test "inline lish with nested braces" {
    const tokens = try tokenize("::main\n{ if (x) { y } }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("if (x) { y }", tokens[1].value);
}

test "inline lish with single-quoted string containing braces" {
    const tokens = try tokenize("::main\n{ say 'hello { world }' }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("say 'hello { world }'", tokens[1].value);
}

test "inline lish with inline comment containing close brace" {
    const tokens = try tokenize("::main\n{ say ## use } when stuck ## :data }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("say ## use } when stuck ## :data", tokens[1].value);
}

test "inline lish with inline comment containing open brace" {
    const tokens = try tokenize("::main\n{ set ## init { state ## :data }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("set ## init { state ## :data", tokens[1].value);
}

test "inline lish with to-EOL comment containing braces" {
    const tokens = try tokenize("::main\n{\n  say :x ## skip } here\n  :y\n}", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("say :x ## skip } here\n  :y", tokens[1].value);
}

test "deferred lish" {
    const tokens = try tokenize("::main\n%{ scene \"next\" }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.deferred_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("scene \"next\"", tokens[1].value);
}

test "instant string double quote" {
    const tokens = try tokenize("::main\n#\"hello\"", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.instant_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello", tokens[1].value);
}

test "instant string single quote" {
    const tokens = try tokenize("::main\n#'hello'", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.instant_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello", tokens[1].value);
}

test "instant string single quote containing double quote" {
    const tokens = try tokenize("::main\n#'she said \"hi\"'", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.instant_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("she said \"hi\"", tokens[1].value);
}

test "instant lish" {
    const tokens = try tokenize("::main\n#{ player-name }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.instant_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("player-name", tokens[1].value);
}

test "typewriter string double quote" {
    const tokens = try tokenize("::main\n@\"hello\"", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.typewriter_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello", tokens[1].value);
}

test "typewriter string single quote" {
    const tokens = try tokenize("::main\n@'hello'", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.typewriter_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello", tokens[1].value);
}

test "typewriter lish" {
    const tokens = try tokenize("::main\n@{ player-name }", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.typewriter_lish, tokens[1].token_type);
    try std.testing.expectEqualStrings("player-name", tokens[1].value);
}

test "mixed line: text and sigils interleaved" {
    const tokens = try tokenize("::main\nhello { color \"red\" } world", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.text, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello ", tokens[1].value);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[2].token_type);
    try std.testing.expectEqualStrings("color \"red\"", tokens[2].value);
    try std.testing.expectEqual(TokenType.text, tokens[3].token_type);
    try std.testing.expectEqualStrings(" world", tokens[3].value);
}

test "escape sequence in instant string preserved raw" {
    const tokens = try tokenize("::main\n#\"hello\\nworld\"", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.instant_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello\\nworld", tokens[1].value);
}

test "escaped quote in instant string does not close it early" {
    const tokens = try tokenize("::main\n#\"say \\\"hi\\\"\"", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.instant_string, tokens[1].token_type);
    try std.testing.expectEqualStrings("say \\\"hi\\\"", tokens[1].value);
}

test "bare sigils without expected follower are plain text" {
    const tokens = try tokenize("::main\n100% done #tag @handle", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.text, tokens[1].token_type);
    try std.testing.expectEqualStrings("100% done #tag @handle", tokens[1].value);
}

test "line comment is skipped entirely" {
    const tokens = try tokenize("::main\n// this is a comment\nhello", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.scene_decl, tokens[0].token_type);
    try std.testing.expectEqual(TokenType.text, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello", tokens[1].value);
}

test "comment between beats produces no blank line" {
    const source =
        \\::main
        \\Hello.
        \\;;
        \\// transitional comment
        \\World.
    ;
    const tokens = try tokenize(source, std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    // scene_decl, text("Hello."), newline, beat_break, text("World."), newline, eof
    var found_comment_text = false;
    for (tokens) |token| {
        if (token.token_type == .text and std.mem.startsWith(u8, token.value, "//")) {
            found_comment_text = true;
        }
    }
    try std.testing.expect(!found_comment_text);
}

test "comment at end of file produces no extra tokens" {
    const tokens = try tokenize("::main\nhello\n// trailing comment", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const last = tokens[tokens.len - 1];
    try std.testing.expectEqual(TokenType.eof, last.token_type);
}

test "// mid-line is plain text not a comment" {
    const tokens = try tokenize("::main\nhello // world", std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.text, tokens[1].token_type);
    try std.testing.expectEqualStrings("hello // world", tokens[1].value);
}

test "unclosed brace is an error" {
    try std.testing.expectError(error.UnclosedBrace, tokenize("::main\n{ unclosed", std.testing.allocator));
}

test "unclosed string is an error" {
    try std.testing.expectError(error.UnclosedString, tokenize("::main\n#\"unclosed", std.testing.allocator));
}

test "multiple scenes" {
    const source =
        \\::intro
        \\Hello.
        \\::shop
        \\Welcome.
    ;
    const tokens = try tokenize(source, std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.scene_decl, tokens[0].token_type);
    try std.testing.expectEqualStrings("intro", tokens[0].value);
    try std.testing.expectEqual(TokenType.scene_decl, tokens[3].token_type);
    try std.testing.expectEqualStrings("shop", tokens[3].value);
}

test "each token starts at its first byte, after a sigil string and non-ASCII text too" {
    const source = "::main\nhello #\"hi\" { say 1 }\n\u{e9}t\u{e9} \u{1f600} \u{4e2d}{ say 2 }\n;;\n";
    const tokens = try tokenize(source, std.testing.allocator);
    defer std.testing.allocator.free(tokens);

    const expected = [_]struct { token_type: TokenType, at: []const u8 }{
        .{ .token_type = .scene_decl, .at = "::main" },
        .{ .token_type = .text, .at = "hello " },
        .{ .token_type = .instant_string, .at = "#\"hi\"" },
        .{ .token_type = .text, .at = " {" },
        .{ .token_type = .inline_lish, .at = "{ say 1 }" },
        .{ .token_type = .text, .at = "\n" },
        .{ .token_type = .text, .at = "\u{e9}t\u{e9} \u{1f600} \u{4e2d}{" },
        .{ .token_type = .inline_lish, .at = "{ say 2 }" },
        .{ .token_type = .text, .at = "\n;;" },
        .{ .token_type = .beat_break, .at = ";;" },
        .{ .token_type = .text, .at = "\n" },
    };
    try std.testing.expectEqual(expected.len + 1, tokens.len);
    for (expected, tokens[0..expected.len]) |want, token| {
        try std.testing.expectEqual(want.token_type, token.token_type);
        try std.testing.expect(std.mem.startsWith(u8, source[token.start..], want.at));
    }
    try std.testing.expectEqual(source.len, tokens[expected.len].start);
}

test "full script" {
    const source =
        \\::main
        \\{ nametag "Vendor" }Welcome, #{ player-name }.
        \\I have some #"items" for sale.
        \\;;
        \\%{ scene "shop" }
    ;
    const tokens = try tokenize(source, std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    try std.testing.expectEqual(TokenType.scene_decl, tokens[0].token_type);
    try std.testing.expectEqual(TokenType.inline_lish, tokens[1].token_type);
    try std.testing.expectEqual(TokenType.text, tokens[2].token_type);
    try std.testing.expectEqual(TokenType.instant_lish, tokens[3].token_type);
    try std.testing.expectEqual(TokenType.text, tokens[4].token_type);
}
