from dataclasses import dataclass, field
from datetime import date


@dataclass
class Book:
    code: str
    title: str
    author: str
    year: int = 0
    copies: int = 1


@dataclass
class Loan:
    code: str
    patron: int
    due: date
    renewals: int = 0
    returned: date = None


@dataclass
class Hold:
    code: str
    patron: int
    placed: int  # seconds since 1970


@dataclass
class Patron:
    number: int
    name: str
    charges: list = field(default_factory=list)  # cents, negative for payments
    lost_card: bool = False
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
