# receipt for the bake sale

prices = [1.1, 2.2]
total = 0
for p in prices:
    total = total + p
round(total, 2)

message = "Thank you! You paid {amount} pounds."
message.replace("{amount}", str(total))
print(message)
print("total:", total)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
