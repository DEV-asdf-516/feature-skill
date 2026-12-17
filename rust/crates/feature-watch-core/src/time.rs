//! Wall-clock text: RFC 3339 with the observing host's local offset, and parsing of RFC 3339 values.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Days since 1970-01-01 to (year, month, day) (Howard Hinnant's algorithm).
fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(month <= 2), month, day)
}

fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let yoe = year - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn days_in_month(year: i64, month: i64) -> i64 {
    match month {
        2 if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn unix_secs(time: SystemTime) -> i64 {
    match time.duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_secs() as i64,
        Err(e) => -(e.duration().as_secs() as i64),
    }
}

fn format_offset(secs: i64, offset: i64) -> String {
    let local = secs + offset;
    let (year, month, day) = civil_from_days(local.div_euclid(86_400));
    let rest = local.rem_euclid(86_400);
    let zone = if offset == 0 {
        "Z".to_string()
    } else {
        let sign = if offset < 0 { '-' } else { '+' };
        let abs = offset.abs() / 60;
        format!("{sign}{:02}:{:02}", abs / 60, abs % 60)
    };
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}{zone}",
        rest / 3_600,
        rest % 3_600 / 60,
        rest % 60
    )
}

/// UTC as YYYY-MM-DDTHH:MM:SSZ.
pub fn format_utc(time: SystemTime) -> String {
    format_offset(unix_secs(time), 0)
}

/// RFC 3339 in the host's local time zone (offset from localtime_r), e.g. 2026-12-17T14:00:00+09:00.
pub fn format_local(time: SystemTime) -> String {
    let secs = unix_secs(time);
    let t = secs as libc::time_t;
    // SAFETY: localtime_r only writes the zeroed tm we own.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let offset = if unsafe { libc::localtime_r(&t, &mut tm) }.is_null() {
        0
    } else {
        tm.tm_gmtoff as i64
    };
    format_offset(secs, offset)
}

/// Parses YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH:MM|±HHMM).
pub fn parse_rfc3339(text: &str) -> Option<SystemTime> {
    let b = text.as_bytes();
    let num = |from: usize, len: usize| -> Option<i64> {
        let part = text.get(from..from + len)?;
        part.bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| part.parse().ok())?
    };
    if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || !matches!(b[10], b'T' | b't' | b' ') {
        return None;
    }
    if b[13] != b':' || b[16] != b':' {
        return None;
    }
    let (year, month, day) = (num(0, 4)?, num(5, 2)?, num(8, 2)?);
    let (hour, minute, second) = (num(11, 2)?, num(14, 2)?, num(17, 2)?);
    if !(1..=12).contains(&month)
        || !(1..=days_in_month(year, month)).contains(&day)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    let mut at = 19;
    if b.get(at) == Some(&b'.') {
        at += 1;
        while b.get(at).is_some_and(u8::is_ascii_digit) {
            at += 1;
        }
    }
    let offset = match &text[at..] {
        "Z" | "z" => 0,
        zone => {
            let sign = match zone.as_bytes().first()? {
                b'+' => 1,
                b'-' => -1,
                _ => return None,
            };
            let digits: String = zone[1..].chars().filter(|c| *c != ':').collect();
            if digits.len() != 4 || !digits.bytes().all(|c| c.is_ascii_digit()) || zone.len() > 6 {
                return None;
            }
            sign * (digits[..2].parse::<i64>().ok()? * 3_600
                + digits[2..].parse::<i64>().ok()? * 60)
        }
    };
    from_secs(
        days_from_civil(year, month, day) * 86_400 + hour * 3_600 + minute * 60 + second - offset,
    )
}

fn from_secs(secs: i64) -> Option<SystemTime> {
    if secs >= 0 {
        UNIX_EPOCH.checked_add(Duration::from_secs(secs as u64))
    } else {
        UNIX_EPOCH.checked_sub(Duration::from_secs(secs.unsigned_abs()))
    }
}

/// Local wall-clock fields converted with mktime (tm_isdst -1) in the process time zone.
fn local_fields(
    year: i64,
    month: i64,
    day: i64,
    hour: i64,
    minute: i64,
    second: i64,
) -> Option<SystemTime> {
    if !(1..=12).contains(&month)
        || !(1..=days_in_month(year, month)).contains(&day)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    // SAFETY: mktime reads and normalizes the tm we own.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    tm.tm_year = (year - 1900) as libc::c_int;
    tm.tm_mon = (month - 1) as libc::c_int;
    tm.tm_mday = day as libc::c_int;
    tm.tm_hour = hour as libc::c_int;
    tm.tm_min = minute as libc::c_int;
    tm.tm_sec = second as libc::c_int;
    tm.tm_isdst = -1;
    let secs = unsafe { libc::mktime(&mut tm) };
    if secs == -1 && !(year == 1969 && month == 12 && day == 31) {
        return None;
    }
    from_secs(secs as i64)
}

/// Offset-less YYYY-MM-DD HH:MM:SS as written by date '+%F %T', read in the process time zone.
pub fn parse_local(text: &str) -> Option<SystemTime> {
    let b = text.as_bytes();
    if b.len() != 19
        || b[4] != b'-'
        || b[7] != b'-'
        || b[10] != b' '
        || b[13] != b':'
        || b[16] != b':'
    {
        return None;
    }
    let num = |from: usize, len: usize| -> Option<i64> {
        let part = &text[from..from + len];
        part.bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| part.parse().ok())?
    };
    local_fields(
        num(0, 4)?,
        num(5, 2)?,
        num(8, 2)?,
        num(11, 2)?,
        num(14, 2)?,
        num(17, 2)?,
    )
}

/// ps -o lstart= output in the C locale, e.g. "Wed Dec 17 14:05:09 2026", read in the process time zone.
pub fn parse_lstart(text: &str) -> Option<SystemTime> {
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let parts: Vec<&str> = text.split_whitespace().collect();
    let [_, month, day, clock, year] = parts.as_slice() else {
        return None;
    };
    let month = MONTHS.iter().position(|m| m == month)? as i64 + 1;
    let hms: Vec<i64> = clock
        .split(':')
        .map(|p| p.parse().ok())
        .collect::<Option<_>>()?;
    let [hour, minute, second] = hms.as_slice() else {
        return None;
    };
    local_fields(
        year.parse().ok()?,
        month,
        day.parse().ok()?,
        *hour,
        *minute,
        *second,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc3339_round_trips_through_utc() {
        let at = parse_rfc3339("2026-12-17T14:05:09+09:00").unwrap();
        assert_eq!(format_utc(at), "2026-12-17T05:05:09Z");
        assert_eq!(parse_rfc3339("2026-12-17T05:05:09.5Z"), Some(at));
        assert_eq!(parse_rfc3339("2026-12-17T05:05:09+0000"), Some(at));
        assert_eq!(parse_rfc3339("2026-12-17 05:05:09"), None);
        assert_eq!(parse_rfc3339("2026-13-17T05:05:09Z"), None);
        assert_eq!(parse_rfc3339("2026-02-30T10:00:00Z"), None);
        assert_eq!(parse_rfc3339("2026-04-31T10:00:00+09:00"), None);
        assert!(parse_rfc3339("2028-02-29T10:00:00Z").is_some());
        assert_eq!(parse_rfc3339("2026-02-29T10:00:00Z"), None);
    }

    #[test]
    fn local_and_lstart_times_read_in_the_process_zone() {
        let local = parse_local("2026-12-17 14:05:09").unwrap();
        assert_eq!(parse_lstart("Thu Dec 17 14:05:09 2026"), Some(local));
        assert_eq!(
            parse_lstart("Thu Dec  7 14:05:09 2026"),
            parse_local("2026-12-07 14:05:09")
        );
        assert_eq!(parse_local("2026-12-17T14:05:09"), None);
        assert_eq!(parse_local("2026-12-17 14:05"), None);
        assert_eq!(parse_local("2026-02-30 10:00:00"), None);
        assert_eq!(parse_local("2026-04-31 10:00:00"), None);
        assert!(parse_local("2028-02-29 10:00:00").is_some());
        assert_eq!(parse_lstart("Mon Feb 30 10:00:00 2026"), None);
    }
}
