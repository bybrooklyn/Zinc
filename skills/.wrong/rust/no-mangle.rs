// expect: unsafe attribute used without unsafe
#[no_mangle]
pub extern "C" fn f() {}
fn main() {}
