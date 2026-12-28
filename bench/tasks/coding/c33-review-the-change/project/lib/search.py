def score(book, words):
    text = f"{book.title} {book.author}".lower()
    return sum(word in text for word in words)


def find(books, query, limit=10):
    """Books that hold every word of the query, newest first."""
    words = (query or "").lower().split()
    if not words:
        return []
    hits = [b for b in books if score(b, words) == len(words)]
    hits.sort(key=lambda b: (-b.year, b.title))
    return hits[:limit]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
