//! Tests of bert.zig.
const std = @import("std");
const bert = @import("bert.zig");
const Config = bert.Config;
const Model = bert.Model;
const cosine = bert.cosine;
const writeSyntheticDir = bert.writeSyntheticDir;

test "bert synthetic checkpoint encodes L2-normalized embeddings and respects dimensions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSyntheticDir(io, a, tmp.dir);

    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = pbuf[0..try tmp.dir.realPath(io, &pbuf)];

    var model = try Model.loadDir(a, io, root, 2);
    defer model.deinit();

    const r1 = try model.embedText(a, "cat", null);
    defer a.free(r1.vec);
    const r2 = try model.embedText(a, "feline", null);
    defer a.free(r2.vec);
    const r3 = try model.embedText(a, "zinc zip", null);
    defer a.free(r3.vec);

    try std.testing.expectEqual(@as(usize, 8), r1.vec.len);
    try std.testing.expectEqual(@as(usize, 3), r1.tokens); // [CLS] cat [SEP]
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cosine(r1.vec, r1.vec), 1e-5);
    try std.testing.expect(cosine(r1.vec, r2.vec) > cosine(r1.vec, r3.vec));

    const r_trunc = try model.embedText(a, "cat", 4);
    defer a.free(r_trunc.vec);
    try std.testing.expectEqual(@as(usize, 4), r_trunc.vec.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cosine(r_trunc.vec, r_trunc.vec), 1e-5);
    try std.testing.expectError(error.InvalidDimensions, model.embedText(a, "cat", 0));
    try std.testing.expectError(error.InvalidDimensions, model.embedText(a, "cat", 9));
}

test "bert config rejects oversized dims, unknown activations, unsupported pooling, and Dense modules" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // intermediate_size > qmat.max_cols (8192) would overflow matmat stack buffers
    try std.testing.expectError(error.InvalidEmbedConfig, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":16384,"vocab_size":100,"max_position_embeddings":512}
    , null));
    try std.testing.expectError(error.InvalidEmbedConfig, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":128,"vocab_size":100,"max_position_embeddings":100000}
    , null));
    try std.testing.expectError(error.InvalidEmbedConfig, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":128,"vocab_size":2000000,"max_position_embeddings":512}
    , null));
    try std.testing.expectError(error.InvalidEmbedConfig, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":128,"vocab_size":100,"type_vocab_size":64}
    , null));
    try std.testing.expectError(error.UnsupportedActivation, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":128,"vocab_size":100,"hidden_act":"relu"}
    , null));
    try std.testing.expectError(error.UnsupportedPooling, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":128,"vocab_size":100}
    ,
        \\{"pooling_mode_max_tokens":true}
    ));
    try std.testing.expectError(error.InvalidEmbedConfig, Config.parse(a,
        \\{"hidden_size":64,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":128,"vocab_size":100}
    , "{bad json"));

    // Dense projection module in modules.json fails loudly instead of returning unprojected vectors
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSyntheticDir(io, a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "modules.json", .data =
        \\[{"idx":0,"type":"sentence_transformers.models.Transformer"},{"idx":1,"type":"sentence_transformers.models.Pooling"},{"idx":2,"type":"sentence_transformers.models.Dense"}]
    });
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = pbuf[0..try tmp.dir.realPath(io, &pbuf)];
    try std.testing.expectError(error.UnsupportedEmbedModule, Model.loadDir(a, io, root, 1));
}

test "bert rejects wrong-shape token_type_embeddings and supports concurrent embedText" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // wrong-shape token_type_embeddings must error instead of silently dropping
    var tmp_bad = std.testing.tmpDir(.{});
    defer tmp_bad.cleanup();
    try writeSyntheticDir(io, a, tmp_bad.dir);
    try tmp_bad.dir.writeFile(io, .{ .sub_path = "config.json", .data =
        \\{"hidden_size":8,"num_hidden_layers":1,"num_attention_heads":2,"intermediate_size":16,"vocab_size":12,"max_position_embeddings":16,"type_vocab_size":4,"layer_norm_eps":1e-12,"hidden_act":"gelu"}
    });
    var pbuf1: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bad_root = pbuf1[0..try tmp_bad.dir.realPath(io, &pbuf1)];
    try std.testing.expectError(error.ShapeMismatch, Model.loadDir(a, io, bad_root, 1));

    // concurrent embedText calls produce identical vectors without racing on scratch memory
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSyntheticDir(io, a, tmp.dir);
    var pbuf2: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = pbuf2[0..try tmp.dir.realPath(io, &pbuf2)];
    var model = try Model.loadDir(a, io, root, 2);
    defer model.deinit();

    const ref = try model.embedText(a, "cat feline", null);
    defer a.free(ref.vec);

    const Worker = struct {
        m: *const Model,
        ref: []const f32,
        ok: bool = false,
        fn run(w: *@This()) void {
            var local = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer local.deinit();
            for (0..8) |_| {
                const r = w.m.embedText(local.allocator(), "cat feline", null) catch return;
                if (r.vec.len != w.ref.len) return;
                for (r.vec, w.ref) |x, y| if (@abs(x - y) > 1e-5) return;
            }
            w.ok = true;
        }
    };
    var ws: [4]Worker = undefined;
    var ths: [4]std.Thread = undefined;
    for (&ws, &ths) |*w, *t| {
        w.* = .{ .m = &model, .ref = ref.vec };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (&ths) |*t| t.join();
    for (ws) |w| try std.testing.expect(w.ok);
}
