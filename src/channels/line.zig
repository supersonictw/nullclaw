const std = @import("std");
const root = @import("root.zig");
const config_types = @import("../config_types.zig");
const builtin = @import("builtin");
const std_compat = @import("compat");

const log = std.log.scoped(.line);

const MAX_REPLY_TARGET_LEN: usize = 64;
const MAX_REPLY_TOKEN_LEN: usize = 512;
const REPLY_TOKEN_CACHE_SIZE: usize = 16;
const REPLY_TOKEN_TTL_MS: i64 = 30 * std.time.ms_per_s;

const ReplyTokenData = struct {
    target: [MAX_REPLY_TARGET_LEN]u8,
    target_len: u8,
    token: [MAX_REPLY_TOKEN_LEN]u8,
    token_len: u16,
    received_at_ms: i64,
};

var g_reply_cache_mu: std_compat.sync.Mutex = .{};
var g_reply_cache: [REPLY_TOKEN_CACHE_SIZE]ReplyTokenData = undefined;
var g_reply_cache_count: usize = 0;

pub fn cacheReplyToken(target: []const u8, token: []const u8) void {
    if (target.len > MAX_REPLY_TARGET_LEN or token.len > MAX_REPLY_TOKEN_LEN) return;

    g_reply_cache_mu.lock();
    defer g_reply_cache_mu.unlock();

    const now = std_compat.time.milliTimestamp();

    var i: usize = 0;
    while (i < g_reply_cache_count) : (i += 1) {
        const cached = &g_reply_cache[i];
        if (std.mem.eql(u8, cached.target[0..cached.target_len], target)) {
            @memcpy(cached.token[0..token.len], token);
            cached.token_len = @intCast(token.len);
            cached.received_at_ms = now;
            return;
        }
    }

    if (g_reply_cache_count < g_reply_cache.len) {
        const cached = &g_reply_cache[g_reply_cache_count];
        @memcpy(cached.target[0..target.len], target);
        cached.target_len = @intCast(target.len);
        @memcpy(cached.token[0..token.len], token);
        cached.token_len = @intCast(token.len);
        cached.received_at_ms = now;
        g_reply_cache_count += 1;
    } else {
        var oldest_idx: usize = 0;
        var oldest_time = g_reply_cache[0].received_at_ms;
        var j: usize = 1;
        while (j < g_reply_cache.len) : (j += 1) {
            if (g_reply_cache[j].received_at_ms < oldest_time) {
                oldest_time = g_reply_cache[j].received_at_ms;
                oldest_idx = j;
            }
        }
        const cached = &g_reply_cache[oldest_idx];
        @memcpy(cached.target[0..target.len], target);
        cached.target_len = @intCast(target.len);
        @memcpy(cached.token[0..token.len], token);
        cached.token_len = @intCast(token.len);
        cached.received_at_ms = now;
    }
}

fn removeReplyCacheEntryLocked(index: usize) void {
    const last = g_reply_cache_count - 1;
    if (index != last) {
        g_reply_cache[index] = g_reply_cache[last];
    }
    g_reply_cache_count = last;
}

pub fn takeReplyToken(target: []const u8, out: *[MAX_REPLY_TOKEN_LEN]u8) ?[]const u8 {
    g_reply_cache_mu.lock();
    defer g_reply_cache_mu.unlock();

    const now = std_compat.time.milliTimestamp();
    var i: usize = 0;
    while (i < g_reply_cache_count) : (i += 1) {
        const cached = &g_reply_cache[i];
        if (std.mem.eql(u8, cached.target[0..cached.target_len], target)) {
            if (now - cached.received_at_ms <= REPLY_TOKEN_TTL_MS) {
                @memcpy(out[0..cached.token_len], cached.token[0..cached.token_len]);
                removeReplyCacheEntryLocked(i);
                return out[0..cached.token_len];
            }
            removeReplyCacheEntryLocked(i);
            return null;
        }
    }
    return null;
}

pub fn resetReplyTokenCacheForTest() void {
    if (!builtin.is_test) return;
    g_reply_cache_mu.lock();
    defer g_reply_cache_mu.unlock();
    g_reply_cache_count = 0;
}

// ── Recent Media Cache ─────────────────────────────────────────
// Stores lightweight metadata (messageId, type, sender, fileName, timestamp) for
// incoming LINE media messages (image, video, audio, file) so unmentioned group
// media can be recorded without triggering an LLM turn and fetched later on demand
// or auto-attached when the sender mentions the bot.

pub const MAX_MEDIA_ID_LEN: usize = 64;
pub const MAX_MEDIA_TYPE_LEN: usize = 16;
pub const MAX_MEDIA_FILE_NAME_LEN: usize = 128;
pub const MEDIA_CACHE_SIZE: usize = 64;
pub const MEDIA_AUTO_ATTACH_TTL_MS: i64 = 5 * 60 * std.time.ms_per_s;
pub const MEDIA_HISTORY_TTL_MS: i64 = 30 * 60 * std.time.ms_per_s;

const MediaRecord = struct {
    chat_id: [MAX_REPLY_TARGET_LEN]u8,
    chat_id_len: u8,
    user_id: [MAX_REPLY_TARGET_LEN]u8,
    user_id_len: u8,
    message_id: [MAX_MEDIA_ID_LEN]u8,
    message_id_len: u8,
    message_type: [MAX_MEDIA_TYPE_LEN]u8,
    message_type_len: u8,
    file_name: [MAX_MEDIA_FILE_NAME_LEN]u8,
    file_name_len: u16,
    received_at_ms: i64,
    consumed: bool,
};

pub const MediaSummary = struct {
    chat_id: []const u8,
    user_id: []const u8,
    message_id: []const u8,
    message_type: []const u8,
    file_name: ?[]const u8,
    received_at_ms: i64,
    consumed: bool,

    pub fn deinit(self: *MediaSummary, allocator: std.mem.Allocator) void {
        allocator.free(self.chat_id);
        allocator.free(self.user_id);
        allocator.free(self.message_id);
        allocator.free(self.message_type);
        if (self.file_name) |fnm| allocator.free(fnm);
    }

    fn fromRecord(allocator: std.mem.Allocator, rec: *const MediaRecord) !MediaSummary {
        const chat_id = try allocator.dupe(u8, rec.chat_id[0..rec.chat_id_len]);
        errdefer allocator.free(chat_id);
        const user_id = try allocator.dupe(u8, rec.user_id[0..rec.user_id_len]);
        errdefer allocator.free(user_id);
        const message_id = try allocator.dupe(u8, rec.message_id[0..rec.message_id_len]);
        errdefer allocator.free(message_id);
        const message_type = try allocator.dupe(u8, rec.message_type[0..rec.message_type_len]);
        errdefer allocator.free(message_type);
        const file_name = if (rec.file_name_len > 0)
            try allocator.dupe(u8, rec.file_name[0..rec.file_name_len])
        else
            null;
        return .{
            .chat_id = chat_id,
            .user_id = user_id,
            .message_id = message_id,
            .message_type = message_type,
            .file_name = file_name,
            .received_at_ms = rec.received_at_ms,
            .consumed = rec.consumed,
        };
    }
};

var g_media_cache_mu: std_compat.sync.Mutex = .{};
var g_media_cache: [MEDIA_CACHE_SIZE]MediaRecord = undefined;
var g_media_cache_count: usize = 0;

fn pruneExpiredMediaLocked(now_ms: i64) void {
    var i: usize = 0;
    while (i < g_media_cache_count) {
        if (now_ms - g_media_cache[i].received_at_ms > MEDIA_HISTORY_TTL_MS) {
            const last = g_media_cache_count - 1;
            if (i != last) {
                g_media_cache[i] = g_media_cache[last];
            }
            g_media_cache_count = last;
        } else {
            i += 1;
        }
    }
}

pub fn recordRecentMedia(
    chat_id: []const u8,
    user_id: []const u8,
    message_id: []const u8,
    message_type: []const u8,
    file_name: ?[]const u8,
) void {
    recordRecentMediaAt(chat_id, user_id, message_id, message_type, file_name, std_compat.time.milliTimestamp());
}

pub fn recordRecentMediaAt(
    chat_id: []const u8,
    user_id: []const u8,
    message_id: []const u8,
    message_type: []const u8,
    file_name: ?[]const u8,
    now_ms: i64,
) void {
    if (chat_id.len == 0 or chat_id.len > MAX_REPLY_TARGET_LEN) return;
    if (user_id.len == 0 or user_id.len > MAX_REPLY_TARGET_LEN) return;
    if (message_id.len == 0 or message_id.len > MAX_MEDIA_ID_LEN) return;
    if (message_type.len == 0 or message_type.len > MAX_MEDIA_TYPE_LEN) return;

    const trimmed_file_name: []const u8 = if (file_name) |fnm|
        fnm[0..@min(fnm.len, MAX_MEDIA_FILE_NAME_LEN)]
    else
        "";

    g_media_cache_mu.lock();
    defer g_media_cache_mu.unlock();

    pruneExpiredMediaLocked(now_ms);

    // Deduplicate by message_id if already recorded
    for (g_media_cache[0..g_media_cache_count]) |*rec| {
        if (std.mem.eql(u8, rec.message_id[0..rec.message_id_len], message_id)) {
            rec.received_at_ms = now_ms;
            return;
        }
    }

    const idx: usize = if (g_media_cache_count < g_media_cache.len) blk: {
        const next = g_media_cache_count;
        g_media_cache_count += 1;
        break :blk next;
    } else blk: {
        var oldest_idx: usize = 0;
        var oldest_time = g_media_cache[0].received_at_ms;
        for (g_media_cache[1..], 1..) |rec, j| {
            if (rec.received_at_ms < oldest_time) {
                oldest_time = rec.received_at_ms;
                oldest_idx = j;
            }
        }
        break :blk oldest_idx;
    };

    var rec = &g_media_cache[idx];
    @memcpy(rec.chat_id[0..chat_id.len], chat_id);
    rec.chat_id_len = @intCast(chat_id.len);
    @memcpy(rec.user_id[0..user_id.len], user_id);
    rec.user_id_len = @intCast(user_id.len);
    @memcpy(rec.message_id[0..message_id.len], message_id);
    rec.message_id_len = @intCast(message_id.len);
    @memcpy(rec.message_type[0..message_type.len], message_type);
    rec.message_type_len = @intCast(message_type.len);
    if (trimmed_file_name.len > 0) {
        @memcpy(rec.file_name[0..trimmed_file_name.len], trimmed_file_name);
    }
    rec.file_name_len = @intCast(trimmed_file_name.len);
    rec.received_at_ms = now_ms;
    rec.consumed = false;
}

pub fn markRecentMediaConsumed(message_id: []const u8) void {
    if (message_id.len == 0) return;
    g_media_cache_mu.lock();
    defer g_media_cache_mu.unlock();
    for (g_media_cache[0..g_media_cache_count]) |*rec| {
        if (std.mem.eql(u8, rec.message_id[0..rec.message_id_len], message_id)) {
            rec.consumed = true;
            return;
        }
    }
}

pub fn listRecentMedia(
    allocator: std.mem.Allocator,
    chat_id: ?[]const u8,
    max_items: usize,
) ![]MediaSummary {
    return listRecentMediaAt(allocator, chat_id, max_items, std_compat.time.milliTimestamp());
}

pub fn listRecentMediaAt(
    allocator: std.mem.Allocator,
    chat_id: ?[]const u8,
    max_items: usize,
    now_ms: i64,
) ![]MediaSummary {
    g_media_cache_mu.lock();
    defer g_media_cache_mu.unlock();

    pruneExpiredMediaLocked(now_ms);

    var matches: std.ArrayListUnmanaged(MediaSummary) = .empty;
    errdefer {
        for (matches.items) |*item| item.deinit(allocator);
        matches.deinit(allocator);
    }

    for (g_media_cache[0..g_media_cache_count]) |*rec| {
        if (chat_id) |cid| {
            if (cid.len > 0 and !std.mem.eql(u8, rec.chat_id[0..rec.chat_id_len], cid)) continue;
        }
        try matches.append(allocator, try MediaSummary.fromRecord(allocator, rec));
    }

    // Sort newest-first
    std.mem.sort(MediaSummary, matches.items, {}, struct {
        fn lessThan(_: void, a: MediaSummary, b: MediaSummary) bool {
            return a.received_at_ms > b.received_at_ms;
        }
    }.lessThan);

    if (max_items > 0 and matches.items.len > max_items) {
        for (matches.items[max_items..]) |*item| item.deinit(allocator);
        matches.shrinkAndFree(allocator, max_items);
    }

    return try matches.toOwnedSlice(allocator);
}

pub fn findRecentMedia(
    allocator: std.mem.Allocator,
    chat_id: ?[]const u8,
    message_id: ?[]const u8,
    preferred_user_id: ?[]const u8,
) !?MediaSummary {
    return findRecentMediaAt(allocator, chat_id, message_id, preferred_user_id, std_compat.time.milliTimestamp());
}

pub fn findRecentMediaAt(
    allocator: std.mem.Allocator,
    chat_id: ?[]const u8,
    message_id: ?[]const u8,
    preferred_user_id: ?[]const u8,
    now_ms: i64,
) !?MediaSummary {
    g_media_cache_mu.lock();
    defer g_media_cache_mu.unlock();

    pruneExpiredMediaLocked(now_ms);

    var best_user_idx: ?usize = null;
    var best_chat_idx: ?usize = null;

    for (g_media_cache[0..g_media_cache_count], 0..) |*rec, i| {
        if (message_id) |mid| {
            if (std.mem.eql(u8, rec.message_id[0..rec.message_id_len], mid)) {
                return try MediaSummary.fromRecord(allocator, rec);
            }
            continue;
        }

        if (chat_id) |cid| {
            if (cid.len > 0 and !std.mem.eql(u8, rec.chat_id[0..rec.chat_id_len], cid)) continue;
        }

        if (best_chat_idx == null or rec.received_at_ms > g_media_cache[best_chat_idx.?].received_at_ms) {
            best_chat_idx = i;
        }
        if (preferred_user_id) |uid| {
            if (uid.len > 0 and std.mem.eql(u8, rec.user_id[0..rec.user_id_len], uid)) {
                if (best_user_idx == null or rec.received_at_ms > g_media_cache[best_user_idx.?].received_at_ms) {
                    best_user_idx = i;
                }
            }
        }
    }

    if (message_id != null) return null;
    const chosen_idx = best_user_idx orelse best_chat_idx orelse return null;
    return try MediaSummary.fromRecord(allocator, &g_media_cache[chosen_idx]);
}

pub fn takeUnconsumedRecentMedia(
    allocator: std.mem.Allocator,
    chat_id: []const u8,
    user_id: []const u8,
    max_age_ms: i64,
) ![]MediaSummary {
    return takeUnconsumedRecentMediaAt(allocator, chat_id, user_id, max_age_ms, std_compat.time.milliTimestamp());
}

pub fn takeUnconsumedRecentMediaAt(
    allocator: std.mem.Allocator,
    chat_id: []const u8,
    user_id: []const u8,
    max_age_ms: i64,
    now_ms: i64,
) ![]MediaSummary {
    if (chat_id.len == 0 or user_id.len == 0) return &.{};

    g_media_cache_mu.lock();
    defer g_media_cache_mu.unlock();

    pruneExpiredMediaLocked(now_ms);

    var taken: std.ArrayListUnmanaged(MediaSummary) = .empty;
    errdefer {
        for (taken.items) |*item| item.deinit(allocator);
        taken.deinit(allocator);
    }

    for (g_media_cache[0..g_media_cache_count]) |*rec| {
        if (rec.consumed) continue;
        if (now_ms - rec.received_at_ms > max_age_ms) continue;
        if (!std.mem.eql(u8, rec.chat_id[0..rec.chat_id_len], chat_id)) continue;
        if (!std.mem.eql(u8, rec.user_id[0..rec.user_id_len], user_id)) continue;
        try taken.append(allocator, try MediaSummary.fromRecord(allocator, rec));
        rec.consumed = true;
    }

    // Sort oldest-first (chronological order of upload)
    std.mem.sort(MediaSummary, taken.items, {}, struct {
        fn lessThan(_: void, a: MediaSummary, b: MediaSummary) bool {
            return a.received_at_ms < b.received_at_ms;
        }
    }.lessThan);

    return try taken.toOwnedSlice(allocator);
}

pub fn resetMediaCacheForTest() void {
    if (!builtin.is_test) return;
    g_media_cache_mu.lock();
    defer g_media_cache_mu.unlock();
    g_media_cache_count = 0;
}

fn buildReplyRequestBody(allocator: std.mem.Allocator, reply_token: []const u8, text: []const u8) ![]u8 {
    var body_list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer body_list.deinit(allocator);
    var body_writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &body_list);
    errdefer body_writer.deinit();
    const w = &body_writer.writer;

    try w.writeAll("{\"replyToken\":");
    try root.appendJsonStringW(w, reply_token);
    try w.writeAll(",\"messages\":[{\"type\":\"text\",\"text\":");
    try root.appendJsonStringW(w, text);
    try w.writeAll("}]}");

    body_list = body_writer.toArrayList();
    return try body_list.toOwnedSlice(allocator);
}

fn buildPushRequestBody(allocator: std.mem.Allocator, user_id: []const u8, text: []const u8) ![]u8 {
    var body_list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer body_list.deinit(allocator);
    var body_writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &body_list);
    errdefer body_writer.deinit();
    const w = &body_writer.writer;

    try w.writeAll("{\"to\":");
    try root.appendJsonStringW(w, user_id);
    try w.writeAll(",\"messages\":[{\"type\":\"text\",\"text\":");
    try root.appendJsonStringW(w, text);
    try w.writeAll("}]}");

    body_list = body_writer.toArrayList();
    return try body_list.toOwnedSlice(allocator);
}

fn buildLoadingRequestBody(allocator: std.mem.Allocator, chat_id: []const u8, loading_seconds: ?u32) ![]u8 {
    var body_list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer body_list.deinit(allocator);
    var body_writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &body_list);
    errdefer body_writer.deinit();
    const w = &body_writer.writer;

    try w.writeAll("{\"chatId\":");
    try root.appendJsonStringW(w, chat_id);
    if (loading_seconds) |sec| {
        const clamped = std.math.clamp(sec, 5, 60);
        try w.print(",\"loadingSeconds\":{d}", .{clamped});
    }
    try w.writeAll("}");

    body_list = body_writer.toArrayList();
    return try body_list.toOwnedSlice(allocator);
}

/// LINE Messaging API channel — webhook-based (push).
///
/// Receives events via LINE webhook endpoint, sends replies via
/// the Reply API (with replyToken) or Push API (direct to userId).
pub const LineChannel = struct {
    allocator: std.mem.Allocator,
    config: config_types.LineConfig,
    bus: ?*anyopaque = null,
    running: bool = false,

    pub const REPLY_URL = "https://api.line.me/v2/bot/message/reply";
    pub const PUSH_URL = "https://api.line.me/v2/bot/message/push";
    pub const LOADING_URL = "https://api.line.me/v2/bot/chat/loading/start";
    pub const CONTENT_URL_BASE = "https://api-data.line.me/v2/bot/message";
    pub const MAX_MESSAGE_LEN: usize = 5000;
    pub const DEFAULT_LOADING_SECONDS: u32 = 60;

    pub fn init(allocator: std.mem.Allocator, config: config_types.LineConfig) LineChannel {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn initFromConfig(allocator: std.mem.Allocator, cfg: config_types.LineConfig) LineChannel {
        return init(allocator, cfg);
    }

    pub fn channelName(_: *LineChannel) []const u8 {
        return "line";
    }

    pub fn healthCheck(self: *LineChannel) bool {
        return self.running or self.config.access_token.len > 0;
    }

    // ── Signature Verification ─────────────────────────────────────

    /// Verify the X-Line-Signature header.
    ///
    /// LINE signs webhooks with HMAC-SHA256(channel_secret, body),
    /// then base64-encodes the digest. We recompute and compare.
    pub fn verifySignature(body: []const u8, signature: []const u8, channel_secret: []const u8) bool {
        return verifyLineSignature(body, signature, channel_secret);
    }

    // ── Message Sending ────────────────────────────────────────────

    /// Reply to a message using a LINE replyToken.
    pub fn replyMessage(self: *LineChannel, reply_token: []const u8, text: []const u8) !void {
        if (builtin.is_test) {
            if (std.mem.indexOf(u8, reply_token, "fail_reply") != null or std.mem.indexOf(u8, reply_token, "fail_reply_and_push") != null) {
                return error.LineApiError;
            }
            return;
        }
        const body = try buildReplyRequestBody(self.allocator, reply_token, text);
        defer self.allocator.free(body);

        var auth_buf: [512]u8 = undefined;
        var auth_writer: std.Io.Writer = .fixed(&auth_buf);
        try auth_writer.print("Authorization: Bearer {s}", .{self.config.access_token});
        const auth_header = auth_writer.buffered();

        const resp = root.http_util.httpPostJsonWithProxy(self.allocator, REPLY_URL, body, &.{auth_header}, null) catch |err| {
            log.err("replyMessage failed: {}", .{err});
            return error.LineApiError;
        };
        self.allocator.free(resp);
    }

    /// Push a message to a user by userId (no replyToken needed).
    pub fn pushMessage(self: *LineChannel, user_id: []const u8, text: []const u8) !void {
        if (builtin.is_test) {
            if (std.mem.indexOf(u8, user_id, "fail_push") != null or std.mem.indexOf(u8, user_id, "fail_reply_and_push") != null) {
                return error.LineApiError;
            }
            return;
        }
        const body = try buildPushRequestBody(self.allocator, user_id, text);
        defer self.allocator.free(body);

        var auth_buf: [512]u8 = undefined;
        var auth_writer: std.Io.Writer = .fixed(&auth_buf);
        try auth_writer.print("Authorization: Bearer {s}", .{self.config.access_token});
        const auth_header = auth_writer.buffered();

        const resp = root.http_util.httpPostJsonWithProxy(self.allocator, PUSH_URL, body, &.{auth_header}, null) catch |err| {
            log.err("pushMessage failed: {}", .{err});
            return error.LineApiError;
        };
        self.allocator.free(resp);
    }

    /// Send a message. If target is a source ID (exactly 33 characters starting with 'U', 'C', or 'R'),
    /// try to use the cached replyToken first, falling back to pushMessage. Otherwise, treat as a replyToken.
    pub fn sendMessage(self: *LineChannel, target: []const u8, text: []const u8) !void {
        const is_source_id = target.len == 33 and (target[0] == 'U' or target[0] == 'C' or target[0] == 'R');

        if (is_source_id) {
            var reply_token_buf: [MAX_REPLY_TOKEN_LEN]u8 = undefined;
            if (takeReplyToken(target, &reply_token_buf)) |rt| {
                self.replyMessage(rt, text) catch |err| {
                    log.warn("replyMessage failed with cached token ({}), falling back to pushMessage", .{err});
                    try self.pushMessage(target, text);
                };
            } else {
                try self.pushMessage(target, text);
            }
        } else {
            try self.replyMessage(target, text);
        }
    }

    /// Display a loading animation in a 1-on-1 chat with a user.
    ///
    /// Per LINE Messaging API documentation, chatId must be a userId (starts with 'U')
    /// in a 1-on-1 chat. Calls for group ('C') or room ('R') chats are ignored.
    /// loading_seconds must be between 5 and 60 seconds (clamped automatically).
    pub fn sendLoadingIndicator(self: *LineChannel, chat_id: []const u8, loading_seconds: ?u32) !void {
        if (self.config.access_token.len == 0) return;
        if (chat_id.len == 0 or chat_id[0] != 'U') return;

        if (builtin.is_test) {
            if (std.mem.indexOf(u8, chat_id, "fail_loading") != null) {
                return error.LineApiError;
            }
            return;
        }

        const body = try buildLoadingRequestBody(self.allocator, chat_id, loading_seconds);
        defer self.allocator.free(body);

        var auth_buf: [512]u8 = undefined;
        var auth_writer: std.Io.Writer = .fixed(&auth_buf);
        try auth_writer.print("Authorization: Bearer {s}", .{self.config.access_token});
        const auth_header = auth_writer.buffered();

        const resp = root.http_util.httpPostJsonWithProxy(self.allocator, LOADING_URL, body, &.{auth_header}, null) catch |err| {
            log.warn("sendLoadingIndicator failed: {}", .{err});
            return error.LineApiError;
        };
        self.allocator.free(resp);
    }

    /// Start processing indicator for a recipient (displays a LINE loading animation).
    pub fn startTyping(self: *LineChannel, recipient: []const u8) !void {
        self.sendLoadingIndicator(recipient, DEFAULT_LOADING_SECONDS) catch |err| {
            log.warn("LineChannel startTyping failed for {s}: {}", .{ recipient, err });
        };
    }

    /// Stop processing indicator for a recipient.
    /// No-op: LINE automatically dismisses the loading indicator when a reply is sent
    /// or when loadingSeconds expires.
    pub fn stopTyping(_: *LineChannel, _: []const u8) !void {}

    // ── Media Download ─────────────────────────────────────────────

    /// Build the LINE Data API content URL for a given message ID.
    pub fn contentUrl(buf: []u8, message_id: []const u8) ![]const u8 {
        if (!isSafeMessageId(message_id)) return error.InvalidMessageId;
        return std.fmt.bufPrint(buf, "{s}/{s}/content", .{ CONTENT_URL_BASE, message_id });
    }

    fn isSafeMessageId(message_id: []const u8) bool {
        if (message_id.len == 0 or message_id.len > MAX_MEDIA_ID_LEN) return false;
        for (message_id) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
        }
        return true;
    }

    fn detectMediaExtension(message_type: []const u8, file_name: ?[]const u8, data: []const u8) []const u8 {
        if (std.mem.eql(u8, message_type, "image")) {
            if (data.len >= 4 and std.mem.eql(u8, data[0..4], "\x89PNG")) return "png";
            if (data.len >= 3 and std.mem.eql(u8, data[0..3], "\xFF\xD8\xFF")) return "jpg";
            if (data.len >= 4 and std.mem.eql(u8, data[0..4], "GIF8")) return "gif";
            if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "webp";
            return "jpg";
        }
        if (std.mem.eql(u8, message_type, "video")) return "mp4";
        if (std.mem.eql(u8, message_type, "audio")) return "m4a";
        if (file_name) |fnm| {
            if (std.mem.lastIndexOfScalar(u8, fnm, '.')) |dot| {
                const ext = fnm[dot + 1 ..];
                if (ext.len > 0 and ext.len <= 10) {
                    var ok = true;
                    for (ext) |c| {
                        if (!std.ascii.isAlphanumeric(c)) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) return ext;
                }
            }
        }
        return "bin";
    }

    /// Download media content from LINE Data API (`api-data.line.me`) and save it
    /// to `output_dir` (or `/tmp` when omitted). Returns the owned local file path,
    /// or `null` on invalid input / download failure.
    pub fn downloadMessageContent(
        allocator: std.mem.Allocator,
        access_token: []const u8,
        message_id: []const u8,
        message_type: []const u8,
        file_name: ?[]const u8,
        output_dir: ?[]const u8,
    ) ?[]u8 {
        if (access_token.len == 0) return null;
        if (!isSafeMessageId(message_id)) return null;

        if (builtin.is_test) {
            if (std.mem.indexOf(u8, message_id, "fail_download") != null) return null;
            const ext = detectMediaExtension(message_type, file_name, "");
            const dir = output_dir orelse "/tmp";
            return std.fmt.allocPrint(allocator, "{s}/line_test_{s}.{s}", .{ dir, message_id, ext }) catch null;
        }

        var url_buf: [256]u8 = undefined;
        const url = contentUrl(&url_buf, message_id) catch return null;

        var auth_buf: [512]u8 = undefined;
        const auth_header = std.fmt.bufPrint(&auth_buf, "Authorization: Bearer {s}", .{access_token}) catch return null;

        const media_bytes = root.http_util.httpGetWithProxy(allocator, url, &.{auth_header}, null) catch |err| {
            log.warn("downloadMessageContent failed for {s}: {}", .{ message_id, err });
            return null;
        };
        defer allocator.free(media_bytes);

        if (media_bytes.len == 0) return null;

        const ext = detectMediaExtension(message_type, file_name, media_bytes);
        const rand_id = std_compat.crypto.random.int(u64);
        const dir = if (output_dir) |d| (if (d.len > 0) d else "/tmp") else "/tmp";

        if (output_dir) |d| {
            if (d.len > 0) {
                std_compat.fs.makeDirAbsolute(d) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => {},
                };
            }
        }

        const local_path = std.fmt.allocPrint(allocator, "{s}/line_{s}_{x}.{s}", .{ dir, message_id, rand_id, ext }) catch return null;
        errdefer allocator.free(local_path);

        const file = std_compat.fs.createFileAbsolute(local_path, .{ .read = false }) catch |err| {
            log.warn("failed to create LINE media file {s}: {}", .{ local_path, err });
            allocator.free(local_path);
            return null;
        };
        file.writeAll(media_bytes) catch |err| {
            log.warn("failed to write LINE media file {s}: {}", .{ local_path, err });
            file.close();
            allocator.free(local_path);
            return null;
        };
        file.close();

        return local_path;
    }

    /// Format a downloaded media file into nullclaw's standard attachment marker.
    pub fn formatMediaMarker(
        allocator: std.mem.Allocator,
        message_type: []const u8,
        local_path: []const u8,
        file_name: ?[]const u8,
    ) ![]u8 {
        if (std.mem.eql(u8, message_type, "image")) {
            return std.fmt.allocPrint(allocator, "[IMAGE:{s}]", .{local_path});
        }
        if (std.mem.eql(u8, message_type, "video")) {
            return std.fmt.allocPrint(allocator, "[VIDEO:{s}]", .{local_path});
        }
        if (std.mem.eql(u8, message_type, "audio")) {
            return std.fmt.allocPrint(allocator, "[AUDIO:{s}]", .{local_path});
        }
        if (file_name) |fnm| {
            if (fnm.len > 0) {
                return std.fmt.allocPrint(allocator, "[FILE:{s}] ({s})", .{ local_path, fnm });
            }
        }
        return std.fmt.allocPrint(allocator, "[FILE:{s}]", .{local_path});
    }

    // ── Webhook Event Parsing ──────────────────────────────────────

    /// Parse a LINE webhook body and extract events.
    pub fn parseWebhookEvents(
        allocator: std.mem.Allocator,
        payload: []const u8,
    ) ![]LineEvent {
        var result: std.ArrayListUnmanaged(LineEvent) = .empty;
        errdefer {
            for (result.items) |*e| e.deinit(allocator);
            result.deinit(allocator);
        }

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return result.items;
        defer parsed.deinit();
        const val = parsed.value;

        if (val != .object) return result.items;
        const events_val = val.object.get("events") orelse return result.items;
        if (events_val != .array) return result.items;
        const events = events_val.array.items;

        const destination_val = val.object.get("destination");
        const destination = if (destination_val) |d| (if (d == .string) d.string else null) else null;

        for (events) |event| {
            if (event != .object) continue;

            // Event type
            const type_val = event.object.get("type") orelse continue;
            const event_type = if (type_val == .string) type_val.string else continue;

            // Reply token
            const reply_token_val = event.object.get("replyToken");
            const reply_token = if (reply_token_val) |rt| (if (rt == .string) rt.string else null) else null;

            // Source
            const source_obj = event.object.get("source");
            var user_id: ?[]const u8 = null;
            var group_id: ?[]const u8 = null;
            var room_id: ?[]const u8 = null;
            var source_type: ?[]const u8 = null;
            if (source_obj) |src| {
                if (src == .object) {
                    const uid_val = src.object.get("userId");
                    user_id = if (uid_val) |u| (if (u == .string) u.string else null) else null;
                    const gid_val = src.object.get("groupId");
                    group_id = if (gid_val) |g| (if (g == .string) g.string else null) else null;
                    const rid_val = src.object.get("roomId");
                    room_id = if (rid_val) |r| (if (r == .string) r.string else null) else null;
                    const st_val = src.object.get("type");
                    source_type = if (st_val) |s| (if (s == .string) s.string else null) else null;
                }
            }

            // Timestamp
            const ts_val = event.object.get("timestamp");
            const timestamp: u64 = if (ts_val) |tv| blk: {
                if (tv == .integer) break :blk @intCast(@as(u64, @intCast(@max(tv.integer, 0))) / 1000);
                break :blk root.nowEpochSecs();
            } else root.nowEpochSecs();

            // Message content (for message events)
            var message_type: ?[]const u8 = null;
            var message_text: ?[]const u8 = null;
            var message_id: ?[]const u8 = null;
            var file_name: ?[]const u8 = null;
            var is_mention: bool = false;

            if (std.mem.eql(u8, event_type, "message")) {
                const msg_obj = event.object.get("message") orelse continue;
                if (msg_obj != .object) continue;

                const mt_val = msg_obj.object.get("type");
                message_type = if (mt_val) |mt| (if (mt == .string) mt.string else null) else null;

                const mid_val = msg_obj.object.get("id");
                message_id = if (mid_val) |mid| (if (mid == .string) mid.string else null) else null;

                if (message_type) |mt| {
                    if (std.mem.eql(u8, mt, "text")) {
                        const text_val = msg_obj.object.get("text");
                        message_text = if (text_val) |t| (if (t == .string) t.string else null) else null;
                    } else if (std.mem.eql(u8, mt, "file")) {
                        const fn_val = msg_obj.object.get("fileName");
                        file_name = if (fn_val) |f| (if (f == .string) f.string else null) else null;
                    }
                }

                if (msg_obj.object.get("mention")) |mention_val| {
                    if (mention_val == .object) {
                        if (mention_val.object.get("mentionees")) |mentionees_val| {
                            if (mentionees_val == .array) {
                                for (mentionees_val.array.items) |m| {
                                    if (m != .object) continue;
                                    if (m.object.get("isSelf")) |is_self_val| {
                                        if (is_self_val == .bool and is_self_val.bool) {
                                            is_mention = true;
                                            break;
                                        }
                                    }
                                    if (destination) |dest| {
                                        if (m.object.get("userId")) |u_val| {
                                            if (u_val == .string and std.mem.eql(u8, u_val.string, dest)) {
                                                is_mention = true;
                                                break;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            try result.append(allocator, .{
                .event_type = try allocator.dupe(u8, event_type),
                .reply_token = if (reply_token) |rt| try allocator.dupe(u8, rt) else null,
                .user_id = if (user_id) |uid| try allocator.dupe(u8, uid) else null,
                .group_id = if (group_id) |gid| try allocator.dupe(u8, gid) else null,
                .room_id = if (room_id) |rid| try allocator.dupe(u8, rid) else null,
                .source_type = if (source_type) |st| try allocator.dupe(u8, st) else null,
                .message_type = if (message_type) |mt| try allocator.dupe(u8, mt) else null,
                .message_text = if (message_text) |mt| try allocator.dupe(u8, mt) else null,
                .message_id = if (message_id) |mid| try allocator.dupe(u8, mid) else null,
                .file_name = if (file_name) |fnm| try allocator.dupe(u8, fnm) else null,
                .timestamp = timestamp,
                .is_mention = is_mention,
            });
        }

        return result.toOwnedSlice(allocator);
    }

    /// Check if an event occurs in a group or room.
    pub fn isGroupOrRoom(evt: LineEvent) bool {
        return evt.isGroupOrRoom();
    }

    /// Check whether a webhook event should be processed according to require_mention policy.
    /// Direct messages (source type user / no group or room) always pass.
    /// Group and room messages require explicit mention when require_mention is enabled.
    pub fn shouldProcessEvent(self: *const LineChannel, evt: LineEvent) bool {
        if (!self.config.require_mention) return true;
        if (!evt.isGroupOrRoom()) return true;
        return evt.is_mention;
    }

    /// Parse webhook events and filter by allow_from config and require_mention.
    /// Events from users not in the allowlist or unmentioned group messages (when require_mention is set) are skipped.
    pub fn parseAndFilterEvents(
        self: *LineChannel,
        payload: []const u8,
    ) ![]LineEvent {
        const events = try parseWebhookEvents(self.allocator, payload);

        // Filter in-place: keep only allowed events
        var kept: usize = 0;
        for (events) |*ev| {
            const sender_allowed = if (ev.user_id) |uid|
                root.isAllowedScoped("line channel", self.config.allow_from, uid)
            else
                false;

            if (sender_allowed and self.shouldProcessEvent(ev.*)) {
                events[kept] = ev.*;
                kept += 1;
                continue;
            }
            ev.deinit(self.allocator);
        }

        if (kept == events.len) return events;

        // Shrink the slice
        if (kept == 0) {
            self.allocator.free(events);
            return &.{};
        }

        // Re-own into a right-sized allocation to preserve correct free() length.
        const out = try self.allocator.alloc(LineEvent, kept);
        @memcpy(out, events[0..kept]);
        self.allocator.free(events);
        return out;
    }

    // ── Channel vtable ──────────────────────────────────────────────

    fn vtableStart(ptr: *anyopaque) anyerror!void {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        self.running = true;
        // LINE uses webhooks (push-based); no persistent connection needed.
    }

    fn vtableStop(ptr: *anyopaque) void {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        self.running = false;
    }

    fn vtableSend(ptr: *anyopaque, target: []const u8, message: []const u8, _: []const []const u8) anyerror!void {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        try self.sendMessage(target, message);
    }

    fn vtableName(ptr: *anyopaque) []const u8 {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        return self.channelName();
    }

    fn vtableHealthCheck(ptr: *anyopaque) bool {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        return self.healthCheck();
    }

    fn vtableStartTyping(ptr: *anyopaque, recipient: []const u8) anyerror!void {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        try self.startTyping(recipient);
    }

    fn vtableStopTyping(ptr: *anyopaque, recipient: []const u8) anyerror!void {
        const self: *LineChannel = @ptrCast(@alignCast(ptr));
        try self.stopTyping(recipient);
    }

    pub const vtable = root.Channel.VTable{
        .start = &vtableStart,
        .stop = &vtableStop,
        .send = &vtableSend,
        .name = &vtableName,
        .healthCheck = &vtableHealthCheck,
        .startTyping = &vtableStartTyping,
        .stopTyping = &vtableStopTyping,
    };

    pub fn channel(self: *LineChannel) root.Channel {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
};

// ════════════════════════════════════════════════════════════════════════════
// Parsed Event
// ════════════════════════════════════════════════════════════════════════════

pub const LineEvent = struct {
    event_type: []const u8,
    reply_token: ?[]const u8 = null,
    user_id: ?[]const u8 = null,
    group_id: ?[]const u8 = null,
    room_id: ?[]const u8 = null,
    source_type: ?[]const u8 = null,
    message_type: ?[]const u8 = null,
    message_text: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
    file_name: ?[]const u8 = null,
    timestamp: u64 = 0,
    is_mention: bool = false,

    pub fn isMediaMessage(self: LineEvent) bool {
        const mt = self.message_type orelse return false;
        return std.mem.eql(u8, mt, "image") or
            std.mem.eql(u8, mt, "video") or
            std.mem.eql(u8, mt, "audio") or
            std.mem.eql(u8, mt, "file");
    }

    pub fn isGroupOrRoom(self: LineEvent) bool {
        if (self.group_id != null or self.room_id != null) return true;
        if (self.source_type) |st| {
            if (std.mem.eql(u8, st, "group") or std.mem.eql(u8, st, "room")) return true;
        }
        return false;
    }

    pub fn deinit(self: *LineEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.event_type);
        if (self.reply_token) |rt| allocator.free(rt);
        if (self.user_id) |uid| allocator.free(uid);
        if (self.group_id) |gid| allocator.free(gid);
        if (self.room_id) |rid| allocator.free(rid);
        if (self.source_type) |st| allocator.free(st);
        if (self.message_type) |mt| allocator.free(mt);
        if (self.message_text) |mt| allocator.free(mt);
        if (self.message_id) |mid| allocator.free(mid);
        if (self.file_name) |fnm| allocator.free(fnm);
    }
};

// ════════════════════════════════════════════════════════════════════════════
// Signature Verification
// ════════════════════════════════════════════════════════════════════════════

/// Verify a LINE webhook signature.
///
/// LINE signs webhook bodies with HMAC-SHA256(channel_secret, body),
/// then base64-encodes the result. The X-Line-Signature header contains
/// this base64-encoded HMAC.
pub fn verifyLineSignature(body: []const u8, signature: []const u8, channel_secret: []const u8) bool {
    if (channel_secret.len == 0) return false;
    if (signature.len == 0) return false;

    // Compute HMAC-SHA256
    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, channel_secret);

    // Base64-encode the MAC
    const Encoder = std.base64.standard.Encoder;
    var encoded_buf: [44]u8 = undefined; // 32 bytes -> 44 base64 chars
    const encoded = Encoder.encode(&encoded_buf, &mac);

    // Compare with provided signature
    if (encoded.len != signature.len) return false;

    // Constant-time comparison
    var diff: u8 = 0;
    for (encoded, signature) |a, b| {
        diff |= a ^ b;
    }
    return diff == 0;
}

// ════════════════════════════════════════════════════════════════════════════
// Tests
// ════════════════════════════════════════════════════════════════════════════

test "line channel name" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "tok",
        .channel_secret = "secret",
    });
    try std.testing.expectEqualStrings("line", ch.channelName());
}

test "line config defaults" {
    const config = config_types.LineConfig{
        .access_token = "tok",
        .channel_secret = "sec",
    };
    try std.testing.expectEqual(@as(u16, 3000), config.port);
    try std.testing.expect(!config.require_mention);
}

test "line config custom require_mention" {
    const config = config_types.LineConfig{
        .access_token = "tok",
        .channel_secret = "sec",
        .require_mention = true,
    };
    try std.testing.expect(config.require_mention);
}

test "line config custom port" {
    const config = config_types.LineConfig{
        .access_token = "tok",
        .channel_secret = "sec",
        .port = 8080,
    };
    try std.testing.expectEqual(@as(u16, 8080), config.port);
}

test "line health check returns true when running" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "tok",
        .channel_secret = "secret",
    });
    ch.running = true;
    try std.testing.expect(ch.healthCheck());
}

test "line health check returns true with valid token" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "tok",
        .channel_secret = "secret",
    });
    try std.testing.expect(ch.healthCheck());
}

test "line health check returns false with no token and not running" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "",
        .channel_secret = "",
    });
    try std.testing.expect(!ch.healthCheck());
}

test "line max message len constant" {
    try std.testing.expectEqual(@as(usize, 5000), LineChannel.MAX_MESSAGE_LEN);
}

test "line buildReplyRequestBody includes non-empty body" {
    const alloc = std.testing.allocator;
    // Regression: Writer.Allocating must be finalized before the LINE POST body is read.
    const body = try buildReplyRequestBody(alloc, "reply-token", "hello line");
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"replyToken\":\"reply-token\",\"messages\":[{\"type\":\"text\",\"text\":\"hello line\"}]}", body);
}

test "line buildPushRequestBody includes non-empty body" {
    const alloc = std.testing.allocator;
    const body = try buildPushRequestBody(alloc, "U123", "hello push");
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"to\":\"U123\",\"messages\":[{\"type\":\"text\",\"text\":\"hello push\"}]}", body);
}

test "line buildLoadingRequestBody formats correctly" {
    const alloc = std.testing.allocator;

    // With explicit loadingSeconds
    const body1 = try buildLoadingRequestBody(alloc, "U4af4980629", 30);
    defer alloc.free(body1);
    try std.testing.expectEqualStrings("{\"chatId\":\"U4af4980629\",\"loadingSeconds\":30}", body1);

    // Without loadingSeconds (omitted)
    const body2 = try buildLoadingRequestBody(alloc, "U4af4980629", null);
    defer alloc.free(body2);
    try std.testing.expectEqualStrings("{\"chatId\":\"U4af4980629\"}", body2);

    // Clamping lower bound (5..60)
    const body3 = try buildLoadingRequestBody(alloc, "U4af4980629", 1);
    defer alloc.free(body3);
    try std.testing.expectEqualStrings("{\"chatId\":\"U4af4980629\",\"loadingSeconds\":5}", body3);

    // Clamping upper bound (5..60)
    const body4 = try buildLoadingRequestBody(alloc, "U4af4980629", 99);
    defer alloc.free(body4);
    try std.testing.expectEqualStrings("{\"chatId\":\"U4af4980629\",\"loadingSeconds\":60}", body4);
}

test "line api urls" {
    try std.testing.expectEqualStrings("https://api.line.me/v2/bot/message/reply", LineChannel.REPLY_URL);
    try std.testing.expectEqualStrings("https://api.line.me/v2/bot/message/push", LineChannel.PUSH_URL);
    try std.testing.expectEqualStrings("https://api.line.me/v2/bot/chat/loading/start", LineChannel.LOADING_URL);
}

// ── Signature Verification Tests ────────────────────────────────

test "line verifySignature with known values" {
    const body = "test body content";
    const secret = "my_channel_secret";

    // Compute expected signature
    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, secret);

    var encoded_buf: [44]u8 = undefined;
    const expected_sig = std.base64.standard.Encoder.encode(&encoded_buf, &mac);

    try std.testing.expect(verifyLineSignature(body, expected_sig, secret));
}

test "line verifySignature rejects wrong signature" {
    try std.testing.expect(!verifyLineSignature("body", "wrong_signature_base64", "secret"));
}

test "line verifySignature rejects empty secret" {
    try std.testing.expect(!verifyLineSignature("body", "sig", ""));
}

test "line verifySignature rejects empty signature" {
    try std.testing.expect(!verifyLineSignature("body", "", "secret"));
}

test "line verifySignature rejects wrong secret" {
    const body = "test body";
    const correct_secret = "correct_secret";
    const wrong_secret = "wrong_secret";

    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, correct_secret);

    var encoded_buf: [44]u8 = undefined;
    const sig = std.base64.standard.Encoder.encode(&encoded_buf, &mac);

    try std.testing.expect(!verifyLineSignature(body, sig, wrong_secret));
}

test "line verifySignature empty body with valid signature" {
    const body = "";
    const secret = "empty_body_secret";

    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, secret);

    var encoded_buf: [44]u8 = undefined;
    const sig = std.base64.standard.Encoder.encode(&encoded_buf, &mac);

    try std.testing.expect(verifyLineSignature(body, sig, secret));
}

test "line verifySignature constant time comparison works" {
    const body = "timing test";
    const secret = "timing_secret";

    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, secret);

    var encoded_buf: [44]u8 = undefined;
    const sig = std.base64.standard.Encoder.encode(&encoded_buf, &mac);

    // Valid signature passes
    try std.testing.expect(verifyLineSignature(body, sig, secret));

    // Altered last char fails
    var altered: [44]u8 = undefined;
    @memcpy(altered[0..sig.len], sig);
    altered[sig.len - 1] ^= 0x01;
    try std.testing.expect(!verifyLineSignature(body, altered[0..sig.len], secret));
}

// ── Event Parsing Tests ─────────────────────────────────────────

test "line parse text message event" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"abc123","source":{"type":"user","userId":"U1234567890abcdef1234567890abcde"},"timestamp":1699999999000,"message":{"id":"msg001","type":"text","text":"Hello LINE!"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("message", events[0].event_type);
    try std.testing.expectEqualStrings("abc123", events[0].reply_token.?);
    try std.testing.expectEqualStrings("U1234567890abcdef1234567890abcde", events[0].user_id.?);
    try std.testing.expectEqualStrings("user", events[0].source_type.?);
    try std.testing.expectEqualStrings("text", events[0].message_type.?);
    try std.testing.expectEqualStrings("Hello LINE!", events[0].message_text.?);
    try std.testing.expectEqualStrings("msg001", events[0].message_id.?);
    try std.testing.expectEqual(@as(u64, 1699999999), events[0].timestamp);
}

test "line parse image message event" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok123","source":{"type":"user","userId":"Uabc"},"timestamp":1700000000000,"message":{"id":"img001","type":"image"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("message", events[0].event_type);
    try std.testing.expectEqualStrings("image", events[0].message_type.?);
    // Image messages have no text
    try std.testing.expect(events[0].message_text == null);
}

test "line parse audio message event" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok456","source":{"type":"user","userId":"Udef"},"timestamp":1700000000000,"message":{"id":"aud001","type":"audio"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("audio", events[0].message_type.?);
    try std.testing.expect(events[0].message_text == null);
}

test "line parse follow event" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"follow","replyToken":"follow_tok","source":{"type":"user","userId":"Unewuser"},"timestamp":1700000000000}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("follow", events[0].event_type);
    try std.testing.expectEqualStrings("Unewuser", events[0].user_id.?);
    try std.testing.expect(events[0].message_type == null);
    try std.testing.expect(events[0].message_text == null);
}

test "line parse unfollow event" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"unfollow","source":{"type":"user","userId":"Uleft"},"timestamp":1700000000000}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("unfollow", events[0].event_type);
    try std.testing.expect(events[0].reply_token == null);
}

test "line parse empty events array" {
    const allocator = std.testing.allocator;
    const events = try LineChannel.parseWebhookEvents(allocator, "{\"events\":[]}");
    defer allocator.free(events);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "line parse missing events field" {
    const allocator = std.testing.allocator;
    const events = try LineChannel.parseWebhookEvents(allocator, "{\"destination\":\"U123\"}");
    defer allocator.free(events);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "line parse invalid json" {
    const allocator = std.testing.allocator;
    const events = try LineChannel.parseWebhookEvents(allocator, "not json at all");
    defer allocator.free(events);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "line parse empty payload" {
    const allocator = std.testing.allocator;
    const events = try LineChannel.parseWebhookEvents(allocator, "{}");
    defer allocator.free(events);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "line parse multiple events" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"user","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"First"}},{"type":"message","replyToken":"tok2","source":{"type":"user","userId":"U2"},"timestamp":1700000001000,"message":{"id":"m2","type":"text","text":"Second"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqualStrings("First", events[0].message_text.?);
    try std.testing.expectEqualStrings("Second", events[1].message_text.?);
    try std.testing.expectEqualStrings("U1", events[0].user_id.?);
    try std.testing.expectEqualStrings("U2", events[1].user_id.?);
}

test "line parse group source" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"grp_tok","source":{"type":"group","groupId":"G123","userId":"Uuser1"},"timestamp":1700000000000,"message":{"id":"gm1","type":"text","text":"Group msg"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("group", events[0].source_type.?);
    try std.testing.expectEqualStrings("G123", events[0].group_id.?);
    try std.testing.expect(events[0].room_id == null);
    try std.testing.expectEqualStrings("Group msg", events[0].message_text.?);
}

test "line parse room source" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"room_tok","source":{"type":"room","roomId":"R987","userId":"Uroom_user"},"timestamp":1700000000000,"message":{"id":"rm1","type":"text","text":"Room msg"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("room", events[0].source_type.?);
    try std.testing.expectEqualStrings("R987", events[0].room_id.?);
    try std.testing.expect(events[0].group_id == null);
}

test "line parse message without source userId" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","source":{"type":"user"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"No userId"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].user_id == null);
    try std.testing.expectEqualStrings("No userId", events[0].message_text.?);
}

test "line parse event without source" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"No source"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].user_id == null);
    try std.testing.expect(events[0].source_type == null);
}

test "line parse sticker message (non-text)" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"stk_tok","source":{"type":"user","userId":"Ustk"},"timestamp":1700000000000,"message":{"id":"stk1","type":"sticker","stickerId":"11538","packageId":"6632"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("sticker", events[0].message_type.?);
    try std.testing.expect(events[0].message_text == null);
}

test "line parse mixed text and non-text events" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"t1","source":{"type":"user","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}},{"type":"message","replyToken":"t2","source":{"type":"user","userId":"U2"},"timestamp":1700000001000,"message":{"id":"m2","type":"image"}},{"type":"follow","replyToken":"t3","source":{"type":"user","userId":"U3"},"timestamp":1700000002000}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 3), events.len);

    // Text message
    try std.testing.expectEqualStrings("message", events[0].event_type);
    try std.testing.expectEqualStrings("text", events[0].message_type.?);
    try std.testing.expectEqualStrings("Hello", events[0].message_text.?);

    // Image message
    try std.testing.expectEqualStrings("message", events[1].event_type);
    try std.testing.expectEqualStrings("image", events[1].message_type.?);
    try std.testing.expect(events[1].message_text == null);

    // Follow event
    try std.testing.expectEqualStrings("follow", events[2].event_type);
    try std.testing.expect(events[2].message_type == null);
}

test "line vtable compiles" {
    // Verify all vtable function pointers are non-null
    try std.testing.expect(@intFromPtr(LineChannel.vtable.start) != 0);
    try std.testing.expect(@intFromPtr(LineChannel.vtable.stop) != 0);
    try std.testing.expect(@intFromPtr(LineChannel.vtable.send) != 0);
    try std.testing.expect(@intFromPtr(LineChannel.vtable.name) != 0);
    try std.testing.expect(@intFromPtr(LineChannel.vtable.healthCheck) != 0);
    try std.testing.expect(@intFromPtr(LineChannel.vtable.startTyping) != 0);
    try std.testing.expect(@intFromPtr(LineChannel.vtable.stopTyping) != 0);
}

test "line sendLoadingIndicator behavior and safety" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "valid_token",
        .channel_secret = "secret",
    });

    // 1-on-1 user chat ID succeeds (in test mode bypass)
    try ch.sendLoadingIndicator("U1234567890abcdef1234567890abcdef", 30);

    // Simulated API failure
    try std.testing.expectError(error.LineApiError, ch.sendLoadingIndicator("U_fail_loading", 30));

    // Group chat ID (starts with 'C' or 'G') is ignored (no-op, not supported by LINE)
    try ch.sendLoadingIndicator("C1234567890abcdef1234567890abcdef", 30);
    try ch.sendLoadingIndicator("G1234567890abcdef1234567890abcdef", 30);

    // Room chat ID (starts with 'R') is ignored
    try ch.sendLoadingIndicator("R1234567890abcdef1234567890abcdef", 30);

    // Empty or non-user chat ID is ignored
    try ch.sendLoadingIndicator("", 30);
    try ch.sendLoadingIndicator("invalid_id", 30);

    // Empty token returns early without error
    var ch_empty_token = LineChannel.init(std.testing.allocator, .{
        .access_token = "",
        .channel_secret = "secret",
    });
    try ch_empty_token.sendLoadingIndicator("U1234567890abcdef1234567890abcdef", 30);
}

test "line startTyping and stopTyping via channel interface" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "valid_token",
        .channel_secret = "secret",
    });
    const iface = ch.channel();

    // Calling startTyping and stopTyping on direct chat is safe
    try iface.startTyping("U1234567890abcdef1234567890abcdef");
    try iface.stopTyping("U1234567890abcdef1234567890abcdef");

    // Calling on group or room is safe no-op
    try iface.startTyping("C1234567890abcdef1234567890abcdef");
    try iface.stopTyping("C1234567890abcdef1234567890abcdef");

    // Error in startTyping is caught and logged gracefully (does not fail caller)
    try iface.startTyping("U_fail_loading");
}

test "line channel interface" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "test_token",
        .channel_secret = "test_secret",
    });
    const iface = ch.channel();
    try std.testing.expectEqualStrings("line", iface.name());
}

test "line channel start and stop" {
    var ch = LineChannel.init(std.testing.allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
    });
    const iface = ch.channel();
    try iface.start();
    try std.testing.expect(ch.running);
    iface.stop();
    try std.testing.expect(!ch.running);
}

test "line event deinit frees all fields" {
    const allocator = std.testing.allocator;
    var event = LineEvent{
        .event_type = try allocator.dupe(u8, "message"),
        .reply_token = try allocator.dupe(u8, "tok123"),
        .user_id = try allocator.dupe(u8, "Uabc"),
        .source_type = try allocator.dupe(u8, "user"),
        .message_type = try allocator.dupe(u8, "text"),
        .message_text = try allocator.dupe(u8, "hello"),
        .message_id = try allocator.dupe(u8, "mid"),
        .timestamp = 12345,
    };
    event.deinit(allocator);
}

test "line event deinit with null fields" {
    const allocator = std.testing.allocator;
    var event = LineEvent{
        .event_type = try allocator.dupe(u8, "follow"),
        .timestamp = 0,
    };
    event.deinit(allocator);
}

test "line parse unicode text message" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","source":{"type":"user","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello world"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("Hello world", events[0].message_text.?);
}

test "line parse postback event" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"postback","replyToken":"pb_tok","source":{"type":"user","userId":"Upb"},"timestamp":1700000000000}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("postback", events[0].event_type);
    try std.testing.expect(events[0].message_type == null);
}

test "line parseAndFilterEvents blocks unlisted user" {
    const allocator = std.testing.allocator;
    var ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .allow_from = &.{"Uallowed"},
    });

    const payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"user","userId":"Ublocked"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}}]}
    ;

    const events = try ch.parseAndFilterEvents(payload);
    defer allocator.free(events);

    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "line parseAndFilterEvents permits listed user" {
    const allocator = std.testing.allocator;
    var ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .allow_from = &.{"U1234"},
    });

    const payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"user","userId":"U1234"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}}]}
    ;

    const events = try ch.parseAndFilterEvents(payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("Hello", events[0].message_text.?);
}

test "line parseAndFilterEvents mixed allowlist keeps only allowed events" {
    const allocator = std.testing.allocator;
    var ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .allow_from = &.{"Uallow"},
    });

    const payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"user","userId":"Uallow"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"A"}},{"type":"message","replyToken":"tok2","source":{"type":"user","userId":"Ublock"},"timestamp":1700000000000,"message":{"id":"m2","type":"text","text":"B"}}]}
    ;

    const events = try ch.parseAndFilterEvents(payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("A", events[0].message_text.?);
}

test "line parseAndFilterEvents empty allow_from denies all" {
    const allocator = std.testing.allocator;
    var ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
    });

    const payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"user","userId":"Uany"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}}]}
    ;

    const events = try ch.parseAndFilterEvents(payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "line parseAndFilterEvents wildcard allow_from passes all" {
    const allocator = std.testing.allocator;
    var ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .allow_from = &.{"*"},
    });

    const payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"user","userId":"Uany"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}}]}
    ;

    const events = try ch.parseAndFilterEvents(payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
}

test "LineChannel create + healthCheck + stop leaks zero bytes" {
    // LineChannel holds no heap allocations at init-time.  No deinit needed.
    var ch_struct = LineChannel.initFromConfig(std.testing.allocator, .{
        .access_token = "test-access-token",
        .channel_secret = "test-channel-secret",
    });

    const ch = ch_struct.channel();
    _ = ch.healthCheck();
    ch.stop();
}

test "verifyLineSignature rejects tampered body" {
    // Compute a valid sig for the original body, then verify that presenting
    // the same sig with a different body is rejected.  Guards against future
    // regressions where the HMAC input is silently short-circuited.
    const secret = "channel-secret-abc";
    const original_body = "webhook-body-content";
    const tampered_body = "webhook-body-content_tampered";

    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, original_body, secret);

    var encoded_buf: [44]u8 = undefined;
    const valid_sig = std.base64.standard.Encoder.encode(&encoded_buf, &mac);

    // Correct body + correct sig: must accept.
    try std.testing.expect(verifyLineSignature(original_body, valid_sig, secret));
    // Tampered body + original sig: must reject.
    try std.testing.expect(!verifyLineSignature(tampered_body, valid_sig, secret));
}

test "line parseWebhookEvents does not cache reply tokens" {
    resetReplyTokenCacheForTest();
    defer resetReplyTokenCacheForTest();

    const allocator = std.testing.allocator;
    const target = "U" ++ ("9" ** 32);
    const payload =
        \\{"events":[{"type":"message","replyToken":"parse_only_token","source":{"type":"user","userId":"
    ++ target ++
        \\"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    var token_buf: [MAX_REPLY_TOKEN_LEN]u8 = undefined;
    // Regression: parsing should stay side-effect-free; the gateway caches only
    // after signature and sender allowlist checks have passed.
    try std.testing.expect(takeReplyToken(target, &token_buf) == null);
}

test "line reply token cache take consumes token" {
    resetReplyTokenCacheForTest();
    defer resetReplyTokenCacheForTest();

    const target = "U" ++ ("8" ** 32);
    cacheReplyToken(target, "one_time_token");

    var token_buf: [MAX_REPLY_TOKEN_LEN]u8 = undefined;
    const token = takeReplyToken(target, &token_buf) orelse return error.TestExpectedEqual;
    // Regression: LINE replyTokens are one-use, so cached tokens must not be reused.
    try std.testing.expectEqualStrings("one_time_token", token);
    try std.testing.expect(takeReplyToken(target, &token_buf) == null);
}

test "LineChannel sendMessage routing and fallback" {
    resetReplyTokenCacheForTest();
    defer resetReplyTokenCacheForTest();

    const allocator = std.testing.allocator;

    var ch = LineChannel.init(allocator, .{
        .access_token = "test-token",
        .channel_secret = "test-secret",
    });

    // 1. Target is a source ID (len == 33, starts with U/C/R) and not cached -> pushMessage directly.
    try std.testing.expectError(error.LineApiError, ch.sendMessage("U1234567890123456789012_fail_push", "hello"));
    try ch.sendMessage("U123456789012345678901234567_norm", "hello");

    // 2. Target is a reply token (len != 33) -> replyMessage directly.
    try std.testing.expectError(error.LineApiError, ch.sendMessage("fail_reply_longer_token_value_here", "hello"));
    try ch.sendMessage("normal_reply_token_longer_value_here", "hello");

    // 3. Test caching: cache a webhook reply token, then call sendMessage on that sourceId.
    const payload =
        \\{"events":[{"type":"message","replyToken":"cached_token_abc","source":{"type":"user","userId":"U1234567890123456789012345_cached"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"Hello"}}]}
    ;
    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }
    cacheReplyToken(events[0].user_id.?, events[0].reply_token.?);

    // Now sendMessage should use the cached token, which routes to replyMessage and succeeds.
    try ch.sendMessage("U1234567890123456789012345_cached", "hello");

    // 4. Test fallback with cached token: cache a token that fails in replyMessage.
    cacheReplyToken("U12345678901234567890123_fallback", "fail_reply");
    // Since replyMessage fails, it should fallback to pushMessage which succeeds.
    try ch.sendMessage("U12345678901234567890123_fallback", "hello");

    // 5. Both fail with cached token.
    cacheReplyToken("U1234567890123456789012_fail_push", "fail_reply");
    try std.testing.expectError(error.LineApiError, ch.sendMessage("U1234567890123456789012_fail_push", "hello"));
}

test "line parse text message with isSelf mention" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","source":{"type":"group","groupId":"G123","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"@bot hello","mention":{"mentionees":[{"index":0,"length":4,"type":"user","userId":"Ubot","isSelf":true}]}}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].is_mention);
}

test "line parse text message with non-bot mention" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","source":{"type":"group","groupId":"G123","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"@alice hello","mention":{"mentionees":[{"index":0,"length":6,"type":"user","userId":"Ualice","isSelf":false}]}}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(!events[0].is_mention);
}

test "line parse text message with multiple mentions including isSelf" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","source":{"type":"group","groupId":"G123","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"@alice @bot hi","mention":{"mentionees":[{"index":0,"length":6,"type":"user","userId":"Ualice","isSelf":false},{"index":7,"length":4,"type":"user","userId":"Ubot","isSelf":true}]}}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].is_mention);
}

test "line parse text message with mention matching destination" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"destination":"Ubot","events":[{"type":"message","replyToken":"tok","source":{"type":"group","groupId":"G123","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"@bot hi","mention":{"mentionees":[{"index":0,"length":4,"type":"user","userId":"Ubot"}]}}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].is_mention);
}

test "line shouldProcessEvent in direct message ignores require_mention" {
    const allocator = std.testing.allocator;
    const ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .require_mention = true,
    });

    const evt = LineEvent{
        .event_type = "message",
        .source_type = "user",
        .user_id = "U123",
        .is_mention = false,
    };
    try std.testing.expect(ch.shouldProcessEvent(evt));
}

test "line shouldProcessEvent in group blocks unmentioned message when require_mention is true" {
    const allocator = std.testing.allocator;
    const ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .require_mention = true,
    });

    const evt = LineEvent{
        .event_type = "message",
        .source_type = "group",
        .group_id = "G123",
        .user_id = "U123",
        .is_mention = false,
    };
    try std.testing.expect(!ch.shouldProcessEvent(evt));
}

test "line shouldProcessEvent in group allows mentioned message when require_mention is true" {
    const allocator = std.testing.allocator;
    const ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .require_mention = true,
    });

    const evt = LineEvent{
        .event_type = "message",
        .source_type = "group",
        .group_id = "G123",
        .user_id = "U123",
        .is_mention = true,
    };
    try std.testing.expect(ch.shouldProcessEvent(evt));
}

test "line shouldProcessEvent in room blocks unmentioned message when require_mention is true" {
    const allocator = std.testing.allocator;
    const ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .require_mention = true,
    });

    const evt = LineEvent{
        .event_type = "message",
        .source_type = "room",
        .room_id = "R123",
        .user_id = "U123",
        .is_mention = false,
    };
    try std.testing.expect(!ch.shouldProcessEvent(evt));
}

test "line shouldProcessEvent in group allows message when require_mention is false" {
    const allocator = std.testing.allocator;
    const ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .require_mention = false,
    });

    const evt = LineEvent{
        .event_type = "message",
        .source_type = "group",
        .group_id = "G123",
        .user_id = "U123",
        .is_mention = false,
    };
    try std.testing.expect(ch.shouldProcessEvent(evt));
}

test "line parseAndFilterEvents respects require_mention for group messages" {
    const allocator = std.testing.allocator;
    var ch = LineChannel.init(allocator, .{
        .access_token = "tok",
        .channel_secret = "sec",
        .allow_from = &.{"*"},
        .require_mention = true,
    });

    // 1. Unmentioned group message -> dropped
    const unmentioned_payload =
        \\{"events":[{"type":"message","replyToken":"tok1","source":{"type":"group","groupId":"G1","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m1","type":"text","text":"hello all"}}]}
    ;
    const events1 = try ch.parseAndFilterEvents(unmentioned_payload);
    defer allocator.free(events1);
    try std.testing.expectEqual(@as(usize, 0), events1.len);

    // 2. Mentioned group message -> kept
    const mentioned_payload =
        \\{"events":[{"type":"message","replyToken":"tok2","source":{"type":"group","groupId":"G1","userId":"U1"},"timestamp":1700000000000,"message":{"id":"m2","type":"text","text":"@bot hi","mention":{"mentionees":[{"index":0,"length":4,"type":"user","userId":"Ubot","isSelf":true}]}}}]}
    ;
    const events2 = try ch.parseAndFilterEvents(mentioned_payload);
    defer {
        for (events2) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events2);
    }
    try std.testing.expectEqual(@as(usize, 1), events2.len);
    try std.testing.expectEqualStrings("@bot hi", events2[0].message_text.?);
}

test "line parse file message extracts file_name" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"events":[{"type":"message","replyToken":"tok","source":{"type":"group","groupId":"G123","userId":"U1"},"timestamp":1700000000000,"message":{"id":"file_001","type":"file","fileName":"report.pdf","fileSize":1024}}]}
    ;

    const events = try LineChannel.parseWebhookEvents(allocator, payload);
    defer {
        for (events) |*e| {
            var ev = e.*;
            ev.deinit(allocator);
        }
        allocator.free(events);
    }

    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].isMediaMessage());
    try std.testing.expectEqualStrings("file", events[0].message_type.?);
    try std.testing.expectEqualStrings("file_001", events[0].message_id.?);
    try std.testing.expectEqualStrings("report.pdf", events[0].file_name.?);
}

test "line contentUrl and formatMediaMarker" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    const url = try LineChannel.contentUrl(&buf, "325708");
    try std.testing.expectEqualStrings("https://api-data.line.me/v2/bot/message/325708/content", url);
    try std.testing.expectError(error.InvalidMessageId, LineChannel.contentUrl(&buf, "../etc/passwd"));

    const m_img = try LineChannel.formatMediaMarker(allocator, "image", "/tmp/a.jpg", null);
    defer allocator.free(m_img);
    try std.testing.expectEqualStrings("[IMAGE:/tmp/a.jpg]", m_img);

    const m_vid = try LineChannel.formatMediaMarker(allocator, "video", "/tmp/a.mp4", null);
    defer allocator.free(m_vid);
    try std.testing.expectEqualStrings("[VIDEO:/tmp/a.mp4]", m_vid);

    const m_aud = try LineChannel.formatMediaMarker(allocator, "audio", "/tmp/a.m4a", null);
    defer allocator.free(m_aud);
    try std.testing.expectEqualStrings("[AUDIO:/tmp/a.m4a]", m_aud);

    const m_file = try LineChannel.formatMediaMarker(allocator, "file", "/tmp/a.pdf", "spec.pdf");
    defer allocator.free(m_file);
    try std.testing.expectEqualStrings("[FILE:/tmp/a.pdf] (spec.pdf)", m_file);
}

test "line recent media cache records, auto-attaches within TTL, and expires" {
    resetMediaCacheForTest();
    defer resetMediaCacheForTest();

    const alloc = std.testing.allocator;
    const base_ms: i64 = 1_700_000_000_000;

    recordRecentMediaAt("G1", "U1", "img_1", "image", null, base_ms);
    recordRecentMediaAt("G1", "U2", "vid_2", "video", null, base_ms + 1_000);
    recordRecentMediaAt("G1", "U1", "file_3", "file", "notes.txt", base_ms + 2_000);

    // List returns newest-first for G1
    const listed = try listRecentMediaAt(alloc, "G1", 10, base_ms + 5_000);
    defer {
        for (listed) |*item| {
            var mut = item.*;
            mut.deinit(alloc);
        }
        alloc.free(listed);
    }
    try std.testing.expectEqual(@as(usize, 3), listed.len);
    try std.testing.expectEqualStrings("file_3", listed[0].message_id);
    try std.testing.expectEqualStrings("vid_2", listed[1].message_id);
    try std.testing.expectEqualStrings("img_1", listed[2].message_id);

    // takeUnconsumedRecentMediaAt within 5 min returns U1's items in chronological order
    const taken = try takeUnconsumedRecentMediaAt(alloc, "G1", "U1", MEDIA_AUTO_ATTACH_TTL_MS, base_ms + 60_000);
    defer {
        for (taken) |*item| {
            var mut = item.*;
            mut.deinit(alloc);
        }
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 2), taken.len);
    try std.testing.expectEqualStrings("img_1", taken[0].message_id);
    try std.testing.expectEqualStrings("file_3", taken[1].message_id);

    // Second call returns empty because U1's items are marked consumed
    const taken_again = try takeUnconsumedRecentMediaAt(alloc, "G1", "U1", MEDIA_AUTO_ATTACH_TTL_MS, base_ms + 61_000);
    defer alloc.free(taken_again);
    try std.testing.expectEqual(@as(usize, 0), taken_again.len);

    // U2's item past 5 min TTL is NOT auto-attached, yet still available via findRecentMediaAt within 30 min
    const taken_u2_expired = try takeUnconsumedRecentMediaAt(alloc, "G1", "U2", MEDIA_AUTO_ATTACH_TTL_MS, base_ms + MEDIA_AUTO_ATTACH_TTL_MS + 10_000);
    defer alloc.free(taken_u2_expired);
    try std.testing.expectEqual(@as(usize, 0), taken_u2_expired.len);

    var found_u2 = (try findRecentMediaAt(alloc, "G1", null, "U2", base_ms + MEDIA_AUTO_ATTACH_TTL_MS + 10_000)).?;
    defer found_u2.deinit(alloc);
    try std.testing.expectEqualStrings("vid_2", found_u2.message_id);

    // Past 30 min history TTL, entries are pruned
    const after_history = try listRecentMediaAt(alloc, "G1", 10, base_ms + MEDIA_HISTORY_TTL_MS + 10_000);
    defer alloc.free(after_history);
    try std.testing.expectEqual(@as(usize, 0), after_history.len);
}

test "line downloadMessageContent test mode guards" {
    const alloc = std.testing.allocator;

    // Empty token -> null
    try std.testing.expect(LineChannel.downloadMessageContent(alloc, "", "m1", "image", null, null) == null);
    // Unsafe message_id -> null
    try std.testing.expect(LineChannel.downloadMessageContent(alloc, "tok", "../bad", "image", null, null) == null);
    // Simulated download failure -> null
    try std.testing.expect(LineChannel.downloadMessageContent(alloc, "tok", "fail_download_1", "image", null, null) == null);
    // Valid image -> deterministic test path
    const p = LineChannel.downloadMessageContent(alloc, "tok", "img99", "image", null, "/tmp/line_ws").?;
    defer alloc.free(p);
    try std.testing.expectEqualStrings("/tmp/line_ws/line_test_img99.jpg", p);
}
