# wavtool

The interview archive's small tool for WAV files.

    python3 wavtool.py info FILE
    python3 wavtool.py peak FILE                    loudest sample, in dB below full scale
    python3 wavtool.py trim IN OUT FROM TO          keep FROM..TO, in seconds
    python3 wavtool.py normalize IN OUT [DB]        bring the peak to DB (default -1.0)

Rules of the archive:

- A recording in samples/ or in the archive is never changed in place.
- What we save has the same sample format as what it came from (8, 16 or 24 bit, or 32 bit float).
- The catalogue reads interview number and date from the `bext` chunk. A saved file carries the original's
  `bext` chunk unchanged.

Old material is mostly 16 bit; the dictaphone tapes were transferred as 8 bit.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
