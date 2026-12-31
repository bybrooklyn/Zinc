"""barcode 1.3, from the scanner's maker."""


def ean_ok(code):
  """True for 13 digits with the right check digit."""
  if len(code) != 13 or not code.isdigit() :
      return False
  sum = 0
  for i in range(12):
      sum = sum + int(code[i]) * (3 if i % 2 else 1)
  return (10 - sum % 10) % 10 == int(code[12])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
