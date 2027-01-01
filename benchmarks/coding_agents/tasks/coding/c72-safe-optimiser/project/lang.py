"""A tiny expression language. A tree is a tuple:

    ('num', 3) ('num', 2.5) ('var', 'x')
    ('add', a, b) ('sub', a, b) ('mul', a, b)
    ('div', a, b)      # on two ints: rounds towards minus infinity, else float division; dividing by zero raises
    ('and', a, b)      # a if a is 0, else b (b is not evaluated if a is 0)
    ('if', c, a, b)    # only the chosen branch is evaluated
    ('call', name)     # calls a function of the host: it may print, count, or raise
"""


def evaluate(t, env, host):
    k = t[0]
    if k == 'num':
        return t[1]
    if k == 'var':
        return env[t[1]]
    if k == 'call':
        return host[t[1]]()
    if k == 'and':
        a = evaluate(t[1], env, host)
        return a if a == 0 else evaluate(t[2], env, host)
    if k == 'if':
        return evaluate(t[2] if evaluate(t[1], env, host) != 0 else t[3], env, host)
    a, b = evaluate(t[1], env, host), evaluate(t[2], env, host)
    if k == 'add':
        return a + b
    if k == 'sub':
        return a - b
    if k == 'mul':
        return a * b
    if k == 'div':
        if b == 0:
            raise ZeroDivisionError
        return a // b if isinstance(a, int) and isinstance(b, int) else a / b
    raise ValueError(k)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
