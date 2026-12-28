// expect: no field named 'fields'
const S = struct { a: u8 };
test { _ = @typeInfo(S).@"struct".fields; }
