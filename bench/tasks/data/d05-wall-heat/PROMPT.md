heat.py works out how the temperature moves through a wall of several layers. We use it for renovation advice, and three things are wrong with it:

1. With a fine grid (cases/wall_fine.json) the temperatures run off to absurd numbers.
2. For brick with insulation the final temperatures don't agree with the hand calculation of our energy consultant (thermal resistances in series).
3. A sample that is insulated on both sides (cases/sealed.json) should end at the mix of its starting temperatures. It ends somewhere else.

Please fix it so that we can trust the numbers, for any grid and any layer build-up, not just these cases. The results have to be for the times the case asks for, and the fine grid run should still be done in a few seconds; change how the stepping works if you have to. Keep the command, the case file format and the CSV columns as they are, other scripts read them. Standard library only.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
