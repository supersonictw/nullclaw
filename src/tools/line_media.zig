//! LINE Media Tool — list and fetch recent LINE media attachments by message ID.
//!
//! Allows the agent to inspect or download images, videos, audio, and files
//! previously sent in a LINE chatroom (even when they were unmentioned under
//! `require_mention = true`), without triggering extra turns on arrival.

const std = @import("std");
const std_compat = @import("compat");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const config_types = @import("../config_types.zig");
const line_channel = @import("../channels/line.zig");

pub const LineMediaTool = struct {
    workspace_dir: []const u8 = "",
    line_configs: []const config_types.LineConfig = &.{},
    default_channel: ?[]const u8 = null,
    default_account_id: ?[]const u8 = null,
    default_chat_id: ?[]const u8 = null,
    default_sender_id: ?[]const u8 = null,

    pub const tool_name = "line_media";
    pub const tool_description = "List or fetch recent LINE media (images, videos, audio, files) received in the current chatroom. Use action='list' to see available message_ids and source URLs, or action='fetch' to download a file locally so it can be read or inspected.";
    pub const tool_params =
        \\{"type":"object","properties":{"action":{"type":"string","enum":["list","fetch"],"description":"Action to perform: 'list' recent media in this chat, or 'fetch' (download) a specific or latest media item. Defaults to 'list'."},"message_id":{"type":"string","description":"Optional LINE message_id to fetch (from 'list'). If omitted for 'fetch', fetches the latest media from the requester or chat."},"chat_id":{"type":"string","description":"Optional LINE chat/group/user ID. Defaults to the current conversation."},"media_type":{"type":"string","enum":["image","video","audio","file"],"description":"Optional media type hint when fetching an uncached message_id."}}}
    ;

    const vtable = root.ToolVTable(@This());

    pub fn tool(self: *LineMediaTool) Tool {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn setContext(
        self: *LineMediaTool,
        channel: ?[]const u8,
        account_id: ?[]const u8,
        chat_id: ?[]const u8,
        sender_id: ?[]const u8,
    ) void {
        self.default_channel = channel;
        self.default_account_id = account_id;
        self.default_chat_id = chat_id;
        self.default_sender_id = sender_id;
    }

    fn resolveAccessToken(self: *const LineMediaTool) ?[]const u8 {
        if (self.default_account_id) |aid| {
            for (self.line_configs) |cfg| {
                if (std.mem.eql(u8, cfg.account_id, aid) and cfg.access_token.len > 0) {
                    return cfg.access_token;
                }
            }
        }
        for (self.line_configs) |cfg| {
            if (cfg.access_token.len > 0) return cfg.access_token;
        }
        return null;
    }

    pub fn execute(self: *LineMediaTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const action = root.getString(args, "action") orelse "list";
        const chat_id = root.getString(args, "chat_id") orelse self.default_chat_id;

        if (std.mem.eql(u8, action, "list")) {
            const items = try line_channel.listRecentMedia(allocator, chat_id, 10);
            defer {
                for (items) |*item| {
                    var mutable = item.*;
                    mutable.deinit(allocator);
                }
                allocator.free(items);
            }

            if (items.len == 0) {
                return ToolResult.ok("No recent LINE media recorded for this chat.");
            }

            const now_ms = std_compat.time.milliTimestamp();
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(allocator);
            var w_alloc: std.Io.Writer.Allocating = .fromArrayList(allocator, &out);
            errdefer w_alloc.deinit();
            const w = &w_alloc.writer;

            try w.print("Recent LINE media ({d} item(s)):\n", .{items.len});
            for (items, 0..) |item, idx| {
                var url_buf: [256]u8 = undefined;
                const url = line_channel.LineChannel.contentUrl(&url_buf, item.message_id) catch "(invalid-id)";
                const age_secs = @divTrunc(@max(now_ms - item.received_at_ms, 0), std.time.ms_per_s);
                try w.print(
                    "{d}. message_id={s} type={s} sender={s} age={d}s consumed={s}",
                    .{
                        idx + 1,
                        item.message_id,
                        item.message_type,
                        item.user_id,
                        age_secs,
                        if (item.consumed) "true" else "false",
                    },
                );
                if (item.file_name) |fnm| {
                    try w.print(" file_name={s}", .{fnm});
                }
                try w.print(" url={s}\n", .{url});
            }

            out = w_alloc.toArrayList();
            return ToolResult{ .success = true, .output = try out.toOwnedSlice(allocator) };
        }

        if (std.mem.eql(u8, action, "fetch")) {
            const message_id_arg = root.getString(args, "message_id");
            var cached_opt = try line_channel.findRecentMedia(
                allocator,
                chat_id,
                message_id_arg,
                self.default_sender_id,
            );
            defer if (cached_opt) |*c| c.deinit(allocator);

            const target_msg_id: []const u8 = if (cached_opt) |c|
                c.message_id
            else
                (message_id_arg orelse return ToolResult.fail("No recent LINE media found for this chat"));

            const target_msg_type: []const u8 = if (cached_opt) |c|
                c.message_type
            else
                (root.getString(args, "media_type") orelse "file");

            const target_file_name: ?[]const u8 = if (cached_opt) |c| c.file_name else null;

            const access_token = self.resolveAccessToken() orelse
                return ToolResult.fail("LINE access_token is not configured");

            var media_dir_buf: ?[]u8 = null;
            defer if (media_dir_buf) |d| allocator.free(d);
            const media_dir: ?[]const u8 = if (self.workspace_dir.len > 0) blk: {
                media_dir_buf = try std.fs.path.join(allocator, &.{ self.workspace_dir, ".line_media" });
                break :blk media_dir_buf;
            } else null;

            const local_path = line_channel.LineChannel.downloadMessageContent(
                allocator,
                access_token,
                target_msg_id,
                target_msg_type,
                target_file_name,
                media_dir,
            ) orelse return ToolResult.fail("Failed to download LINE media content");
            defer allocator.free(local_path);

            line_channel.markRecentMediaConsumed(target_msg_id);

            const marker = try line_channel.LineChannel.formatMediaMarker(allocator, target_msg_type, local_path, target_file_name);
            defer allocator.free(marker);

            var url_buf: [256]u8 = undefined;
            const url = line_channel.LineChannel.contentUrl(&url_buf, target_msg_id) catch "(unknown)";

            const output = try std.fmt.allocPrint(
                allocator,
                "Downloaded LINE {s} (message_id={s}, url={s})\nlocal_path: {s}\nmarker: {s}\nUse file_read or image_info on local_path to inspect the content.",
                .{ target_msg_type, target_msg_id, url, local_path, marker },
            );
            return ToolResult{ .success = true, .output = output };
        }

        return ToolResult.fail("Invalid 'action' parameter (expected 'list' or 'fetch')");
    }
};

// ══════════════════════════════════════════════════════════════════
// Tests
// ══════════════════════════════════════════════════════════════════

const testing = std.testing;

test "LineMediaTool metadata" {
    var lt = LineMediaTool{};
    const t = lt.tool();
    try testing.expectEqualStrings("line_media", t.name());
    try testing.expect(t.description().len > 0);
    try testing.expect(t.parametersJson()[0] == '{');
}

test "LineMediaTool list returns empty message when no media cached" {
    line_channel.resetMediaCacheForTest();
    defer line_channel.resetMediaCacheForTest();

    var lt = LineMediaTool{
        .default_channel = "line",
        .default_chat_id = "C_empty",
    };
    const parsed = try root.parseTestArgs("{\"action\":\"list\"}");
    defer parsed.deinit();

    const result = try lt.execute(testing.allocator, parsed.value.object);
    try testing.expect(result.success);
    try testing.expectEqualStrings("No recent LINE media recorded for this chat.", result.output);
}

test "LineMediaTool list and fetch work with cached media" {
    line_channel.resetMediaCacheForTest();
    defer line_channel.resetMediaCacheForTest();

    line_channel.recordRecentMedia("C_grp1", "U_alice", "msg_img_1", "image", null);
    line_channel.recordRecentMedia("C_grp1", "U_bob", "msg_file_2", "file", "spec.pdf");

    const configs = [_]config_types.LineConfig{
        .{
            .account_id = "default",
            .access_token = "tok_123",
            .channel_secret = "sec_123",
        },
    };
    var lt = LineMediaTool{
        .workspace_dir = "/tmp/ws_line_test",
        .line_configs = &configs,
    };
    lt.setContext("line", "default", "C_grp1", "U_alice");

    // List
    {
        const parsed = try root.parseTestArgs("{\"action\":\"list\"}");
        defer parsed.deinit();
        const res = try lt.execute(testing.allocator, parsed.value.object);
        defer testing.allocator.free(res.output);
        try testing.expect(res.success);
        try testing.expect(std.mem.indexOf(u8, res.output, "msg_img_1") != null);
        try testing.expect(std.mem.indexOf(u8, res.output, "msg_file_2") != null);
        try testing.expect(std.mem.indexOf(u8, res.output, "spec.pdf") != null);
        try testing.expect(std.mem.indexOf(u8, res.output, "https://api-data.line.me/v2/bot/message/msg_img_1/content") != null);
    }

    // Fetch (defaults to requester U_alice's latest media: msg_img_1)
    {
        const parsed = try root.parseTestArgs("{\"action\":\"fetch\"}");
        defer parsed.deinit();
        const res = try lt.execute(testing.allocator, parsed.value.object);
        defer testing.allocator.free(res.output);
        try testing.expect(res.success);
        try testing.expect(std.mem.indexOf(u8, res.output, "msg_img_1") != null);
        try testing.expect(std.mem.indexOf(u8, res.output, "[IMAGE:/tmp/ws_line_test/.line_media/line_test_msg_img_1.jpg]") != null);
    }

    // Fetch specific message_id (U_bob's file)
    {
        const parsed = try root.parseTestArgs("{\"action\":\"fetch\",\"message_id\":\"msg_file_2\"}");
        defer parsed.deinit();
        const res = try lt.execute(testing.allocator, parsed.value.object);
        defer testing.allocator.free(res.output);
        try testing.expect(res.success);
        try testing.expect(std.mem.indexOf(u8, res.output, "[FILE:/tmp/ws_line_test/.line_media/line_test_msg_file_2.pdf]") != null);
    }
}

test "LineMediaTool fetch fails cleanly when token missing" {
    line_channel.resetMediaCacheForTest();
    defer line_channel.resetMediaCacheForTest();

    line_channel.recordRecentMedia("C_grp1", "U_alice", "msg_img_1", "image", null);

    var lt = LineMediaTool{
        .default_channel = "line",
        .default_chat_id = "C_grp1",
    };
    const parsed = try root.parseTestArgs("{\"action\":\"fetch\"}");
    defer parsed.deinit();
    const res = try lt.execute(testing.allocator, parsed.value.object);
    try testing.expect(!res.success);
    try testing.expectEqualStrings("LINE access_token is not configured", res.error_msg.?);
}
