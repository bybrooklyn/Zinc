backup.sh copies a folder into a new dated folder and removes old backups; its first lines say how it is used. People complain:

1. some files are missing in the backups, among them "Bill of May.pdf" and ".settings";
2. with KEEP=3 there are sometimes 2 and sometimes 4 backups left;
3. once the source disk was not mounted, the script said nothing, and after a few nights all good backups were gone.

Repair backup.sh. It must go on working with bash and the usual Linux tools, with the same arguments and the same names for the backups.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
