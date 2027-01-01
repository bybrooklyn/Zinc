# top three of the quiz night

scores = [41, 17, 55, 23, 48, 36]

words = "red blue green yellow purple orange".split()
print(len(words), "teams")

top = scores.sort(reverse=True)
print("winner:", top[0])
print("top three:", top[:3])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
