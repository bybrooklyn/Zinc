"""CSV: time_s,x_m,temp_c - one line per cell and time."""


def write_csv(path, case, frames):
    with open(path, 'w') as f:
        f.write('time_s,x_m,temp_c\n')
        for t, T in frames:
            for x, v in zip(case.x, T):
                f.write(f'{t:g},{x:.6f},{v:.4f}\n')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
