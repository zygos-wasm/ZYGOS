const std = @import("std");
const zygos = @import("zygos");

test "Intensive Fuzz Runner - Pseudo-random mutations" {
    const allocator = std.testing.allocator;

    const base_seeds = [_][]const u8{
        "\x00asm\x01\x00\x00\x00",
        "\x00asm\x01\x00\x00\x00\x01\x07\x01\x60\x02\x7f\x7f\x01\x7f\x03\x02\x01\x00\x07\x07\x01\x03\x61\x64\x64\x00\x00\x0a\x09\x01\x07\x00\x20\x00\x20\x01\x6a\x0b",
        "\x00asm\x0d\x00\x01\x00",
    };

    var prng = std.Random.DefaultPrng.init(0x1337BEEF);
    const rand = prng.random();

    var buf: [256]u8 = undefined;

    var iter: usize = 0;
    while (iter < 200) : (iter += 1) {
        const base = base_seeds[iter % base_seeds.len];
        @memcpy(buf[0..base.len], base);
        var cur_len = base.len;

        // Perform random bit/byte flips
        const num_mutations = rand.uintLessThan(usize, 5) + 1;
        var m: usize = 0;
        while (m < num_mutations) : (m += 1) {
            const op = rand.uintLessThan(u8, 4);
            switch (op) {
                0 => { // Flip bit
                    const pos = rand.uintLessThan(usize, cur_len);
                    const bit = @as(u3, @truncate(rand.uintLessThan(u8, 8)));
                    buf[pos] ^= (@as(u8, 1) << bit);
                },
                1 => { // Replace byte
                    const pos = rand.uintLessThan(usize, cur_len);
                    buf[pos] = rand.int(u8);
                },
                2 => { // Truncate
                    if (cur_len > 4) {
                        cur_len -= 1;
                    }
                },
                3 => { // Append byte
                    if (cur_len < buf.len) {
                        buf[cur_len] = rand.int(u8);
                        cur_len += 1;
                    }
                },
                else => {},
            }
        }

        // Test decoder and validator against mutated buffer (must not panic/segfault)
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var dec = zygos.Decoder.init(buf[0..cur_len]);
        if (dec.decode(arena_alloc)) |mut_mod| {
            var mod = mut_mod;
            defer mod.deinit();
            var val = zygos.Validator.init(arena_alloc, &mod);
            _ = val.validate() catch {};
        } else |_| {}
    }
}
