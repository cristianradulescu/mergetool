#![no_main]

use libfuzzer_sys::fuzz_target;
use mergetool_core::merge;

fuzz_target!(|data: &[u8]| {
    if data.len() < 3 {
        return;
    }
    let third = data.len() / 3;
    // Mod down to a small alphabet so duplicate/overlapping lines are
    // common, exercising the coalescing loop's boundary arithmetic instead
    // of mostly hitting the trivial all-unique path.
    let base: Vec<u32> = data[..third].iter().map(|&b| (b % 8) as u32).collect();
    let ours: Vec<u32> = data[third..2 * third]
        .iter()
        .map(|&b| (b % 8) as u32)
        .collect();
    let theirs: Vec<u32> = data[2 * third..].iter().map(|&b| (b % 8) as u32).collect();

    let regions = merge(&base, &ours, &theirs);

    let mut pos = 0;
    for r in &regions {
        assert_eq!(r.base.start, pos);
        pos = r.base.end;
    }
    assert_eq!(pos, base.len());

    let mut pos = 0;
    for r in &regions {
        assert_eq!(r.ours.start, pos);
        pos = r.ours.end;
    }
    assert_eq!(pos, ours.len());

    let mut pos = 0;
    for r in &regions {
        assert_eq!(r.theirs.start, pos);
        pos = r.theirs.end;
    }
    assert_eq!(pos, theirs.len());
});
