//! What dklilo concludes about UEFI Secure Boot. dklilo verifies no signature
//! itself: the firmware does, inside `LoadImage`. These rules decide when
//! dklilo has to restrict what can be done at its menu, and when a failure to
//! load an image means that the firmware refused it.
//!
//! UEFI Specification 2.10, section 3.3 (the global variables `SecureBoot`, 1
//! when the firmware is performing signature verification, and `SetupMode`, 1
//! when no platform key is enrolled) and section 7.4
//! (`LoadImage`: `EFI_ACCESS_DENIED` and `EFI_SECURITY_VIOLATION`).

const std = @import("std");
const Status = std.os.uefi.Status;

/// What reading the `SecureBoot` or `SetupMode` variable gave.
pub const Variable = union(enum) {
    value: []const u8,
    /// The firmware has no such variable: it knows no Secure Boot.
    absent,
    /// Reading it failed in some other way.
    unreadable,
};

/// Whether to behave as with Secure Boot on. Only a firmware that says it is
/// off, or has never heard of it, turns the restrictions off: an answer that
/// can't be understood counts as on.
pub fn enforcing(v: Variable) bool {
    return switch (v) {
        .absent => false,
        .unreadable => true,
        .value => |bytes| !(bytes.len == 1 and bytes[0] == 0),
    };
}

/// Whether the firmware says it is in Setup Mode, where keys can be enrolled
/// without being signed. It is only shown to the user: what is restricted
/// depends on `enforcing` alone, so an answer that can't be understood is not
/// reported as Setup Mode.
pub fn inSetupMode(v: Variable) bool {
    return switch (v) {
        .absent, .unreadable => false,
        .value => |bytes| bytes.len == 1 and bytes[0] == 1,
    };
}

/// Whether `status`, from loading or starting an image, says that the
/// firmware's security policy turned the image down.
pub fn isRefusal(secure_boot: bool, status: Status) bool {
    return secure_boot and (status == .access_denied or status == .security_violation);
}

/// Whether `LoadImage` made an image despite returning `status`. With
/// `EFI_SECURITY_VIOLATION` it does: the image must not be started, and has to
/// be unloaded.
pub fn leavesImageLoaded(status: Status) bool {
    return status == .security_violation;
}

const testing = std.testing;

test "only a plain no, or no variable at all, means off" {
    try testing.expect(!enforcing(.absent));
    try testing.expect(!enforcing(.{ .value = &.{0} }));
    try testing.expect(enforcing(.{ .value = &.{1} }));
    try testing.expect(enforcing(.unreadable));
    try testing.expect(enforcing(.{ .value = &.{2} }));
    try testing.expect(enforcing(.{ .value = &.{} }));
    try testing.expect(enforcing(.{ .value = &.{ 0, 0 } }));
}

test "only a plain yes is Setup Mode" {
    try testing.expect(inSetupMode(.{ .value = &.{1} }));
    try testing.expect(!inSetupMode(.{ .value = &.{0} }));
    try testing.expect(!inSetupMode(.{ .value = &.{2} }));
    try testing.expect(!inSetupMode(.{ .value = &.{} }));
    try testing.expect(!inSetupMode(.absent));
    try testing.expect(!inSetupMode(.unreadable));
}

test "which failures are the firmware refusing an image" {
    try testing.expect(isRefusal(true, .access_denied));
    try testing.expect(isRefusal(true, .security_violation));
    try testing.expect(!isRefusal(true, .load_error));
    try testing.expect(!isRefusal(false, .access_denied));
    try testing.expect(leavesImageLoaded(.security_violation));
    try testing.expect(!leavesImageLoaded(.access_denied));
}
