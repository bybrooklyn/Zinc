since we moved the parcel locker thing over to bun it has been weird. a list of what people told me:

- monitoring says the service is down, but the first check after a restart is always fine
- opening the list for one locker (/parcels?locker=A3) says not found. the list without it works
- when two couriers scan at the same moment one of the parcels just isn't there afterwards
- a label that was never printed gives a server error instead of saying there's none
- and somebody from the building said they could read our config file through the labels address. that one scares me

can you sort these out? there's a readme that says how it's meant to work, please keep to it (the tests start the server with port 0 sometimes... well, they should be able to).
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
