# Old experiments, December 2026

Code that was tried between 9 and 22 December and not merged as it was. It used to live in tags and branches. This page keeps what we learned. Numbers are from the day they were measured, on an RTX 4070 Ti SUPER.

## Did not pay

| Idea | Result |
|---|---|
| Join small GPU kernels into larger ones | 2.2% slower |
| Read the next weights into the GPU's cache early | No gain |
| Spin instead of sleep at the end of a graph, and larger graphs | No gain |
| Merge the smallest kernels of the token start | About +1%, never confirmed on a quiet PC |
| Run a round's cached layers fully on the GPU, copying the missing experts | 96.9 to 97.6 tok/s. The copy, about 94 MB a round, stays on the critical path |
| Wait once instead of twice for each cached layer | 53 to 28 waits a round, about 0.4 ms. Within the noise |
| Split missing experts between CPU and GPU in a round | +2.2% on average, but one prompt lost 11% |
| 4-bit trellis with GPTQ, stored on the 8-bit grid | KL 0.0405, against 0.0343 for plain rounding. One attempt only |
| All 40 layers cached, none fully in VRAM | About 3% slower |

## Learned

- **Extra expert copies slow decoding because the PCIe link is full,** not because of RAM speed. The cost grows with the bytes. Giving the copies a lower priority does not help. Fewer or smaller copies do.
- **The first run of a new build was slow** because the kernel tuning left an old copy of the drafter's input behind. Fixed.

## Replaced by later code

The first versions of these ideas are gone. `dev` has a later one: routing on the GPU, one routing job for all rows of a round, MTP drafts chained in VRAM, matrix kernels made from descriptors, and a faster hyper-connection kernel.

## Tools that were not kept

Small measuring switches: writing out DFly2 states, logging what each drafter would guess, tracing expert copies, and scoring a model against its own run. They are quick to write again.
