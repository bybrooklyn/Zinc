// expect: invalid builtin function
const c = @cImport({});
test { _ = c; }
