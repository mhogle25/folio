const std = @import("std");
const lish = @import("lish");

/// The largest script `compileFile` reads, in bytes.
pub const FOLIO_FILE_MAX_SIZE = 1024 * 1024;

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
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, lish.readLimit(FOLIO_FILE_MAX_SIZE));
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

test "compileFile reads a script of exactly the size limit and refuses one byte more" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const spaces = try std.testing.allocator.alloc(u8, FOLIO_FILE_MAX_SIZE + 1);
    defer std.testing.allocator.free(spaces);
    @memset(spaces, ' ');
    try temporary.dir.writeFile(io, .{ .sub_path = "at.folio", .data = spaces[0..FOLIO_FILE_MAX_SIZE] });
    try temporary.dir.writeFile(io, .{ .sub_path = "over.folio", .data = spaces });
    const at_path = try temporary.dir.realPathFileAlloc(io, "at.folio", std.testing.allocator);
    defer std.testing.allocator.free(at_path);
    const over_path = try temporary.dir.realPathFileAlloc(io, "over.folio", std.testing.allocator);
    defer std.testing.allocator.free(over_path);

    // Read whole: all spaces, so the mistake is the missing `::main`.
    var at_result = try compileFile(io, at_path, std.testing.allocator);
    defer switch (at_result) {
        .ok => |*compiled| compiled.deinit(),
        .err => |*errors| errors.deinit(),
    };
    try std.testing.expect(at_result == .err);
    try std.testing.expectError(error.StreamTooLong, compileFile(io, over_path, std.testing.allocator));
}
