const std = @import("std");
const lish = @import("lish");
const folio = @import("folio");
const terminal_mod = @import("terminal.zig");
const diagnostics = lish.diagnostics;

const USAGE = "usage: folio <script.folio> [--scene <name>] | folio --dump-ops\n";
const DUMP_OPS_FLAG = "--dump-ops";
const SCENE_FLAG = "--scene";
const DEFAULT_SCENE = "main";
const FAILURE_EXIT_CODE = 1;
const STDOUT_BUFFER_BYTES = 4096;
const STDERR_BUFFER_BYTES = 4096;

const CommandLine = union(enum) {
    dump_ops,
    play: struct { script_path: []const u8, scene_name: []const u8 },
};

pub fn main(init: std.process.Init) !u8 {
    var stdout_buffer: [STDOUT_BUFFER_BYTES]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    var stderr_buffer: [STDERR_BUFFER_BYTES]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    return play(init, &stdout_file.interface, stderr) catch |err| {
        reportFailure(stderr, err, stdout_file.err);
        return FAILURE_EXIT_CODE;
    };
}

fn reportFailure(stderr: *std.Io.Writer, err: anyerror, stdout_failure: ?std.Io.File.Writer.Error) void {
    // stderr is the last place left to report anything, so a failure to report there is dropped.
    writeFailure(stderr, err, stdout_failure) catch {};
}

fn writeFailure(stderr: *std.Io.Writer, err: anyerror, stdout_failure: ?std.Io.File.Writer.Error) std.Io.Writer.Error!void {
    if (err != error.WriteFailed) return writeAndFlush(stderr, "folio: {s}\n", .{diagnostics.fileProblem(err)});
    const reason: anyerror = stdout_failure orelse err;
    try writeAndFlush(stderr, "folio: cannot write output: {s}\n", .{diagnostics.fileProblem(reason)});
}

fn writeLoadFailure(stderr: *std.Io.Writer, script_path: []const u8, err: anyerror) std.Io.Writer.Error!void {
    try writeAndFlush(stderr, "folio: error loading \"{s}\": {s}\n", .{ script_path, diagnostics.readProblem(err, folio.FOLIO_FILE_MAX_SIZE) });
}

fn writeAndFlush(stderr: *std.Io.Writer, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
    try stderr.print(format, args);
    try stderr.flush();
}

fn play(init: std.process.Init, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    const allocator = init.gpa;
    const io = init.io;

    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const command_line = parseCommandLine(arguments[@min(1, arguments.len)..]) orelse {
        try stderr.writeAll(USAGE);
        try stderr.flush();
        return FAILURE_EXIT_CODE;
    };

    const request = switch (command_line) {
        .dump_ops => {
            try folio.dumpOps(stdout, allocator);
            try stdout.flush();
            return 0;
        },
        .play => |request| request,
    };

    var compile_result = folio.compileFile(io, request.script_path, allocator) catch |err| {
        try writeLoadFailure(stderr, request.script_path, err);
        return FAILURE_EXIT_CODE;
    };
    var programme = switch (compile_result) {
        .ok => |compiled| compiled,
        .err => |*errors| {
            defer errors.deinit();
            try errors.write(stderr, request.script_path, diagnostics.useColor(io, init.minimal.environ, std.Io.File.stderr()));
            try stderr.flush();
            return FAILURE_EXIT_CODE;
        },
    };
    defer programme.deinit();

    var terminal_target = terminal_mod.TerminalTarget.init(stdout);
    const folio_session = try folio.FolioSession.init(&programme, terminal_target.renderTarget(), .{}, allocator);
    defer folio_session.deinit();

    try stdout.print("folio: playing \"{s}\" (scene: {s})\n\n", .{ request.script_path, request.scene_name });
    try stdout.flush();

    folio_session.runner.loadScene(request.scene_name) catch |err| switch (err) {
        error.UnknownScene => {
            try stderr.print("folio: scene \"{s}\" not found\n", .{request.scene_name});
            try stderr.flush();
            return FAILURE_EXIT_CODE;
        },
    };

    const original_termios = terminal_mod.enableRawMode() catch |err| switch (err) {
        error.NotATerminal => {
            try terminal_mod.runLoop(io, folio_session, stdout, false);
            return 0;
        },
        else => |other| return other,
    };
    terminal_mod.runLoop(io, folio_session, stdout, true) catch |err| {
        // The failure that ended playback is the one reported, so a restore failing on top of it is dropped.
        terminal_mod.disableRawMode(original_termios) catch {};
        return err;
    };
    try terminal_mod.disableRawMode(original_termios);

    try stdout.writeAll("\r\n");
    try stdout.flush();
    return 0;
}

fn parseCommandLine(arguments: []const [:0]const u8) ?CommandLine {
    if (arguments.len == 0) return null;
    if (std.mem.eql(u8, arguments[0], DUMP_OPS_FLAG)) return if (arguments.len == 1) .dump_ops else null;
    if (std.mem.startsWith(u8, arguments[0], "-")) return null;

    var scene_name: []const u8 = DEFAULT_SCENE;
    var remaining = arguments[1..];
    while (remaining.len > 0) {
        if (!std.mem.eql(u8, remaining[0], SCENE_FLAG) or remaining.len < 2) return null;
        scene_name = remaining[1];
        remaining = remaining[2..];
    }
    return .{ .play = .{ .script_path = arguments[0], .scene_name = scene_name } };
}

test "the command line plays a script, picks a scene, or dumps ops; anything else is a usage error" {
    const play_default = parseCommandLine(&.{"story.folio"}).?;
    try std.testing.expectEqualStrings("story.folio", play_default.play.script_path);
    try std.testing.expectEqualStrings(DEFAULT_SCENE, play_default.play.scene_name);

    const play_scene = parseCommandLine(&.{ "story.folio", "--scene", "intro" }).?;
    try std.testing.expectEqualStrings("intro", play_scene.play.scene_name);

    try std.testing.expect(parseCommandLine(&.{"--dump-ops"}).? == .dump_ops);

    try std.testing.expectEqual(@as(?CommandLine, null), parseCommandLine(&.{}));
    try std.testing.expectEqual(@as(?CommandLine, null), parseCommandLine(&.{ "story.folio", "--scene" }));
    try std.testing.expectEqual(@as(?CommandLine, null), parseCommandLine(&.{ "story.folio", "--scen", "intro" }));
    try std.testing.expectEqual(@as(?CommandLine, null), parseCommandLine(&.{ "story.folio", "extra.folio" }));
    try std.testing.expectEqual(@as(?CommandLine, null), parseCommandLine(&.{"--scene"}));
    try std.testing.expectEqual(@as(?CommandLine, null), parseCommandLine(&.{ "--dump-ops", "story.folio" }));
}

test {
    _ = terminal_mod;
}

test "a script that can't be read is reported in words, with folio's own size limit" {
    const cases = [_]struct { err: anyerror, expected: []const u8 }{
        .{ .err = error.FileNotFound, .expected = "folio: error loading \"story.folio\": no such file\n" },
        .{ .err = error.IsDir, .expected = "folio: error loading \"story.folio\": is a directory\n" },
        .{ .err = error.StreamTooLong, .expected = "folio: error loading \"story.folio\": larger than the 1 MB limit\n" },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        var stderr = std.Io.Writer.fixed(&buffer);
        try writeLoadFailure(&stderr, "story.folio", case.err);
        try std.testing.expectEqualStrings(case.expected, stderr.buffered());
    }
}

test "a failed write is reported by the reason stdout recorded; other failures by their own name, in words when lish has them" {
    const cases = [_]struct { err: anyerror, stdout_failure: ?std.Io.File.Writer.Error, expected: []const u8 }{
        .{ .err = error.WriteFailed, .stdout_failure = error.NoSpaceLeft, .expected = "folio: cannot write output: no space left on the device\n" },
        .{ .err = error.WriteFailed, .stdout_failure = null, .expected = "folio: cannot write output: WriteFailed\n" },
        .{ .err = error.OutOfMemory, .stdout_failure = error.NoSpaceLeft, .expected = "folio: out of memory\n" },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        var stderr = std.Io.Writer.fixed(&buffer);
        try writeFailure(&stderr, case.err, case.stdout_failure);
        try std.testing.expectEqualStrings(case.expected, stderr.buffered());
    }
}
