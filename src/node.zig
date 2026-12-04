const std = @import("std");

/// Each holds its text as a slice of the script's source: a string still has its escapes, and a block is
/// the lish inside its braces, parsed when the script is compiled.
pub const Node = union(enum) {
    text: []const u8,
    typewriter_string: []const u8,
    instant_string: []const u8,
    inline_lish: []const u8,
    deferred_lish: []const u8,
    instant_lish: []const u8,
    typewriter_lish: []const u8,
};

pub const Beat = []const Node;
pub const Scene = []const Beat;

pub const Script = struct {
    arena: std.heap.ArenaAllocator,
    /// Borrowed: the text the script was parsed from, which its nodes slice.
    source: []const u8,
    scenes: std.StringHashMapUnmanaged(Scene),
    /// Beats that can never play (before the first scene, or under a repeated name), kept only so their
    /// mistakes are reported too.
    unplayable: []const Beat,

    pub fn getScene(self: *const Script, name: []const u8) ?Scene {
        return self.scenes.get(name);
    }

    pub fn deinit(self: *Script) void {
        self.arena.deinit();
    }
};
