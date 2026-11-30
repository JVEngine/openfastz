//! openfastz: FIX/FAST (FIX Adapted for STreaming) codec and market-depth books.
pub const fast = @import("fast.zig");
pub const depth = @import("depth.zig");
pub const xml_templates = @import("xml_templates.zig");

test {
    _ = fast;
    _ = depth;
    _ = xml_templates;
}
