/// 0.10 is newer than 0.9. Anything that isn't a version is never newer.
pub fn is_newer(version: &str, current: &str) -> bool {
    let parts = |text: &str| {
        text.split('.')
            .map(|p| p.bytes().all(|b| b.is_ascii_digit()).then(|| p.parse::<u64>().ok()).flatten())
            .collect::<Option<Vec<_>>>()
    };
    let (Some(mut new), Some(mut old)) = (parts(version), parts(current)) else { return false };
    if !(2..=4).contains(&new.len()) {
        return false;
    }
    let length = new.len().max(old.len());
    new.resize(length, 0);
    old.resize(length, 0);
    new > old
}
