const std = @import("std");
const lish = @import("lish");
const runner_mod = @import("runner.zig");

const Allocator = std.mem.Allocator;
const Args = lish.Args;
const ExecError = lish.exec.ExecError;
const Operation = lish.Operation;
const Param = lish.Param;
const LishType = lish.LishType;
const Registry = lish.Registry;
const Runner = runner_mod.Runner;

const on_off = [_]Param{.{ .name = "on", .arity = .optional }};

// Named presets, single-sourced: the op looks values up here, and each signature's
// literal-set is derived from `.keys()` (below) so the two can't drift.
const speed_presets = std.StaticStringMap(f32).initComptime(.{
    .{ "slow", 30.0 }, .{ "normal", 60.0 }, .{ "fast", 120.0 },
});
const delay_presets = std.StaticStringMap(f32).initComptime(.{
    .{ "short", 250.0 }, .{ "medium", 500.0 }, .{ "long", 1000.0 },
});

pub const INSTANT_ID = "instant";
pub const FFWD_ID = "ffwd";
pub const SPEED_ID = "speed";
pub const DELAY_ID = "delay";
pub const SCENE_ID = "scene";
pub const SKIP_ID = "skip";
pub const CONTINUE_ID = "continue";
pub const CLEAR_ID = "clear";
pub const END_ID = "end";

/// Shared by the live and `--dump-ops` registrations, so their signatures can't drift.
const OpEntry = struct {
    name: []const u8,
    function: fn (*Runner, Args) ExecError!?lish.Value,
    meta: Operation.Meta,
};

const OPS = [_]OpEntry{
    .{
        .name = INSTANT_ID,
        .function = instantOp,
        .meta = .{
            .signature = .{ .params = &on_off, .returns = .none },
            .description = "Toggle instant mode, or set it by truthiness.",
        },
    },
    .{
        .name = FFWD_ID,
        .function = ffwdOp,
        .meta = .{
            .signature = .{ .params = &on_off, .returns = .none },
            .description = "Toggle skip confirmation (fast-forward), or set it by truthiness.",
        },
    },
    .{
        .name = SPEED_ID,
        .function = speedOp,
        .meta = .{
            .signature = .{ .params = &.{Param{ .name = "speed", .arity = .optional, .type = LishType.oneOf(&.{.number}, speed_presets.keys()) }}, .returns = .none },
            .description = "Set typewriter speed: chars/sec, or a named preset; no arg resets to default.",
        },
    },
    .{
        .name = DELAY_ID,
        .function = delayOp,
        .meta = .{
            .signature = .{ .params = &.{Param{ .name = "duration", .type = LishType.oneOf(&.{.number}, delay_presets.keys()) }}, .returns = .none },
            .description = "Pause the typewriter: milliseconds, or a named preset.",
        },
    },
    .{
        .name = SCENE_ID,
        .function = sceneOp,
        .meta = .{
            .signature = .{ .params = &.{Param{ .name = "name", .type = .string }}, .returns = .none },
            .description = "Jump to a named scene.",
        },
    },
    .{
        .name = SKIP_ID,
        .function = skipOp,
        .meta = .{
            .signature = .{ .returns = .none },
            .description = "Flush and advance to the next beat without waiting for confirm.",
        },
    },
    .{
        .name = CONTINUE_ID,
        .function = continueOp,
        .meta = .{
            .signature = .{ .returns = .none },
            .description = "Flush the current beat to waiting state without advancing.",
        },
    },
    .{
        .name = CLEAR_ID,
        .function = clearOp,
        .meta = .{
            .signature = .{ .returns = .none },
            .description = "Clear the render target.",
        },
    },
    .{
        .name = END_ID,
        .function = endOp,
        .meta = .{
            .signature = .{ .returns = .none },
            .description = "Immediately end the scene, bypassing remaining beats.",
        },
    },
};

/// Register all folio runner ops into the given registry, bound to the given runner.
pub fn registerAll(registry: *Registry, runner: *Runner, allocator: Allocator) lish.exec.RegisterOperationError!void {
    const g = registry.group(allocator, "folio");
    inline for (OPS) |op| try g.register(op.name, Operation.fromBoundFn(Runner, op.function, runner, op.meta));
}

/// Register only the metadata for folio's ops (no runner binding), so a registry
/// can describe folio's vocabulary without standing up a live session. Used by
/// `--dump-ops` to expose folio ops to editor tooling. The registered call is a
/// no-op: these entries describe the ops, they are never executed.
pub fn registerMetadataInto(registry: *Registry, allocator: Allocator) lish.exec.RegisterOperationError!void {
    const g = registry.group(allocator, "folio");
    inline for (OPS) |op| try g.register(op.name, Operation.fromFn(metadataNoop, op.meta));
}

fn metadataNoop(_: Args) ExecError!?lish.Value {
    return null;
}

/// Toggle instant mode (0 args), or set it by truthiness (1 arg).
fn instantOp(self: *Runner, args: Args) ExecError!?lish.Value {
    switch (args.count()) {
        0 => self.config.instant_mode = !self.config.instant_mode,
        1 => self.config.instant_mode = (try args.at(0).get()) != null,
        else => |count| return args.env.failFmt(.arity_mismatch, "'" ++ INSTANT_ID ++ "' expects 0 or 1 arguments, got {d}", .{count}),
    }
    return null;
}

/// Toggle confirm_skips (0 args), or set it by truthiness (1 arg).
fn ffwdOp(self: *Runner, args: Args) ExecError!?lish.Value {
    switch (args.count()) {
        0 => self.config.confirm_skips = !self.config.confirm_skips,
        1 => self.config.confirm_skips = (try args.at(0).get()) != null,
        else => |count| return args.env.failFmt(.arity_mismatch, "'" ++ FFWD_ID ++ "' expects 0 or 1 arguments, got {d}", .{count}),
    }
    return null;
}

/// Set the typewriter speed. Accepts a number (chars/sec) or one of:
///   "slow" = 30, "normal" = 60, "fast" = 120
/// With no arguments, resets to the host-configured default.
fn speedOp(self: *Runner, args: Args) ExecError!?lish.Value {
    if (args.count() == 0) {
        self.config.chars_per_sec = self.base_config.chars_per_sec;
        return null;
    }
    const value = try args.resolveSingle(SPEED_ID);
    switch (value) {
        .string => |str| self.config.chars_per_sec = speed_presets.get(str) orelse
            return args.env.failFmt(.invalid_argument, "'" ++ SPEED_ID ++ "' has no preset named '{s}'", .{str}),
        .int => |n| self.config.chars_per_sec = try zeroOrMore(args, SPEED_ID, @floatFromInt(n)),
        .float => |f| self.config.chars_per_sec = try zeroOrMore(args, SPEED_ID, f),
        .list => return args.env.failFmt(.type_mismatch, "'" ++ SPEED_ID ++ "' expects a number or a preset name, got {s}", .{value.typeName()}),
    }
    return null;
}

/// Pause the typewriter for a duration. Accepts a number (milliseconds) or one of:
///   "short" = 250, "medium" = 500, "long" = 1000
fn delayOp(self: *Runner, args: Args) ExecError!?lish.Value {
    const value = try args.resolveSingle(DELAY_ID);
    switch (value) {
        .string => |str| self.pause_remaining = delay_presets.get(str) orelse
            return args.env.failFmt(.invalid_argument, "'" ++ DELAY_ID ++ "' has no preset named '{s}'", .{str}),
        .int => |n| self.pause_remaining = try zeroOrMore(args, DELAY_ID, @floatFromInt(n)),
        .float => |f| self.pause_remaining = try zeroOrMore(args, DELAY_ID, f),
        .list => return args.env.failFmt(.type_mismatch, "'" ++ DELAY_ID ++ "' expects a number or a preset name, got {s}", .{value.typeName()}),
    }
    return null;
}

/// Jump to a named scene.
fn sceneOp(self: *Runner, args: Args) ExecError!?lish.Value {
    var name_buffer: [256]u8 = undefined;
    const name = try (try args.single(SCENE_ID)).resolveString(SCENE_ID, &name_buffer);
    if (!self.loadScene(name)) {
        return args.env.failFmt(.invalid_argument, "'" ++ SCENE_ID ++ "': no scene named '{s}'", .{name});
    }
    return null;
}

/// Flush and immediately advance to the next beat without waiting for confirm.
fn skipOp(self: *Runner, args: Args) ExecError!?lish.Value {
    self.skipBeat() catch return outputFailed(args, SKIP_ID);
    return null;
}

/// Flush the current beat to waiting state without advancing.
fn continueOp(self: *Runner, args: Args) ExecError!?lish.Value {
    self.continueBeat() catch return outputFailed(args, CONTINUE_ID);
    return null;
}

/// Clear the render target.
fn clearOp(self: *Runner, args: Args) ExecError!?lish.Value {
    self.render_target.clear() catch return outputFailed(args, CLEAR_ID);
    return null;
}

fn zeroOrMore(args: Args, comptime op: []const u8, number: f64) ExecError!f64 {
    // NaN fails this comparison, like a negative.
    if (number >= 0) return number;
    return args.env.failFmt(.invalid_argument, "'" ++ op ++ "' expects a number that is 0 or more, got {d}", .{number});
}

fn outputFailed(args: Args, comptime op: []const u8) ExecError {
    // An op's error type is lish's, so a render failure becomes a lish error that stops the script.
    return args.env.fail(.internal, "'" ++ op ++ "' couldn't write its output");
}

/// Immediately end the scene, bypassing any remaining beats.
fn endOp(self: *Runner, args: Args) ExecError!?lish.Value {
    _ = args;
    self.endScene();
    return null;
}

const testing = std.testing;

test "registerMetadataInto exposes exactly folio's ops" {
    var registry = Registry.init(testing.allocator);
    defer registry.deinit(testing.allocator);
    try registerMetadataInto(&registry, testing.allocator);

    // Both registrations walk OPS, so every op registered live is described here too.
    const names = [_][]const u8{
        INSTANT_ID, FFWD_ID,     SPEED_ID, DELAY_ID, SCENE_ID,
        SKIP_ID,    CONTINUE_ID, CLEAR_ID, END_ID,
    };
    for (names) |name| try testing.expect(registry.getOperation(name) != null);

    // And no extras: exactly these folio-category ops, nothing stray.
    var folio_count: usize = 0;
    var it = registry.operationIterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.category) |category| {
            if (std.mem.eql(u8, category, "folio")) folio_count += 1;
        }
    }
    try testing.expectEqual(names.len, folio_count);
}
