const std = @import("std");
const ztsc = @import("ztsc");

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var app = try ztsc.App.init(arena.allocator());
    defer app.deinit();

    const args = try std.process.argsAlloc(arena.allocator());
    defer std.process.argsFree(arena.allocator(), args);

    if (args.len < 2) {
        std.debug.print("Usage: ztsc <source_directory> [--out-dir <output_directory>]\n", .{});
        return;
    }

    const src_dir = args[1];
    var out_dir = src_dir;

    if (args.len >= 4 and std.mem.eql(u8, args[2], "--out-dir")) {
        out_dir = args[3];
    }

    // Process all TypeScript files in the source directory
    var dir = try std.fs.cwd().openDir(src_dir, .{ .iterate = true });
    defer dir.close();

    var walker = try dir.walk(arena.allocator());
    defer walker.deinit();

    while (try walker.next()) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".ts")) {
            // Skip files in predist directory to avoid recursive processing
            if (std.mem.indexOf(u8, entry.path, "predist") != null) {
                continue;
            }
            
            const input_path = try std.fmt.allocPrint(arena.allocator(), "{s}/{s}", .{ src_dir, entry.path });
            defer arena.allocator().free(input_path);

            // Create output path in predist folder
            const output_path = try std.fmt.allocPrint(arena.allocator(), "{s}/predist/{s}", .{ out_dir, entry.path });
            defer arena.allocator().free(output_path);

            std.debug.print("Processing: {s} -> {s}\n", .{ input_path, output_path });
            app.processFile(input_path, output_path) catch |err| {
                std.debug.print("Error processing {s}: {}\n", .{ input_path, err });
            };
        }
    }
}
