const std = @import("std");
const lish = @import("lish");
const runner_mod = @import("runner.zig");

const Allocator = std.mem.Allocator;
const Args = lish.Args;
const ExecutionError = lish.exec.ExecutionError;
const Operation = lish.Operation;
const Param = lish.Param;
const LishType = lish.LishType;
const Registry = lish.Registry;
const Runner = runner_mod.Runner;
const SpeedPreset = runner_mod.SpeedPreset;
const DelayPreset = runner_mod.DelayPreset;

const on_off = [_]Param{.{ .name = "on", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .optional }};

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
    function: fn (*Runner, Args) ExecutionError!?lish.Value,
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
            .signature = .{ .params = &.{Param{ .name = "speed", .arity = .optional, .type = LishType.oneOf(&.{.number}, std.meta.fieldNames(SpeedPreset)) }}, .returns = .none },
            .description = "Set typewriter speed: chars/sec, or a named preset; no arg resets to default.",
        },
    },
    .{
        .name = DELAY_ID,
        .function = delayOp,
        .meta = .{
            .signature = .{ .params = &.{Param{ .name = "duration", .type = LishType.oneOf(&.{.number}, std.meta.fieldNames(DelayPreset)) }}, .returns = .none },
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

pub fn registerAll(registry: *Registry, runner: *Runner, allocator: Allocator) lish.exec.RegisterOperationError!void {
    const group = registry.group(allocator, "folio");
    inline for (OPS) |op| try group.register(op.name, Operation.fromBoundFn(Runner, op.function, runner, op.meta));
}

/// The ops' metadata only, never run: describes folio's vocabulary without a live session (`--dump-ops`).
pub fn registerMetadataInto(registry: *Registry, allocator: Allocator) lish.exec.RegisterOperationError!void {
    const group = registry.group(allocator, "folio");
    inline for (OPS) |op| try group.register(op.name, Operation.fromFn(metadataNoop, op.meta));
}

fn metadataNoop(_: Args) ExecutionError!?lish.Value {
    return null;
}

fn instantOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    self.setInstantMode(try toggled(args, INSTANT_ID, self.instantMode()));
    return null;
}

fn ffwdOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    self.setConfirmSkips(try toggled(args, FFWD_ID, self.confirmSkips()));
    return null;
}

/// No argument flips `current`; one sets it by truthiness.
fn toggled(args: Args, comptime op: []const u8, current: bool) ExecutionError!bool {
    return switch (args.count()) {
        0 => !current,
        1 => (try args.at(0).get()) != null,
        else => |count| args.env.failFmt(.arity_mismatch, "'" ++ op ++ "' expects 0 or 1 arguments, got {d}", .{count}),
    };
}

fn speedOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    if (args.count() == 0) {
        self.resetSpeed();
        return null;
    }
    const characters_per_second = try numberOrPreset(args, SPEED_ID, SpeedPreset, SpeedPreset.charactersPerSecond);
    self.setSpeed(characters_per_second) catch |err| switch (err) {
        error.InvalidSpeed => return notZeroOrMore(args, SPEED_ID, characters_per_second),
    };
    return null;
}

fn delayOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    const milliseconds = try numberOrPreset(args, DELAY_ID, DelayPreset, DelayPreset.milliseconds);
    self.delay(milliseconds) catch |err| switch (err) {
        error.InvalidDelay => return notZeroOrMore(args, DELAY_ID, milliseconds),
    };
    return null;
}

/// The op's one argument as a number: given as one, or as the name of a preset.
fn numberOrPreset(args: Args, comptime op: []const u8, comptime Preset: type, comptime presetValue: fn (Preset) f64) ExecutionError!f64 {
    const value = try args.resolveSingle(op);
    return switch (value) {
        .string => |text| presetValue(std.meta.stringToEnum(Preset, text) orelse
            return args.env.failFmt(.invalid_argument, "'" ++ op ++ "' has no preset named '{s}'", .{text})),
        .int => |integer| @floatFromInt(integer),
        .float => |float| float,
        .list => args.env.failFmt(.type_mismatch, "'" ++ op ++ "' expects a number or a preset name, got {s}", .{value.typeName()}),
    };
}

fn notZeroOrMore(args: Args, comptime op: []const u8, number: f64) ExecutionError {
    return args.env.failFmt(.invalid_argument, "'" ++ op ++ "' expects a number that is 0 or more, got {d}", .{number});
}

fn sceneOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    var name_buffer: [256]u8 = undefined;
    const name = try (try args.single(SCENE_ID)).resolveString(SCENE_ID, &name_buffer);
    self.loadScene(name) catch |err| switch (err) {
        error.UnknownScene => return args.env.failFmt(.invalid_argument, "'" ++ SCENE_ID ++ "': no scene named '{s}'", .{name}),
    };
    return null;
}

fn skipOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    self.skipBeat() catch return outputFailed(args, SKIP_ID);
    return null;
}

fn continueOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    self.continueBeat() catch return outputFailed(args, CONTINUE_ID);
    return null;
}

fn clearOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
    self.clear() catch return outputFailed(args, CLEAR_ID);
    return null;
}

fn outputFailed(args: Args, comptime op: []const u8) ExecutionError {
    // An op's error type is lish's, so a render failure becomes a lish error that stops the script.
    return args.env.fail(.internal, "'" ++ op ++ "' couldn't write its output");
}

fn endOp(self: *Runner, args: Args) ExecutionError!?lish.Value {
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
    var iterator = registry.operationIterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.category) |category| {
            if (std.mem.eql(u8, category, "folio")) folio_count += 1;
        }
    }
    try testing.expectEqual(names.len, folio_count);
}

test "instant and ffwd say their on takes none, which turns the mode off" {
    var registry = Registry.init(testing.allocator);
    defer registry.deinit(testing.allocator);
    try registerMetadataInto(&registry, testing.allocator);

    const none: LishType = .none;
    for ([_][]const u8{ INSTANT_ID, FFWD_ID }) |op| {
        const operation = registry.getOperation(op) orelse return error.TestExpectedOperation;
        try testing.expect(try none.fits(operation.signature.params[0].type, testing.allocator));
    }
}

test "the presets a script can name are the enums' own names, in their order" {
    var registry = Registry.init(testing.allocator);
    defer registry.deinit(testing.allocator);
    try registerMetadataInto(&registry, testing.allocator);

    const cases = [_]struct { op: []const u8, names: []const []const u8 }{
        .{ .op = SPEED_ID, .names = std.meta.fieldNames(SpeedPreset) },
        .{ .op = DELAY_ID, .names = std.meta.fieldNames(DelayPreset) },
    };
    for (cases) |case| {
        const operation = registry.getOperation(case.op) orelse return error.TestExpectedOperation;
        const members = operation.signature.params[0].type.one_of.members;
        try testing.expectEqual(case.names.len + 1, members.len);
        for (case.names, members[1..]) |name, member| try testing.expectEqualStrings(name, member.literal.string);
    }
}
