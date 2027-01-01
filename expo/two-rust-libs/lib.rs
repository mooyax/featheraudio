//! One of the two Rust static libraries of check.sh: a panic inside it must stay inside it.
use std::panic::{catch_unwind, AssertUnwindSafe};

struct Bell(*mut i32);
impl Drop for Bell {
    fn drop(&mut self) {
        // the clean-up while unwinding
        unsafe { *self.0 += 1 }
    }
}

#[no_mangle]
pub extern "C" fn NAME(n: i32, dropped: *mut i32) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let _bell = Bell(dropped);
        let v = vec![1, 2, 3];
        v[n as usize]
    }))
    .unwrap_or(-1)
}
