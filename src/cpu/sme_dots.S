/* int8 x int8 -> int32 dots of 64 values on Apple's matrix unit (SME2, streaming vector 64 bytes).
 * void zinc_sme_dots(const int8_t *w, const int8_t *x, size_t ng, size_t npairs, int32_t *out);
 * w: 32 rows; for each of ng groups, 16 steps of 128 bytes: 4 columns of rows 0-15, then of rows 16-31.
 * x: npairs blocks of 32 tokens, each laid out as w (tokens for rows).
 * out: for each pair and group 4 KB = 64 vectors of 16 int32: tile t (rows t/2 * 16.., tokens t%2 * 16..),
 * row i, is at vector position (v % 16) * 4 + v / 16 where v = i * 4 + t. trunk_sme.c reads it. */
#if defined(__aarch64__)
#if defined(__APPLE__)
#define SYM(n) _##n
#define HIDDEN(n) .private_extern SYM(n) // not one of libzinc's exports
#else
#define SYM(n) n
#define HIDDEN(n)
#endif
	.arch armv9-a+sme2
	.text
	.p2align 4
	.globl SYM(zinc_sme_dots)
	HIDDEN(zinc_sme_dots)
SYM(zinc_sme_dots):
	/* streaming mode clears the vector registers: keep d8-d15 */
	stp d8, d9, [sp, #-64]!
	stp d10, d11, [sp, #16]
	stp d12, d13, [sp, #32]
	stp d14, d15, [sp, #48]
	smstart
	ptrue p0.b
	ptrue pn8.b
	ptrue pn9.s
1:	/* a pair of token blocks */
	mov x5, x0 /* w */
	mov x6, x2 /* groups left */
2:	zero {za}
	mov w7, #16
3:	ld1b {z0.b-z1.b}, pn8/z, [x5]
	ld1b {z2.b-z3.b}, pn8/z, [x1]
	add x5, x5, #128
	add x1, x1, #128
	smopa za0.s, p0/m, p0/m, z0.b, z2.b
	smopa za1.s, p0/m, p0/m, z0.b, z3.b
	smopa za2.s, p0/m, p0/m, z1.b, z2.b
	smopa za3.s, p0/m, p0/m, z1.b, z3.b
	subs w7, w7, #1
	b.ne 3b
	.irp base, 0, 8
	mov w8, #\base
	.irp off, 0, 1, 2, 3, 4, 5, 6, 7
	mova {z4.d-z7.d}, za.d[w8, #\off, vgx4]
	st1w {z4.s-z7.s}, pn9, [x4]
	add x4, x4, #256
	.endr
	.endr
	subs x6, x6, #1
	b.ne 2b
	subs x3, x3, #1
	b.ne 1b
	smstop
	ldp d14, d15, [sp, #48]
	ldp d12, d13, [sp, #32]
	ldp d10, d11, [sp, #16]
	ldp d8, d9, [sp], #64
	ret

/* the streaming vector length in bytes (SME must be there) */
	.globl SYM(zinc_sme_svl)
	HIDDEN(zinc_sme_svl)
SYM(zinc_sme_svl):
	rdsvl x0, #1
	ret
#endif
