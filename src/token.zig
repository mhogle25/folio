pub const TokenType = enum {
    scene_decl,
    beat_break,
    text,
    typewriter_string,
    inline_lish,
    deferred_lish,
    instant_string,
    instant_lish,
    typewriter_lish,
    eof,
};

pub const Token = struct {
    token_type: TokenType,
    /// Always a slice of the source, so `lexer.offsetOf` finds where it sits.
    value: []const u8,
    /// Byte offset of the token's first byte (its sigil, quote, brace or text) in the source.
    start: usize,
};

pub const SCENE_SIGIL = ':';
pub const BEAT_SIGIL = ';';
pub const BLOCK_OPEN = '{';
pub const BLOCK_CLOSE = '}';
pub const DEFERRED_SIGIL = '%';
pub const INSTANT_SIGIL = '#';
pub const TYPEWRITER_SIGIL = '@';
pub const QUOTE_DOUBLE = '"';
pub const QUOTE_SINGLE = '\'';
pub const BACKSLASH = '\\';
pub const NEWLINE = '\n';
pub const CARRIAGE_RETURN = '\r';
pub const COMMENT = "//";
