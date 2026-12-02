const std = @import("std");
const posix = std.posix;
const folio = @import("folio");
const runner_mod = folio.runner;

const RenderTarget = runner_mod.RenderTarget;
const RunnerState = runner_mod.RunnerState;

const POLL_TIMEOUT_MS = 16;
const WAITING_PROMPT = "\r\n\u{25b6} ";
const SECTION_BREAK = "\r\n\r\n---\r\n\r\n";
const KEY_ENTER = '\r';
const KEY_SPACE = ' ';
const KEY_QUIT = 'q';
const KEY_CTRL_C = 0x03;

var global_original_termios: ?posix.termios = null;

fn sigintHandler(_: posix.SIG) callconv(.c) void {
    if (global_original_termios) |original| {
        // A signal handler has nowhere to report a failed restore, and folio exits right after.
        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, original) catch {};
    }
    writeFromSignalHandler(posix.STDOUT_FILENO, "\n");
    std.process.exit(130);
}

fn writeFromSignalHandler(file_descriptor: posix.fd_t, bytes: []const u8) void {
    // A signal handler has no std.Io to write with, so it writes to the file descriptor directly.
    var remaining = bytes;
    while (remaining.len > 0) {
        const result = posix.system.write(file_descriptor, remaining.ptr, remaining.len);
        switch (posix.errno(result)) {
            .SUCCESS => remaining = remaining[@intCast(result)..],
            .INTR => continue,
            else => return,
        }
    }
}

pub fn enableRawMode() posix.TermiosSetError!posix.termios {
    const original = try posix.tcgetattr(posix.STDIN_FILENO);
    global_original_termios = original;

    const action = posix.Sigaction{
        .handler = .{ .handler = &sigintHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.INT, &action, null);

    var raw = original;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    // Non-blocking reads
    raw.cc[@backingInt(posix.V.MIN)] = 0;
    raw.cc[@backingInt(posix.V.TIME)] = 0;

    try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw);
    return original;
}

pub fn disableRawMode(original: posix.termios) posix.TermiosSetError!void {
    global_original_termios = null;
    try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, original);
}

/// Raw-mode output: every newline goes out as `\r\n`, and each call flushes so typing shows as it happens.
pub const TerminalTarget = struct {
    writer: *std.Io.Writer,

    pub fn init(writer: *std.Io.Writer) TerminalTarget {
        return .{ .writer = writer };
    }

    pub fn renderTarget(self: *TerminalTarget) RenderTarget {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = RenderTarget.Vtable{
        .appendChar = appendChar,
        .appendText = appendText,
        .clear = clear,
        .reportError = reportError,
    };

    fn fromContext(context: *anyopaque) *TerminalTarget {
        return @ptrCast(@alignCast(context));
    }

    fn appendChar(context: *anyopaque, character: []const u8) RenderTarget.Error!void {
        const target = fromContext(context);
        try writeLines(target.writer, character);
        try target.writer.flush();
    }

    fn appendText(context: *anyopaque, text: []const u8) RenderTarget.Error!void {
        const target = fromContext(context);
        try writeLines(target.writer, text);
        try target.writer.flush();
    }

    fn clear(context: *anyopaque) RenderTarget.Error!void {
        const target = fromContext(context);
        try target.writer.writeAll(SECTION_BREAK);
        try target.writer.flush();
    }

    fn reportError(context: *anyopaque, message: []const u8, location: ?runner_mod.Location) RenderTarget.Error!void {
        const target = fromContext(context);
        try target.writer.writeAll("\r\n\x1b[31m[error] ");
        if (location) |where| try target.writer.print("{d}:{d}: ", .{ where.line, where.column });
        try writeLines(target.writer, message);
        try target.writer.writeAll("\x1b[0m\r\n");
        try target.writer.flush();
    }
};

fn writeLines(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var remaining = text;
    while (std.mem.findScalar(u8, remaining, '\n')) |index| {
        try writer.writeAll(remaining[0..index]);
        try writer.writeAll("\r\n");
        remaining = remaining[index + 1 ..];
    }
    try writer.writeAll(remaining);
}

/// Plays until the scene is done or the player quits. A render, poll or read failure is returned.
pub fn runLoop(io: std.Io, folio_session: *folio.FolioSession, writer: *std.Io.Writer, is_terminal: bool) !void {
    var last = std.Io.Timestamp.now(io, .awake);
    var waiting_prompt_shown = false;

    while (folio_session.runner.getState() != .done) {
        const now = std.Io.Timestamp.now(io, .awake);
        const delta_ns = last.durationTo(now).nanoseconds;
        last = now;
        const delta_ms = @as(f64, @floatFromInt(delta_ns)) / 1_000_000.0;
        _ = try folio_session.runner.advance(delta_ms);

        if (folio_session.runner.getState() == .waiting and !waiting_prompt_shown) {
            try writer.writeAll(WAITING_PROMPT);
            try writer.flush();
            waiting_prompt_shown = true;
        }

        if (!is_terminal) {
            if (folio_session.runner.getState() == .waiting) {
                waiting_prompt_shown = false;
                try folio_session.runner.confirm();
            }
            continue;
        }

        var poll_descriptors = [1]posix.pollfd{.{
            .fd = posix.STDIN_FILENO,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        _ = try posix.poll(&poll_descriptors, POLL_TIMEOUT_MS);
        if (poll_descriptors[0].revents & posix.POLL.IN == 0) continue;

        var byte: u8 = undefined;
        const count = try posix.read(posix.STDIN_FILENO, (&byte)[0..1]);
        if (count == 0) continue;

        switch (byte) {
            KEY_ENTER, KEY_SPACE => {
                if (folio_session.runner.getState() == .waiting) waiting_prompt_shown = false;
                try folio_session.runner.confirm();
            },
            KEY_QUIT, KEY_CTRL_C => break,
            else => {},
        }
    }
}

test "the terminal target writes newlines as \r\n and returns a failed write" {
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    var target = TerminalTarget.init(&output);
    const render_target = target.renderTarget();
    try render_target.appendText("a\nb");
    try render_target.appendChar("\n");
    try render_target.appendChar("\u{e9}");
    try std.testing.expectEqualStrings("a\r\nb\r\n\u{e9}", output.buffered());

    var dead_output = std.Io.Writer.fixed(&.{});
    var dead_target = TerminalTarget.init(&dead_output);
    try std.testing.expectError(error.WriteFailed, dead_target.renderTarget().appendText("x"));
    try std.testing.expectError(error.WriteFailed, dead_target.renderTarget().reportError("x", null));
}

test "the terminal target shows a runtime mistake with its line and column when it has them" {
    var buffer: [128]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    var target = TerminalTarget.init(&output);
    try target.renderTarget().reportError("boom", .{ .line = 2, .column = 14 });
    try target.renderTarget().reportError("out of memory", null);
    try std.testing.expectEqualStrings("\r\n\x1b[31m[error] 2:14: boom\x1b[0m\r\n\r\n\x1b[31m[error] out of memory\x1b[0m\r\n", output.buffered());
}
