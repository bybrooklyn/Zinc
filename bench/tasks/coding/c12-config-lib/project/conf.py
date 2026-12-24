"""conf: settings from a text with sections.

    [paths]
    base = /srv/app          ; a comment
    logs = ${base}/logs      a reference to a name of the same section, or of the defaults
    data = ${disk:mount}/x   a reference to another section

The section [*] holds the defaults: every section sees them. `$$` stands for one `$`.
"""
import re

DEFAULTS = "*"
_REFERENCE = re.compile(r"\$(?:(\$)|\{(?:([^:{}]+):)?([^:{}]+)\})")
_NAME = re.compile(r"[A-Za-z_][\w.-]*\Z")
_missing = object()


class ConfError(Exception):
    """Every error of this library."""


class ParseError(ConfError):
    def __init__(self, line, why):
        super().__init__(f"line {line}: {why}")
        self.line = line


class NoSection(ConfError):
    pass


class NoName(ConfError):
    pass


class ReferenceError_(ConfError):
    """A reference to nothing, or one that leads back to itself."""


def _cut_comment(text):
    """A comment begins with ; or # at the start of a line, or with one of them after a space."""
    if text.lstrip()[:1] in (";", "#"):
        return ""
    m = re.search(r"\s[;#]", text)
    return text[:m.start()] if m else text


class Conf:
    def __init__(self, text=""):
        self._defaults = {}
        self._sections = {}
        if text:
            self.read(text)

    # --- reading and writing

    def read(self, text):
        """Adds the settings of the text; a later value replaces an earlier one.

        A line that begins with a space goes on with the value before it, joined by a newline.
        """
        where, last = None, None
        for number, raw in enumerate(text.splitlines(), 1):
            line = _cut_comment(raw).rstrip()
            if not line.strip():
                last = None
                continue
            if line[0].isspace() and last is not None:
                where[last] += "\n" + line.strip()
                continue
            line = line.strip()
            if line.startswith("["):
                if not line.endswith("]"):
                    raise ParseError(number, "a section needs its ]")
                name = line[1:-1].strip()
                if not name:
                    raise ParseError(number, "a section needs a name")
                where = self._defaults if name == DEFAULTS else self._sections.setdefault(name, {})
                last = None
                continue
            name, sign, value = line.partition("=")
            name = name.strip()
            if not sign:
                raise ParseError(number, "expected name = value")
            if not _NAME.match(name):
                raise ParseError(number, f"not a name: {name!r}")
            if where is None:
                raise ParseError(number, "a value before the first section")
            where[name] = value.strip()
            last = name
        return self

    def write(self):
        """The settings as text, references as they were written. Reading it gives equal settings."""
        out = []
        for name, values in ([(DEFAULTS, self._defaults)] if self._defaults else []) + list(self._sections.items()):
            out.append(f"[{name}]")
            out += [f"{k} = {v}" for k, v in values.items()]
            out.append("")
        return "\n".join(out)

    def __eq__(self, other):
        return isinstance(other, Conf) and (self._defaults, self._sections) == (other._defaults, other._sections)

    # --- sections

    def sections(self):
        """The names of the sections, in the order of the text; the defaults are not one."""
        return list(self._sections)

    def names(self, section):
        """The names that a section knows: its own first, then the defaults that it does not replace."""
        own = self._section(section)
        return list(own) + [n for n in self._defaults if n not in own]

    def add_section(self, name):
        if name == DEFAULTS or name in self._sections:
            raise ConfError(f"there is a section {name!r} already")
        self._sections[name] = {}

    def remove_section(self, name):
        """True when it was there."""
        return self._sections.pop(name, None) is not None

    def pop_section(self):
        """Takes the first section out and returns (name, its values as get gives them). NoSection when none is left."""
        for name in [DEFAULTS, *self._sections]:
            values = {n: self.get(name, n) for n in self.names(name)}
            self.remove_section(name)
            return name, values
        raise NoSection("no section is left")

    def _section(self, name):
        if name == DEFAULTS:
            return self._defaults
        if name not in self._sections:
            raise NoSection(name)
        return self._sections[name]

    # --- values

    def set(self, section, name, value):
        if not _NAME.match(name):
            raise ConfError(f"not a name: {name!r}")
        if not isinstance(value, str):
            raise TypeError("values are text")
        self._section(section)[name] = value

    def raw(self, section, name, given=None):
        """A value as it was written. Looked for in `given` first, then in the section, then in the defaults."""
        for layer in (self._section(section), given or {}, self._defaults):
            if name in layer:
                return layer[name]
        raise NoName(f"{section}: {name}")

    def get(self, section, name, fallback=_missing, given=None):
        """A value with its references filled in. `given` is a dict of values that win over all others, in
        references too. `fallback` is returned when the section or the name is not there."""
        try:
            value = self.raw(section, name, given)
        except (NoSection, NoName):
            if fallback is _missing:
                raise
            return fallback
        return self._fill(section, value, given, ((section, name),))

    def _fill(self, section, value, given, path):
        """path: the values that are being filled in, to notice a circle."""
        def one(m):
            if m[1]:
                return "$"
            there, name = m[2] or section, m[3]
            if (there, name) in path[:1]:
                raise ReferenceError_(f"{section}: {value!r} leads back to itself")
            try:
                found = self.raw(there, name, given)
            except (NoSection, NoName):
                raise ReferenceError_(f"{section}: {value!r} refers to nothing") from None
            return found if m[2] else self._fill(there, found, given, path + ((there, name),))
        return _REFERENCE.sub(one, value)

    def number(self, section, name, **more):
        """A value as a whole number; 0x and 0o are understood."""
        v = self.get(section, name, **more)
        try:
            return v if isinstance(v, int) else int(v, 0)
        except (TypeError, ValueError):
            raise ConfError(f"{section}: {name} is not a whole number: {v!r}") from None

    def flag(self, section, name, **more):
        """A value as True or False: yes, true, on, 1 or no, false, off, 0, in any case."""
        v = self.get(section, name, **more)
        if isinstance(v, bool):
            return v
        for words, is_ in ((("yes", "true", "on", "1"), True), (("no", "false", "off", "0"), False)):
            if str(v).lower() in words:
                return is_
        raise ConfError(f"{section}: {name} is neither yes nor no: {v!r}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
