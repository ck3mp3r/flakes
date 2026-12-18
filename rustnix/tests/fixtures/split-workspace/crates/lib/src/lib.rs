mod util;

const GREETING: &str = include_str!("../assets/greeting.txt");

pub fn greeting() -> &'static str {
    GREETING.trim()
}

pub fn marker() -> &'static str {
    util::MARKER
}
