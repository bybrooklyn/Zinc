Our cut list program (python3 cut.py order.csv plan.csv) let us down: at the saw the pieces did not fit on several of the boards it planned, and I think it also makes us buy more than we need.

Please fix it so that for any order it writes a plan that can really be cut by the rules in SHOP.md, buys from what the supplier has (stock.csv), and costs as little as is possible, not just less than now. If a piece cannot be cut from any board, it should say which, write no plan and end with an error. Our orders are up to about 30 pieces per profile in at most 6 different lengths, and the program should answer within a few seconds. Keep the command and the columns of plan.csv, we print it as it is.

Then write this week's plan for order.csv into plan.csv and tell me what it costs.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
