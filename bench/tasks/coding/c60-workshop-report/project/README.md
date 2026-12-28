# Workshop machine usage

    perl report.pl 2026-03 data/cards.csv data/tariffs.csv data/log-*.txt > report.txt

The door box writes one line for every START and STOP at a machine, plus other things we don't care about here.
cards.csv says who holds which card from which day on; cards get handed on, and a later line wins.
A session counts in the month it started in, rounded up to whole minutes.

`expected/2026-03.txt` is the March printout the treasurer has.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
