//! Dates and times in the local time zone and the interface language.

use std::time::{SystemTime, UNIX_EPOCH};

use gtk::glib;

use crate::i18n::{Lang, lang, t, tr};

struct Local {
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    /// Days since the epoch counted in the local time zone (to compare "today"/"yesterday").
    day_number: i64,
}

fn local(secs: i64) -> Local {
    // SAFETY: localtime_r only writes to the `tm` we pass.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let t = secs as libc::time_t;
    unsafe { libc::localtime_r(&t, &mut tm) };
    Local {
        year: tm.tm_year + 1900,
        month: tm.tm_mon + 1,
        day: tm.tm_mday,
        hour: tm.tm_hour,
        minute: tm.tm_min,
        day_number: (secs + tm.tm_gmtoff).div_euclid(86_400),
    }
}

pub fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Local day of an instant, to group lists by date.
pub fn day_number(secs: i64) -> i64 {
    local(secs).day_number
}

/// "Today", "Yesterday", "N days ago" within the last week; after that, dd/mm/yyyy. In
/// English the day and month order varies by country: the system date format is used.
pub fn relative_day(secs: i64) -> String {
    if secs <= 0 {
        return String::new();
    }
    let date = local(secs);
    match local(now_secs()).day_number - date.day_number {
        0 => t("Today").into(),
        1 => t("Yesterday").into(),
        n @ 2..=6 => tr!("{n} days ago", n),
        _ => system_date(secs)
            .filter(|_| lang() == Lang::En)
            .unwrap_or_else(|| format!("{:02}/{:02}/{}", date.day, date.month, date.year)),
    }
}

fn system_date(secs: i64) -> Option<String> {
    let date = glib::DateTime::from_unix_local(secs).ok()?;
    date.format("%x").ok().map(Into::into)
}

/// "14:05"
pub fn time(secs: i64) -> String {
    let t = local(secs);
    format!("{:02}:{:02}", t.hour, t.minute)
}

/// "2026-10-20"
pub fn iso_date(secs: i64) -> String {
    let t = local(secs);
    format!("{}-{:02}-{:02}", t.year, t.month, t.day)
}
