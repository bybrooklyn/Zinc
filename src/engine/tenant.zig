//! Whose request this thread serves. 0: the owner (this user's own programs, and every caller
//! with the key). Else one caller who chats without the key: nothing that was read or kept for
//! anybody else is reused for it, and nothing of its own goes to disk.
pub threadlocal var current: u64 = 0;
