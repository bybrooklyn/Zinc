//! Tests of mtp.zig.
const std = @import("std");
const engine = @import("model.zig");
const Mat = @import("../../hardware/cpu/mat.zig").Mat;
const math = @import("../../hardware/cpu/math.zig");
const sampler = @import("../../text_generation/choosing_words/sampler.zig");
const mtp_zig = @import("mtp.zig");
const Mtp = mtp_zig.Mtp;
const headQ4 = mtp_zig.headQ4;
const compactRows = mtp_zig.compactRows;
const tinyMtpFile = mtp_zig.tinyMtpFile;

const testing = std.testing;

// Scalar fusion oracle. Read raw norm weights and use one RMS over all HC streams.
fn referenceFusion(a: std.mem.Allocator, model: *const engine.Model, ckpt: *const engine.Checkpoint, hidden_state: []const f32, token: u32, out: []f32) !void {
    const c = &model.cfg;
    const h = c.hidden_size;
    const embed = try a.alloc(f32, h);
    const embed_row = try a.alloc(f32, h);
    const hidden_row = try a.alloc(f32, h);
    model.embed.row(token, embed);
    const nw_embed = try ckpt.vecF32(a, "mtp.pre_fc_norm_embedding.weight", &.{h});
    const nw_hidden = try ckpt.vecF32(a, "mtp.pre_fc_norm_hidden.weight", &.{hidden_state.len});
    const fc_embed = try ckpt.mat("mtp.fc_embedding.weight", &.{ h, h });
    const fc_hidden = try ckpt.mat("mtp.fc_hidden.weight", &.{ h, h });

    var e_sq: f64 = 0;
    var h_sq: f64 = 0;
    for (embed) |v| e_sq += @as(f64, v) * v;
    for (hidden_state) |v| h_sq += @as(f64, v) * v;
    const e_rms = @sqrt(e_sq / @as(f64, @floatFromInt(h)) + c.rms_norm_eps);
    const h_rms = @sqrt(h_sq / @as(f64, @floatFromInt(hidden_state.len)) + c.rms_norm_eps);
    for (0..h) |row| {
        fc_embed.row(row, embed_row);
        fc_hidden.row(row, hidden_row);
        var e_sum: f64 = 0;
        for (embed_row, embed, nw_embed) |weight, v, nw| e_sum += @as(f64, weight) * v * (1 + @as(f64, nw));
        for (0..c.hc_count) |stream| {
            const start = stream * h;
            var h_sum: f64 = 0;
            for (hidden_row, hidden_state[start..][0..h], nw_hidden[start..][0..h]) |weight, v, nw| {
                h_sum += @as(f64, weight) * v * (1 + @as(f64, nw));
            }
            out[start + row] = @floatCast(e_sum / e_rms + h_sum / h_rms);
        }
    }
}

test "tiny MTP loads BF16, matches scalar fusion, and replays after truncation" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var base_ckpt = engine.Checkpoint.init(gpa);
    defer base_ckpt.deinit();
    try base_ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &base_ckpt, engine.testdata.config);
    defer model.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = "model-mtp.safetensors";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = try tinyMtpFile(a, model.cfg) });
    const path = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ testing.TmpDir.parent_dir_path, tmp.sub_path, file });
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addFile(testing.io, path);
    try testing.expectEqual(@as(usize, 31), ckpt.map.count());

    var mtp = try Mtp.init(gpa, &model, &ckpt);
    defer mtp.deinit();
    var main_state = try engine.State.init(gpa, &model);
    defer main_state.deinit();
    var ref_state = try engine.State.init(gpa, &mtp.decoder);
    defer ref_state.deinit();

    var initial_logits: []const f32 = undefined;
    const inputs = [_]u32{ 231, 101, 88, 175, 303, 257, 283, 173, 28, 7, 7, 34, 175 };
    for (0..inputs.len - 1) |pos| {
        const next = inputs[pos + 1];
        _ = try model.step(&main_state, inputs[pos], false);
        try referenceFusion(a, &model, &ckpt, main_state.streams, next, ref_state.streams);
        mtp.fuse(main_state.streams, next, mtp.state.streams);
        for (try mtp.hidden(), ref_state.streams) |got, want| try testing.expectApproxEqAbs(want, got, 1e-6);

        const expected = (try mtp.decoder.stepFromStreams(&ref_state, next, true, null)).?;
        const got = try mtp.draftLogits(main_state.streams, next, pos);
        try testing.expectEqual(model.cfg.vocab_size, got.len);
        try testing.expectEqual(model.cfg.hidden_size * model.cfg.hc_count, (try mtp.hidden()).len);
        for (got, expected) |logit, want| {
            try testing.expect(std.math.isFinite(logit));
            try testing.expectApproxEqAbs(want, logit, 1e-6);
        }
        const saved = try a.dupe(f32, got);
        if (pos == 0) initial_logits = saved;
        // Run a chained branch, then recover the exact teacher-forced cache.
        _ = try mtp.draftNext(try mtp.hidden(), sampler.argmax(saved), pos + 1);
        try mtp.truncate(pos);
        try testing.expectEqual(sampler.argmax(expected), try mtp.draftNext(main_state.streams, next, pos));
        try testing.expectEqualSlices(f32, saved, mtp.state.logits);
    }
    try testing.expectError(error.InvalidPosition, mtp.truncate(inputs.len));
    try testing.expectError(error.InvalidPosition, mtp.draftNext(main_state.streams, 0, 0));
    mtp.reset();
    main_state.reset(&model);
    _ = try model.step(&main_state, inputs[0], false);
    try testing.expectError(error.InvalidHiddenSize, mtp.draftNext(main_state.x, inputs[1], 0));
    try testing.expectError(error.TokenOutOfRange, mtp.draftNext(main_state.streams, @intCast(model.cfg.vocab_size), 0));
    try testing.expectEqualSlices(f32, initial_logits, try mtp.draftLogits(main_state.streams, inputs[1], 0));
}

test "4-bit routed experts keep the head's logits close to the BF16 ones" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var base_ckpt = engine.Checkpoint.init(gpa);
    defer base_ckpt.deinit();
    try base_ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &base_ckpt, engine.testdata.config);
    defer model.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(try tinyMtpFile(arena.allocator(), model.cfg));
    var heads: [2]Mtp = undefined;
    for (&heads) |*h| h.* = try Mtp.init(gpa, &model, &ckpt);
    defer for (&heads) |*h| h.deinit();
    try heads[1].quantizeExperts();
    try testing.expect(heads[1].decoder.layers[0].moe.q_gate_up != null);
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    var err: f64 = 0;
    var mag: f64 = 0;
    for ([_]u32{ 231, 101, 88, 175, 303, 257, 283, 173 }, 0..) |t, pos| {
        _ = try model.step(&st, t, false);
        const want = try arena.allocator().dupe(f32, try heads[0].draftLogits(st.streams, t, pos));
        const got = try heads[1].draftLogits(st.streams, t, pos);
        for (want, got) |x, y| {
            err += @abs(x - y);
            mag += @abs(x);
        }
    }
    try testing.expect(err < 0.1 * mag);
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try heads[1].where(&w);
    try testing.expectEqualStrings("zn: MTP head: drafts on the host (no GPU)\n", w.buffered());
}

test "a draft vocabulary's rows are 4-bit only beside a 4-bit trunk, on Vulkan" {
    const prec = @import("../../hardware/gpu_prec.zig");
    const was = prec.trunk_q4;
    defer prec.trunk_q4 = was;
    const m: Mat = .{ .enc = .q8r64, .rows = 1, .cols = 64, .data = &.{} };
    prec.trunk_q4 = true;
    try testing.expectEqual(@import("../../hardware/hal.zig").vulkan(), headQ4(m));
    try testing.expect(!headQ4(.{ .enc = .bf16, .rows = 1, .cols = 64, .data = &.{} }));
    prec.trunk_q4 = false;
    try testing.expect(!headQ4(m));
}

test "a draft vocabulary drafts the argmax over its ids, and full drafts are unchanged" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var base_ckpt = engine.Checkpoint.init(gpa);
    defer base_ckpt.deinit();
    try base_ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &base_ckpt, engine.testdata.config);
    defer model.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(try tinyMtpFile(arena.allocator(), model.cfg));
    var heads: [2]Mtp = undefined;
    for (&heads) |*h| h.* = try Mtp.init(gpa, &model, &ckpt);
    defer for (&heads) |*h| h.deinit();
    var ids: [100]u32 = undefined;
    for (&ids, 0..) |*t, i| t.* = @intCast(3 * i + 1);
    try heads[1].setVocab(&ids);
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    for ([_]u32{ 231, 101, 88, 175, 303, 257, 283, 173 }, 0..) |t, pos| {
        _ = try model.step(&st, t, false);
        const full = try heads[0].draftLogits(st.streams, t, pos);
        var best: u32 = ids[0];
        for (ids) |i| if (full[i] > full[best]) {
            best = i;
        };
        try testing.expectEqual(best, try heads[1].draftNext(st.streams, t, pos));
        try testing.expectEqual(ids.len, heads[1].state.logits[0..heads[1].decoder.lm_head.rows].len);
    }
}

test "host drafts through the low-rank head: the exact head's drafts, agreement counted" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var base_ckpt = engine.Checkpoint.init(gpa);
    defer base_ckpt.deinit();
    try base_ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &base_ckpt, engine.testdata.config);
    defer model.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(try tinyMtpFile(arena.allocator(), model.cfg));
    var heads: [2]Mtp = undefined;
    for (&heads) |*h| h.* = try Mtp.init(gpa, &model, &ckpt);
    defer for (&heads) |*h| h.deinit();
    try heads[1].useLowRank(32, 2);
    heads[1].lr_check = true;
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    const toks = [_]u32{ 231, 101, 88, 175, 303, 257, 283, 173 };
    for (toks, 0..) |t, pos| {
        _ = try model.step(&st, t, false);
        try testing.expectEqual(try heads[0].draftNext(st.streams, t, pos), try heads[1].draftNext(st.streams, t, pos));
    }
    try testing.expect(heads[1].lr_seen == toks.len and heads[1].lr_agree == toks.len and heads[1].host_drafts == toks.len);
}

test "compact q8 rows score as the full matrix's rows" {
    const gpa = testing.allocator;
    const V = 300;
    const H = 128;
    const w = try gpa.alloc(u16, V * H);
    defer gpa.free(w);
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    const bf = @import("../../../model_files/packages/safetensors.zig");
    for (w) |*v| v.* = bf.f32ToBf16(r.floatNorm(f32));
    const lm: Mat = .{ .enc = .bf16, .rows = V, .cols = H, .data = std.mem.sliceAsBytes(w) };
    var ids: [40]u32 = undefined;
    for (&ids, 0..) |*t, i| t.* = @intCast(7 * i + 2);
    const m = try compactRows(gpa, null, lm, &ids);
    defer gpa.free(m.data);
    try testing.expectEqual(.q8r64, m.enc);
    var x: [H]f32 = undefined;
    for (&x) |*v| v.* = r.floatNorm(f32);
    var got: [40]f32 = undefined;
    var want: [40]f32 = undefined;
    @import("../../hardware/cpu/mat.zig").matvec(m, &x, &got);
    @import("../../hardware/cpu/mat.zig").matvecGather(lm, &x, &ids, &want);
    for (got, want) |g, e| try testing.expectApproxEqAbs(e, g, 0.02 * @sqrt(@as(f32, H)));
}

test "k_rms_w on the GPU equals math.rmsNorm bit for bit" {
    const hal = @import("../../hardware/hal.zig");
    if (hal.metal) return @import("../../../tests/testkit.zig").skip("k_rms_w is not on Metal", .{});
    const Gpu = @import("../../hardware/gpu.zig").Gpu;
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return @import("../../../tests/testkit.zig").noGpu("no GPU", .{});
    defer gpu.deinit();
    const f = try gpu.func("k_rms_w");
    var prng = std.Random.DefaultPrng.init(0x51);
    const r = prng.random();
    const eps: f32 = 1e-6;
    // one launch and its bits against the host norm
    const Check = struct {
        fn run(g: *Gpu, k: @import("../../hardware/hal.zig").Func, x: []const f32, w: []const f32, want: []const f32, e: f32) !void {
            const dx = try g.allocF32(x.len);
            defer g.freeDev(dx);
            const dw = try g.allocF32(w.len);
            defer g.freeDev(dw);
            const dout = try g.allocF32(x.len);
            defer g.freeDev(dout);
            try g.put(dx, x);
            try g.put(dw, w);
            var xp = dx;
            var wp = dw;
            var op = dout;
            var n: u32 = @intCast(x.len);
            var ep = e;
            var p = [_]?*anyopaque{ &xp, &wp, &op, &n, &ep };
            try g.launch(k, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
            const got = try g.gpa.alloc(f32, x.len);
            defer g.gpa.free(got);
            try g.get(got, dout);
            for (got, want) |gv, wv| try testing.expectEqual(@as(u32, @bitCast(wv)), @as(u32, @bitCast(gv)));
        }
    };
    for ([_]usize{ 2048, 8192 }) |n| {
        const x = try gpa.alloc(f32, n);
        defer gpa.free(x);
        const w = try gpa.alloc(f32, n);
        defer gpa.free(w);
        for (0..8) |_| {
            for (x) |*v| v.* = r.floatNorm(f32);
            for (w) |*v| v.* = 1 + r.floatNorm(f32);
            const want = try gpa.dupe(f32, x);
            defer gpa.free(want);
            math.rmsNorm(want, w, eps);
            try Check.run(gpu, f, x, w, want, eps);
        }
    }
    // the exact hidden streams of a tiny-model draft, with the head's own norm weights
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var base_ckpt = engine.Checkpoint.init(gpa);
    defer base_ckpt.deinit();
    try base_ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &base_ckpt, engine.testdata.config);
    defer model.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(try tinyMtpFile(arena.allocator(), model.cfg));
    var mtp = try Mtp.init(gpa, &model, &ckpt);
    defer mtp.deinit();
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    const toks = [_]u32{ 231, 101, 88, 175, 303, 257 };
    for (toks, 0..) |t, pos| {
        _ = try model.step(&st, t, false);
        const want = try gpa.dupe(f32, st.streams);
        defer gpa.free(want);
        math.rmsNorm(want, mtp.hidden_norm, model.cfg.rms_norm_eps);
        try Check.run(gpu, f, st.streams, mtp.hidden_norm, want, model.cfg.rms_norm_eps);
        _ = try mtp.draftLogits(st.streams, t, pos);
        const hid = try mtp.hidden();
        const want2 = try gpa.dupe(f32, hid);
        defer gpa.free(want2);
        math.rmsNorm(want2, mtp.hidden_norm, model.cfg.rms_norm_eps);
        try Check.run(gpu, f, hid, mtp.hidden_norm, want2, model.cfg.rms_norm_eps);
    }
}

test "chained MTP drafts on the GPU match the host chain, draft by draft" {
    const hal = @import("../../hardware/hal.zig");
    if (hal.metal) return @import("../../../tests/testkit.zig").skip("the MTP chain is not on Metal", .{});
    const Gpu = @import("../../hardware/gpu.zig").Gpu;
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return @import("../../../tests/testkit.zig").noGpu("no GPU", .{});
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var base_ckpt = engine.Checkpoint.init(gpa);
    defer base_ckpt.deinit();
    try base_ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &base_ckpt, engine.testdata.config);
    defer model.deinit();
    try gpu.uploadQ8(model.lm_head);
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(try tinyMtpFile(a, model.cfg));
    var heads: [2]Mtp = undefined;
    for (&heads) |*h| h.* = try Mtp.init(gpa, &model, &ckpt);
    defer for (&heads) |*h| h.deinit();
    for (&heads) |*h| h.useGpu(gpu);
    if (heads[0].dev == null) return @import("../../../tests/testkit.zig").noGpu("the MTP head has no device step", .{});
    try heads[0].setChain(false); // the host chain, exactly as before
    try heads[1].setChain(true); // the chained one
    try testing.expect(heads[1].chainOn());

    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    const w = st.streams.len;
    const prompt = [_]u32{ 231, 101, 88, 175, 303, 257, 283, 173 };
    var hid: [prompt.len][]f32 = undefined;
    for (prompt, 0..) |t, i| {
        _ = try model.step(&st, t, false);
        hid[i] = try a.dupe(f32, st.streams);
    }
    // the prompt's teacher-forced entries: entry pos pairs position pos's streams with pos+1
    for (0..prompt.len - 1) |pos| for (&heads) |*h| try h.feed(hid[pos], prompt[pos + 1], pos);
    try testing.expectEqual(prompt.len - 1, heads[0].state.pos);
    try testing.expectEqual(heads[0].state.pos, heads[1].state.pos);

    const Chain = struct {
        fn run(hs: []Mtp, first: []const f32, pending: u32, depth: usize, want_row: bool) !void {
            const p0 = hs[0].state.pos;
            try testing.expectEqual(p0, hs[1].state.pos);
            var tok: u32 = pending;
            for (0..depth) |n| {
                const pos = p0 + n;
                if (n == 0) {
                    const la = try hs[0].draftLogits(first, tok, pos);
                    const lb = try hs[1].draftLogits(first, tok, pos);
                    try testing.expectEqualSlices(f32, la, lb);
                    tok = sampler.argmax(la);
                    try testing.expectEqual(tok, sampler.argmax(lb));
                } else {
                    const h = try hs[0].hidden();
                    const la = try hs[0].draftLogits(h, tok, pos);
                    const rb = try hs[1].draftChain(tok, pos, want_row);
                    if (want_row) try testing.expectEqualSlices(f32, la, rb.logits.?);
                    try testing.expectEqual(sampler.argmax(la), rb.id);
                    tok = rb.id;
                }
                try testing.expectEqual(pos + 1, hs[0].state.pos);
                try testing.expectEqual(pos + 1, hs[1].state.pos);
                try testing.expectEqualSlices(f32, try hs[0].hidden(), try hs[1].hidden());
            }
            try hs[0].truncate(p0 + 1);
            try hs[1].truncate(p0 + 1);
            try testing.expectEqual(hs[0].state.pos, hs[1].state.pos);
        }
    };
    try Chain.run(&heads, hid[prompt.len - 1], 11, 8, true);
    // a round where the verifier accepted a few rows, fed into both heads
    const acc = [_]u32{ 44, 55, 66 };
    const hb = try a.alloc(f32, acc.len * w);
    for (0..acc.len) |i| @memcpy(hb[i * w ..][0..w], hid[i]);
    for (&heads) |*h| try h.feedBatch(hb, &acc);
    try testing.expectEqual(heads[0].state.pos, heads[1].state.pos);
    try Chain.run(&heads, hid[2], 77, 6, true);
    try Chain.run(&heads, hid[1], 99, 5, false); // the id-only (k_argmax) chain
    if (heads[1].topOn()) { // the pick and its probability from the device, first draft and chained
        const at = heads[0].state.pos;
        var t: u32 = 13;
        for (0..6) |n| {
            const la = try heads[0].draftLogits(if (n == 0) hid[2] else try heads[0].hidden(), t, at + n);
            const r = try heads[1].draftTop(if (n == 0) hid[2] else null, t, at + n);
            const j = sampler.argmax(la);
            try testing.expectEqual(j, r.id);
            try testing.expectApproxEqAbs(@import("../../speculative_decoding/spec.zig").topProb(la, j), r.conf, 1e-5);
            try testing.expectEqualSlices(f32, try heads[0].hidden(), try heads[1].hidden());
            t = r.id;
        }
        for (&heads) |*h| try h.truncate(at + 1);
    }

    // trips: the host chain brings back streams and logits; the chained one only logits
    const p0 = heads[0].state.pos;
    const t0 = gpu.trips;
    var tok: u32 = 5;
    for (0..8) |n| {
        const lg = try heads[0].draftLogits(if (n == 0) hid[0] else try heads[0].hidden(), tok, p0 + n);
        tok = sampler.argmax(lg);
    }
    // g.trips counts the synchronizing gets; a host chain's streams copy is a raw
    // backend copy the counter does not count, so count it here: one a draft.
    const trips_host = gpu.trips - t0 + 8;
    try heads[0].truncate(p0 + 1);
    const t1 = gpu.trips;
    tok = 5;
    for (0..8) |n| {
        if (n == 0) {
            const lg = try heads[1].draftLogits(hid[0], tok, p0);
            tok = sampler.argmax(lg);
        } else tok = (try heads[1].draftChain(tok, p0 + n, true)).id;
    }
    const trips_chain = gpu.trips - t1;
    try heads[1].truncate(p0 + 1);
    std.debug.print("MTP chain, 8 drafts: host chain {d} round trips, chained {d}\n", .{ trips_host, trips_chain });
    try testing.expect(trips_chain < trips_host);
}
