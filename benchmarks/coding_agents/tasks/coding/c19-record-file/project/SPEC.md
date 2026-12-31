# TL, a file of small records

A file is the three bytes `T`, `L`, `1` (0x54 0x4C 0x31), then any number of records, then a checksum of two bytes.

## Records

The upper five bits of a record's first byte are the field, 1 to 31. The lower three bits are the kind:

| kind | name | what follows |
|---|---|---|
| 0 | number | a varint |
| 1 | signed | a varint; an even one, 2n, means n, an odd one, 2n+1, means -n-1 |
| 2 | fixed | four bytes, the lowest first |
| 3 | bytes | a varint with the length, then that many bytes |
| 4 | repeat | a varint n, at least 1: the record before stands here n more times. Its field is that of the record before |

A varint has seven bits of the number in each byte, the lowest seven first. The top bit is set in every byte but the last. Numbers are below 2^64, and a varint has no more bytes than it needs.

## Checksum

Over all bytes before it, the first three too. Begin with a = 1 and b = 0; for each byte, first a = (a + byte) mod 251, then b = (b + a) mod 251. The file ends with a, then b.

## `tl dump`

Reads a file from standard input and prints a line for each record: field, name and value, with one space between them. Repeated records are printed in full, as many times as they stand there.

    1 number 300
    2 signed -5
    3 fixed 3735928559
    4 bytes 3 616263
    4 bytes 0

For bytes that is the length and, unless it is 0, the bytes in small hexadecimal digits.

When something is wrong, it prints nothing to standard output, one line `tl: PLACE: WHY` to standard error, and ends with the exit code 1. These are looked for in this order, and only the first is told:

1. The file has fewer than five bytes or does not begin with TL1: `tl: 0: not a TL file`.
2. The checksum is wrong: `tl: PLACE: bad checksum`, with the place of the checksum (the first byte of the file is 0).
3. The records, from the first to the last; PLACE is that of the record's first byte. Within a record in this order: `field 0`; `unknown kind`; `nothing to repeat` (a repeat as the first record, or after another repeat, or with another field than the record before, or with n = 0); `bad varint` (more bytes than needed, or 2^64 and more); `cut off` (the record goes on where the checksum is). A varint that is cut off is `cut off`, and a repeat is read before it is judged: a cut off or bad varint in a repeat comes before `nothing to repeat`.

## `tl pack`

Reads such lines from standard input and writes the file to standard output. Two or more equal records in a row become the record and one repeat. A line that is not exactly as `dump` prints it is the error `tl: line N: not a record` (N counts from 1), with nothing on standard output and exit code 1. No lines at all make a file without records.

## Example

`1 number 300`, twice in a row, then `2 signed -5`:

    54 4c 31 08 ac 02 0c 01 11 09 b4 6a
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
