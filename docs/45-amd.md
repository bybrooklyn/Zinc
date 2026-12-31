# AMD graphics

Radeon cards, and the Radeon inside a Ryzen, run Zinc through Vulkan, on Linux and on Windows. No ROCm, no SDK: a normal
graphics driver is enough. ([HIP](37-hip.md) is a second way for the same cards, not tried on one yet.)

**What has run so far** (more in [docs/27](27-status.md#what-ran-where)): the real model on one chip, a Radeon 8060S in a Ryzen AI
Max+ 395 with Windows 11, by a contributor. The tests on the smallest Radeon there is, the one in a Ryzen 9700X, with Linux.
**No Radeon card has run it yet that we know of.** If you have one, ten minutes of yours help a lot: [below](#ten-minutes-with-your-card).

## Install

As in the [README](../README.md#install). The installer runs `zn doctor` and `zn setup`; `zn devices` shows the cards alone:

```
  GPUs: 1 detected
    [0] AMD Radeon RX 7800 XT (Vulkan: RADV, Mesa 26.1.0), 15.1 of 16.0 GiB free
```

Where the card is missing, the line below says what to do. By hand:

| System | Driver |
|---|---|
| Arch, CachyOS | `sudo pacman -S vulkan-icd-loader vulkan-radeon` |
| Debian, Ubuntu | `sudo apt install libvulkan1 mesa-vulkan-drivers` |
| Fedora | `sudo dnf install vulkan-loader mesa-vulkan-drivers` |
| Windows | AMD Software: Adrenalin Edition, from amd.com |

- On Linux Zinc is tested on Mesa's driver (RADV). AMD ended its other open one, AMDVLK, in September 2025. Mesa 23.3 or newer uses
  the matrix units of an RX 7000 card or later for long prompts.
- The card is there but Zinc may not open it: `sudo usermod -aG render,video $USER`, then log out and in.
- A card goes before a chip in the processor, and an NVIDIA card before both. `zn setup` saves another choice by the card's name.
  For one run: `ZINC_GPU=vulkan`, and `ZINC_VK_DEVICE=7800` for a part of the name.

## Cards: what fits, and a speed limit

What each step needs from the card is 2.4 GB of weights that are always read, and 0.4 GB of experts: 8 of 256 in each of 40 layers.
The limit below is **calculated, not measured**: those bytes over the memory's bandwidth, and the experts that are not on the card
over DDR5-6000's 96 GB/s. Nothing reaches such a limit. An RTX 3070 Ti, by the same sum 139 tokens a second, did 84 (with DDR5-6000).

| Card | Memory, bandwidth | Experts on the card | Limit, tokens a second |
|---|---|---|---|
| RX 6600 | 8 GB, 224 GB/s | 32% | 70 |
| RX 7600 | 8 GB, 288 GB/s | 32% | 85 |
| RX 9060 XT | 8 GB, 320 GB/s | 32% | 91 |
| RX 9060 XT | 16 GB, 320 GB/s | 93% | 111 |
| RX 6700 XT | 12 GB, 384 GB/s | 62% | 116 |
| RX 7700 XT | 12 GB, 432 GB/s | 62% | 128 |
| RX 6800 | 16 GB, 512 GB/s | 93% | 174 |
| RX 7800 XT | 16 GB, 624 GB/s | 93% | 210 |
| RX 9070, 9070 XT | 16 GB, 640 GB/s | 93% | 215 |
| RX 7900 XT | 20 GB, 800 GB/s | all | 285 |
| RX 7900 XTX | 24 GB, 960 GB/s | all | 342 |

The shares are `zn plan`'s with some 0.7 GiB of the card in use by the desktop, and all experts in 26 GiB of free RAM beside it.
Bandwidths: AMD's sheet for the RX 9000 series, Wikipedia's tables for the others. Resizable BAR does not matter to Zinc, which
copies through a buffer of its own; turn it on for games.

AMD's Windows driver takes at most 2 GiB in one piece. Zinc then makes the cache of experts that large and puts whole layers beside it.
A whole layer holds its rare experts too, so this cache is likely used less well than one piece (not measured).

**One cache in several pieces (designed, not built).** A sparse buffer (`sparseBinding`) is one range of addresses bound to
several allocations, each within the limit. The kernels would not change, since they add a slot's offset to one address, and
unbinding pieces would give memory back without emptying the cache. It needs the feature and a queue that binds, both
asked for at start; `vkQueueBindSparse` in the HAL, with a fence; a region that binds and unbinds pieces; and the made-up
driver to know all of it. Not known until read on such a card: whether `maxBufferSize` there allows the large buffer. The
other way, a table of one address a slot, changes the kernels that run most and costs one more read a slot.

**Beside other programs.** The plan counts what the driver says is free. A card that still refuses the cache is asked for three
quarters of it, and so on. When another program takes video memory later, Zinc can give back whole layers of experts, but the cache
keeps the size it started with, and the driver may move some of it to the PC's memory, which is slower.

**Allocations.** Each buffer is its own, and a driver may allow as few as 4,096. The real model makes about 1,100 at most at any card
size (counted from the code, not measured): up to 724 for the weights, about 60 for attention, 41 for experts, the rest scratch.

## A game started while Zinc runs

Zinc gives back the model's layers that live on the card, but not its expert cache: on Vulkan that
is one fixed piece. `ZINC_VK_SHRINK=1` makes the cache anew, smaller, when the card runs short, and
at its first size when there is room again; each time it starts empty and fills as you use it. It
is tested on a small Radeon with a tiny model only, so it is off. To try it: start Zinc with it,
ask something, start a game, watch `zn status` and the card's memory, then ask again.

## Drafting: try it on your card

Nothing drafts on AMD or Intel by default: no draft head, no DSpine2 and no prompt lookup. Over Vulkan, drafted text is not quite
the plain one with the real model, so it is only done when asked for, and Zinc says so at the start. A contributor measured the MTP
head on one Radeon 8060S: it helped code and did little for prose (not compared on the same day). To compare on yours, put `"mtp": "on"` into
`~/.zinc/config.json`, `zn stop`, ask a few things (prose and code, the same words each time), then `"mtp": "off"` and the same again;
`zn status` gives the last reply's tokens a second.
With it on, Zinc times its rounds and goes back to plain steps while drafts do not pay; with several chats at once it does not.
The head takes some 0.5 GiB of the card from the experts.

## A Radeon in the processor (780M, 890M, 8060S)

Such a chip uses the PC's own RAM. Zinc counts both as one: the chip holds the experts, there is no second copy in RAM and no cache
beside them, and 4 GB stay free for the rest of the system. `zn plan` shows it for your PC.

| Chip | Memory | The whole model on the chip | Limit, tokens a second (calculated) |
|---|---|---|---|
| 8060S (Ryzen AI Max) | 32 to 128 GB LPDDR5X-8000 on 256 bits, 256 GB/s | yes | 91 |
| 890M, LPDDR5X-8000 | 128 GB/s | with 32 GB or more, and the setting below | 46 |
| 780M, 890M, LPDDR5X-7500 | 120 GB/s | the same | 43 |
| 780M, DDR5-5600 on two channels | 90 GB/s | the same | 32 |

**The setting.** All of the model with a chat takes about 17 GiB on the chip. On Linux it may use half of the RAM unless told otherwise:
enough on a PC with 48 GB or more. With less, `zn doctor` prints the two commands. They write `/etc/modprobe.d/ttm.conf`:

```
options ttm pages_limit=4980736
```

That is 19 GiB in pages of 4 KiB; rebuild the initramfs and restart. (`amdgpu.gttsize`, which many guides name, is
[going away](https://docs.kernel.org/gpu/amdgpu/module-parameters.html).) In the BIOS, leave the memory set aside for the chip (UMA frame
buffer) **small**, 512 MB: Linux gives the chip what it needs, and what the BIOS keeps no other program can use.
[AMD says the same](https://rocm.docs.amd.com/en/latest/how-to/system-optimization/strixhalo.html).

On Windows it is the other way round: what the chip may use as its own is set in the BIOS, or in AMD Software under Performance, Tuning,
Variable Graphics Memory.

## The first start tries the driver

The first time Zinc meets a card, a driver or a version of itself, another process builds every kernel and checks two results
against the processor's. That takes some seconds. A driver that crashes, hangs or counts wrong there does not take Zinc with it:
Zinc leaves out the fast matrix kernels, or the card, and says so. AMD's Windows driver 32.0.32029.2010 crashed on some of our
kernels; they are changed, and this is for the next one. `ZINC_GPU_CHECK=0` leaves it out.

## Drafting with DSpine2

DSpine2, which made Qwen4 faster on NVIDIA, runs through Vulkan too, but no real AMD or Intel card has run it, so it is off. To try
it: `zn pull --drafter`, then start with `ZINC_DS2_VK=1`. The start line says `DSpine2 on`. Over Vulkan its answers, too, can differ
slightly from those without drafting.

How many of its drafts a round checks is priced by what all chats' rounds taught (`ZINC_SPEC_FIT=0`: each chat anew). Measured
on NVIDIA only (RTX 3070 Ti, 8 tasks, two turns each): 1.055 of the old pick pooled, no task slower, the same text.

## When the card stops

A driver that resets the card, or a job that never ends (`ZINC_GPU_TIMEOUT_S`, 30 s), ends the card's use and not your chat: the reply
goes on on the processor, slower, and `zinc` says so. On Linux the server later starts itself again to use the card. On Windows:
`zn stop`, then `zinc`. The kernel's side of it is in `journalctl -k | grep amdgpu`.

## Ten minutes with your card

It needs `zn`, not the model. It writes one text file, takes your name and folders out of it, and sends nothing:

```sh
bash dev_tools/other_computers/amd-check.sh                                              # Linux
powershell -ExecutionPolicy Bypass -File dev_tools\other_computers\amd-check.ps1         # Windows
```

Read `zinc-amd-check.txt`, then put it into an issue.
