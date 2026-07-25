pub mod diff;
pub mod intern;

pub use diff::{diff as diff_ids, Hunk};
pub use intern::{Doc, Interner};
