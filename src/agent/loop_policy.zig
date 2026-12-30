//! Agent loop policy helpers: step budget convergence, ephemeral turn context
//! injection (preserving provider prefix cache), and historical tool-result
//! truncation.

const std = @import("std");
const providers = @import("../providers/root.zig");
const ChatMessage = providers.ChatMessage;
const ContentPart = providers.ContentPart;

/// Maximum byte length of `.tool` outputs from earlier turns kept in outgoing
/// provider requests. Active-turn tool outputs remain untruncated so the model
/// can reason over full results while working.
pub const DEFAULT_MAX_HISTORICAL_TOOL_CHARS: usize = 1500;

/// Suffix appended when truncating an oversized historical `.tool` message.
pub const HISTORICAL_TOOL_TRUNCATION_SUFFIX: []const u8 = "\n... [truncated from earlier turn]";

/// Governs tool-step budgeting and clean text-only convergence for a turn.
pub const StepBudget = struct {
    max_steps: u32,
    extra_steps: u32 = 0,

    pub const WRAP_UP_INSTRUCTION: []const u8 =
        "You have reached the maximum number of tool iterations for this turn. " ++
        "You MUST NOT call any more tools. Summarize what you have accomplished " ++
        "so far and what remains to be done. Respond in the same language the user used.";

    pub const EMPTY_RESPONSE_RETRY_INSTRUCTION: []const u8 =
        "Your previous reply was empty. Respond with a direct user-visible answer " ++
        "or call the necessary tool(s). Do not return an empty response.";

    pub fn totalToolSteps(self: StepBudget) u32 {
        return self.max_steps +| self.extra_steps;
    }

    /// True once all tool-calling iterations are spent and the loop should run
    /// one final text-only convergence request with tools revoked.
    pub fn isConvergenceStep(self: StepBudget, iteration: u32) bool {
        return iteration >= self.totalToolSteps();
    }

    /// True when at least one more tool-enabled iteration remains after `iteration`.
    pub fn hasNextToolStep(self: StepBudget, iteration: u32) bool {
        return iteration +| 1 < self.totalToolSteps();
    }
};

/// Return a UTF-8 safe byte prefix length `<= max_bytes`.
fn utf8FloorIndex(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return end;
}

/// Truncate oversized `.tool` messages belonging to earlier turns (`i < turn_start_idx`)
/// on the outgoing provider slice without mutating persisted `Agent.history`.
/// Tool messages from the active turn (`i >= turn_start_idx`) are never truncated.
pub fn sanitizeHistoricalToolMessages(
    arena: std.mem.Allocator,
    messages: []const ChatMessage,
    turn_start_idx: usize,
    max_chars: usize,
) ![]ChatMessage {
    const cap = @min(turn_start_idx, messages.len);
    var out = try arena.dupe(ChatMessage, messages);
    for (out[0..cap]) |*msg| {
        if (msg.role != .tool) continue;
        if (msg.content.len <= max_chars) continue;

        const prefix_end = utf8FloorIndex(msg.content, max_chars);
        msg.content = try std.fmt.allocPrint(
            arena,
            "{s}{s}",
            .{ msg.content[0..prefix_end], HISTORICAL_TOOL_TRUNCATION_SUFFIX },
        );
    }
    return out;
}

/// Attach ephemeral dynamic context (current date/time, conversation metadata,
/// etc.) onto the active turn's `.user` message in the outgoing provider slice.
///
/// Keeping dynamic context off `history[0]` preserves the provider prefix cache
/// across turns and across different speakers in group chats. Attaching it to
/// the active turn's user message once per turn also preserves the intra-turn
/// prefix cache across multi-step tool loops and avoids consecutive `.user`
/// messages for strict providers such as Anthropic.
pub fn attachEphemeralTurnContext(
    arena: std.mem.Allocator,
    messages: []const ChatMessage,
    turn_user_idx: usize,
    ephemeral_context: []const u8,
) ![]ChatMessage {
    const trimmed_ctx = std.mem.trim(u8, ephemeral_context, " \t\r\n");
    var out = try arena.dupe(ChatMessage, messages);
    if (trimmed_ctx.len == 0 or turn_user_idx >= out.len) return out;
    if (out[turn_user_idx].role != .user) return out;

    const wrapped_ctx = try std.fmt.allocPrint(
        arena,
        "<runtime_context>\n{s}\n</runtime_context>",
        .{trimmed_ctx},
    );

    if (out[turn_user_idx].content_parts) |parts| {
        const new_parts = try arena.alloc(ContentPart, parts.len + 1);
        new_parts[0] = .{ .text = wrapped_ctx };
        @memcpy(new_parts[1..], parts);
        out[turn_user_idx].content_parts = new_parts;
    }

    if (out[turn_user_idx].content.len > 0) {
        out[turn_user_idx].content = try std.fmt.allocPrint(
            arena,
            "{s}\n\n{s}",
            .{ wrapped_ctx, out[turn_user_idx].content },
        );
    } else {
        out[turn_user_idx].content = wrapped_ctx;
    }

    return out;
}

/// Append an ephemeral turn notice (for example, StepBudget wrap-up or empty
/// response retry) to the outgoing provider slice without polluting history.
///
/// If the final message is already `.user`, the notice is merged into it to
/// avoid producing consecutive `.user` turns. Otherwise, a new `.user` message
/// is appended to the slice.
pub fn appendEphemeralNotice(
    arena: std.mem.Allocator,
    messages: []const ChatMessage,
    notice: []const u8,
) ![]ChatMessage {
    const trimmed = std.mem.trim(u8, notice, " \t\r\n");
    if (trimmed.len == 0) return try arena.dupe(ChatMessage, messages);

    if (messages.len > 0 and messages[messages.len - 1].role == .user) {
        var out = try arena.dupe(ChatMessage, messages);
        const last = &out[out.len - 1];
        const formatted = try std.fmt.allocPrint(
            arena,
            "<runtime_notice>\n{s}\n</runtime_notice>",
            .{trimmed},
        );
        if (last.content_parts) |parts| {
            const new_parts = try arena.alloc(ContentPart, parts.len + 1);
            @memcpy(new_parts[0..parts.len], parts);
            new_parts[parts.len] = .{ .text = formatted };
            last.content_parts = new_parts;
        }
        if (last.content.len > 0) {
            last.content = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ last.content, formatted });
        } else {
            last.content = formatted;
        }
        return out;
    }

    var out = try arena.alloc(ChatMessage, messages.len + 1);
    @memcpy(out[0..messages.len], messages);
    out[messages.len] = ChatMessage.user(trimmed);
    return out;
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "StepBudget distinguishes tool steps from convergence step" {
    const budget = StepBudget{ .max_steps = 3, .extra_steps = 1 };
    try std.testing.expectEqual(@as(u32, 4), budget.totalToolSteps());
    try std.testing.expect(!budget.isConvergenceStep(0));
    try std.testing.expect(!budget.isConvergenceStep(3));
    try std.testing.expect(budget.isConvergenceStep(4));
    try std.testing.expect(budget.hasNextToolStep(2));
    try std.testing.expect(!budget.hasNextToolStep(3));
}

test "StepBudget handles zero max_steps cleanly" {
    const budget = StepBudget{ .max_steps = 0 };
    try std.testing.expect(budget.isConvergenceStep(0));
    try std.testing.expect(!budget.hasNextToolStep(0));
}

test "sanitizeHistoricalToolMessages truncates earlier tool outputs but preserves active turn" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const long_old = "a" ** 64;
    const long_cur = "b" ** 64;
    const messages = [_]ChatMessage{
        ChatMessage.system("static sys"),
        ChatMessage.user("turn 1"),
        .{ .role = .tool, .content = long_old, .name = "shell", .tool_call_id = "call_1" },
        ChatMessage.assistant("done 1"),
        ChatMessage.user("turn 2"),
        .{ .role = .tool, .content = long_cur, .name = "shell", .tool_call_id = "call_2" },
    };

    const sanitized = try sanitizeHistoricalToolMessages(arena, &messages, 4, 20);
    try std.testing.expectEqualStrings("static sys", sanitized[0].content);
    try std.testing.expect(std.mem.startsWith(u8, sanitized[2].content, "a" ** 20));
    try std.testing.expect(std.mem.endsWith(u8, sanitized[2].content, HISTORICAL_TOOL_TRUNCATION_SUFFIX));
    // Active-turn tool output (index 5 >= turn_start_idx 4) must remain untouched.
    try std.testing.expectEqualStrings(long_cur, sanitized[5].content);
    // Input slice must not be mutated.
    try std.testing.expectEqualStrings(long_old, messages[2].content);
}

test "sanitizeHistoricalToolMessages preserves UTF-8 boundaries" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // Each Chinese character is 3 bytes in UTF-8.
    const utf8_payload = "繁體中文測試字串";
    const messages = [_]ChatMessage{
        .{ .role = .tool, .content = utf8_payload, .name = "shell", .tool_call_id = "call_utf8" },
        ChatMessage.user("next"),
    };

    // max_chars = 5 falls mid-character (between bytes 3 and 6); must floor to 3.
    const sanitized = try sanitizeHistoricalToolMessages(arena, &messages, 1, 5);
    try std.testing.expect(std.unicode.utf8ValidateSlice(sanitized[0].content));
    try std.testing.expect(std.mem.startsWith(u8, sanitized[0].content, "繁"));
    try std.testing.expect(std.mem.endsWith(u8, sanitized[0].content, HISTORICAL_TOOL_TRUNCATION_SUFFIX));
}

test "attachEphemeralTurnContext wraps plain and multimodal user messages" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const parts = [_]ContentPart{
        .{ .text = "describe this" },
        .{ .image_url = .{ .url = "https://example.com/a.png" } },
    };
    const messages = [_]ChatMessage{
        ChatMessage.system("static"),
        ChatMessage.user("hello"),
        .{ .role = .user, .content = "describe this", .content_parts = &parts },
    };

    const attached_plain = try attachEphemeralTurnContext(arena, &messages, 1, "## Current Date & Time\n\n2026-12-30 10:00 UTC");
    try std.testing.expectEqualStrings("static", attached_plain[0].content);
    try std.testing.expect(std.mem.indexOf(u8, attached_plain[1].content, "<runtime_context>") != null);
    try std.testing.expect(std.mem.indexOf(u8, attached_plain[1].content, "2026-12-30 10:00 UTC") != null);
    try std.testing.expect(std.mem.endsWith(u8, attached_plain[1].content, "hello"));

    const attached_mm = try attachEphemeralTurnContext(arena, &messages, 2, "ctx-mm");
    try std.testing.expect(attached_mm[2].content_parts != null);
    try std.testing.expectEqual(@as(usize, 3), attached_mm[2].content_parts.?.len);
    try std.testing.expect(std.mem.indexOf(u8, attached_mm[2].content_parts.?[0].text, "ctx-mm") != null);
}

test "appendEphemeralNotice merges into trailing user message or appends after tool" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const user_tail = [_]ChatMessage{
        ChatMessage.system("sys"),
        ChatMessage.user("hi"),
    };
    const merged = try appendEphemeralNotice(arena, &user_tail, StepBudget.EMPTY_RESPONSE_RETRY_INSTRUCTION);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expect(std.mem.indexOf(u8, merged[1].content, "previous reply was empty") != null);

    const tool_tail = [_]ChatMessage{
        ChatMessage.system("sys"),
        ChatMessage.user("hi"),
        .{ .role = .tool, .content = "ok", .name = "shell", .tool_call_id = "call_1" },
    };
    const appended = try appendEphemeralNotice(arena, &tool_tail, StepBudget.WRAP_UP_INSTRUCTION);
    try std.testing.expectEqual(@as(usize, 4), appended.len);
    try std.testing.expectEqual(providers.Role.user, appended[3].role);
    try std.testing.expect(std.mem.indexOf(u8, appended[3].content, "MUST NOT call any more tools") != null);
}
