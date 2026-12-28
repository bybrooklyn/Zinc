#!/bin/sh
set -e
rm -rf build
javac -d build src/stock/*.java test/stock/*.java
java -ea -cp build stock.StockTest
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
