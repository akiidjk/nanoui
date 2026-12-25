//! The families looked for by name, in order, of those installed.
const android = @import("builtin").abi.isAndroid();

/// Families tried when the theme names none (or one not installed):
/// Android's own first there.
pub const sans = (if (android) [_][]const u8{"Roboto"} else [_][]const u8{}) ++ [_][]const u8{ "Inter", "Geist", "Segoe UI", "Noto Sans", "Cantarell", "Ubuntu", "DejaVu Sans", "Liberation Sans", "Arial", "Helvetica" };
pub const monos = (if (android) [_][]const u8{ "Droid Sans Mono", "Cutive Mono" } else [_][]const u8{}) ++ [_][]const u8{ "JetBrains Mono", "Geist Mono", "Cascadia Mono", "Consolas", "Noto Sans Mono", "DejaVu Sans Mono", "Ubuntu Mono", "Liberation Mono", "Menlo", "Courier New" };
/// Families a CJK string needs when the UI family has no glyph for it:
/// Windows, macOS and Linux each name theirs. Kept ahead of the symbol
/// fallbacks so a hanzi never lands in a partial-coverage font.
/// Android ships Noto Sans CJK only with CFF2 outlines, which are not read,
/// so its Noto Serif CJK is the last resort there.
const cjk = [_][]const u8{ "Microsoft YaHei UI", "Microsoft YaHei", "PingFang SC", "Hiragino Sans GB", "Noto Sans CJK SC", "Noto Sans SC", "Source Han Sans SC", "SimSun", "MS Gothic", "Noto Serif CJK SC", "Noto Serif CJK JP" };
/// Where characters a font lacks are looked for first.
pub const fallbacks = cjk ++ [_][]const u8{ "Noto Sans", "DejaVu Sans", "Segoe UI Symbol", "Noto Sans Symbols", "Noto Sans Symbols2", "Arial Unicode MS", "Symbola" };
