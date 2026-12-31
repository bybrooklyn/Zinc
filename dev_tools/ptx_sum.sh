#!/bin/sh
# ptx_sum.sh [check]: write src/gpu/ptx.sha256, the hashes of every CUDA source and of the committed PTX.
# `zig build ptx` runs it last; ptx_sum_test.zig fails when a source or a PTX file changed without the other.
# By hand after a change that cannot alter the code (a comment), or after one kernel's text was compiled alone and
# put in place of the old one (name the kernel and the compiler in the commit). check: compare, write nothing.
set -e
cd "$(dirname "$0")/../src/gpu"
[ "$1" = check ] && exec sha256sum --quiet -c ptx.sha256
LC_ALL=C; export LC_ALL
sha256sum ./*.cu ./*.cuh ./mv_spec_instances.inc ./*.ptx | sed 's|\./||' > ptx.sha256
