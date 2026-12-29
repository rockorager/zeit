const std = @import("std");
const builtin = @import("builtin");
const location = @import("location.zig");
pub const timezone = @import("timezone.zig");

const assert = std.debug.assert;

pub const TimeZone = timezone.TimeZone;
pub const Location = location.Location;

pub const Days = i32;
pub const Nanoseconds = i128;
pub const Milliseconds = i128;
pub const Seconds = i64;

pub const EnvConfig = struct {
    tz: ?[]const u8 = null,
    tzdir: ?[]const u8 = null,
};

const ns_per_us = std.time.ns_per_us;
const ns_per_ms = std.time.ns_per_ms;
const ns_per_s = std.time.ns_per_s;
const ns_per_min = std.time.ns_per_min;
const ns_per_hour = std.time.ns_per_hour;
const ns_per_day = std.time.ns_per_day;
const s_per_min = std.time.s_per_min;
const s_per_hour = std.time.s_per_hour;
const s_per_day = std.time.s_per_day;
const days_per_era = 365 * 400 + 97;

pub const utc: TimeZone = .{ .fixed = .{
    .name = "UTC",
    .offset = 0,
    .is_dst = false,
} };

pub fn local(alloc: std.mem.Allocator, io: std.Io, env: EnvConfig) !TimeZone {
    switch (builtin.os.tag) {
        .windows => {
            const win = try timezone.Windows.local(alloc);
            return .{ .windows = win };
        },
        else => {
            if (env.tz) |tz| {
                // Following glibc convention, which uses UTC if the TZ envvar
                // is set, but the value is empty string.
                if (tz.len == 0) return utc; // 'utc' being .fixed, utc.deinit() is a no-op
                return localFromEnv(alloc, io, tz, env);
            }

            const f = try std.Io.Dir.cwd().openFile(io, "/etc/localtime", .{});
            defer f.close(io);
            var io_buffer: [2048]u8 = undefined;
            var reader = f.reader(io, &io_buffer);
            return .{ .tzinfo = try timezone.TZInfo.parse(alloc, &reader.interface) };
        },
    }
}

// Returns the local time zone from the given TZ environment variable
// TZ can be one of three things:
// 1. A POSIX TZ string (TZ=CST6CDT,M3.2.0,M11.1.0)
// 2. An absolute path, prefixed with ':' (TZ=:/etc/localtime)
// 3. A relative path, prefixed with ':'
fn localFromEnv(
    alloc: std.mem.Allocator,
    io: std.Io,
    tz: []const u8,
    env: EnvConfig,
) !TimeZone {
    assert(tz.len != 0); // TZ is empty string

    // Return early we we are a posix TZ string
    if (tz[0] != ':') return .{ .posix = try timezone.Posix.parse(tz) };

    assert(tz.len > 1); // TZ not long enough
    if (tz[1] == '/') {
        const f = try std.Io.Dir.cwd().openFile(io, tz[1..], .{});
        defer f.close(io);
        var io_buffer: [1024]u8 = undefined;
        var reader = f.reader(io, &io_buffer);
        return .{ .tzinfo = try timezone.TZInfo.parse(alloc, &reader.interface) };
    }

    if (std.meta.stringToEnum(Location, tz[1..])) |loc|
        return loadTimeZone(alloc, io, loc, env)
    else
        return error.UnknownLocation;
}

pub fn loadTimeZone(
    alloc: std.mem.Allocator,
    io: std.Io,
    loc: Location,
    env: EnvConfig,
) !TimeZone {
    switch (builtin.os.tag) {
        .windows => {
            const tz = try timezone.Windows.loadFromName(alloc, loc.asText());
            return .{ .windows = tz };
        },
        else => {},
    }

    var dir: std.Io.Dir = blk: {
        // If we have an env and a TZDIR, use that
        if (env.tzdir) |tzdir| {
            const d = try std.Io.Dir.cwd().openDir(io, tzdir, .{});
            break :blk d;
        }
        // Otherwise check well-known locations
        const zone_dirs = [_][]const u8{
            "/usr/share/zoneinfo/",
            "/usr/share/lib/zoneinfo/",
            "/usr/lib/locale/TZ/",
            "/share/zoneinfo/",
            "/etc/zoneinfo/",
        };
        for (zone_dirs) |zone_dir| {
            const d = std.Io.Dir.cwd().openDir(io, zone_dir, .{}) catch continue;
            break :blk d;
        } else return error.FileNotFound;
    };

    defer dir.close(io);
    const f = try dir.openFile(io, loc.asText(), .{});
    defer f.close(io);
    var io_buffer: [2048]u8 = undefined;
    var reader = f.reader(io, &io_buffer);
    return .{ .tzinfo = try timezone.TZInfo.parse(alloc, &reader.interface) };
}

/// An Instant in time. Instants occur at a precise time and place, thus must
/// always carry with them a timezone.
pub const Instant = struct {
    /// the instant of time, in nanoseconds
    timestamp: Nanoseconds = 0,
    /// every instant occurs in a timezone. This is the timezone
    timezone: *const TimeZone,

    /// possible sources to create an Instant
    pub const Source = union(enum) {
        /// current wall clock determined using std.Io
        now: std.Io,

        /// a specific unix timestamp (in seconds)
        unix_timestamp: Seconds,

        /// a specific unix timestamp (in nanoseconds)
        unix_nano: Nanoseconds,

        /// create an Instant from a calendar date and time
        time: Time,
    };

    /// text time format for parsing
    pub const TextFormat = enum {
        /// parse a datetime from an ISO8601 string
        /// Supports most ISO8601 formats, _except_:
        /// - Week numbers (ie YYYY-Www)
        /// - Fractional minutes (ie YYYY-MM-DDTHH:MM.mmm)
        ///
        /// Strings can be in the extended or compact format and use ' ' or "T"
        /// as the time delimiter
        /// Examples of paresable strings:
        /// YYYY-MM-DD
        /// YYYY-MM-DDTHH
        /// YYYY-MM-DDTHH:MM
        /// YYYY-MM-DDTHH:MM:SS
        /// YYYY-MM-DDTHH:MM:SS.sss
        /// YYYY-MM-DDTHH:MM:SS.ssssss
        /// YYYY-MM-DDTHH:MM:SSZ
        /// YYYY-MM-DDTHH:MM:SS+hh:mm
        /// YYYYMMDDTHHMMSSZ
        iso8601,

        /// Parse a datetime from an RFC3339 string. RFC3339 is similar to
        /// ISO8601 but is more strict, and allows for arbitrary fractional
        /// seconds. Using this field will use the same parser `iso8601`, but is
        /// provided for clarity
        /// has nanoseconds precision (9 digits after period), same as rfc3339Nano could be
        /// Format: YYYY-MM-DDTHH:MM:SS.s{,9}+hh:mm
        rfc3339,

        /// Parse a datetime from an RFC5322 date-time spec
        rfc5322,

        /// Parse a datetime from an RFC2822 date-time spec. This is an alias for RFC5322
        rfc2822,

        /// Parse a datetime from an RFC1123 date-time spec
        rfc1123,
    };

    /// convert this Instant to another timezone
    pub fn in(self: Instant, zone: *const TimeZone) Instant {
        return .{
            .timestamp = self.timestamp,
            .timezone = zone,
        };
    }

    // convert the nanosecond timestamp into a unix timestamp (in seconds)
    pub fn unixTimestamp(self: Instant) Seconds {
        return @intCast(@divFloor(self.timestamp, ns_per_s));
    }

    pub fn milliTimestamp(self: Instant) Milliseconds {
        return @intCast(@divFloor(self.timestamp, ns_per_ms));
    }

    // generate a calendar date and time for this instant
    pub fn time(self: Instant) Time {
        const adjusted = self.timezone.adjust(self.unixTimestamp());
        const days = daysSinceEpoch(adjusted.timestamp);
        const date = civilFromDays(days);

        // Normalize before narrowing so pre-epoch timestamps stay nonnegative.
        const day_seconds: u32 = @intCast(@mod(adjusted.timestamp, s_per_day));
        // Independent divisions shorten the H:M:S dependency chain.
        // https://www.benjoffe.com/fast-time-of-day
        const total_minutes = day_seconds / s_per_min;
        const hours = day_seconds / s_per_hour;
        const minutes = total_minutes - hours * 60;
        const seconds = day_seconds - total_minutes * s_per_min;

        // get the nanoseconds from the original timestamp
        var nanos = @mod(self.timestamp, ns_per_s);
        const millis = @divFloor(nanos, ns_per_ms);
        nanos -= millis * ns_per_ms;
        const micros = @divFloor(nanos, ns_per_us);
        nanos -= micros * ns_per_us;

        return .{
            .year = date.year,
            .month = date.month,
            .day = date.day,
            .hour = @intCast(hours),
            .minute = @intCast(minutes),
            .second = @intCast(seconds),
            .millisecond = @intCast(millis),
            .microsecond = @intCast(micros),
            .nanosecond = @intCast(nanos),
            .offset = @intCast(adjusted.timestamp - self.unixTimestamp()),
            .designation = adjusted.designation,
        };
    }

    /// add the duration to the Instant
    pub fn add(self: Instant, duration: Duration) error{Overflow}!Instant {
        const ns = try duration.inNanoseconds();

        // check for addition with overflow
        const timestamp = @addWithOverflow(self.timestamp, ns);
        if (timestamp[1] == 1) return error.Overflow;

        return .{
            .timestamp = timestamp[0],
            .timezone = self.timezone,
        };
    }

    /// subtract the duration from the Instant
    pub fn subtract(self: Instant, duration: Duration) error{Overflow}!Instant {
        const ns = try duration.inNanoseconds();

        // check for subtraction with overflow
        const timestamp = @subWithOverflow(self.timestamp, ns);
        if (timestamp[1] == 1) return error.Overflow;

        return .{
            .timestamp = timestamp[0],
            .timezone = self.timezone,
        };
    }
};

/// Creates a new Instant from time value specified by *source*.
///
/// See also .instantFromText().
pub fn instant(source: Instant.Source, tz: *const TimeZone) Instant {
    const ts: Nanoseconds = switch (source) {
        .now => |io| std.Io.Clock.now(.real, io).nanoseconds,
        .unix_timestamp => |unix| @as(i128, unix) * ns_per_s,
        .unix_nano => |nano| nano,
        .time => |time| time.instant().timestamp,
    };
    return .{
        .timestamp = ts,
        .timezone = tz,
    };
}

test "instant" {
    const original = instant(.{ .time = .{} }, &utc);
    const time = original.time();
    const round_trip = time.instant();
    try std.testing.expectEqual(original.timestamp, round_trip.timestamp);
}

test "Instant.time decomposes every second around the epoch" {
    for ([_]Seconds{ -19800, 0, 19800 }) |offset| {
        const zone: TimeZone = .{ .fixed = .{ .name = "test", .offset = offset, .is_dst = false } };
        for ([_]Seconds{ -1, 0 }) |day| {
            for (0..s_per_day) |s| {
                const local_seconds = day * s_per_day + @as(Seconds, @intCast(s));
                const original = instant(.{ .unix_nano = @as(Nanoseconds, local_seconds - offset) * ns_per_s + ns_per_s - 1 }, &zone);
                const expected: Time = .{
                    .year = if (day == -1) 1969 else 1970,
                    .month = if (day == -1) .dec else .jan,
                    .day = if (day == -1) 31 else 1,
                    .hour = @intCast(s / s_per_hour),
                    .minute = @intCast((s / s_per_min) % 60),
                    .second = @intCast(s % s_per_min),
                    .millisecond = 999,
                    .microsecond = 999,
                    .nanosecond = 999,
                    .offset = @intCast(offset),
                    .designation = "test",
                };
                try std.testing.expectEqualDeep(expected, original.time());
            }
        }
    }
}

/// Creates a new Instant by parsing text.
///
/// See also .instant()
pub fn instantFromText(format: Instant.TextFormat, text: []const u8, tz: *const TimeZone) !Instant {
    const ts: Nanoseconds = switch (format) {
        .iso8601,
        .rfc3339,
        => blk: {
            const t = try Time.fromISO8601(text);
            break :blk t.instant().timestamp;
        },
        .rfc2822,
        .rfc5322,
        => blk: {
            const t = try Time.fromRFC5322(text);
            break :blk t.instant().timestamp;
        },
        .rfc1123 => blk: {
            const t = try Time.fromRFC1123(text);
            break :blk t.instant().timestamp;
        },
    };
    return .{
        .timestamp = ts,
        .timezone = tz,
    };
}

test "instantFromText" {
    const original_text = "2001-09-09T03:46:40+0200";
    const original_tz: TimeZone = .{ .fixed = .{
        .name = "foo",
        .offset = 2 * std.time.s_per_hour,
        .is_dst = true,
    } };
    // ^ not a real TZ but close enough (only offset matters here)
    const round_trip_instant = try instantFromText(.iso8601, original_text, &original_tz);
    const round_trip_text = try std.fmt.allocPrint(
        std.testing.allocator,
        "{f}",
        .{round_trip_instant.time().timeFmt(.strftime, "%Y-%m-%dT%H:%M:%S%z")},
    );
    defer std.testing.allocator.free(round_trip_text);
    try std.testing.expectEqualStrings(original_text, round_trip_text);
}

pub const Month = enum(u4) {
    jan = 1,
    feb,
    mar,
    apr,
    may,
    jun,
    jul,
    aug,
    sep,
    oct,
    nov,
    dec,

    /// returns the last day of the month
    /// Neri/Schneider algorithm
    pub fn lastDay(self: Month, year: i32) u5 {
        const m: u5 = @backingInt(self);
        if (m == 2) return if (isLeapYear(year)) 29 else 28;
        return 30 | (m ^ (m >> 3));
    }

    /// returns the full name of the month, eg "January"
    pub fn name(self: Month) []const u8 {
        return switch (self) {
            .jan => "January",
            .feb => "February",
            .mar => "March",
            .apr => "April",
            .may => "May",
            .jun => "June",
            .jul => "July",
            .aug => "August",
            .sep => "September",
            .oct => "October",
            .nov => "November",
            .dec => "December",
        };
    }

    /// returns the short name of the month, eg "Jan"
    pub fn shortName(self: Month) []const u8 {
        return self.name()[0..3];
    }

    test "lastDayOfMonth" {
        try std.testing.expectEqual(29, Month.feb.lastDay(2000));

        try std.testing.expectEqual(31, Month.jan.lastDay(2001));
        try std.testing.expectEqual(28, Month.feb.lastDay(2001));
        try std.testing.expectEqual(31, Month.mar.lastDay(2001));
        try std.testing.expectEqual(30, Month.apr.lastDay(2001));
        try std.testing.expectEqual(31, Month.may.lastDay(2001));
        try std.testing.expectEqual(30, Month.jun.lastDay(2001));
        try std.testing.expectEqual(31, Month.jul.lastDay(2001));
        try std.testing.expectEqual(31, Month.aug.lastDay(2001));
        try std.testing.expectEqual(30, Month.sep.lastDay(2001));
        try std.testing.expectEqual(31, Month.oct.lastDay(2001));
        try std.testing.expectEqual(30, Month.nov.lastDay(2001));
        try std.testing.expectEqual(31, Month.dec.lastDay(2001));
    }

    /// the number of days in a year before this month
    /// https://www.benjoffe.com/fast-iso-week-date
    pub fn daysBefore(self: Month, year: i32) u9 {
        const m: u32 = @backingInt(self);
        const correction: u32 = if (m <= 2) 30 else if (isLeapYear(year)) 31 else 32;
        return @intCast(m * 489 / 16 - correction);
    }

    test "daysBefore" {
        try std.testing.expectEqual(60, Month.mar.daysBefore(2000));
        try std.testing.expectEqual(0, Month.jan.daysBefore(2001));
        try std.testing.expectEqual(31, Month.feb.daysBefore(2001));
        try std.testing.expectEqual(59, Month.mar.daysBefore(2001));

        for ([_]i32{ 2000, 2001 }) |year| {
            var expected: u9 = 0;
            for (std.enums.values(Month)) |month| {
                try std.testing.expectEqual(expected, month.daysBefore(year));
                expected += month.lastDay(year);
            }
        }
    }
};

pub const Duration = struct {
    days: usize = 0,
    hours: usize = 0,
    minutes: usize = 0,
    seconds: usize = 0,
    milliseconds: usize = 0,
    microseconds: usize = 0,
    nanoseconds: usize = 0,

    /// duration expressed as the total number of nanoseconds
    pub fn inNanoseconds(self: Duration) error{Overflow}!u64 {
        // check for multiplication with overflow
        const days_in_ns = @mulWithOverflow(self.days, ns_per_day);
        const hours_in_ns = @mulWithOverflow(self.hours, ns_per_hour);
        const minutes_in_ns = @mulWithOverflow(self.minutes, ns_per_min);
        const seconds_in_ns = @mulWithOverflow(self.seconds, ns_per_s);
        const milliseconds_in_ns = @mulWithOverflow(self.milliseconds, ns_per_ms);
        const microseconds_in_ns = @mulWithOverflow(self.microseconds, ns_per_us);
        if (days_in_ns[1] == 1 or
            hours_in_ns[1] == 1 or
            minutes_in_ns[1] == 1 or
            seconds_in_ns[1] == 1 or
            milliseconds_in_ns[1] == 1 or
            microseconds_in_ns[1] == 1) return error.Overflow;

        // check for addition with overflow
        var ns = days_in_ns[0];
        const components = [_]usize{
            hours_in_ns[0],
            minutes_in_ns[0],
            seconds_in_ns[0],
            milliseconds_in_ns[0],
            microseconds_in_ns[0],
            self.nanoseconds,
        };
        for (components) |value| {
            const sum_with_overflow = @addWithOverflow(ns, value);
            if (sum_with_overflow[1] == 1) return error.Overflow;
            ns = sum_with_overflow[0];
        }

        return ns;
    }
};

pub const Weekday = enum(u3) {
    sun = 0,
    mon,
    tue,
    wed,
    thu,
    fri,
    sat,

    /// number of days from self until other. Returns 0 when self == other
    pub fn daysUntil(self: Weekday, other: Weekday) u3 {
        const d: u8 = @as(u8, @backingInt(other)) -% @as(u8, @backingInt(self));
        return if (d <= 6) @intCast(d) else @intCast(d +% 7);
    }

    /// returns the full name of the day, eg "Tuesday"
    pub fn name(self: Weekday) []const u8 {
        return switch (self) {
            .sun => "Sunday",
            .mon => "Monday",
            .tue => "Tuesday",
            .wed => "Wednesday",
            .thu => "Thursday",
            .fri => "Friday",
            .sat => "Saturday",
        };
    }

    /// returns the short name of the day, eg "Tue"
    pub fn shortName(self: Weekday) []const u8 {
        return self.name()[0..3];
    }

    test "daysUntil" {
        const wed: Weekday = .wed;
        try std.testing.expectEqual(0, wed.daysUntil(.wed));
        try std.testing.expectEqual(6, wed.daysUntil(.tue));
        try std.testing.expectEqual(5, wed.daysUntil(.mon));
        try std.testing.expectEqual(4, wed.daysUntil(.sun));
    }
};

pub const Date = struct {
    year: i32,
    month: Month,
    day: u5, // 1-31

    /// Checks for equality of two dates
    pub fn eql(date1: Date, date2: Date) bool {
        return date1.year == date2.year and
            date1.month == date2.month and
            date1.day == date2.day;
    }

    test "Date-Equality" {
        const date: Date = .{
            .year = 2025,
            .month = Month.sep,
            .day = 13,
        };
        try std.testing.expect(date.eql(Date{ .year = 2025, .month = Month.sep, .day = 13 }));
        try std.testing.expect(!date.eql(Date{ .year = 2025, .month = Month.sep, .day = 12 }));
        try std.testing.expect(!date.eql(Date{ .year = 2025, .month = Month.aug, .day = 13 }));
        try std.testing.expect(!date.eql(Date{ .year = 2024, .month = Month.sep, .day = 13 }));
    }

    /// Compares two dates with another. If `date2` happens after `date1`, then the `TimeComparison.after` is returned.
    /// If `date2` happens before `date1`, then `TimeComparison.before` is returned. If both represent the same date, `TimeComparison.equal` is returned;
    pub fn compare(date1: Date, date2: Date) TimeComparison {
        if (date1.year > date2.year) {
            return .before;
        } else if (date1.year < date2.year) {
            return .after;
        }

        if (@backingInt(date1.month) > @backingInt(date2.month)) {
            return .before;
        } else if (@backingInt(date1.month) < @backingInt(date2.month)) {
            return .after;
        }

        if (date1.day > date2.day) {
            return .before;
        } else if (date1.day < date2.day) {
            return .after;
        }

        return .equal;
    }

    test "Date-Comparison" {
        const date: Date = .{
            .year = 2025,
            .month = Month.sep,
            .day = 13,
        };

        try std.testing.expectEqual(TimeComparison.before, date.compare(Date{ .year = 2025, .month = Month.sep, .day = 12 }));
        try std.testing.expectEqual(TimeComparison.before, date.compare(Date{ .year = 2025, .month = Month.aug, .day = 13 }));
        try std.testing.expectEqual(TimeComparison.before, date.compare(Date{ .year = 2024, .month = Month.sep, .day = 13 }));
        try std.testing.expectEqual(TimeComparison.before, date.compare(Date{ .year = 2024, .month = Month.dec, .day = 31 }));
        try std.testing.expectEqual(TimeComparison.before, date.compare(Date{ .year = 2025, .month = Month.aug, .day = 31 }));

        try std.testing.expectEqual(TimeComparison.after, date.compare(Date{ .year = 2025, .month = Month.sep, .day = 14 }));
        try std.testing.expectEqual(TimeComparison.after, date.compare(Date{ .year = 2025, .month = Month.oct, .day = 13 }));
        try std.testing.expectEqual(TimeComparison.after, date.compare(Date{ .year = 2026, .month = Month.sep, .day = 13 }));
        try std.testing.expectEqual(TimeComparison.after, date.compare(Date{ .year = 2026, .month = Month.jan, .day = 1 }));
        try std.testing.expectEqual(TimeComparison.after, date.compare(Date{ .year = 2025, .month = Month.oct, .day = 1 }));

        try std.testing.expectEqual(TimeComparison.equal, date.compare(Date{ .year = 2025, .month = Month.sep, .day = 13 }));
    }
};

pub const TimeComparison = enum(u2) {
    after,
    before,
    equal,
};

pub const Time = struct {
    year: i32 = 1970,
    month: Month = .jan,
    day: u5 = 1, // 1-31
    hour: u5 = 0, // 0-23
    minute: u6 = 0, // 0-59
    second: u6 = 0, // 0-60
    millisecond: u10 = 0, // 0-999
    microsecond: u10 = 0, // 0-999
    nanosecond: u10 = 0, // 0-999
    offset: i32 = 0, // offset from UTC in seconds
    designation: []const u8 = "",

    /// Creates a UTC Instant for this time
    pub fn instant(self: Time) Instant {
        const days = daysFromCivil(.{
            .year = self.year,
            .month = self.month,
            .day = self.day,
        });
        return .{
            .timestamp = @as(i128, days) * ns_per_day +
                @as(i128, self.hour) * ns_per_hour +
                @as(i128, self.minute) * ns_per_min +
                @as(i128, self.second) * ns_per_s +
                @as(i128, self.millisecond) * ns_per_ms +
                @as(i128, self.microsecond) * ns_per_us +
                @as(i128, self.nanosecond) -
                @as(i128, self.offset) * ns_per_s,

            .timezone = &utc,
        };
    }

    pub fn fromISO8601(iso: []const u8) !Time {
        const parseInt = std.fmt.parseInt;
        var time: Time = .{};
        const State = enum {
            year,
            month_or_ordinal,
            day,
            hour,
            minute,
            minute_fraction_or_second,
            second_fraction_or_offset,
        };
        var state: State = .year;
        var i: usize = 0;
        while (i < iso.len) {
            switch (state) {
                .year => {
                    // the year must be four digits, without a sign
                    if (iso.len < 4) return error.InvalidISO8601;
                    for (iso[0..4]) |c| {
                        if (!std.ascii.isDigit(c)) return error.InvalidISO8601;
                    }
                    time.year = try parseInt(i32, iso[0..4], 10);
                    if (iso.len == 4) break; // year only data
                    state = .month_or_ordinal;
                    i += 4;
                    if (iso[i] == '-') {
                        i += 1;
                        // the dash introduces the month, which must be present
                        if (i == iso.len) return error.InvalidISO8601;
                    }
                },
                .month_or_ordinal => {
                    if (iso[i] == 'W') { // week date: Www, WwwD, or Www-D
                        const date_end = std.mem.indexOfAnyPos(u8, iso, i, " T") orelse iso.len;
                        const token = iso[i + 1 .. date_end];
                        const day_str = switch (token.len) {
                            // Without a weekday, use Monday. A time needs a complete date
                            2 => if (date_end == iso.len) "1" else return error.InvalidISO8601,
                            3 => token[2..],
                            4 => if (token[2] == '-') token[3..] else return error.InvalidISO8601,
                            else => return error.InvalidISO8601,
                        };
                        const week = try parseInt(u8, token[0..2], 10);
                        const weekday = try parseInt(u8, day_str, 10);
                        const weeks: u8 = if (isLongIsoYear(time.year)) 53 else 52;
                        if (week < 1 or week > weeks) return error.InvalidISO8601;
                        if (weekday < 1 or weekday > 7) return error.InvalidISO8601;

                        const date = civilFromDays(daysFromIsoWeek(
                            .{ .year = time.year, .week = @intCast(week) },
                            @fromBackingInt(@intCast(weekday % 7)),
                        ));
                        time.year = date.year;
                        time.month = date.month;
                        time.day = date.day;
                        i = date_end + 1;
                        // the separator must not be the last character
                        if (i == iso.len) return error.InvalidISO8601;
                        state = .hour;
                        continue;
                    }
                    const token_end = std.mem.indexOfAnyPos(u8, iso, i, "- T") orelse iso.len;
                    switch (token_end - i) {
                        2 => {
                            const m: u4 = try parseInt(u4, iso[i..token_end], 10);
                            time.month = @fromBackingInt(m);
                            state = .day;
                        },
                        3 => { // ordinal
                            const doy = try parseInt(u9, iso[i..token_end], 10);
                            var m: u4 = 1;
                            var days: u9 = 0;
                            while (m <= 12) : (m += 1) {
                                const month: Month = @fromBackingInt(m);

                                if (days + month.lastDay(time.year) < doy) {
                                    days += month.lastDay(time.year);
                                    continue;
                                }
                                time.month = month;
                                time.day = @intCast(doy - days);
                                break;
                            }
                            state = .hour;
                        },
                        4 => { // MMDD
                            const m: u4 = try parseInt(u4, iso[i .. i + 2], 10);
                            time.month = @fromBackingInt(m);
                            time.day = try parseInt(u5, iso[i + 2 .. token_end], 10);
                            state = .hour;
                        },
                        else => return error.InvalidISO8601,
                    }
                    // only ' ' or 'T' may separate the date from the time
                    if (state == .hour and token_end < iso.len and iso[token_end] == '-')
                        return error.InvalidISO8601;
                    i = token_end + 1;
                    // the separator must not be the last character
                    if (i == iso.len) return error.InvalidISO8601;
                },
                .day => {
                    if (i + 2 > iso.len) return error.InvalidISO8601;
                    time.day = try parseInt(u5, iso[i .. i + 2], 10);
                    i += 2;
                    if (i == iso.len) break;
                    // only ' ' or 'T' may separate the date from the time
                    if (iso[i] != ' ' and iso[i] != 'T') return error.InvalidISO8601;
                    i += 1;
                    // the separator must not be the last character
                    if (i == iso.len) return error.InvalidISO8601;
                    state = .hour;
                },
                .hour => {
                    if (i + 2 > iso.len) return error.InvalidISO8601;
                    time.hour = try parseInt(u5, iso[i .. i + 2], 10);
                    i += 2;
                    state = .minute;
                },
                .minute => {
                    if (iso[i] == ':') i += 1;
                    if (i + 2 > iso.len) return error.InvalidISO8601;
                    time.minute = try parseInt(u6, iso[i .. i + 2], 10);
                    i += 2;
                    state = .minute_fraction_or_second;
                },
                .minute_fraction_or_second => {
                    const b = iso[i];
                    if (b == '.') return error.UnhandledFormat; // TODO:
                    if (b == ':') {
                        i += 1;
                        // the colon introduces the seconds, which must be two digits
                        if (i + 2 > iso.len) return error.InvalidISO8601;
                    }
                    if (std.ascii.isDigit(iso[i])) {
                        if (i + 2 > iso.len) return error.InvalidISO8601;
                        time.second = try parseInt(u6, iso[i .. i + 2], 10);
                        i += 2;
                    }
                    state = .second_fraction_or_offset;
                },
                .second_fraction_or_offset => {
                    switch (iso[i]) {
                        'Z' => break,
                        '+', '-' => {
                            const sign: i32 = if (iso[i] == '-') -1 else 1;
                            i += 1;
                            if (i + 2 > iso.len) return error.InvalidISO8601;
                            const hour = try parseInt(u5, iso[i .. i + 2], 10);
                            i += 2;
                            time.offset = sign * hour * s_per_hour;
                            if (i == iso.len) break;
                            if (iso[i] == ':') i += 1;
                            // the offset minutes must be two digits
                            if (i + 2 > iso.len) return error.InvalidISO8601;
                            const minute = try parseInt(u6, iso[i .. i + 2], 10);
                            time.offset += sign * minute * s_per_min;
                            i += 2;
                            break;
                        },
                        '.' => {
                            i += 1;
                            const frac_end = std.mem.indexOfAnyPos(u8, iso, i, "Z+-") orelse iso.len;
                            // keep up to nanosecond precision and drop the
                            // remaining digits
                            const digits = iso[i..frac_end];
                            const sigs = @min(digits.len, 9);
                            const rhs = try parseInt(u64, digits[0..sigs], 10);
                            for (digits[sigs..]) |d| {
                                if (!std.ascii.isDigit(d)) return error.InvalidISO8601;
                            }
                            // convert sigs to nanoseconds
                            const pow = std.math.pow(u64, 10, @as(u64, @intCast(9 - sigs)));
                            var nanos = rhs * pow;
                            time.millisecond = @intCast(@divFloor(nanos, ns_per_ms));
                            nanos -= @as(u64, time.millisecond) * ns_per_ms;
                            time.microsecond = @intCast(@divFloor(nanos, ns_per_us));
                            nanos -= @as(u64, time.microsecond) * ns_per_us;
                            time.nanosecond = @intCast(nanos);
                            i = frac_end;
                        },
                        else => return error.InvalidISO8601,
                    }
                },
            }
        }
        return time;
    }

    test "fromISO8601" {
        {
            const year2000 = try Time.fromISO8601("2000");
            try std.testing.expectEqual(2000, year2000.year);

            const year200 = try Time.fromISO8601("0200");
            try std.testing.expectEqual(200, year200.year);

            // year is too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("20"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("200"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("02"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("002"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("020"));

            // year has a sign
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("+200"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("-200"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("-200-02"));
        }
        {
            const ym = try Time.fromISO8601("200002");
            try std.testing.expectEqual(2000, ym.year);
            try std.testing.expectEqual(.feb, ym.month);

            // month is too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("20001"));

            const ym_ext = try Time.fromISO8601("2000-02");
            try std.testing.expectEqual(2000, ym_ext.year);
            try std.testing.expectEqual(.feb, ym_ext.month);

            // month is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-1"));
        }
        {
            const ymd = try Time.fromISO8601("20000212");
            try std.testing.expectEqual(2000, ymd.year);
            try std.testing.expectEqual(.feb, ymd.month);
            try std.testing.expectEqual(12, ymd.day);

            // time is missing
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("20000212-"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("20000212T"));

            const ymd_ext = try Time.fromISO8601("2000-02-12");
            try std.testing.expectEqual(2000, ymd_ext.year);
            try std.testing.expectEqual(.feb, ymd_ext.month);
            try std.testing.expectEqual(12, ymd_ext.day);

            // day is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-1"));
        }
        {
            const ordinal = try Time.fromISO8601("2000031");
            try std.testing.expectEqual(2000, ordinal.year);
            try std.testing.expectEqual(.jan, ordinal.month);
            try std.testing.expectEqual(31, ordinal.day);

            const ordinal_ext = try Time.fromISO8601("2000-043");
            try std.testing.expectEqual(2000, ordinal_ext.year);
            try std.testing.expectEqual(.feb, ordinal_ext.month);
            try std.testing.expectEqual(12, ordinal_ext.day);
        }
        {
            const cases = [_]struct { []const u8, Time }{
                .{ "2026-W52-3", .{ .year = 2026, .month = .dec, .day = 23 } },
                .{ "2026W523", .{ .year = 2026, .month = .dec, .day = 23 } },
                .{ "2026-W52", .{ .year = 2026, .month = .dec, .day = 21 } },
                .{ "2026W52", .{ .year = 2026, .month = .dec, .day = 21 } },
                // the calendar year differs from the week year
                .{ "2026-W01-1", .{ .year = 2025, .month = .dec, .day = 29 } },
                .{ "2026-W53-7", .{ .year = 2027, .month = .jan, .day = 3 } },
                .{ "2026-W52-3T11:12:13Z", .{ .year = 2026, .month = .dec, .day = 23, .hour = 11, .minute = 12, .second = 13 } },
                .{ "2026W523T111213-0600", .{ .year = 2026, .month = .dec, .day = 23, .hour = 11, .minute = 12, .second = 13, .offset = -6 * s_per_hour } },
            };
            for (cases) |case| {
                try std.testing.expectEqualDeep(case[1], try Time.fromISO8601(case[0]));
            }

            const invalid = [_][]const u8{
                "2025-W53-1", // 2025 has 52 weeks
                "2026-W54-1",
                "2026-W00-1",
                "2026-W52-0",
                "2026-W52-8",
                "2026-W",
                "2026-W5",
                "2026-W52-",
                "2026-W52-3 ", // time is missing
                "2026-W52-33",
                "2026-W52T11",
                "2026W523 ", // time is missing
            };
            for (invalid) |text| {
                if (Time.fromISO8601(text)) |_| return error.TestUnexpectedResult else |_| {}
            }
        }
        {
            const ymdh = try Time.fromISO8601("20000212 11");
            try std.testing.expectEqual(2000, ymdh.year);
            try std.testing.expectEqual(.feb, ymdh.month);
            try std.testing.expectEqual(12, ymdh.day);
            try std.testing.expectEqual(11, ymdh.hour);

            // hour is too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("20000212 1"));

            const ymdh_ext = try Time.fromISO8601("2000-02-12T11");
            try std.testing.expectEqual(2000, ymdh_ext.year);
            try std.testing.expectEqual(.feb, ymdh_ext.month);
            try std.testing.expectEqual(12, ymdh_ext.day);
            try std.testing.expectEqual(11, ymdh_ext.hour);

            // hour is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02T"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12 "));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12T"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12T1"));

            // only ' ' or 'T' separates the date from the time
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12x11"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12-11"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12+02:00"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12Z"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("20000212-11"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000043-11"));
        }
        {
            const ymdhm = try Time.fromISO8601("2025-05-19T11:23");
            try std.testing.expectEqual(2025, ymdhm.year);
            try std.testing.expectEqual(.may, ymdhm.month);
            try std.testing.expectEqual(19, ymdhm.day);
            try std.testing.expectEqual(11, ymdhm.hour);
            try std.testing.expectEqual(23, ymdhm.minute);

            // minute is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:2"));
        }
        {
            const ymdhms = try Time.fromISO8601("2025-05-19T11:23:45");
            try std.testing.expectEqual(2025, ymdhms.year);
            try std.testing.expectEqual(.may, ymdhms.month);
            try std.testing.expectEqual(19, ymdhms.day);
            try std.testing.expectEqual(11, ymdhms.hour);
            try std.testing.expectEqual(23, ymdhms.minute);
            try std.testing.expectEqual(45, ymdhms.second);

            // second is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:23:"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:23:4"));
        }
        {
            const full = try Time.fromISO8601("20000212 111213Z");
            try std.testing.expectEqual(2000, full.year);
            try std.testing.expectEqual(.feb, full.month);
            try std.testing.expectEqual(12, full.day);
            try std.testing.expectEqual(11, full.hour);
            try std.testing.expectEqual(12, full.minute);
            try std.testing.expectEqual(13, full.second);

            const full_ext = try Time.fromISO8601("2000-02-12T11:12:13Z");
            try std.testing.expectEqual(2000, full_ext.year);
            try std.testing.expectEqual(.feb, full_ext.month);
            try std.testing.expectEqual(12, full_ext.day);
            try std.testing.expectEqual(11, full_ext.hour);
            try std.testing.expectEqual(12, full_ext.minute);
            try std.testing.expectEqual(13, full_ext.second);
        }
        {
            const s_frac = try Time.fromISO8601("2000-02-12T11:12:13.123Z");
            try std.testing.expectEqual(123, s_frac.millisecond);
            try std.testing.expectEqual(0, s_frac.microsecond);
            try std.testing.expectEqual(0, s_frac.nanosecond);

            // digits past nanoseconds are truncated
            const long_frac = try Time.fromISO8601("2000-02-12T11:12:13.12345678961234567890123+01:00");
            try std.testing.expectEqual(123, long_frac.millisecond);
            try std.testing.expectEqual(456, long_frac.microsecond);
            try std.testing.expectEqual(789, long_frac.nanosecond);
            try std.testing.expectEqual(s_per_hour, long_frac.offset);

            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2000-02-12T11:12:13.1234567890x"));
        }
        {
            const offset = try Time.fromISO8601("20000212T111213+1230");
            try std.testing.expectEqual(12 * s_per_hour + 30 * s_per_min, offset.offset);

            const ext_offset_millis = try Time.fromISO8601("2000-02-12T11:12:13.123-12:00");
            try std.testing.expectEqual(-12 * s_per_hour, ext_offset_millis.offset);

            const ext_offset_seconds = try Time.fromISO8601("2000-02-12T11:12:13+12:30");
            try std.testing.expectEqual(12 * s_per_hour + 30 * s_per_min, ext_offset_seconds.offset);

            const ext_offset = try Time.fromISO8601("2025-05-19T11:23+0200");
            try std.testing.expectEqual(2 * s_per_hour, ext_offset.offset);

            // offset hour is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:23+"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:23+0"));

            // offset minute is missing/too short
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:23+02:"));
            try std.testing.expectError(error.InvalidISO8601, Time.fromISO8601("2025-05-19T11:23+02:5"));
        }
        {
            const basic = try Time.fromISO8601("20240224T154944");
            try std.testing.expectEqual(2024, basic.year);
            try std.testing.expectEqual(Month.feb, basic.month);
            try std.testing.expectEqual(24, basic.day);
            try std.testing.expectEqual(15, basic.hour);
            try std.testing.expectEqual(49, basic.minute);
            try std.testing.expectEqual(44, basic.second);
            try std.testing.expectEqual(0, basic.offset);
        }
        {
            const basic = try Time.fromISO8601("20240224T154944Z");
            try std.testing.expectEqual(2024, basic.year);
            try std.testing.expectEqual(Month.feb, basic.month);
            try std.testing.expectEqual(24, basic.day);
            try std.testing.expectEqual(15, basic.hour);
            try std.testing.expectEqual(49, basic.minute);
            try std.testing.expectEqual(44, basic.second);
            try std.testing.expectEqual(0, basic.offset);
        }
    }

    /// Parse an RFC 5322 date-time string (e.g., "Thu, 13 Feb 1969 23:32:54 -0330").
    ///
    /// Supports obsolete timezone names from RFC 5322 section 4.3:
    /// - UT, GMT: UTC (+0000)
    /// - US timezones: EST/EDT, CST/CDT, MST/MDT, PST/PDT
    /// - Single-letter military timezones (A-I, K-M, N-Y, Z)
    ///
    /// Note: Military timezones use conventional offsets (A=+1, N=-1, etc.) rather than
    /// RFC 5322's recommendation to treat them as "-0000" (unknown offset).
    pub fn fromRFC5322(eml: []const u8) !Time {
        const parseInt = std.fmt.parseInt;
        var time: Time = .{};
        var i: usize = 0;
        // day
        {
            // consume until a digit
            while (i < eml.len and !std.ascii.isDigit(eml[i])) : (i += 1) {}
            const end = std.mem.indexOfScalarPos(u8, eml, i, ' ') orelse return error.InvalidFormat;
            time.day = try parseInt(u5, eml[i..end], 10);
            i = end + 1;
        }

        // month
        {
            // consume until an alpha
            while (i < eml.len and !std.ascii.isAlphabetic(eml[i])) : (i += 1) {}
            assert(eml.len >= i + 3);
            var buf: [3]u8 = undefined;
            buf[0] = std.ascii.toLower(eml[i]);
            buf[1] = std.ascii.toLower(eml[i + 1]);
            buf[2] = std.ascii.toLower(eml[i + 2]);
            time.month = std.meta.stringToEnum(Month, &buf) orelse return error.InvalidFormat;
            i += 3;
        }

        // year
        {
            // consume until a digit
            while (i < eml.len and !std.ascii.isDigit(eml[i])) : (i += 1) {}
            assert(eml.len >= i + 4);
            time.year = try parseInt(i32, eml[i .. i + 4], 10);
            i += 4;
        }

        // hour
        {
            // consume until a digit
            while (i < eml.len and !std.ascii.isDigit(eml[i])) : (i += 1) {}
            const end = std.mem.indexOfScalarPos(u8, eml, i, ':') orelse return error.InvalidFormat;
            time.hour = try parseInt(u5, eml[i..end], 10);
            i = end + 1;
        }
        // minute
        {
            // consume until a digit
            while (i < eml.len and !std.ascii.isDigit(eml[i])) : (i += 1) {}
            assert(i + 2 < eml.len);
            time.minute = try parseInt(u6, eml[i .. i + 2], 10);
            i += 2;
        }
        // second and zone
        {
            assert(i < eml.len);
            // seconds are optional
            if (eml[i] == ':') {
                i += 1;
                assert(i + 2 < eml.len);
                time.second = try parseInt(u6, eml[i .. i + 2], 10);
                i += 2;
            }
            // consume whitespace
            while (i < eml.len and std.ascii.isWhitespace(eml[i])) : (i += 1) {}
            switch (eml.len - i) {
                else => {
                    const hours = try parseInt(i32, eml[i .. i + 3], 10);
                    const minutes = try parseInt(i32, eml[i + 3 .. i + 5], 10);
                    const offset_minutes: i32 = if (hours > 0)
                        hours * 60 + minutes
                    else
                        hours * 60 - minutes;
                    time.offset = offset_minutes * 60;
                },
                4 => return error.InvalidFormat, // No formats should have a 4 character zone
                3 => {
                    const ObsoleteZoneParseState = enum {
                        start,
                        g,
                        gm,
                        e,
                        ed,
                        es,
                        c,
                        cs,
                        cd,
                        m,
                        ms,
                        md,
                        p,
                        ps,
                        pd,
                        invalid,
                    };
                    const first = std.ascii.toUpper(eml[i]);
                    const second = std.ascii.toUpper(eml[i + 1]);
                    const third = std.ascii.toUpper(eml[i + 2]);
                    // The last of all should be 'T'
                    if (third != 'T') return error.InvalidFormat;
                    parse: switch (ObsoleteZoneParseState.start) {
                        .start => switch (first) {
                            'G' => continue :parse .g,
                            'E' => continue :parse .e,
                            'C' => continue :parse .c,
                            'M' => continue :parse .m,
                            'P' => continue :parse .p,
                            else => return error.InvalidFormat,
                        },
                        .g => if (second == 'M') continue :parse .gm else continue :parse .invalid,
                        .e => if (second == 'D') continue :parse .ed else if (second == 'S') continue :parse .es else continue :parse .invalid,
                        .c => if (second == 'D') continue :parse .cd else if (second == 'S') continue :parse .cs else continue :parse .invalid,
                        .m => if (second == 'D') continue :parse .md else if (second == 'S') continue :parse .ms else continue :parse .invalid,
                        .p => if (second == 'D') continue :parse .pd else if (second == 'S') continue :parse .ps else continue :parse .invalid,
                        .gm => {
                            time.offset = 0;
                        },
                        .ed => {
                            time.offset = -4 * 3600;
                        },
                        .es, .cd => {
                            time.offset = -5 * 3600;
                        },
                        .cs, .md => {
                            time.offset = -6 * 3600;
                        },
                        .ms, .pd => {
                            time.offset = -7 * 3600;
                        },
                        .ps => {
                            time.offset = -8 * 3600;
                        },
                        .invalid => return error.InvalidFormat,
                    }
                },
                2 => {
                    if (std.ascii.toUpper(eml[i]) == 'U' and std.ascii.toUpper(eml[i + 1]) == 'T') {
                        time.offset = 0;
                    } else {
                        return error.InvalidFormat;
                    }
                },
                1 => {
                    switch (eml[i]) {
                        'Z', 'z' => time.offset = 0,
                        'A'...'I' => time.offset = (@as(i32, eml[i] - 'A') + 1) * 3600,
                        'a'...'i' => time.offset = (@as(i32, eml[i] - 'a') + 1) * 3600,
                        'K'...'M' => time.offset = (@as(i32, eml[i] - 'A')) * 3600, // J is skipped, already offset by 1
                        'k'...'m' => time.offset = (@as(i32, eml[i] - 'a')) * 3600, // j is skipped, already offset by 1
                        'N'...'Y' => time.offset = -((@as(i32, eml[i] - 'N') + 1) * 3600),
                        'n'...'y' => time.offset = -((@as(i32, eml[i] - 'n') + 1) * 3600),
                        else => return error.InvalidFormat,
                    }
                },
            }
        }
        return time;
    }

    test "fromRFC5322" {
        {
            const time = try Time.fromRFC5322("Thu, 13 Feb 1969 23:32:54 -0330");
            try std.testing.expectEqual(1969, time.year);
            try std.testing.expectEqual(.feb, time.month);
            try std.testing.expectEqual(13, time.day);
            try std.testing.expectEqual(23, time.hour);
            try std.testing.expectEqual(32, time.minute);
            try std.testing.expectEqual(54, time.second);
            try std.testing.expectEqual(-12_600, time.offset);
        }
        {
            // FWS everywhere
            const time = try Time.fromRFC5322("  Thu,    13 \tFeb 1969\t\r\n 23:32:54    -0330");
            try std.testing.expectEqual(1969, time.year);
            try std.testing.expectEqual(.feb, time.month);
            try std.testing.expectEqual(13, time.day);
            try std.testing.expectEqual(23, time.hour);
            try std.testing.expectEqual(32, time.minute);
            try std.testing.expectEqual(54, time.second);
            try std.testing.expectEqual(-12_600, time.offset);
        }
        {
            const Test = struct {
                name: []const u8,
                value: i32,
            };
            const tests = [_]Test{
                .{ .name = "UT", .value = 0 },
                .{ .name = "ut", .value = 0 },
                .{ .name = "GMT", .value = 0 },
                .{ .name = "gmt", .value = 0 },
                .{ .name = "EDT", .value = -4 * 3600 },
                .{ .name = "edt", .value = -4 * 3600 },
                .{ .name = "EST", .value = -5 * 3600 },
                .{ .name = "est", .value = -5 * 3600 },
                .{ .name = "CDT", .value = -5 * 3600 },
                .{ .name = "cdt", .value = -5 * 3600 },
                .{ .name = "CST", .value = -6 * 3600 },
                .{ .name = "cst", .value = -6 * 3600 },
                .{ .name = "MDT", .value = -6 * 3600 },
                .{ .name = "mdt", .value = -6 * 3600 },
                .{ .name = "MST", .value = -7 * 3600 },
                .{ .name = "mst", .value = -7 * 3600 },
                .{ .name = "PDT", .value = -7 * 3600 },
                .{ .name = "pdt", .value = -7 * 3600 },
                .{ .name = "PST", .value = -8 * 3600 },
                .{ .name = "pst", .value = -8 * 3600 },
                .{ .name = "I", .value = 9 * 3600 },
                .{ .name = "K", .value = 10 * 3600 },
                .{ .name = "M", .value = 12 * 3600 },
                .{ .name = "n", .value = -1 * 3600 },
                .{ .name = "y", .value = -12 * 3600 },
                .{ .name = "z", .value = 0 },
                .{ .name = "Z", .value = 0 },
            };
            for (tests) |t| {
                var buf: [64]u8 = undefined;
                const rfc5322_str = std.fmt.bufPrint(&buf, "Thu, 13 Feb 1969 23:32:54 {s}", .{t.name}) catch unreachable;
                const time = try Time.fromRFC5322(rfc5322_str);
                try std.testing.expectEqual(1969, time.year);
                try std.testing.expectEqual(.feb, time.month);
                try std.testing.expectEqual(13, time.day);
                try std.testing.expectEqual(23, time.hour);
                try std.testing.expectEqual(32, time.minute);
                try std.testing.expectEqual(54, time.second);
                try std.testing.expectEqual(t.value, time.offset);
            }

            try std.testing.expectError(
                error.InvalidFormat,
                Time.fromRFC5322("Thu, 13 Feb 1969 23:32:54 XYZ"),
            );
            try std.testing.expectError(
                error.InvalidFormat,
                Time.fromRFC5322("Thu, 13 Feb 1969 23:32:54 J"), // J is not allowed in Military timezones
            );
        }
    }

    pub fn fromRFC1123(http_date: []const u8) !Time {
        const parseInt = std.fmt.parseInt;
        var time: Time = .{};
        var i: usize = 0;

        // day
        {
            // consume until a digit
            while (i < http_date.len and !std.ascii.isDigit(http_date[i])) : (i += 1) {}
            const end = std.mem.indexOfScalarPos(u8, http_date, i, ' ') orelse return error.InvalidFormat;
            time.day = try parseInt(u5, http_date[i..end], 10);
            i = end + 1;
        }

        // month
        {
            // consume until an alpha
            while (i < http_date.len and !std.ascii.isAlphabetic(http_date[i])) : (i += 1) {}
            assert(http_date.len >= i + 3);
            var buf: [3]u8 = undefined;
            buf[0] = std.ascii.toLower(http_date[i]);
            buf[1] = std.ascii.toLower(http_date[i + 1]);
            buf[2] = std.ascii.toLower(http_date[i + 2]);
            time.month = std.meta.stringToEnum(Month, &buf) orelse return error.InvalidFormat;
            i += 3;
        }

        // year
        {
            // consume until a digit
            while (i < http_date.len and !std.ascii.isDigit(http_date[i])) : (i += 1) {}
            assert(http_date.len >= i + 4);
            time.year = try parseInt(i32, http_date[i .. i + 4], 10);
            i += 4;
        }

        // hour
        {
            // consume until a digit
            while (i < http_date.len and !std.ascii.isDigit(http_date[i])) : (i += 1) {}
            const end = std.mem.indexOfScalarPos(u8, http_date, i, ':') orelse return error.InvalidFormat;
            time.hour = try parseInt(u5, http_date[i..end], 10);
            i = end + 1;
        }
        // minute
        {
            // consume until a digit
            while (i < http_date.len and !std.ascii.isDigit(http_date[i])) : (i += 1) {}
            assert(i + 2 < http_date.len);
            time.minute = try parseInt(u6, http_date[i .. i + 2], 10);
            i += 2;
        }
        // second
        {
            assert(i < http_date.len);
            i += 1;
            assert(i + 2 < http_date.len);
            time.second = try parseInt(u6, http_date[i .. i + 2], 10);
            i += 2;
        }
        // zone
        {
            // consume whitespace
            while (i < http_date.len and std.ascii.isWhitespace(http_date[i])) : (i += 1) {}
            assert(std.mem.eql(u8, http_date[i..], "GMT"));
            time.offset = 0;
        }
        return time;
    }

    test "fromRFC1123" {
        {
            const time = try Time.fromRFC1123("Sun, 06 Nov 1994 08:49:37 GMT");
            try std.testing.expectEqual(1994, time.year);
            try std.testing.expectEqual(.nov, time.month);
            try std.testing.expectEqual(6, time.day);
            try std.testing.expectEqual(8, time.hour);
            try std.testing.expectEqual(49, time.minute);
            try std.testing.expectEqual(37, time.second);
            try std.testing.expectEqual(0, time.offset);
        }
    }

    pub const Format = union(enum) {
        rfc3339, // YYYY-MM-DD-THH:MM:SS.sss+00:00
        rfc3339Nano, // YYYY-MM-DD-THH:MM:SS.sssssssss+00:00, has 9 digits after period, nanos precision
    };

    pub fn bufPrint(self: Time, buf: []u8, fmt: Format) ![]u8 {
        switch (fmt) {
            .rfc3339 => {
                if (self.year < 0) return error.InvalidTime;
                if (self.offset == 0)
                    return std.fmt.bufPrint(
                        buf,
                        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z",
                        .{
                            @as(u32, @intCast(self.year)),
                            @backingInt(self.month),
                            self.day,
                            self.hour,
                            self.minute,
                            self.second,
                            self.millisecond,
                        },
                    )
                else {
                    const h = @divFloor(@abs(self.offset), s_per_hour);
                    const min = @divFloor(@abs(self.offset) - h * s_per_hour, s_per_min);
                    const sign: u8 = if (self.offset > 0) '+' else '-';
                    return std.fmt.bufPrint(
                        buf,
                        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}{c}{d:0>2}:{d:0>2}",
                        .{
                            @as(u32, @intCast(self.year)),
                            @backingInt(self.month),
                            self.day,
                            self.hour,
                            self.minute,
                            self.second,
                            self.millisecond,
                            sign,
                            h,
                            min,
                        },
                    );
                }
            },
            .rfc3339Nano => {
                if (self.year < 0) return error.InvalidTime;
                if (self.offset == 0)
                    return std.fmt.bufPrint(
                        buf,
                        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}{d:0>3}{d:0>3}Z",
                        .{
                            @as(u32, @intCast(self.year)),
                            @backingInt(self.month),
                            self.day,
                            self.hour,
                            self.minute,
                            self.second,
                            self.millisecond,
                            self.microsecond,
                            self.nanosecond,
                        },
                    )
                else {
                    const h = @divFloor(@abs(self.offset), s_per_hour);
                    const min = @divFloor(@abs(self.offset) - h * s_per_hour, s_per_min);
                    const sign: u8 = if (self.offset > 0) '+' else '-';
                    return std.fmt.bufPrint(
                        buf,
                        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}{d:0>3}{d:0>3}{c}{d:0>2}:{d:0>2}",
                        .{
                            @as(u32, @intCast(self.year)),
                            @backingInt(self.month),
                            self.day,
                            self.hour,
                            self.minute,
                            self.second,
                            self.millisecond,
                            self.microsecond,
                            self.nanosecond,
                            sign,
                            h,
                            min,
                        },
                    );
                }
            },
        }
    }

    pub const FmtKind = enum { gofmt, strftime };
    pub fn timeFmt(self: Time, kind: FmtKind, fmt_str: []const u8) TimeFmt {
        return .{
            .time = self,
            .kind = kind,
            .str = fmt_str,
        };
    }

    const TimeFmt = struct {
        time: Time,
        kind: FmtKind,
        str: []const u8,

        pub fn format(self: TimeFmt, writer: *std.Io.Writer) !void {
            switch (self.kind) {
                .gofmt => self.time.gofmt(writer, self.str) catch return error.WriteFailed,
                .strftime => self.time.strftime(writer, self.str) catch return error.WriteFailed,
            }
        }
    };

    /// Format time using strftime(3) specified, eg %Y-%m-%dT%H:%M:%S
    pub fn strftime(self: Time, writer: *std.Io.Writer, fmt: []const u8) !void {
        const inst = self.instant();
        var i: usize = 0;
        while (i < fmt.len) {
            const last = i;
            i = std.mem.indexOfScalarPos(u8, fmt, i, '%') orelse {
                try writer.writeAll(fmt[i..]);
                i = fmt.len;
                break;
            };
            if (i + 1 >= fmt.len) return error.InvalidFormat;

            try writer.writeAll(fmt[last..i]);
            defer i = i + 2;
            const b = fmt[i + 1];
            switch (b) {
                '%' => try writer.writeByte('%'),
                'a' => {
                    const days = daysFromCivil(
                        .{ .year = self.year, .month = self.month, .day = self.day },
                    );
                    const weekday = weekdayFromDays(days);
                    try writer.writeAll(weekday.shortName());
                },
                'A' => {
                    const days = daysFromCivil(
                        .{ .year = self.year, .month = self.month, .day = self.day },
                    );
                    const weekday = weekdayFromDays(days);
                    try writer.writeAll(weekday.name());
                },
                'b', 'h' => try writer.writeAll(self.month.shortName()),
                'B' => try writer.writeAll(self.month.name()),
                'c' => try self.strftime(writer, "%a %b %e %H:%M:%S %Y"), // locale specific
                'C' => {
                    if (self.year > 9999 or self.year < -9999) return error.Overflow;
                    var buf: [5]u8 = undefined;
                    // year is an i64, which gets printed with a + or a -
                    _ = try std.fmt.bufPrint(&buf, "{d:0>4}", .{self.year});
                    try writer.writeAll(buf[1..3]);
                },
                'd' => try writer.print("{d:0>2}", .{self.day}),
                'D' => try self.strftime(writer, "%m/%d/%y"),
                'e' => try writer.print("{d: >2}", .{self.day}),
                'f' => try writer.print("{d:0>3}{d:0>3}", .{ self.millisecond, self.microsecond }),
                'F' => try self.strftime(writer, "%Y-%m-%d"),
                'G', 'g', 'V' => {
                    const days = daysFromCivil(
                        .{ .year = self.year, .month = self.month, .day = self.day },
                    );
                    const iso = isoWeekFromDays(days);
                    switch (b) {
                        'G' => try writer.print("{d}", .{iso.year}),
                        'g' => try writer.print("{d:0>2}", .{@abs(iso.year) % 100}),
                        else => try writer.print("{d:0>2}", .{iso.week}),
                    }
                },
                'H' => try writer.print("{d:0>2}", .{self.hour}),
                'I' => {
                    switch (self.hour) {
                        0 => try writer.writeAll("12"),
                        1...12 => try writer.print("{d:0>2}", .{self.hour}),
                        else => try writer.print("{d:0>2}", .{self.hour - 12}),
                    }
                },
                'j' => {
                    const before_month = self.month.daysBefore(self.year);
                    try writer.print("{d:0>3}", .{self.day + before_month});
                },
                'k' => try writer.print("{d}", .{self.hour}),
                'l' => {
                    switch (self.hour) {
                        0 => try writer.writeAll("12"),
                        1...12 => try writer.print("{d}", .{self.hour}),
                        else => try writer.print("{d}", .{self.hour - 12}),
                    }
                },
                'm' => try writer.print("{d:0>2}", .{@backingInt(self.month)}),
                'M' => try writer.print("{d:0>2}", .{self.minute}),
                'n' => try writer.writeByte('\n'),
                'O' => return error.UnsupportedSpecifier,
                'p' => {
                    if (self.hour >= 12)
                        try writer.writeAll("PM")
                    else
                        try writer.writeAll("AM");
                },
                'P' => {
                    if (self.hour >= 12)
                        try writer.writeAll("pm")
                    else
                        try writer.writeAll("am");
                },
                'r' => try self.strftime(writer, "%I:%M:%S %p"),
                'R' => try self.strftime(writer, "%H:%M"),
                's' => try writer.print("{d}", .{inst.unixTimestamp()}),
                'S' => try writer.print("{d:0>2}", .{self.second}),
                't' => try writer.writeByte('\t'),
                'T' => try self.strftime(writer, "%H:%M:%S"),
                'u' => {
                    const days = daysFromCivil(
                        .{ .year = self.year, .month = self.month, .day = self.day },
                    );
                    const weekday = weekdayFromDays(days);
                    switch (weekday) {
                        .sun => try writer.writeByte('7'),
                        else => try writer.writeByte(@as(u8, @backingInt(weekday)) + 0x30),
                    }
                },
                'U' => {
                    const day_of_year = self.day + self.month.daysBefore(self.year);
                    // find the date of the first sunday
                    const weekd_jan_1 = blk: {
                        const jan_1: Date = .{ .year = self.year, .month = .jan, .day = 1 };
                        const days = daysFromCivil(jan_1);
                        break :blk weekdayFromDays(days);
                    };
                    // Day of year of first sunday. This represents the start of week 1
                    const first_sunday = switch (weekd_jan_1) {
                        .sun => 1,
                        else => 7 - @backingInt(weekd_jan_1) + 1,
                    };
                    if (day_of_year < first_sunday)
                        try writer.writeAll("00")
                    else
                        try writer.print("{d:0>2}", .{(day_of_year + 7 - first_sunday) / 7});
                },
                'w' => {
                    const days = daysFromCivil(
                        .{ .year = self.year, .month = self.month, .day = self.day },
                    );
                    const weekday = weekdayFromDays(days);
                    try writer.writeByte(@as(u8, @backingInt(weekday)) + 0x30);
                },
                'W' => {
                    const day_of_year = self.day + self.month.daysBefore(self.year);
                    // find the date of the first sunday
                    const weekd_jan_1 = blk: {
                        const jan_1: Date = .{ .year = self.year, .month = .jan, .day = 1 };
                        const days = daysFromCivil(jan_1);
                        break :blk weekdayFromDays(days);
                    };
                    // Day of year of first sunday. This represents the start of week 1
                    const first_monday = switch (weekd_jan_1) {
                        .sun => 2,
                        .mon => 1,
                        else => 7 - @backingInt(weekd_jan_1) + 2,
                    };
                    if (day_of_year < first_monday)
                        try writer.writeAll("00")
                    else
                        try writer.print("{d:0>2}", .{(day_of_year + 7 - first_monday) / 7});
                },
                'x' => try self.strftime(writer, "%m/%d/%y"),
                'X' => try self.strftime(writer, "%H:%M:%S"),
                'y' => {
                    var buf: [16]u8 = undefined;
                    _ = try std.fmt.bufPrint(&buf, "{d:0>16}", .{self.year});
                    try writer.writeAll(buf[14..16]);
                },
                'Y' => try writer.print("{d}", .{self.year}),
                'z' => {
                    const hours = absHoursFromSeconds(self.offset);
                    const minutes = absMinutesFromSeconds(self.offset);
                    if (self.offset < 0)
                        try writer.print("-{d:0>2}{d:0>2}", .{ hours, minutes })
                    else
                        try writer.print("+{d:0>2}{d:0>2}", .{ hours, minutes });
                },
                'Z' => try writer.writeAll(self.designation),
                else => return error.UnknownSpecifier,
            }
        }
    }

    /// Format using golang magic date format.
    pub fn gofmt(self: Time, writer: *std.Io.Writer, fmt: []const u8) !void {
        var i: usize = 0;
        while (i < fmt.len) : (i += 1) {
            const b = fmt[i];
            switch (b) {
                'J' => { // Jan, January
                    if (std.mem.startsWith(u8, fmt[i..], "January")) {
                        try writer.writeAll(self.month.name());
                        i += 6;
                    } else if (std.mem.startsWith(u8, fmt[i..], "Jan")) {
                        try writer.writeAll(self.month.shortName());
                        i += 2;
                    } else try writer.writeByte(b);
                },
                'M' => { // Monday, Mon, MST
                    if (std.mem.startsWith(u8, fmt[i..], "Monday")) {
                        const days = daysFromCivil(
                            .{ .year = self.year, .month = self.month, .day = self.day },
                        );
                        const weekday = weekdayFromDays(days);
                        try writer.writeAll(weekday.name());
                        i += 5;
                    } else if (std.mem.startsWith(u8, fmt[i..], "Mon")) {
                        if (i + 3 >= fmt.len) {
                            const days = daysFromCivil(
                                .{ .year = self.year, .month = self.month, .day = self.day },
                            );
                            const weekday = weekdayFromDays(days);
                            try writer.writeAll(weekday.shortName());
                            i += 2;
                        } else if (!std.ascii.isLower(fmt[i + 3])) {
                            // We only write "Mon" if the next char is *not* a lowercase
                            const days = daysFromCivil(
                                .{ .year = self.year, .month = self.month, .day = self.day },
                            );
                            const weekday = weekdayFromDays(days);
                            try writer.writeAll(weekday.shortName());
                            i += 2;
                        }
                    } else if (std.mem.startsWith(u8, fmt[i..], "MST")) {
                        try writer.writeAll(self.designation);
                        i += 2;
                    } else try writer.writeByte(b);
                },
                '0' => { // 01, 02, 03, 04, 05, 06, 002
                    if (i == fmt.len - 1) {
                        try writer.writeByte(b);
                        continue;
                    }
                    i += 1;
                    const b2 = fmt[i];
                    switch (b2) {
                        '1' => try writer.print("{d:0>2}", .{@backingInt(self.month)}),
                        '2' => try writer.print("{d:0>2}", .{self.day}),
                        '3' => {
                            if (self.hour == 0)
                                try writer.writeAll("12")
                            else if (self.hour > 12)
                                try writer.print("{d:0>2}", .{self.hour - 12})
                            else
                                try writer.print("{d:0>2}", .{self.hour});
                        },
                        '4' => try writer.print("{d:0>2}", .{self.minute}),
                        '5' => try writer.print("{d:0>2}", .{self.second}),
                        '6' => {
                            var buf: [16]u8 = undefined;
                            _ = try std.fmt.bufPrint(&buf, "{d:0>16}", .{self.year});
                            try writer.writeAll(buf[14..16]);
                        },
                        else => {
                            if (std.mem.startsWith(u8, fmt[i..], "02")) {
                                i += 1;
                                const before_month = self.month.daysBefore(self.year);
                                try writer.print("{d:0>3}", .{self.day + before_month});
                            } else {
                                try writer.writeByte(b);
                                try writer.writeByte(b2);
                            }
                        },
                    }
                },
                '1' => { // 15, 1
                    if (std.mem.startsWith(u8, fmt[i..], "15")) {
                        i += 1;
                        try writer.print("{d:0>2}", .{self.hour});
                    } else {
                        try writer.print("{d}", .{@backingInt(self.month)});
                    }
                },
                '2' => { // 2006, 2
                    if (std.mem.startsWith(u8, fmt[i..], "2006")) {
                        i += 3;
                        if (self.year < 0)
                            try writer.print("{d}", .{self.year})
                        else
                            try writer.print("{d}", .{@as(u32, @intCast(self.year))});
                    } else try writer.print("{d}", .{self.day});
                },
                '_' => { // _2, __2
                    if (std.mem.startsWith(u8, fmt[i..], "_2")) {
                        i += 1;
                        try writer.print("{d: >2}", .{self.day});
                    } else if (std.mem.startsWith(u8, fmt[i..], "__2")) {
                        i += 2;
                        const before_month = self.month.daysBefore(self.year);
                        try writer.print("{d: >3}", .{self.day + before_month});
                    } else try writer.writeByte(b);
                },
                '3' => {
                    if (self.hour == 0)
                        try writer.writeAll("12")
                    else if (self.hour > 12)
                        try writer.print("{d}", .{self.hour - 12})
                    else
                        try writer.print("{d}", .{self.hour});
                },
                '4' => try writer.print("{d}", .{self.minute}),
                '5' => try writer.print("{d}", .{self.second}),
                'P' => {
                    if (i + 1 < fmt.len and fmt[i + 1] == 'M') {
                        i += 1;
                        if (self.hour >= 12)
                            try writer.writeAll("PM")
                        else
                            try writer.writeAll("AM");
                    } else try writer.writeByte(b);
                },
                'p' => {
                    if (i + 1 < fmt.len and fmt[i + 1] == 'm') {
                        i += 1;
                        if (self.hour >= 12)
                            try writer.writeAll("pm")
                        else
                            try writer.writeAll("am");
                    } else try writer.writeByte(b);
                },
                '-', 'Z' => { // -070000, -07:00:00, -0700, -07:00, -07
                    if (i == fmt.len - 1) {
                        try writer.writeByte(b);
                        continue;
                    }
                    if (std.mem.startsWith(u8, fmt[i + 1 ..], "070000")) {
                        i += 6;
                        if (self.offset == 0 and b == 'Z') {
                            try writer.writeByte('Z');
                            continue;
                        }
                        const hours = absHoursFromSeconds(self.offset);
                        const minutes = absMinutesFromSeconds(self.offset);
                        const seconds = absSecondsFromSeconds(self.offset);
                        const sign: u8 = if (self.offset < 0) '-' else '+';
                        try writer.print("{c}{d:0>2}{d:0>2}{d:0>2}", .{ sign, hours, minutes, seconds });
                    } else if (std.mem.startsWith(u8, fmt[i + 1 ..], "07:00:00")) {
                        i += 8;
                        if (self.offset == 0 and b == 'Z') {
                            try writer.writeByte('Z');
                            continue;
                        }
                        const hours = absHoursFromSeconds(self.offset);
                        const minutes = absMinutesFromSeconds(self.offset);
                        const seconds = absSecondsFromSeconds(self.offset);
                        const sign: u8 = if (self.offset < 0) '-' else '+';
                        try writer.print("{c}{d:0>2}:{d:0>2}:{d:0>2}", .{ sign, hours, minutes, seconds });
                    } else if (std.mem.startsWith(u8, fmt[i + 1 ..], "0700")) {
                        i += 4;
                        if (self.offset == 0 and b == 'Z') {
                            try writer.writeByte('Z');
                            continue;
                        }
                        const hours = absHoursFromSeconds(self.offset);
                        const minutes = absMinutesFromSeconds(self.offset);
                        const sign: u8 = if (self.offset < 0) '-' else '+';
                        try writer.print("{c}{d:0>2}{d:0>2}", .{ sign, hours, minutes });
                    } else if (std.mem.startsWith(u8, fmt[i + 1 ..], "07:00")) {
                        i += 5;
                        if (self.offset == 0 and b == 'Z') {
                            try writer.writeByte('Z');
                            continue;
                        }
                        const hours = absHoursFromSeconds(self.offset);
                        const minutes = absMinutesFromSeconds(self.offset);
                        const sign: u8 = if (self.offset < 0) '-' else '+';
                        try writer.print("{c}{d:0>2}:{d:0>2}", .{ sign, hours, minutes });
                    } else if (std.mem.startsWith(u8, fmt[i + 1 ..], "07")) {
                        i += 2;
                        if (self.offset == 0 and b == 'Z') {
                            try writer.writeByte('Z');
                            continue;
                        }
                        const hours = absHoursFromSeconds(self.offset);
                        const sign: u8 = if (self.offset < 0) '-' else '+';
                        try writer.print("{c}{d:0>2}", .{ sign, hours });
                    } else try writer.writeByte(b);
                },
                '.', ',' => { // ,000, or .000, or ,999, or .999 - repeated digits for fractional seconds.
                    try writer.writeByte(b);

                    if (i == fmt.len - 1) continue;

                    const c = fmt[i + 1];
                    switch (c) {
                        '0' => {
                            var n: usize = 0;
                            const j: usize = i + 1;
                            while (j + n < fmt.len and fmt[j + n] == '0') : (n += 1) {}

                            // If we ended on a digit, it wasn't a 0. That means this was not a
                            // valid fractional second
                            if (j + n < fmt.len and std.ascii.isDigit(fmt[j + n])) continue;
                            i += j + n;

                            var buf: [9]u8 = undefined;
                            const str = try std.fmt.bufPrint(
                                &buf,
                                "{d:0>3}{d:0>3}{d:0>3}",
                                .{ self.millisecond, self.microsecond, self.nanosecond },
                            );
                            try writer.writeAll(str[0..@min(n, str.len)]);
                            if (n > str.len)
                                try writer.splatByteAll('0', n - str.len);
                        },
                        '9' => {
                            var n: usize = 0;
                            const j: usize = i + 1;
                            while (j + n < fmt.len and fmt[j + n] == '9') : (n += 1) {}

                            // If we ended on a digit, it wasn't a 0. That means this was not a
                            // valid fractional second
                            if (j + n < fmt.len and std.ascii.isDigit(fmt[j + n])) continue;
                            i += j + n;

                            var buf: [9]u8 = undefined;
                            const str = try std.fmt.bufPrint(
                                &buf,
                                "{d:0>3}{d:0>3}{d:0>3}",
                                .{ self.millisecond, self.microsecond, self.nanosecond },
                            );

                            var iter = std.mem.reverseIterator(str[0..@min(n, str.len)]);
                            var last_non_zero = @min(n, str.len);
                            while (iter.next()) |d| {
                                if (d != '0') break;
                                last_non_zero -= 1;
                            }
                            try writer.writeAll(str[0..last_non_zero]);
                        },
                        else => continue,
                    }
                },
                'N' => {
                    if (std.mem.startsWith(u8, fmt[i..], "ND")) {
                        i += 1;
                        switch (self.day) {
                            0, 4...20, 24...30 => try writer.writeAll("TH"),
                            1, 21, 31 => try writer.writeAll("ST"),
                            2, 22 => try writer.writeAll("ND"),
                            3, 23 => try writer.writeAll("RD"),
                        }
                    } else try writer.writeByte(b);
                },
                'n' => {
                    if (std.mem.startsWith(u8, fmt[i..], "nd")) {
                        i += 1;
                        switch (self.day) {
                            0, 4...20, 24...30 => try writer.writeAll("th"),
                            1, 21, 31 => try writer.writeAll("st"),
                            2, 22 => try writer.writeAll("nd"),
                            3, 23 => try writer.writeAll("rd"),
                        }
                    } else try writer.writeByte(b);
                },
                else => try writer.writeByte(b),
            }
        }
    }

    fn absHoursFromSeconds(seconds: Seconds) u32 {
        if (seconds < 0)
            return @intCast(@divTrunc(-seconds, 60 * 60))
        else
            return @intCast(@divTrunc(seconds, 60 * 60));
    }

    fn absMinutesFromSeconds(seconds: Seconds) u32 {
        const hours = absHoursFromSeconds(seconds);
        if (seconds < 0)
            return @intCast(@divTrunc((-seconds) - hours * 3600, 60))
        else
            return @intCast(@divTrunc(seconds - hours * 3600, 60));
    }

    fn absSecondsFromSeconds(seconds: Seconds) u32 {
        const hours = absHoursFromSeconds(seconds);
        const minutes = absMinutesFromSeconds(seconds);
        if (seconds < 0)
            return @intCast(@divTrunc((-seconds) - hours * 3600 - minutes * 60, 1))
        else
            return @intCast(@divTrunc(seconds - hours * 3600 - minutes * 60, 1));
    }

    pub fn compare(self: Time, time: Time) TimeComparison {
        const self_instant = self.instant();
        const time_instant = time.instant();

        if (self_instant.timestamp > time_instant.timestamp) {
            return .after;
        } else if (self_instant.timestamp < time_instant.timestamp) {
            return .before;
        } else {
            return .equal;
        }
    }

    pub fn after(self: Time, time: Time) bool {
        const self_instant = self.instant();
        const time_instant = time.instant();
        return self_instant.timestamp > time_instant.timestamp;
    }

    pub fn before(self: Time, time: Time) bool {
        const self_instant = self.instant();
        const time_instant = time.instant();
        return self_instant.timestamp < time_instant.timestamp;
    }

    pub fn eql(self: Time, time: Time) bool {
        const self_instant = self.instant();
        const time_instant = time.instant();
        return self_instant.timestamp == time_instant.timestamp;
    }
};

/// Returns the number of days since the Unix epoch. timestamp should be the number of seconds from
/// the Unix epoch
pub fn daysSinceEpoch(timestamp: Seconds) Days {
    return @intCast(@divFloor(timestamp, s_per_day));
}

test "days since epoch" {
    try std.testing.expectEqual(0, daysSinceEpoch(0));
    try std.testing.expectEqual(0, daysSinceEpoch(1));
    try std.testing.expectEqual(-1, daysSinceEpoch(-1));
    try std.testing.expectEqual(-2, daysSinceEpoch(-(s_per_day + 1)));
    try std.testing.expectEqual(1, daysSinceEpoch(s_per_day + 1));
    try std.testing.expectEqual(19797, daysSinceEpoch(1710523947));
}

pub fn isLeapYear(year: i32) bool {
    // Neri/Schneider algorithm
    const d: i32 = if (@mod(year, 100) != 0) 4 else 16;
    return (year & (d - 1)) == 0;
}

/// Returns the weekday given a number of days since the Unix epoch.
/// https://www.benjoffe.com/fast-day-of-week
pub fn weekdayFromDays(days: Days) Weekday {
    const multiplier: u32 = (1 << 32) / 7;
    const rotation: u32 = 0x95000000;
    const product = @as(u32, @bitCast(days)) *% multiplier +% rotation;
    const correction: u32 = @bitCast((days >> 1) + (days >> 4));
    return @fromBackingInt(@intCast((product +% correction) >> 29));
}

test "weekdayFromDays" {
    try std.testing.expectEqual(.thu, weekdayFromDays(0));
    try std.testing.expectEqual(.sat, weekdayFromDays(-5));
    try std.testing.expectEqual(.wed, weekdayFromDays(-8));
    try std.testing.expectEqual(.tue, weekdayFromDays(std.math.minInt(Days)));
    try std.testing.expectEqual(.fri, weekdayFromDays(std.math.maxInt(Days)));

    const ranges = [_][2]Days{
        .{ std.math.minInt(Days), std.math.minInt(Days) + 10_000 },
        .{ -10_000, 10_000 },
        .{ std.math.maxInt(Days) - 10_000, std.math.maxInt(Days) },
    };
    for (ranges) |range| {
        var days = range[0];
        while (true) : (days += 1) {
            const expected: u3 = @intCast(@mod(@as(i64, days) + 4, 7));
            try std.testing.expectEqual(@as(Weekday, @fromBackingInt(expected)), weekdayFromDays(days));
            if (days == range[1]) break;
        }
    }
}

pub const IsoWeek = struct {
    /// ISO week-numbering year. Differs from the calendar year for some dates near January 1st
    year: i32,
    week: u6, // 1-53
};

/// Returns the ISO 8601 week given a number of days since the Unix epoch. A week belongs to the
/// year that contains its Thursday.
/// https://www.benjoffe.com/fast-iso-week-date
pub fn isoWeekFromDays(days: Days) IsoWeek {
    const weekday: Days = @backingInt(weekdayFromDays(days));
    const iso_weekday = if (weekday == 0) 7 else weekday;
    const thursday = civilFromDays(days + (4 - iso_weekday));
    const day_of_year: u32 = thursday.month.daysBefore(thursday.year) + thursday.day;
    return .{
        .year = thursday.year,
        // (day_of_year - 1) / 7 + 1
        .week = @intCast((day_of_year + 7) * 73 / 512),
    };
}

/// Returns the number of days since the Unix epoch for a weekday in an ISO 8601 week
/// https://www.benjoffe.com/fast-iso-week-date
pub fn daysFromIsoWeek(iso: IsoWeek, weekday: Weekday) Days {
    // Enough 400 year eras to make every year in the range of Days positive
    const eras = 14_704;
    const shift = eras * 146_097 + 722_089;
    const year: u32 = @intCast(@as(i64, iso.year) + eras * 400);

    // January 4th is always in week 1. Its weekday is folded into the constants
    const cen = (year - 1) / 100;
    const year_days = (@as(u64, year + 7) * 1461 >> 2) - cen + (cen >> 2);
    // year_days % 7. The 64 bit multiplier keeps this exact for the whole range
    const multiplier: u64 = (1 << 64) / 7 + 1;
    const remainder = (year_days *% multiplier) >> 61;

    const iso_weekday: u32 = if (weekday == .sun) 7 else @backingInt(weekday);
    const days = year_days - remainder + 7 * @as(u32, iso.week) + iso_weekday;
    return @intCast(@as(i64, @intCast(days)) - shift);
}

test "daysFromIsoWeek" {
    // Round trip one full 400 year cycle and both ends of the range
    const ranges = [_][2]Days{
        .{ std.math.minInt(Days), std.math.minInt(Days) + 1000 },
        .{ -146_097, 1000 },
        .{ std.math.maxInt(Days) - 1000, std.math.maxInt(Days) },
    };
    for (ranges) |range| {
        var days = range[0];
        while (true) : (days += 1) {
            try std.testing.expectEqual(days, daysFromIsoWeek(isoWeekFromDays(days), weekdayFromDays(days)));
            if (days == range[1]) break;
        }
    }
}

/// Returns true if the ISO 8601 week-numbering year has 53 weeks instead of 52. The constants fit
/// the pattern of long years, which repeats every 400 years.
/// https://www.benjoffe.com/fast-iso-week-date
pub fn isLongIsoYear(year: i32) bool {
    const year_step = 11680;
    // Floor division by 100: https://www.benjoffe.com/fast-floordiv
    const cen: i32 = @intCast((@as(i64, year) * 1374389535 + 687144960) >> 37);
    const phase: u32 = @bitCast(cen + 8 * (cen >> 2) + 126);
    return @as(u16, @truncate(@as(u32, @bitCast(year)) *% year_step +% phase *% 58496)) < year_step;
}

test "isLongIsoYear" {
    // December 28th is always in the last week of its ISO year
    var year: i32 = -400;
    while (year < 2400) : (year += 1) {
        const last = isoWeekFromDays(daysFromCivil(.{ .year = year, .month = .dec, .day = 28 }));
        try std.testing.expectEqual(last.week == 53, isLongIsoYear(year));
    }
}

test "isoWeekFromDays" {
    const cases = [_]struct { Date, IsoWeek }{
        // Thursday January 1st starts a 53 week year
        .{ .{ .year = 2025, .month = .dec, .day = 28 }, .{ .year = 2025, .week = 52 } },
        .{ .{ .year = 2025, .month = .dec, .day = 29 }, .{ .year = 2026, .week = 1 } },
        .{ .{ .year = 2026, .month = .dec, .day = 23 }, .{ .year = 2026, .week = 52 } },
        .{ .{ .year = 2027, .month = .jan, .day = 3 }, .{ .year = 2026, .week = 53 } },
        .{ .{ .year = 2027, .month = .jan, .day = 4 }, .{ .year = 2027, .week = 1 } },
        // A leap year that starts on Wednesday also has 53 weeks
        .{ .{ .year = 2020, .month = .dec, .day = 31 }, .{ .year = 2020, .week = 53 } },
        // Sunday January 1st belongs to a 52 week year
        .{ .{ .year = 2023, .month = .jan, .day = 1 }, .{ .year = 2022, .week = 52 } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], isoWeekFromDays(daysFromCivil(case[0])));
    }

    // The nearest Thursday is in range for every representable day
    _ = isoWeekFromDays(std.math.minInt(Days));
    _ = isoWeekFromDays(std.math.maxInt(Days));
}

/// Ben Joffe's very fast 64-bit date algorithm
/// https://www.benjoffe.com/fast-date-64
pub fn civilFromDays(days: Days) Date {
    const is_arm = builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .arm;

    const eras: u64 = 4726498270;
    const d_shift: u64 = 146097 * eras - 719469;
    const y_shift: u64 = 400 * eras - 1;
    const scale: u64 = if (is_arm) 1 else 32;
    const shift_0: u64 = 30556 * scale;
    const shift_1: u64 = 5980 * scale;
    const c1: u64 = 505054698555331;
    const c2: u64 = 50504432782230121;
    const c3: u64 = 8619973866219416 * 32 / scale;

    // Adjust for 100/400 leap year rule, reverse day count
    const rev: u64 = d_shift -% @as(u64, @bitCast(@as(i64, days)));
    const cen: u64 = @truncate(@as(u128, c1) * rev >> 64);
    const jul: u64 = rev +% cen -% cen / 4;

    // Determine year and year-part
    const num: u128 = @as(u128, c2) * jul;
    const yrs: u64 = y_shift -% @as(u64, @truncate(num >> 64));
    const low: u64 = @truncate(num);
    const ypt: u64 = @truncate(@as(u128, 24451 * scale) * low >> 64);

    // Year-modulo-bitshift for leap years
    const bump: u64, const shift: u64, const month: u64 = if (is_arm) blk: {
        const s: u64 = shift_0;
        const n: u64 = (yrs % 4) * (16 * scale) +% s -% ypt;
        const m: u64 = n / (2048 * scale);
        break :blk .{ if (m > 12) 1 else 0, s, if (m > 12) m - 12 else m };
    } else blk: {
        const b: u64 = if (ypt < 3952 * scale) 1 else 0;
        const s: u64 = if (b == 1) shift_1 else shift_0;
        const n: u64 = (yrs % 4) * (16 * scale) +% s -% ypt;
        break :blk .{ b, s, n / (2048 * scale) };
    };

    const n: u64 = (yrs % 4) * (16 * scale) +% shift -% ypt;
    const day: u64 = @truncate(@as(u128, c3) * (n % (2048 * scale)) >> 64);

    return .{
        .year = @intCast(@as(i64, @bitCast(yrs)) + @as(i64, @intCast(bump))),
        .month = @fromBackingInt(@intCast(month)),
        .day = @intCast(day + 1),
    };
}

test "civilFromDays" {
    // trigger a doe and yoe range asserts if the era is not computed correctly
    try std.testing.expectEqual(0, civilFromDays(-719469).year);
    try std.testing.expectEqual(1970, civilFromDays(0).year);
}

/// Ben Joffe's fast overflow-safe inverse function
/// https://www.benjoffe.com/fast-date-64
pub fn daysFromCivil(date: Date) Days {
    const month: u32 = @backingInt(date.month);
    const bump: u32 = if (month <= 2) 1 else 0;
    const yrs: u32 = @bitCast(date.year +% 5880000 - @as(i32, @intCast(bump)));
    const cen: u32 = yrs / 100;
    const shift: i32 = if (bump == 1) 8829 else -2919;

    const year_days: u32 = yrs * 365 + yrs / 4 - cen + cen / 4;
    const month_days: u32 = @bitCast(@divFloor(979 * @as(i32, @intCast(month)) + shift, 32));
    return @bitCast(year_days +% month_days +% date.day -% 2148345369);
}

test "daysFromCivil" {
    // -1 is not a leap year, so Feb 28th and Mar 1st should be 1 day apart
    try std.testing.expectEqual(false, isLeapYear(-1));
    try std.testing.expectEqual(
        1,
        daysFromCivil(.{ .year = -1, .month = .mar, .day = 1 }) -
            daysFromCivil(.{ .year = -1, .month = .feb, .day = 28 }),
    );

    try std.testing.expectEqual(-719893, daysFromCivil(.{ .year = -1, .month = .jan, .day = 1 }));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("timezone.zig");
}

test "local returns UTC when TZ is empty" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const local_tz = try local(std.testing.allocator, std.testing.io, .{ .tz = "" });
    defer local_tz.deinit();

    try std.testing.expectEqualStrings("UTC", local_tz.fixed.name);
    try std.testing.expectEqual(0, local_tz.fixed.offset);
    try std.testing.expectEqual(false, local_tz.fixed.is_dst);
}

test "fmtStrftime" {
    var buf: [128]u8 = undefined;
    const epoch = instant(.{ .unix_timestamp = 0 }, &utc);
    const time = epoch.time();

    var writer = std.Io.Writer.fixed(&buf);

    try std.testing.expectError(error.InvalidFormat, time.strftime(&writer, "no trailing lone percent %"));

    writer.end = 0;
    try time.strftime(&writer, "%%");
    try std.testing.expectEqualStrings("%", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%a %A %b %B %c %C");
    try std.testing.expectEqualStrings("Thu Thursday Jan January Thu Jan  1 00:00:00 1970 19", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%d %D %e %F %h");
    try std.testing.expectEqualStrings("01 01/01/70  1 1970-01-01 Jan", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%H %I %j %k %l %m %M");
    try std.testing.expectEqualStrings("00 12 001 0 12 01 00", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%p %P %r %R %s %S");
    try std.testing.expectEqualStrings("AM am 12:00:00 AM 00:00 0 00", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%T %u");
    try std.testing.expectEqualStrings("00:00:00 4", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%U");
    try std.testing.expectEqualStrings("00", writer.buffered());

    writer.end = 0;
    const d2 = (try time.instant().add(.{ .days = 3 })).time();
    try d2.strftime(&writer, "%U");
    try std.testing.expectEqualStrings("01", writer.buffered());

    writer.end = 0;
    try time.strftime(&writer, "%w %W %x %X %y %Y %z %Z");
    try std.testing.expectEqualStrings("4 00 01/01/70 00:00:00 70 1970 +0000 UTC", writer.buffered());

    writer.end = 0;
    const new_year: Time = .{ .year = 2010, .month = .jan, .day = 3 };
    try new_year.strftime(&writer, "%Y %G-W%V-%u %g");
    try std.testing.expectEqualStrings("2010 2009-W53-7 09", writer.buffered());

    writer.end = 0;
    var d3 = time;
    d3.offset = -3600;
    try d3.strftime(&writer, "%z");
    try std.testing.expectEqualStrings("-0100", writer.buffered());
}

test "gofmt" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const time: Time = .{
        .year = 1970,
        .month = .feb,
        .day = 3,
        .designation = "UTC",
    };

    writer.end = 0;
    try time.gofmt(&writer, "Jan January J 01 02 03 04 05 06 002 Jan");
    try std.testing.expectEqualStrings("Feb February J 02 03 12 00 00 70 034 Feb", writer.buffered());

    writer.end = 0;
    try time.gofmt(&writer, "Mon Monday MST M 1 15 2 2006 _2 __2 Mon");
    try std.testing.expectEqualStrings("Tue Tuesday UTC M 2 00 3 1970  3  34 Tue", writer.buffered());

    writer.end = 0;
    try time.gofmt(&writer, "3 4 5");
    try std.testing.expectEqualStrings("12 0 0", writer.buffered());

    const time2: Time = .{
        .offset = 3661, // 1 hour, 1 minute, 1 second
        .millisecond = 123,
        .microsecond = 456,
        .nanosecond = 789,
    };

    writer.end = 0;
    try time2.gofmt(&writer, "-070000 -07:00:00 -0700 -07:00 -07 -00");
    try std.testing.expectEqualStrings("+010101 +01:01:01 +0101 +01:01 +01 -00", writer.buffered());

    writer.end = 0;
    try time2.gofmt(&writer, "Z070000 Z07:00:00 Z0700 Z07:00 Z07 Z00");
    try std.testing.expectEqualStrings("+010101 +01:01:01 +0101 +01:01 +01 Z00", writer.buffered());

    writer.end = 0;
    try time.gofmt(&writer, "Z070000 Z07:00:00 Z0700 Z07:00 Z07 Z00");
    try std.testing.expectEqualStrings("Z Z Z Z Z Z00", writer.buffered());

    writer.end = 0;
    try time2.gofmt(&writer, "frac .");
    try std.testing.expectEqualStrings("frac .", writer.buffered());

    writer.end = 0;
    try time2.gofmt(&writer, "frac .000000000");
    try std.testing.expectEqualStrings("frac .123456789", writer.buffered());

    writer.end = 0;
    try time2.gofmt(&writer, "frac .999999999");
    try std.testing.expectEqualStrings("frac .123456789", writer.buffered());

    writer.end = 0;
    try time2.gofmt(&writer, "frac .000000000000");
    try std.testing.expectEqualStrings("frac .123456789000", writer.buffered());

    writer.end = 0;
    try time2.gofmt(&writer, "frac .0000000");
    try std.testing.expectEqualStrings("frac .1234567", writer.buffered());

    const time3: Time = .{
        .offset = 3661, // 1 hour, 1 minute, 1 second
        .millisecond = 123,
        .microsecond = 456,
    };

    writer.end = 0;
    try time3.gofmt(&writer, "frac .999999999");
    try std.testing.expectEqualStrings("frac .123456", writer.buffered());
}

test "Time.timeFmt" {
    const time: Time = .{
        .year = 1970,
        .month = .feb,
        .day = 3,
        .designation = "UTC",
    };
    try std.testing.expectFmt(
        "Feb February J 02 03 12 00 00 70 034 Feb",
        "{f}",
        .{time.timeFmt(.gofmt, "Jan January J 01 02 03 04 05 06 002 Jan")},
    );

    try std.testing.expectFmt(
        "Tue Tuesday UTC M 2 00 3 1970  3  34 Tue",
        "{f}",
        .{time.timeFmt(.gofmt, "Mon Monday MST M 1 15 2 2006 _2 __2 Mon")},
    );

    try std.testing.expectFmt(
        "12 0 0",
        "{f}",
        .{time.timeFmt(.gofmt, "3 4 5")},
    );

    const time2: Time = .{
        .offset = 3661, // 1 hour, 1 minute, 1 second
        .millisecond = 123,
        .microsecond = 456,
        .nanosecond = 789,
    };

    try std.testing.expectFmt(
        "+010101 +01:01:01 +0101 +01:01 +01 -00",
        "{f}",
        .{time2.timeFmt(.gofmt, "-070000 -07:00:00 -0700 -07:00 -07 -00")},
    );

    try std.testing.expectFmt(
        "+010101 +01:01:01 +0101 +01:01 +01 Z00",
        "{f}",
        .{time2.timeFmt(.gofmt, "Z070000 Z07:00:00 Z0700 Z07:00 Z07 Z00")},
    );

    try std.testing.expectFmt(
        "Z Z Z Z Z Z00",
        "{f}",
        .{time.timeFmt(.gofmt, "Z070000 Z07:00:00 Z0700 Z07:00 Z07 Z00")},
    );

    try std.testing.expectFmt(
        "frac .",
        "{f}",
        .{time2.timeFmt(.gofmt, "frac .")},
    );

    const time3: Time = .{
        .offset = 3661, // 1 hour, 1 minute, 1 second
        .millisecond = 123,
        .microsecond = 456,
    };

    try std.testing.expectFmt(
        "frac .123456",
        "{f}",
        .{time3.timeFmt(.gofmt, "frac .999999999")},
    );

    const epoch = instant(.{ .unix_timestamp = 0 }, &utc);
    const time4 = epoch.time();

    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(error.WriteFailed, writer.print(
        "{f}",
        .{time4.timeFmt(.strftime, "no trailing lone percent %")},
    ));

    try std.testing.expectFmt(
        "%",
        "{f}",
        .{time4.timeFmt(.strftime, "%%")},
    );

    try std.testing.expectFmt(
        "Thu Thursday Jan January Thu Jan  1 00:00:00 1970 19",
        "{f}",
        .{time4.timeFmt(.strftime, "%a %A %b %B %c %C")},
    );

    try std.testing.expectFmt(
        "01 01/01/70  1 1970-01-01 Jan",
        "{f}",
        .{time4.timeFmt(.strftime, "%d %D %e %F %h")},
    );
}

test Instant {
    const zeit = @This();

    const alloc = std.testing.allocator;

    // Get an instant in time. The default gets "now" in UTC
    const now = instant(.{ .now = std.testing.io }, &utc);

    // Load our local timezone. This needs an allocator. Optionally pass in an
    // EnvConfig to support TZ and TZDIR environment variables
    const local_tz = try zeit.local(alloc, std.testing.io, .{});
    defer local_tz.deinit();

    // Convert our instant to a new timezone
    const now_local = now.in(&local_tz);

    // Generate date/time info for this instant
    const dt = now_local.time();

    // Print it out
    std.log.info("{}", .{dt});

    // zeit.Time{
    //    .year = 2024,
    //    .month = zeit.Month.mar,
    //    .day = 16,
    //    .hour = 8,
    //    .minute = 38,
    //    .second = 29,
    //    .millisecond = 496,
    //    .microsecond = 706,
    //    .nanosecond = 64
    //    .offset = -18000,
    // }

    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    // Format using strftime specifier. Format strings are not required to be comptime
    try dt.strftime(&discarding.writer, "%Y-%m-%d %H:%M:%S %Z");

    // Or...golang magic date specifiers. Format strings are not required to be comptime
    try dt.gofmt(&discarding.writer, "2006-01-02 15:04:05 MST");

    // Load an arbitrary location using IANA location syntax. The location name
    // comes from an enum which will automatically map IANA location names to
    // Windows names, as needed. Pass an optional EnvConfig to support TZDIR
    const vienna = try zeit.loadTimeZone(alloc, std.testing.io, .@"Europe/Vienna", .{});
    defer vienna.deinit();

    // Parse an Instant from an ISO8601 or RFC3339 string
    _ = try zeit.instantFromText(
        .iso8601,
        "2024-03-16T08:38:29.496-1200",
        &utc,
    );

    _ = try zeit.instantFromText(
        .rfc3339,
        "2024-03-16T08:38:29.496706064-1200",
        &utc,
    );
}

test "github.com/rockorager/zeit/issues/15" {
    // https://github.com/rockorager/zeit/issues/15
    const timestamp = 1732838300;
    const tz = try loadTimeZone(std.testing.allocator, std.testing.io, .@"Europe/Berlin", .{});
    defer tz.deinit();
    const inst = instant(.{ .unix_timestamp = timestamp }, &tz);
    const time = inst.time();

    try std.testing.expectEqual(timestamp, time.instant().unixTimestamp());

    try std.testing.expectEqual(2024, time.year);
    try std.testing.expectEqual(Month.nov, time.month);
    try std.testing.expectEqual(29, time.day);
    try std.testing.expectEqual(0, time.hour);
    try std.testing.expectEqual(58, time.minute);
    try std.testing.expectEqual(20, time.second);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try time.strftime(&aw.writer, "%a %A %u");
    try std.testing.expectEqualStrings("Fri Friday 5", aw.writer.buffered());

    aw.writer.end = 0;
    try time.gofmt(&aw.writer, "Mon Monday");
    try std.testing.expectEqualStrings("Fri Friday", aw.writer.buffered());
}

test "github.com/rockorager/zeit/issues/27" {
    // April 23, 2025
    const timestamp = 1745414170;
    const inst = instant(.{ .unix_timestamp = timestamp }, &utc);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const time = inst.time();

    try time.gofmt(&aw.writer, "02.01.2006");
    try std.testing.expectEqualStrings("23.04.2025", aw.writer.buffered());
}

test "github.com/rockorager/zeit/issues/24" {
    // April 23, 2025
    const timestamp = 1745414170;
    const inst = instant(.{ .unix_timestamp = timestamp }, &utc);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const time = inst.time();

    try time.gofmt(&aw.writer, "3pm MST");
    try std.testing.expectEqualStrings("1pm UTC", aw.writer.buffered());

    aw.writer.end = 0;
    try time.gofmt(&aw.writer, "3p MST");
    try std.testing.expectEqualStrings("1p UTC", aw.writer.buffered());
}

test "github.com/rockorager/zeit/issues/26" {
    // April 23, 2025
    const timestamp = 1745414170;
    const inst = instant(.{ .unix_timestamp = timestamp }, &utc);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const time = inst.time();

    try time.gofmt(&aw.writer, "02nd");
    try std.testing.expectEqualStrings("23rd", aw.writer.buffered());
    aw.writer.end = 0;

    try time.gofmt(&aw.writer, "02ND");
    try std.testing.expectEqualStrings("23RD", aw.writer.buffered());
}

test "bufPrintRFC3339Nano" {
    const Case = struct {
        timestamp: []const u8,
    };
    const cases = [_]Case{
        .{ .timestamp = "2023-01-15T23:45:51.123456789Z" },
        .{ .timestamp = "2023-01-15T23:45:51.000000789Z" },
        .{ .timestamp = "2023-01-15T00:00:00.000000000Z" },
        .{ .timestamp = "2023-01-15T00:00:00.001002003Z" },
    };
    for (cases) |case| {
        const iso = try instantFromText(
            .rfc3339,
            case.timestamp,
            &utc,
        );
        var timeBuf: [35]u8 = undefined;
        const time = try iso.time().bufPrint(&timeBuf, .rfc3339Nano);
        try std.testing.expectEqualStrings(case.timestamp, time);
    }
}

test "bufPrintRFC3339Nano with offset" {
    var timeBuf: [35]u8 = undefined;

    // positive offset +05:30
    const t1 = Time{
        .year = 2023,
        .month = .jan,
        .day = 15,
        .hour = 23,
        .minute = 45,
        .second = 51,
        .millisecond = 123,
        .microsecond = 456,
        .nanosecond = 789,
        .offset = 5 * 3600 + 30 * 60,
    };
    const s1 = try t1.bufPrint(&timeBuf, .rfc3339Nano);
    try std.testing.expectEqualStrings("2023-01-15T23:45:51.123456789+05:30", s1);

    // negative offset -08:00
    const t2 = Time{
        .year = 2023,
        .month = .jan,
        .day = 15,
        .hour = 23,
        .minute = 45,
        .second = 51,
        .millisecond = 123,
        .microsecond = 456,
        .nanosecond = 789,
        .offset = -(8 * 3600),
    };
    const s2 = try t2.bufPrint(&timeBuf, .rfc3339Nano);
    try std.testing.expectEqualStrings("2023-01-15T23:45:51.123456789-08:00", s2);
}
