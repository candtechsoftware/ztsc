const std = @import("std");
const ts = @cImport({
    @cInclude("tree_sitter/api.h");
});

extern fn tree_sitter_typescript() *ts.TSLanguage;

pub const App = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    parser: *ts.TSParser,
    language: *const ts.TSLanguage,

    const ComptimeTransform = struct {
        start_byte: u32,
        end_byte: u32,
        replacement: []const u8,
        transform_type: enum {
            comptime_block,
            comptime_expression,
            comptime_enum,
            comptime_type,
            comptime_if,
            inline_function,
            inline_call,
        },
    };

    const InlineFunction = struct {
        name: []const u8,
        params: [][]const u8,
        body: []const u8,
        source: []const u8, // The source without "inline " prefix
        start_pos: usize,
        end_pos: usize,
    };

    const Symbol = struct {
        name: []const u8,
        kind: enum {
            variable,
            function,
            type_alias,
            interface,
            class,
            enum_member,
        },
        source_file: []const u8,
        declaration: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator) !App {
        const parser = ts.ts_parser_new() orelse return error.ParserInitFailed;
        const language = tree_sitter_typescript();

        if (!ts.ts_parser_set_language(parser, language)) {
            ts.ts_parser_delete(parser);
            return error.LanguageSetFailed;
        }

        return App{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .parser = parser,
            .language = language,
        };
    }

    pub fn deinit(self: *App) void {
        self.arena.deinit();
        ts.ts_parser_delete(self.parser);
    }

    pub fn processFile(self: *App, input_path: []const u8, output_path: []const u8) !void {
        const source_file = try std.fs.cwd().openFile(input_path, .{});
        defer source_file.close();

        const source = try source_file.readToEndAlloc(self.allocator, 1024 * 1024 * 10); // 10MB max
        defer self.allocator.free(source);

        const src_dir = std.fs.path.dirname(input_path) orelse ".";

        const transformed = try self.transformSource(source, src_dir);
        defer self.allocator.free(transformed);

        const output_dir = std.fs.path.dirname(output_path) orelse ".";
        std.fs.cwd().makePath(output_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };

        const output_file = try std.fs.cwd().createFile(output_path, .{});
        defer output_file.close();

        try output_file.writeAll(transformed);
    }

    fn buildSymbolTable(self: *App, src_dir: []const u8) !std.StringHashMap([]Symbol) {
        var symbol_table = std.StringHashMap([]Symbol).init(self.allocator);

        var src_directory = try std.fs.cwd().openDir(src_dir, .{ .iterate = true });
        defer src_directory.close();

        var walker = try src_directory.walk(self.allocator);
        defer walker.deinit();

        while (try walker.next()) |entry| {
            if (std.mem.indexOf(u8, entry.path, "node_modules") != null) continue;
            if (!std.mem.endsWith(u8, entry.path, ".ts") or std.mem.endsWith(u8, entry.path, ".d.ts")) continue;

            const file_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ src_dir, entry.path });
            defer self.allocator.free(file_path);

            const file = try std.fs.cwd().openFile(file_path, .{});
            defer file.close();

            const content = try file.readToEndAlloc(self.allocator, 1024 * 1024 * 10);
            defer self.allocator.free(content);

            var symbols = std.ArrayList(Symbol).init(self.allocator);
            try self.extractSymbols(content, entry.path, &symbols);

            if (symbols.items.len > 0) {
                try symbol_table.put(entry.path, try symbols.toOwnedSlice());
            }
        }

        return symbol_table;
    }

    fn extractSymbols(self: *App, source: []const u8, file_path: []const u8, symbols: *std.ArrayList(Symbol)) !void {
        var i: usize = 0;
        var comptime_depth: i32 = 0; // Track if we're inside a comptime block

        while (i < source.len) {
            while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\n' or source[i] == '\r')) : (i += 1) {}
            if (i >= source.len) break;

            const line_start = i;

            if ((i + 4 <= source.len and std.mem.eql(u8, source[i .. i + 4], "enum")) or
                (i + 4 <= source.len and std.mem.eql(u8, source[i .. i + 4], "type")))
            {
                const saved_i = i;

                if (std.mem.eql(u8, source[i .. i + 4], "enum")) {
                    i += 4;
                } else {
                    i += 4;
                }

                var found_comptime = false;
                var search_pos = i;
                while (search_pos < source.len and search_pos < i + 100) { // Look ahead up to 100 chars
                    if (search_pos + 8 <= source.len and std.mem.eql(u8, source[search_pos .. search_pos + 8], "comptime")) {
                        var j = search_pos + 8;
                        while (j < source.len and (source[j] == ' ' or source[j] == '\t')) : (j += 1) {}
                        if (j < source.len and source[j] == '{') {
                            found_comptime = true;
                            break;
                        }
                    }
                    if (source[search_pos] == '\n' or source[search_pos] == '{') break;
                    search_pos += 1;
                }

                if (found_comptime) {
                    // Skip the entire enum/type declaration with comptime
                    i = saved_i;
                    var brace_count: i32 = 0;
                    var found_first_brace = false;
                    while (i < source.len) {
                        if (source[i] == '{') {
                            brace_count += 1;
                            found_first_brace = true;
                        } else if (source[i] == '}') {
                            brace_count -= 1;
                            if (found_first_brace and brace_count == 0) {
                                i += 1;
                                break;
                            }
                        }
                        i += 1;
                    }
                    continue;
                } else {
                    i = saved_i; // Reset if no comptime found
                }
            }

            if (i + 8 <= source.len and std.mem.eql(u8, source[i .. i + 8], "comptime")) {
                const after_comptime = i + 8;
                var j = after_comptime;
                while (j < source.len and (source[j] == ' ' or source[j] == '\t')) : (j += 1) {}

                // Check if it's a comptime block (starts with {)
                if (j < source.len and source[j] == '{') {
                    comptime_depth += 1;
                    i = j + 1;
                    continue;
                }
            }

            if (source[i] == '{' and comptime_depth > 0) {
                comptime_depth += 1;
                i += 1;
                continue;
            } else if (source[i] == '}' and comptime_depth > 0) {
                comptime_depth -= 1;
                i += 1;
                continue;
            }

            if (comptime_depth > 0) {
                i += 1;
                continue;
            }

            if (i + 7 <= source.len and std.mem.eql(u8, source[i .. i + 7], "export ")) {
                i += 7;
                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) : (i += 1) {}
            }

            if ((i + 5 <= source.len and std.mem.eql(u8, source[i .. i + 5], "const")) or
                (i + 3 <= source.len and std.mem.eql(u8, source[i .. i + 3], "let")) or
                (i + 3 <= source.len and std.mem.eql(u8, source[i .. i + 3], "var")))
            {
                if (std.mem.eql(u8, source[i .. i + 5], "const")) {
                    i += 5;
                } else {
                    i += 3;
                }

                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) : (i += 1) {}

                const name_start = i;
                while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) : (i += 1) {}

                if (i > name_start) {
                    const var_name = source[name_start..i];

                    const decl_start = line_start;
                    var decl_end = i;
                    var brace_depth: i32 = 0;
                    var contains_comptime = false;

                    while (i < source.len) {
                        if (i + 8 <= source.len and std.mem.eql(u8, source[i .. i + 8], "comptime")) {
                            contains_comptime = true;
                        }

                        if (source[i] == '{') brace_depth += 1;
                        if (source[i] == '}') brace_depth -= 1;
                        if (brace_depth == 0 and (source[i] == ';' or source[i] == '\n')) {
                            if (source[i] == ';') i += 1;
                            break;
                        }
                        i += 1;
                    }
                    decl_end = i;

                    const declaration = source[decl_start..decl_end];

                    if (!contains_comptime) {
                        try symbols.append(.{
                            .name = try self.allocator.dupe(u8, var_name),
                            .kind = .variable,
                            .source_file = try self.allocator.dupe(u8, file_path),
                            .declaration = try self.allocator.dupe(u8, declaration),
                        });
                    }
                }
            } else if (i + 6 <= source.len and std.mem.eql(u8, source[i .. i + 6], "inline")) {
                var j = i + 6;
                while (j < source.len and (source[j] == ' ' or source[j] == '\t')) : (j += 1) {}

                if (j + 8 <= source.len and std.mem.eql(u8, source[j .. j + 8], "function")) {
                    i = j + 8; // Skip to after "function"

                    while (i < source.len and (source[i] == ' ' or source[i] == '\t')) : (i += 1) {}

                    const name_start = i;
                    while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) : (i += 1) {}

                    if (i > name_start) {
                        const func_name = source[name_start..i];

                        var brace_count: i32 = 0;
                        var found_first_brace = false;
                        const func_start = line_start;

                        while (i < source.len) {
                            if (source[i] == '{') {
                                brace_count += 1;
                                found_first_brace = true;
                            } else if (source[i] == '}') {
                                brace_count -= 1;
                                if (found_first_brace and brace_count == 0) {
                                    i += 1;
                                    break;
                                }
                            }
                            i += 1;
                        }

                        const declaration = source[func_start..i];

                        const clean_decl_start = if (std.mem.indexOf(u8, declaration, "function")) |fn_pos| fn_pos else 0;
                        const clean_declaration = declaration[clean_decl_start..];

                        try symbols.append(.{
                            .name = try self.allocator.dupe(u8, func_name),
                            .kind = .function,
                            .source_file = try self.allocator.dupe(u8, file_path),
                            .declaration = try self.allocator.dupe(u8, clean_declaration),
                        });
                    }
                }
            } else if (i + 8 <= source.len and std.mem.eql(u8, source[i .. i + 8], "function")) {
                i += 8;

                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) : (i += 1) {}

                const name_start = i;
                while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) : (i += 1) {}

                if (i > name_start) {
                    const func_name = source[name_start..i];

                    var brace_count: i32 = 0;
                    var found_first_brace = false;
                    const func_start = line_start;

                    while (i < source.len) {
                        if (source[i] == '{') {
                            brace_count += 1;
                            found_first_brace = true;
                        } else if (source[i] == '}') {
                            brace_count -= 1;
                            if (found_first_brace and brace_count == 0) {
                                i += 1;
                                break;
                            }
                        }
                        i += 1;
                    }

                    const declaration = source[func_start..i];

                    try symbols.append(.{
                        .name = try self.allocator.dupe(u8, func_name),
                        .kind = .function,
                        .source_file = try self.allocator.dupe(u8, file_path),
                        .declaration = try self.allocator.dupe(u8, declaration),
                    });
                }
            } else if (i + 9 <= source.len and std.mem.eql(u8, source[i .. i + 9], "interface")) {
                i += 9;

                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) : (i += 1) {}

                const name_start = i;
                while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) : (i += 1) {}

                if (i > name_start) {
                    const interface_name = source[name_start..i];

                    var brace_count: i32 = 0;
                    var found_first_brace = false;
                    const interface_start = line_start;

                    while (i < source.len) {
                        if (source[i] == '{') {
                            brace_count += 1;
                            found_first_brace = true;
                        } else if (source[i] == '}') {
                            brace_count -= 1;
                            if (found_first_brace and brace_count == 0) {
                                i += 1;
                                break;
                            }
                        }
                        i += 1;
                    }

                    const declaration = source[interface_start..i];

                    try symbols.append(.{
                        .name = try self.allocator.dupe(u8, interface_name),
                        .kind = .interface,
                        .source_file = try self.allocator.dupe(u8, file_path),
                        .declaration = try self.allocator.dupe(u8, declaration),
                    });
                }
            }
            // Skip to next line if nothing matched
            else {
                while (i < source.len and source[i] != '\n') : (i += 1) {}
                if (i < source.len) i += 1;
            }
        }
    }

    fn transformSource(self: *App, source: []const u8, src_dir: []const u8) ![]const u8 {
        var transforms = std.ArrayList(ComptimeTransform).init(self.allocator);
        defer transforms.deinit();

        const symbol_table = try self.buildSymbolTable(src_dir);
        defer {
            var iter = symbol_table.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.value_ptr.*);
            }
            var table = symbol_table;
            table.deinit();
        }

        var comptime_transforms = std.ArrayList(ComptimeTransform).init(self.allocator);
        defer comptime_transforms.deinit();
        
        try self.findComptimeExpressions(source, &comptime_transforms);
        try self.findComptimeBlocks(source, &comptime_transforms, src_dir, symbol_table);
        try self.findComptimeIf(source, &comptime_transforms);
        
        try self.evaluateComptimeTransforms(source, &comptime_transforms, &transforms, src_dir, symbol_table);
        
        try self.findComptimeEnums(source, &transforms, src_dir, symbol_table);
        try self.findComptimeTypes(source, &transforms, src_dir, symbol_table);

        var inline_functions = std.ArrayList(InlineFunction).init(self.allocator);
        defer inline_functions.deinit();
        try self.parseInlineFunctions(source, &inline_functions, &transforms);

        for (inline_functions.items) |func| {
            try self.replaceInlineFunctionCalls(source, func, &transforms);
        }

        // Sort transforms by start position (ascending) to apply them in order
        std.mem.sort(ComptimeTransform, transforms.items, {}, compareTransforms);

        // Apply transformations
        var result = std.ArrayList(u8).init(self.allocator);
        defer result.deinit();

        var last_end: usize = 0;
        for (transforms.items) |transform| {
            // Skip overlapping transforms
            if (transform.start_byte < last_end) {
                std.log.warn("Skipping overlapping transform at {d}-{d} (last_end: {d}), type: {s}\n", .{ 
                    transform.start_byte, 
                    transform.end_byte, 
                    last_end,
                    @tagName(transform.transform_type)
                });
                continue;
            }

            // Append the text before this transform
            try result.appendSlice(source[last_end..transform.start_byte]);

            // Append the replacement text
            try result.appendSlice(transform.replacement);

            last_end = transform.end_byte;
        }

        // Append any remaining text
        try result.appendSlice(source[last_end..]);

        return result.toOwnedSlice();
    }

    fn findComptimeExpressions(self: *App, source: []const u8, transforms: *std.ArrayList(ComptimeTransform)) !void {
        var i: usize = 0;
        while (i < source.len) {
            if (std.mem.startsWith(u8, source[i..], "comptime ")) {
                // Skip if in comment
                if (i > 1 and source[i-1] == '/' and source[i-2] == '/') {
                    while (i < source.len and source[i] != '\n') i += 1;
                    continue;
                }
                
                const start = i;
                i += 9;
                
                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) i += 1;
                
                // Only handle expressions starting with { that aren't blocks
                if (i < source.len and source[i] == '{') {
                    // Check if this is a block (already handled by findComptimeBlocks)
                    var j = i + 1;
                    while (j < source.len and (source[j] == ' ' or source[j] == '\t' or source[j] == '\n')) j += 1;
                    
                    // If it starts with keywords like const, let, var, if, return, it's a block
                    if (j < source.len) {
                        const rest = source[j..];
                        if (std.mem.startsWith(u8, rest, "const ") or
                            std.mem.startsWith(u8, rest, "let ") or
                            std.mem.startsWith(u8, rest, "var ") or
                            std.mem.startsWith(u8, rest, "if ") or
                            std.mem.startsWith(u8, rest, "for ") or
                            std.mem.startsWith(u8, rest, "while ") or
                            std.mem.startsWith(u8, rest, "return ") or
                            std.mem.indexOf(u8, rest, ";") != null) {
                            // This is a block, skip it
                            i = start + 9;
                            continue;
                        }
                    }
                    
                    var depth: i32 = 1;
                    i += 1;
                    const expr_start = i;
                    
                    while (i < source.len and depth > 0) {
                        if (source[i] == '{') {
                            depth += 1;
                        } else if (source[i] == '}') {
                            depth -= 1;
                        }
                        i += 1;
                    }
                    
                    if (depth == 0) {
                        const expr_end = i - 1;
                        const expr = source[expr_start..expr_end];
                        
                        std.log.info("Found comptime expression at {d}-{d}\n", .{start, i});
                        try transforms.append(.{
                            .start_byte = @intCast(start),
                            .end_byte = @intCast(i),
                            .replacement = try self.allocator.dupe(u8, expr),
                            .transform_type = .comptime_expression,
                        });
                    }
                } else {
                    // Not a valid comptime expression
                    i = start + 1;
                }
            } else {
                i += 1;
            }
        }
    }

    fn findComptimeBlocks(self: *App, source: []const u8, transforms: *std.ArrayList(ComptimeTransform), src_dir: []const u8, symbol_table: std.StringHashMap([]Symbol)) !void {
        _ = src_dir;
        _ = symbol_table;
        var i: usize = 0;
        while (i < source.len) {
            if (i + 8 <= source.len and std.mem.startsWith(u8, source[i..], "comptime")) {
                std.log.info("Checking potential comptime at position {d}", .{i});
                var is_enum_or_type = false;
                if (i > 0) {
                    const look_back_start = if (i > 100) i - 100 else 0;
                    const look_back = source[look_back_start..i];

                    var j = look_back.len;
                    while (j > 0) {
                        j -= 1;
                        if (j + 4 <= look_back.len and std.mem.eql(u8, look_back[j .. j + 4], "enum")) {
                            const between = look_back[j + 4 ..];
                            if (std.mem.indexOf(u8, between, "\n") == null) {
                                is_enum_or_type = true;
                                break;
                            }
                        } else if (j + 4 <= look_back.len and std.mem.eql(u8, look_back[j .. j + 4], "type")) {
                            const between = look_back[j + 4 ..];
                            if (std.mem.indexOf(u8, between, "\n") == null and std.mem.indexOf(u8, between, "=") != null) {
                                is_enum_or_type = true;
                                break;
                            }
                        }
                    }
                }

                if (is_enum_or_type) {
                    std.log.info("  Skipping - is enum or type", .{});
                    i += 1;
                    continue;
                }

                const start = i;

                // Skip "comptime" and any whitespace
                i += 8;
                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) i += 1;

                if (i < source.len and source[i] == '{') {
                    std.log.info("  Found opening brace at {d}", .{i});
                    var depth: i32 = 1;
                    i += 1;
                    const block_start = i;
                    std.log.info("  Starting block parse from position {d}", .{block_start});
                    
                    var loop_count: usize = 0;
                    const max_loops = 10000; // Increase safety limit
                    var last_i: usize = i;
                    while (i < source.len and depth > 0 and loop_count < max_loops) {
                        loop_count += 1;
                        if (loop_count % 100 == 0) {
                            std.log.info("  Loop {d}: position {d}, char '{c}', depth {d}", .{loop_count, i, source[i], depth});
                        }
                        // Check if we're stuck at the same position
                        if (i == last_i and loop_count > 1) {
                            std.log.err("Parser stuck at position {d}, char '{c}'", .{i, source[i]});
                            return error.InfiniteLoop;
                        }
                        last_i = i;
                        if (source[i] == '{') {
                            depth += 1;
                            i += 1;
                        } else if (source[i] == '}') {
                            depth -= 1;
                            i += 1;
                        } else if (source[i] == '"' or source[i] == '\'') {
                            // Skip string literals
                            const quote = source[i];
                            std.log.info("  Found string quote '{c}' at position {d}", .{quote, i});
                            i += 1;
                            while (i < source.len and source[i] != quote) {
                                if (source[i] == '\\' and i + 1 < source.len) {
                                    i += 2; // Skip escaped character
                                } else {
                                    i += 1;
                                }
                                if (i >= source.len) break;
                            }
                            if (i < source.len) {
                                // Skip the closing quote
                                i += 1;
                            }
                            std.log.info("  String parsing ended at position {d}", .{i});
                        } else {
                            i += 1;
                        }
                    }

                    if (loop_count >= max_loops) {
                        std.log.err("Infinite loop detected in block parsing at position {d}", .{i});
                        return error.InfiniteLoop;
                    }
                    
                    if (depth == 0 and i > 0 and block_start < source.len and i - 1 >= block_start) {
                        const block_end = i - 1;
                        const block_content = source[block_start..block_end];
                        const actual_end = i;
                        
                        var final_end = actual_end;
                        if (actual_end < source.len and source[actual_end] == '\n') {
                            final_end = actual_end + 1;
                        }
                        
                        std.log.info("Found comptime block at {d}-{d}\n", .{start, final_end});
                        std.log.info("About to cast: start={d}, final_end={d}", .{start, final_end});
                        if (start > std.math.maxInt(u32) or final_end > std.math.maxInt(u32)) {
                            std.log.err("Position too large for u32: start={d}, final_end={d}, max_u32={d}", .{start, final_end, std.math.maxInt(u32)});
                            return error.PositionTooLarge;
                        }
                        try transforms.append(.{
                            .start_byte = @intCast(start),
                            .end_byte = @intCast(final_end),
                            .replacement = try self.allocator.dupe(u8, block_content),
                            .transform_type = .comptime_block,
                        });
                    } else {
                        std.log.info("  Block parsing failed - depth={d} at position {d}", .{depth, i});
                        // Skip this malformed comptime block
                        i = start + 9;
                        continue;
                    }
                } else {
                    // Not a block, check if it's "comptime if"
                    // But we'll handle that in findComptimeIf
                    std.log.info("  No opening brace found at position {d}", .{i});
                }
            } else {
                i += 1;
            }
        }
    }

    fn findComptimeEnums(self: *App, source: []const u8, transforms: *std.ArrayList(ComptimeTransform), src_dir: []const u8, symbol_table: std.StringHashMap([]Symbol)) !void {
        var i: usize = 0;
        while (i < source.len) {
            while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\n' or source[i] == '\r')) {
                i += 1;
            }

            if (i + 5 <= source.len and std.mem.eql(u8, source[i .. i + 5], "enum ")) {
                const start = i;

                i += 5;
                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) i += 1;

                const name_start = i;
                while (i < source.len and source[i] != ' ' and source[i] != '\t' and source[i] != '\n' and source[i] != '{') i += 1;

                if (i == name_start) {
                    continue;
                }

                const enum_name = source[name_start..i];

                while (i < source.len and source[i] == ' ') i += 1;

                if (i + 8 < source.len and std.mem.eql(u8, source[i .. i + 8], "comptime")) {
                    i += 8;
                    while (i < source.len and source[i] == ' ') i += 1;

                    if (i < source.len and source[i] == '{') {
                        var depth: i32 = 1;
                        i += 1;
                        const block_start = i;

                        while (i < source.len and depth > 0) {
                            if (source[i] == '{') {
                                depth += 1;
                                i += 1;
                            } else if (source[i] == '}') {
                                depth -= 1;
                                i += 1;
                            } else if (source[i] == '"' or source[i] == '\'') {
                                const quote = source[i];
                                i += 1;
                                while (i < source.len and source[i] != quote) {
                                    if (source[i] == '\\' and i + 1 < source.len) {
                                        i += 2;
                                    } else {
                                        i += 1;
                                    }
                                }
                                if (i < source.len) {
                                    i += 1; // Skip the closing quote
                                }
                            } else {
                                i += 1;
                            }
                        }

                        if (depth == 0) {
                            const block_end = i - 1;
                            const block_content = source[block_start..block_end];

                            const enum_members_raw = try evaluateComptimeBlock(self.allocator, block_content, src_dir, source, symbol_table);
                            defer self.allocator.free(enum_members_raw);

                            var cleaned_members = std.ArrayList(u8).init(self.allocator);
                            defer cleaned_members.deinit();

                            const trimmed = std.mem.trim(u8, enum_members_raw, " \t\n\r");
                            var content_to_process = trimmed;

                            if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
                                content_to_process = trimmed[1 .. trimmed.len - 1];
                            }

                            var content_i: usize = 0;
                            while (content_i < content_to_process.len) {
                                if (content_to_process[content_i] == '\\' and content_i + 1 < content_to_process.len) {
                                    if (content_to_process[content_i + 1] == 'n') {
                                        try cleaned_members.append('\n');
                                        content_i += 2;
                                    } else if (content_to_process[content_i + 1] == '"') {
                                        try cleaned_members.append('"');
                                        content_i += 2;
                                    } else {
                                        try cleaned_members.append(content_to_process[content_i]);
                                        content_i += 1;
                                    }
                                } else {
                                    try cleaned_members.append(content_to_process[content_i]);
                                    content_i += 1;
                                }
                            }

                            const enum_members = try cleaned_members.toOwnedSlice();
                            defer self.allocator.free(enum_members);

                            const generated_enum = try std.fmt.allocPrint(self.arena.allocator(), "enum {s} {{\n    {s}\n}}", .{ enum_name, enum_members });

                            try transforms.append(.{
                                .start_byte = @intCast(start),
                                .end_byte = @intCast(i),
                                .replacement = generated_enum,
                                .transform_type = .comptime_enum,
                            });
                        }
                    }
                }
            } else {
                i += 1;
            }
        }
    }

    fn findComptimeTypes(self: *App, source: []const u8, transforms: *std.ArrayList(ComptimeTransform), src_dir: []const u8, symbol_table: std.StringHashMap([]Symbol)) !void {
        var i: usize = 0;
        while (i < source.len) {
            while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\n' or source[i] == '\r')) {
                i += 1;
            }

            if (i + 5 <= source.len and std.mem.eql(u8, source[i .. i + 5], "type ")) {
                const start = i;

                i += 5;
                while (i < source.len and source[i] == ' ') i += 1;

                const name_start = i;
                while (i < source.len and source[i] != ' ' and source[i] != '\t' and source[i] != '\n' and source[i] != '=' and source[i] != '\r') i += 1;

                if (i == name_start) {
                    continue;
                }

                const type_name = source[name_start..i];

                while (i < source.len and source[i] == ' ') i += 1;

                if (i < source.len and source[i] == '=') {
                    i += 1;
                    while (i < source.len and source[i] == ' ') i += 1;

                    if (i + 8 < source.len and std.mem.eql(u8, source[i .. i + 8], "comptime")) {
                        i += 8;
                        while (i < source.len and source[i] == ' ') i += 1;

                        if (i < source.len and source[i] == '{') {
                            var depth: i32 = 1;
                            i += 1;
                            const block_start = i;

                            while (i < source.len and depth > 0) {
                                if (source[i] == '{') {
                                    depth += 1;
                                    i += 1;
                                } else if (source[i] == '}') {
                                    depth -= 1;
                                    i += 1;
                                } else if (source[i] == '"' or source[i] == '\'') {
                                    // Skip string literals
                                    const quote = source[i];
                                    i += 1;
                                    while (i < source.len and source[i] != quote) {
                                        if (source[i] == '\\' and i + 1 < source.len) {
                                            i += 2; // Skip escaped characters
                                        } else {
                                            i += 1;
                                        }
                                    }
                                    if (i < source.len) {
                                        i += 1; // Skip the closing quote
                                    }
                                } else {
                                    i += 1;
                                }
                            }

                            if (depth == 0) {
                                if (i < source.len and source[i] == ';') i += 1;

                                const block_end = i - 1;
                                var actual_block_end = block_end;
                                while (actual_block_end > block_start and source[actual_block_end - 1] == '}') {
                                    actual_block_end -= 1;
                                }
                                const block_content = source[block_start..actual_block_end];

                                const type_def_raw = try evaluateComptimeBlock(self.allocator, block_content, src_dir, source, symbol_table);
                                defer self.allocator.free(type_def_raw);

                                // For type definitions, we don't need to remove quotes or unescape
                                // because the TypeScript type syntax should be preserved as-is
                                const trimmed = std.mem.trim(u8, type_def_raw, " \t\n\r");
                                const type_def = try self.allocator.dupe(u8, trimmed);

                                const generated_type = try std.fmt.allocPrint(self.arena.allocator(), "type {s} = {s};", .{ type_name, type_def });

                                try transforms.append(.{
                                    .start_byte = @intCast(start),
                                    .end_byte = @intCast(i),
                                    .replacement = generated_type,
                                    .transform_type = .comptime_type,
                                });
                            }
                        }
                    }
                }
            } else {
                i += 1;
            }
        }
    }

    fn findComptimeIf(self: *App, source: []const u8, transforms: *std.ArrayList(ComptimeTransform)) !void {
        var i: usize = 0;
        while (i < source.len) {
            if (std.mem.startsWith(u8, source[i..], "comptime if")) {
                const start = i;

                i += 11; // Skip "comptime if"

                while (i < source.len and source[i] == ' ') i += 1;

                if (i < source.len and source[i] == '(') {
                    var paren_depth: i32 = 1;
                    i += 1;
                    const cond_start = i;

                    while (i < source.len and paren_depth > 0) {
                        if (source[i] == '(') {
                            paren_depth += 1;
                        } else if (source[i] == ')') {
                            paren_depth -= 1;
                        }
                        i += 1;
                    }

                    const cond_end = i - 1;
                    const condition = source[cond_start..cond_end];
                    _ = condition;

                    while (i < source.len and source[i] == ' ') i += 1;

                    if (i < source.len and source[i] == '{') {
                        var depth: i32 = 1;
                        i += 1;
                        const then_start = i;

                        while (i < source.len and depth > 0) {
                            if (source[i] == '{') {
                                depth += 1;
                            } else if (source[i] == '}') {
                                depth -= 1;
                            }
                            i += 1;
                        }

                        const then_end = i - 1;
                        const then_block = source[then_start..then_end];
                        _ = then_block;

                        var else_block: ?[]const u8 = null;
                        const check_pos = i;
                        while (i < source.len and source[i] == ' ') i += 1;

                        if (i + 4 <= source.len and std.mem.eql(u8, source[i .. i + 4], "else")) {
                            i += 4;
                            while (i < source.len and source[i] == ' ') i += 1;

                            if (i < source.len and source[i] == '{') {
                                depth = 1;
                                i += 1;
                                const else_start = i;

                                while (i < source.len and depth > 0) {
                                    if (source[i] == '{') {
                                        depth += 1;
                                    } else if (source[i] == '}') {
                                        depth -= 1;
                                    }
                                    i += 1;
                                }

                                const else_end = i - 1;
                                else_block = source[else_start..else_end];
                            }
                        } else {
                            i = check_pos; // Reset if no else found
                        }

                        try transforms.append(.{
                            .start_byte = @intCast(start),
                            .end_byte = @intCast(i),
                            .replacement = try self.allocator.dupe(u8, source[start..i]),
                            .transform_type = .comptime_if,
                        });
                    }
                }
            } else {
                i += 1;
            }
        }
    }

    fn evaluateComptimeTransforms(self: *App, source: []const u8, comptime_transforms: *std.ArrayList(ComptimeTransform), final_transforms: *std.ArrayList(ComptimeTransform), src_dir: []const u8, symbol_table: std.StringHashMap([]Symbol)) !void {
        _ = src_dir;
        
        if (comptime_transforms.items.len == 0) return;
        
        std.log.info("Found {d} comptime transforms to evaluate\n", .{comptime_transforms.items.len});
        
        std.mem.sort(ComptimeTransform, comptime_transforms.items, {}, compareTransforms);
        
        var eval_script = std.ArrayList(u8).init(self.allocator);
        defer eval_script.deinit();
        
        try eval_script.appendSlice("const __blocks = {};\n");
        try eval_script.appendSlice("const __results = {};\n\n");
        
        var all_sources = std.ArrayList(u8).init(self.allocator);
        defer all_sources.deinit();
        
        var iter = symbol_table.iterator();
        while (iter.next()) |entry| {
            const symbols = entry.value_ptr.*;
            for (symbols) |symbol| {
                if (std.mem.indexOf(u8, symbol.declaration, "comptime") != null) continue;
                
                if (symbol.kind == .variable and std.mem.indexOf(u8, symbol.declaration, "=") != null) {
                    if (std.mem.indexOf(u8, symbol.declaration, "=")) |eq_pos| {
                        const after_eq = symbol.declaration[eq_pos + 1 ..];
                        if (std.mem.indexOf(u8, after_eq, "comptime") != null) {
                            continue;
                        }
                    }
                }
                
                if (std.mem.startsWith(u8, symbol.declaration, "export ")) {
                    try all_sources.appendSlice(symbol.declaration[7..]);
                } else {
                    try all_sources.appendSlice(symbol.declaration);
                }
                try all_sources.append('\n');
            }
        }
        
        try eval_script.appendSlice(all_sources.items);
        try eval_script.append('\n');
        
        for (comptime_transforms.items, 0..) |transform, idx| {
            if (transform.transform_type == .comptime_block) {
                const block_content = std.mem.trim(u8, transform.replacement, " \t\n\r");
                const has_return = std.mem.indexOf(u8, block_content, "return") != null;
                const is_expression = !has_return and (std.mem.indexOf(u8, block_content, "const ") == null and 
                                                       std.mem.indexOf(u8, block_content, "let ") == null and
                                                       std.mem.indexOf(u8, block_content, "var ") == null);
                
                if (has_return) {
                    try eval_script.appendSlice(try std.fmt.allocPrint(self.allocator,
                        \\__blocks[{d}] = (function() {{
                        \\    {s}
                        \\}})();
                        \\
                    , .{idx, block_content}));
                } else if (is_expression) {
                    try eval_script.appendSlice(try std.fmt.allocPrint(self.allocator,
                        \\__blocks[{d}] = (function() {{
                        \\    return ({s});
                        \\}})();
                        \\
                    , .{idx, block_content}));
                } else {
                    try eval_script.appendSlice(try std.fmt.allocPrint(self.allocator,
                        \\__blocks[{d}] = (function() {{
                        \\    {s}
                        \\}})();
                        \\
                    , .{idx, block_content}));
                }
            } else if (transform.transform_type == .comptime_expression) {
                const expr = std.mem.trim(u8, transform.replacement, " \t\n\r");
                try eval_script.appendSlice(try std.fmt.allocPrint(self.allocator,
                    \\__blocks[{d}] = {s};
                    \\
                , .{idx, expr}));
            } else if (transform.transform_type == .comptime_if) {
                const content = transform.replacement;
                const if_pos = std.mem.indexOf(u8, content, "comptime if") orelse continue;
                const paren_start = std.mem.indexOf(u8, content[if_pos + 11 ..], "(") orelse continue;
                const paren_end = findMatchingParen(content[if_pos + 11 + paren_start + 1 ..]) orelse continue;
                
                const condition = content[if_pos + 11 + paren_start + 1 .. if_pos + 11 + paren_start + 1 + paren_end];
                
                const then_start = std.mem.indexOf(u8, content[if_pos + 11 + paren_start + paren_end + 2 ..], "{") orelse continue;
                const then_block_start = if_pos + 11 + paren_start + paren_end + 2 + then_start;
                const then_block_end = findMatchingBrace(content[then_block_start + 1 ..]) orelse continue;
                const then_content = content[then_block_start + 1 .. then_block_start + 1 + then_block_end];
                
                var else_content: []const u8 = "";
                const else_pos = std.mem.indexOf(u8, content[then_block_start + 1 + then_block_end + 1 ..], "else");
                if (else_pos) |ep| {
                    const else_brace = std.mem.indexOf(u8, content[then_block_start + 1 + then_block_end + 1 + ep + 4 ..], "{") orelse 0;
                    const else_start = then_block_start + 1 + then_block_end + 1 + ep + 4 + else_brace;
                    const else_end = findMatchingBrace(content[else_start + 1 ..]) orelse 0;
                    else_content = content[else_start + 1 .. else_start + 1 + else_end];
                }
                
                try eval_script.appendSlice(try std.fmt.allocPrint(self.allocator,
                    \\__results[{d}] = (function() {{
                    \\    if ({s}) {{
                    \\        return {s};
                    \\    }} else {{
                    \\        return {s};
                    \\    }}
                    \\}})();
                    \\
                , .{idx, condition, 
                    std.json.Stringify.valueAlloc(self.allocator, then_content, .{}) catch try std.fmt.allocPrint(self.allocator, "'{s}'", .{then_content}),
                    std.json.Stringify.valueAlloc(self.allocator, else_content, .{}) catch try std.fmt.allocPrint(self.allocator, "'{s}'", .{else_content})}));
            }
        }
        
        try eval_script.appendSlice(
            \\console.log(JSON.stringify({
            \\    blocks: Object.fromEntries(Object.entries(__blocks).map(([k,v]) => {
            \\        if (v === undefined || v === null) return [k, ''];
            \\        if (typeof v === 'object' && !Array.isArray(v)) {
            \\            const toObjectLiteral = (obj) => {
            \\                if (obj === null) return 'null';
            \\                if (obj === undefined) return 'undefined';
            \\                if (typeof obj === 'string') return JSON.stringify(obj);
            \\                if (typeof obj === 'number' || typeof obj === 'boolean') return String(obj);
            \\                if (Array.isArray(obj)) return '[' + obj.map(toObjectLiteral).join(', ') + ']';
            \\                if (typeof obj === 'object') {
            \\                    const entries = Object.entries(obj);
            \\                    if (entries.length === 0) return '{}';
            \\                    const props = entries.map(([key, value]) => {
            \\                        const needsQuotes = !/^[a-zA-Z_$][a-zA-Z0-9_$]*$/.test(key);
            \\                        const formattedKey = needsQuotes ? JSON.stringify(key) : key;
            \\                        return `${formattedKey}: ${toObjectLiteral(value)}`;
            \\                    });
            \\                    return '{' + props.join(', ') + '}';
            \\                }
            \\                return String(obj);
            \\            };
            \\            return [k, toObjectLiteral(v)];
            \\        }
            \\        if (Array.isArray(v)) {
            \\            return [k, '[' + v.map(x => typeof x === 'string' ? JSON.stringify(x) : x).join(', ') + ']'];
            \\        }
            \\        return [k, String(v)];
            \\    })),
            \\    results: __results
            \\}));
            \\
        );
        
        const temp_file_path = "comptime_eval_all_temp.ts";
        var temp_file = try std.fs.cwd().createFile(temp_file_path, .{});
        defer temp_file.close();
        defer std.fs.cwd().deleteFile(temp_file_path) catch {};
        
        try temp_file.writeAll(eval_script.items);
        
        const cwd_path = try std.process.getCwdAlloc(self.allocator);
        defer self.allocator.free(cwd_path);
        
        const absolute_temp_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ cwd_path, temp_file_path });
        defer self.allocator.free(absolute_temp_path);
        
        const result = std.process.Child.run(.{
            .allocator = self.allocator,
            .argv = &[_][]const u8{ "bun", absolute_temp_path },
            .cwd = ".",
        }) catch |err| blk: {
            if (err == error.FileNotFound) {
                break :blk try std.process.Child.run(.{
                    .allocator = self.allocator,
                    .argv = &[_][]const u8{ "node", absolute_temp_path },
                    .cwd = ".",
                });
            }
            return err;
        };
        
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        
        if (result.stderr.len > 0) {
            std.log.err("Failed to evaluate comptime blocks: {s}\n", .{result.stderr});
            return error.ComptimeEvaluationFailed;
        }
        
        std.log.info("Evaluation result: {s}\n", .{result.stdout});
        
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, result.stdout, .{}) catch {
            std.log.err("Failed to parse JSON results: {s}\n", .{result.stdout});
            return error.ComptimeEvaluationFailed;
        };
        defer parsed.deinit();
        
        const root = parsed.value.object;
        const blocks = root.get("blocks") orelse return error.ComptimeEvaluationFailed;
        const results = root.get("results") orelse return error.ComptimeEvaluationFailed;
        
        for (comptime_transforms.items, 0..) |transform, idx| {
            const idx_str = try std.fmt.allocPrint(self.allocator, "{d}", .{idx});
            defer self.allocator.free(idx_str);
            
            if (transform.transform_type == .comptime_block or transform.transform_type == .comptime_expression) {
                const block_result = blocks.object.get(idx_str);
                const result_str = if (block_result) |br| switch (br) {
                    .string => |s| s,
                    else => "",
                } else "";
                
                const is_side_effect = result_str.len == 0;
                const replacement = result_str;
                if (is_side_effect) {
                    var end = transform.end_byte;
                    if (end < source.len and source[end] == '\n') {
                        end += 1;
                    }
                    try final_transforms.append(.{
                        .start_byte = transform.start_byte,
                        .end_byte = @intCast(end),
                        .replacement = try self.allocator.dupe(u8, ""),
                        .transform_type = transform.transform_type,
                    });
                } else {
                    try final_transforms.append(.{
                        .start_byte = transform.start_byte,
                        .end_byte = transform.end_byte,
                        .replacement = try self.allocator.dupe(u8, replacement),
                        .transform_type = transform.transform_type,
                    });
                }
            } else if (transform.transform_type == .comptime_if) {
                const if_result = results.object.get(idx_str);
                const content_str = if (if_result) |ir| switch (ir) {
                    .string => |s| s,
                    else => "",
                } else "";
                
                try final_transforms.append(.{
                    .start_byte = transform.start_byte,
                    .end_byte = transform.end_byte,
                    .replacement = try self.allocator.dupe(u8, content_str),
                    .transform_type = transform.transform_type,
                });
            }
        }
    }
    
    fn findMatchingParen(content: []const u8) ?usize {
        var depth: i32 = 1;
        for (content, 0..) |c, i| {
            if (c == '(') depth += 1;
            if (c == ')') {
                depth -= 1;
                if (depth == 0) return i;
            }
        }
        return null;
    }
    
    fn findMatchingBrace(content: []const u8) ?usize {
        var depth: i32 = 1;
        for (content, 0..) |c, i| {
            if (c == '{') depth += 1;
            if (c == '}') {
                depth -= 1;
                if (depth == 0) return i;
            }
        }
        return null;
    }

    fn evaluateComptimeIf(allocator: std.mem.Allocator, condition: []const u8, then_block: []const u8, else_block: ?[]const u8) ![]const u8 {
        // Create a temporary file to evaluate the condition
        const temp_ts = try std.fmt.allocPrint(allocator,
            \\const __condition = {s};
            \\console.log(__condition ? "true" : "false");
        , .{condition});
        defer allocator.free(temp_ts);

        const temp_file_path = "comptime_cond_temp.ts";
        var temp_file = try std.fs.cwd().createFile(temp_file_path, .{});
        defer temp_file.close();
        defer std.fs.cwd().deleteFile(temp_file_path) catch {};

        try temp_file.writeAll(temp_ts);

        // Get absolute path to the temp file
        const cwd_path = try std.process.getCwdAlloc(allocator);
        defer allocator.free(cwd_path);

        const absolute_temp_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd_path, temp_file_path });
        defer allocator.free(absolute_temp_path);

        // Execute with Bun or Node
        const result = std.process.Child.run(.{
            .allocator = allocator,
            .argv = &[_][]const u8{ "bun", absolute_temp_path },
            .cwd = ".",
        }) catch |err| blk: {
            if (err == error.FileNotFound) {
                break :blk try std.process.Child.run(.{
                    .allocator = allocator,
                    .argv = &[_][]const u8{ "node", absolute_temp_path },
                    .cwd = ".",
                });
            }
            return err;
        };
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        const is_true = std.mem.startsWith(u8, std.mem.trim(u8, result.stdout, " \t\n\r"), "true");

        // Return the appropriate block
        if (is_true) {
            return allocator.dupe(u8, then_block);
        } else if (else_block) |else_b| {
            return allocator.dupe(u8, else_b);
        } else {
            return allocator.dupe(u8, ""); // No else block, return empty
        }
    }

    fn parseInlineFunctions(self: *App, source: []const u8, functions: *std.ArrayList(InlineFunction), transforms: *std.ArrayList(ComptimeTransform)) !void {
        var i: usize = 0;
        while (i < source.len) {
            if (std.mem.startsWith(u8, source[i..], "inline function")) {
                const func_start = i; // Capture the start position

                // Skip "inline " prefix
                i += 7;

                // Now at "function" keyword,  this is where the actual function starts
                const actual_func_start = i;

                // Skip "function" and find the name
                i += 8; // Skip "function"
                while (i < source.len and source[i] == ' ') i += 1;

                const name_start = i;
                while (i < source.len and source[i] != '(' and source[i] != ' ') i += 1;
                const func_name = source[name_start..i];

                while (i < source.len and source[i] != '(') i += 1;

                var params = std.ArrayList([]const u8).init(self.allocator);
                if (i < source.len and source[i] == '(') {
                    i += 1; // Skip '('
                    const params_start = i;
                    var paren_depth: i32 = 1;

                    while (i < source.len and paren_depth > 0) {
                        if (source[i] == '(') {
                            paren_depth += 1;
                        } else if (source[i] == ')') {
                            paren_depth -= 1;
                        }
                        i += 1;
                    }

                    const params_end = i - 1;
                    const params_str = source[params_start..params_end];

                    var param_iter = std.mem.tokenizeScalar(u8, params_str, ',');
                    while (param_iter.next()) |param| {
                        const trimmed = std.mem.trim(u8, param, " \t");
                        // Extract parameter name (before ':' if TypeScript)
                        var param_name = trimmed;
                        if (std.mem.indexOf(u8, trimmed, ":")) |colon_pos| {
                            param_name = std.mem.trim(u8, trimmed[0..colon_pos], " \t");
                        }
                        try params.append(try self.arena.allocator().dupe(u8, param_name));
                    }
                }

                // Find function body
                while (i < source.len and source[i] != '{') i += 1;

                if (i < source.len and source[i] == '{') {
                    var depth: i32 = 1;
                    i += 1;
                    const body_start = i;

                    while (i < source.len and depth > 0) {
                        if (source[i] == '{') {
                            depth += 1;
                        } else if (source[i] == '}') {
                            depth -= 1;
                        }
                        i += 1;
                    }

                    const body_end = i - 1;
                    const func_body = source[body_start..body_end];

                    // Store the function without "inline " prefix
                    const func_source = source[actual_func_start..i];

                    try functions.append(.{
                        .name = try self.arena.allocator().dupe(u8, func_name),
                        .params = try params.toOwnedSlice(),
                        .body = try self.arena.allocator().dupe(u8, func_body),
                        .source = try self.arena.allocator().dupe(u8, func_source),
                        .start_pos = func_start,
                        .end_pos = i,
                    });

                    // Add a transform to remove "inline " prefix from the function declaration
                    try transforms.append(.{
                        .start_byte = @intCast(func_start),
                        .end_byte = @intCast(i),
                        .replacement = try self.arena.allocator().dupe(u8, func_source),
                        .transform_type = .inline_function,
                    });
                }
            } else {
                i += 1;
            }
        }
    }

    fn replaceInlineFunctionCalls(self: *App, source: []const u8, func: InlineFunction, transforms: *std.ArrayList(ComptimeTransform)) !void {
        var i: usize = 0;
        while (i < source.len) {
            if (std.mem.startsWith(u8, source[i..], func.name)) {
                // Check if this is a function call (followed by '(')
                var j = i + func.name.len;
                while (j < source.len and source[j] == ' ') j += 1;

                if (j < source.len and source[j] == '(') {
                    j += 1; // Skip '('
                    const args_start = j;
                    var paren_depth: i32 = 1;

                    while (j < source.len and paren_depth > 0) {
                        if (source[j] == '(') {
                            paren_depth += 1;
                        } else if (source[j] == ')') {
                            paren_depth -= 1;
                        }
                        j += 1;
                    }

                    const args_end = j - 1;
                    const args_str = source[args_start..args_end];

                    // Parse individual arguments
                    var args = std.ArrayList([]const u8).init(self.allocator);
                    defer args.deinit();

                    var arg_iter = std.mem.tokenizeScalar(u8, args_str, ',');
                    while (arg_iter.next()) |arg| {
                        const trimmed = std.mem.trim(u8, arg, " \t");
                        try args.append(trimmed);
                    }

                    const should_inline = try self.shouldInlineCall(args.items);

                    if (should_inline) {
                        const replacement = try self.evaluateInlineCall(func, args.items);

                        try transforms.append(.{
                            .start_byte = @intCast(i),
                            .end_byte = @intCast(j),
                            .replacement = replacement,
                            .transform_type = .inline_call,
                        });
                    }

                    i = j;
                } else {
                    i += 1;
                }
            } else {
                i += 1;
            }
        }
    }

    fn shouldInlineCall(self: *App, args: [][]const u8) !bool {
        _ = self;
        // TODO(Alex) For now, inline all calls
        // In a more sophisticated implementation, we'd check if args are compile-time constants
        _ = args;
        return true;
    }

    fn evaluateInlineCall(self: *App, func: InlineFunction, args: [][]const u8) ![]const u8 {
        var all_numeric = true;
        for (args) |arg| {
            const trimmed = std.mem.trim(u8, arg, " \t");
            if (!isNumericLiteral(trimmed)) {
                all_numeric = false;
                break;
            }
        }

        if (all_numeric) {
            // If all arguments are numeric, evaluate the function
            var eval_code = std.ArrayList(u8).init(self.allocator);
            defer eval_code.deinit();

            try eval_code.appendSlice("(function(");
            for (func.params, 0..) |param, idx| {
                if (idx > 0) try eval_code.appendSlice(", ");
                try eval_code.appendSlice(param);
            }
            try eval_code.appendSlice(") {\n");
            try eval_code.appendSlice(func.body);
            try eval_code.appendSlice("\n})(");
            for (args, 0..) |arg, idx| {
                if (idx > 0) try eval_code.appendSlice(", ");
                try eval_code.appendSlice(arg);
            }
            try eval_code.appendSlice(")");

            const code = try eval_code.toOwnedSlice();
            defer self.allocator.free(code);

            return evaluateExpression(self.allocator, code);
        } else {
            // If arguments are not all numeric, inline the function body with parameter substitution
            // Find return statement in function body
            const return_pos = std.mem.indexOf(u8, func.body, "return ");
            if (return_pos) |pos| {
                const expr_start = pos + 7; // Skip "return "
                var expr_end = expr_start;
                while (expr_end < func.body.len and func.body[expr_end] != ';' and func.body[expr_end] != '\n') {
                    expr_end += 1;
                }
                const return_expr = std.mem.trim(u8, func.body[expr_start..expr_end], " \t");

                var result_expr = try self.arena.allocator().dupe(u8, return_expr);

                for (func.params, 0..) |param, idx| {
                    if (idx < args.len) {
                        // TODO(Alex) Simple word boundary replacement (this is basic, could be improved)
                        var new_expr = std.ArrayList(u8).init(self.arena.allocator());
                        var i: usize = 0;
                        while (i < result_expr.len) {
                            if (i + param.len <= result_expr.len and std.mem.eql(u8, result_expr[i .. i + param.len], param)) {
                                // Check word boundaries (simple version)
                                const prev_ok = i == 0 or !std.ascii.isAlphanumeric(result_expr[i - 1]);
                                const next_ok = i + param.len >= result_expr.len or !std.ascii.isAlphanumeric(result_expr[i + param.len]);

                                if (prev_ok and next_ok) {
                                    try new_expr.appendSlice(args[idx]);
                                    i += param.len;
                                } else {
                                    try new_expr.append(result_expr[i]);
                                    i += 1;
                                }
                            } else {
                                try new_expr.append(result_expr[i]);
                                i += 1;
                            }
                        }
                        result_expr = try new_expr.toOwnedSlice();
                    }
                }

                return result_expr;
            }

            // If no return statement found, just return the original call
            // This shouldn't happen for a well-formed inline function
            var original = std.ArrayList(u8).init(self.arena.allocator());
            try original.appendSlice(func.name);
            try original.append('(');
            for (args, 0..) |arg, idx| {
                if (idx > 0) try original.appendSlice(", ");
                try original.appendSlice(arg);
            }
            try original.append(')');
            return original.toOwnedSlice();
        }
    }

    fn isNumericLiteral(s: []const u8) bool {
        if (s.len == 0) return false;
        var i: usize = 0;

        // Handle negative numbers
        if (s[0] == '-') {
            if (s.len == 1) return false;
            i = 1;
        }

        var has_digit = false;
        var has_dot = false;

        while (i < s.len) : (i += 1) {
            if (s[i] >= '0' and s[i] <= '9') {
                has_digit = true;
            } else if (s[i] == '.' and !has_dot) {
                has_dot = true;
            } else {
                return false;
            }
        }

        return has_digit;
    }
};

fn evaluateExpression(allocator: std.mem.Allocator, expr: []const u8) ![]const u8 {
    // For simple expressions, we'll use Node.js/Bun to evaluate them
    const temp_js = try std.fmt.allocPrint(allocator, "console.log({s});", .{expr});
    defer allocator.free(temp_js);

    const temp_file_path = "comptime_expr_temp.js";
    var temp_file = try std.fs.cwd().createFile(temp_file_path, .{});
    defer temp_file.close();
    defer std.fs.cwd().deleteFile(temp_file_path) catch {};

    try temp_file.writeAll(temp_js);

    // Try Bun first, fall back to Node
    const result = std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "bun", temp_file_path },
    }) catch |err| blk: {
        if (err == error.FileNotFound) {
            break :blk try std.process.Child.run(.{
                .allocator = allocator,
                .argv = &[_][]const u8{ "node", temp_file_path },
            });
        }
        return err;
    };

    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Remove newline from output
    const output = std.mem.trimRight(u8, result.stdout, "\r\n");
    return allocator.dupe(u8, output);
}

fn evaluateComptimeBlock(allocator: std.mem.Allocator, block_content: []const u8, src_dir: []const u8, source_context: []const u8, symbol_table: std.StringHashMap([]App.Symbol)) ![]const u8 {
    _ = source_context; // TODO (Alex) do we need this, left over from inital refactor 
    _ = src_dir;
    // Use Bun/Node to evaluate the JavaScript/TypeScript code
    const trimmed = std.mem.trim(u8, block_content, " \t\n\r");

    // Check if this is a side-effect only block or an expression
    const has_return = std.mem.indexOf(u8, trimmed, "return") != null;
    
    // Check if it's a simple expression (starts with object/array literal, function call, etc)
    const is_expression = blk: {
        // Skip whitespace
        var idx: usize = 0;
        while (idx < trimmed.len and (trimmed[idx] == ' ' or trimmed[idx] == '\t')) idx += 1;
        
        if (idx < trimmed.len) {
            const first_char = trimmed[idx];
            // Check for expression patterns
            if (first_char == '{' or first_char == '[' or first_char == '"' or first_char == '\'' or 
                (first_char >= '0' and first_char <= '9') or first_char == '-' or first_char == '+') {
                break :blk true;
            }
            // Check for function calls or property access
            if (std.mem.indexOf(u8, trimmed, "(") != null and std.mem.indexOf(u8, trimmed, ";") == null) {
                break :blk true;
            }
        }
        break :blk false;
    };
    
    // Check if it contains statements (const, let, var, if, for, etc)
    const has_statements = std.mem.indexOf(u8, trimmed, "const ") != null or
                          std.mem.indexOf(u8, trimmed, "let ") != null or
                          std.mem.indexOf(u8, trimmed, "var ") != null or
                          std.mem.indexOf(u8, trimmed, "if ") != null or
                          std.mem.indexOf(u8, trimmed, "for ") != null or
                          std.mem.indexOf(u8, trimmed, "while ") != null or
                          std.mem.indexOf(u8, trimmed, "try ") != null;

    // Wrap the comptime block content in an IIFE 
    var wrapped_code: []const u8 = undefined;
    if (has_return) {
        // Explicit return statement
        wrapped_code = try std.fmt.allocPrint(allocator, "(function() {{ {s} }})()", .{trimmed});
    } else if (is_expression and !has_statements) {
        // Simple expression without statements
        wrapped_code = try std.fmt.allocPrint(allocator, "(function() {{ return {s}; }})()", .{trimmed});
    } else {
        // Side-effect blocks with statements
        wrapped_code = try std.fmt.allocPrint(allocator, "(function() {{ {s}; return '__SIDE_EFFECT_ONLY__'; }})()", .{trimmed});
    }
    defer allocator.free(wrapped_code);

    // Build context from symbol table
    var all_sources = std.ArrayList(u8).init(allocator);
    defer all_sources.deinit();

    var iter = symbol_table.iterator();
    while (iter.next()) |entry| {
        const symbols = entry.value_ptr.*;
        for (symbols) |symbol| {
            if (std.mem.indexOf(u8, symbol.declaration, "comptime") != null) continue;

            if (symbol.kind == .variable and std.mem.indexOf(u8, symbol.declaration, "=") != null) {
                if (std.mem.indexOf(u8, symbol.declaration, "=")) |eq_pos| {
                    const after_eq = symbol.declaration[eq_pos + 1 ..];
                    if (std.mem.indexOf(u8, after_eq, "comptime") != null) {
                        // Skip this - it will be evaluated separately
                        continue;
                    }
                }
            }

            if (std.mem.startsWith(u8, symbol.declaration, "export ")) {
                try all_sources.appendSlice(symbol.declaration[7..]);
            } else {
                try all_sources.appendSlice(symbol.declaration);
            }
            try all_sources.append('\n');
            try all_sources.append('\n');
        }
    }

    // Use all the combined sources as the context
    const combined_sources = try all_sources.toOwnedSlice();
    defer allocator.free(combined_sources);

    // Create a temporary TypeScript file with full context
    // Bun can execute TypeScript directly, so we don't need to convert it
    const temp_ts = try std.fmt.allocPrint(allocator,
        \\// Helper to convert to JS object literal syntax
        \\function toObjectLiteral(obj: any): string {{
        \\    if (obj === null) return 'null';
        \\    if (obj === undefined) return 'undefined';
        \\    if (typeof obj === 'string') return JSON.stringify(obj);
        \\    if (typeof obj === 'number' || typeof obj === 'boolean') return String(obj);
        \\    if (Array.isArray(obj)) {{
        \\        return '[' + obj.map(toObjectLiteral).join(', ') + ']';
        \\    }}
        \\    if (typeof obj === 'object') {{
        \\        const entries = Object.entries(obj);
        \\        if (entries.length === 0) return '{{}}';
        \\        const props = entries.map(([key, value]) => {{
        \\            const needsQuotes = !/^[a-zA-Z_$][a-zA-Z0-9_$]*$/.test(key);
        \\            const formattedKey = needsQuotes ? JSON.stringify(key) : key;
        \\            return `${{formattedKey}}: ${{toObjectLiteral(value)}}`;
        \\        }});
        \\        return '{{' + props.join(', ') + '}}';
        \\    }}
        \\    return String(obj);
        \\}}
        \\
        \\// Include the cleaned source file for context
        \\{s}
        \\
        \\// Evaluate the comptime expression at the end
        \\const __comptime_result = {s};
        \\// For strings that are meant to be code (like enum members or type definitions),
        \\// we output them directly without JSON stringification
        \\if (typeof __comptime_result === 'string' && (__comptime_result.includes('=') || __comptime_result.includes('|'))) {{
        \\    console.log(__comptime_result);
        \\}} else {{
        \\    console.log(toObjectLiteral(__comptime_result));
        \\}}
    , .{ combined_sources, wrapped_code });
    defer allocator.free(temp_ts);

    // Write to a temporary file with absolute path
    const temp_file_path = "comptime_eval_temp.ts";
    var temp_file = try std.fs.cwd().createFile(temp_file_path, .{});
    defer temp_file.close();
    defer std.fs.cwd().deleteFile(temp_file_path) catch {};

    try temp_file.writeAll(temp_ts);

    // Get absolute path to the temp file
    const cwd_path = try std.process.getCwdAlloc(allocator);
    defer allocator.free(cwd_path);

    const absolute_temp_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd_path, temp_file_path });
    defer allocator.free(absolute_temp_path);

    // The working directory should be the current working directory where ztsc was invoked
    // This way "./src/data.json" resolves correctly relative to where the user ran the command
    const work_dir = ".";

    // Execute with Bun or Node in the project directory
    const result = std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "bun", absolute_temp_path },
        .cwd = work_dir,
    }) catch |err| blk: {
        // If Bun fails, try Node.js
        if (err == error.FileNotFound) {
            break :blk try std.process.Child.run(.{
                .allocator = allocator,
                .argv = &[_][]const u8{ "node", absolute_temp_path },
                .cwd = work_dir,
            });
        }
        std.log.err("Failed to run Bun: {}\n", .{err});
        return err;
    };

    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.stderr.len > 0) {
        std.log.err("Failed to evaluate comptime block: {s}\n", .{result.stderr});
        return error.ComptimeEvaluationFailed;
    }

    const output = std.mem.trimRight(u8, result.stdout, "\r\n");
    
    // Check if this was a side-effect only block
    if (std.mem.eql(u8, output, "__SIDE_EFFECT_ONLY__")) {
        // Return empty string for side-effect blocks so they get removed from output
        return allocator.dupe(u8, "") catch return error.OutOfMemory;
    }
    
    return allocator.dupe(u8, output) catch return error.OutOfMemory;
}

const compareTransforms = struct {
    fn compareTransforms(context: void, a: App.ComptimeTransform, b: App.ComptimeTransform) bool {
        _ = context;
        return a.start_byte < b.start_byte;
    }
}.compareTransforms;
