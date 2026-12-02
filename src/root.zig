const std = @import("std");
const lish = @import("lish");

pub const token = @import("token.zig");
pub const lexer = @import("lexer.zig");
pub const node = @import("node.zig");
pub const parser = @import("parser.zig");
pub const programme = @import("programme.zig");
pub const runner = @import("runner.zig");
pub const ops = @import("ops.zig");
pub const session = @import("session.zig");

pub const FolioSession = session.FolioSession;
pub const FolioSessionConfig = session.FolioSessionConfig;

/// folio's full vocabulary (lish core + folio's ops) as `--dump-ops` JSON, for lish-lsp's vocabulary setting.
pub fn dumpOps(writer: *std.Io.Writer, allocator: std.mem.Allocator) !void {
    var registry = lish.Registry.init(allocator);
    defer registry.deinit(allocator);

    try lish.builtins.registerAll(&registry, allocator);
    try ops.registerMetadataInto(&registry, allocator);

    try lish.introspect.serializeOperations(writer, &registry, allocator);
}

pub const compileSource = programme.compileSource;
pub const compileLexed = programme.compileLexed;

/// Read a file and compile it as `compileSource` does; only reading the file adds errors of its own.
pub fn compileFile(io: std.Io, path: []const u8, allocator: std.mem.Allocator) !programme.CompileResult {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
    defer allocator.free(source);
    return compileSource(source, allocator);
}

test {
    _ = token;
    _ = lexer;
    _ = node;
    _ = parser;
    _ = programme;
    _ = runner;
    _ = ops;
    _ = session;
}
