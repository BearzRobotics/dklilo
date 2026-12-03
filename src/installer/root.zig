//! Installer modules, for the unit-test target.
pub const plan = @import("plan.zig");
pub const fat12 = @import("fat12.zig");
pub const genconfig = @import("genconfig.zig");
pub const addmissing = @import("addmissing.zig");
pub const arch = @import("arch.zig");
pub const bootvars = @import("bootvars.zig");
pub const blockinfo = @import("blockinfo.zig");
pub const mounts = @import("mounts.zig");
pub const safefile = @import("safefile.zig");
pub const pe = @import("pe.zig");
test {
    _ = plan;
    _ = fat12;
    _ = genconfig;
    _ = addmissing;
    _ = arch;
    _ = bootvars;
    _ = blockinfo;
    _ = mounts;
    _ = safefile;
    _ = pe;
}
