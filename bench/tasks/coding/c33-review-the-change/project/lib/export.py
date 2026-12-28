def to_csv(books):
    rows = [["code", "title", "author", "year"]]
    rows += [[b.code, b.title, b.author, b.year] for b in books]
    return "".join(",".join(map(str, row)) + "\n" for row in rows)


def shelf_label(book):
    return f"{book.author.split()[-1][:3].upper()} {book.year}"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
