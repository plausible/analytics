//! Port of `LegacyQueryBuilder.put_input_date_range/3`. Dates are in the site's timezone;
//! conversion to UTC happens in SQL (`AT TIME ZONE`), so no tz database lives in our RSS.

use time::{Date, Duration, Month};

use crate::QueryError;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DateRange {
    pub from: Date,
    pub to: Date,
}

fn parse_date(s: &str) -> Result<Date, QueryError> {
    let f = time::macros::format_description!("[year]-[month]-[day]");
    Date::parse(s.trim(), &f).map_err(|_| {
        QueryError("Error parsing `date` parameter: invalid date. Please specify a valid date in ISO-8601 format.".to_string())
    })
}

fn end_of_month(d: Date) -> Date {
    let next = if d.month() == Month::December {
        Date::from_calendar_date(d.year() + 1, Month::January, 1)
    } else {
        Date::from_calendar_date(d.year(), d.month().next(), 1)
    }
    .unwrap();
    next - Duration::days(1)
}

fn begin_of_month(d: Date) -> Date {
    d.replace_day(1).unwrap()
}

fn shift_months(d: Date, n: i32) -> Date {
    let total = d.year() * 12 + (d.month() as i32 - 1) + n;
    let (y, m) = (total.div_euclid(12), total.rem_euclid(12) + 1);
    let first = Date::from_calendar_date(y, Month::try_from(m as u8).unwrap(), 1).unwrap();
    let last = end_of_month(first);
    first.replace_day(d.day().min(last.day())).unwrap()
}

/// `today` is the current date in the site's timezone.
pub fn resolve(period: &str, date: Option<&str>, today: Date) -> Result<DateRange, QueryError> {
    let single = || -> Result<Date, QueryError> {
        match date {
            Some(d) => parse_date(d),
            None => Ok(today),
        }
    };
    Ok(match period {
        "day" => {
            let d = single()?;
            DateRange { from: d, to: d }
        }
        "7d" | "28d" | "30d" | "91d" => {
            let days: i64 = period.trim_end_matches('d').parse().unwrap();
            let to = single()? - Duration::days(1);
            DateRange { from: to - Duration::days(days - 1), to }
        }
        "month" => {
            let d = single()?;
            DateRange { from: begin_of_month(d), to: end_of_month(d) }
        }
        "6mo" | "12mo" => {
            let n = if period == "6mo" { 6 } else { 12 };
            let to = end_of_month(shift_months(single()?, -1));
            DateRange { from: begin_of_month(shift_months(to, -(n - 1))), to }
        }
        "year" => {
            let y = single()?.year();
            DateRange {
                from: Date::from_calendar_date(y, Month::January, 1).unwrap(),
                to: Date::from_calendar_date(y, Month::December, 31).unwrap(),
            }
        }
        "custom" => {
            let d = date.ok_or_else(|| {
                QueryError("The `date` parameter is required when using a custom period. See https://plausible.io/docs/stats-api#time-periods".into())
            })?;
            let (a, b) = d.split_once(',').ok_or_else(|| {
                QueryError("Invalid format for `date` parameter. When using a custom period, please include two ISO-8601 formatted dates joined by a comma. See https://plausible.io/docs/stats-api#time-periods".into())
            })?;
            DateRange { from: parse_date(a)?, to: parse_date(b)? }
        }
        other => {
            return Err(QueryError(format!(
                "Error parsing `period` parameter: invalid period `{other}`. Please find accepted values in our docs: https://plausible.io/docs/stats-api#time-periods"
            )))
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use time::macros::date;

    #[test]
    fn periods() {
        let t = date!(2026 - 03 - 15);
        assert_eq!(
            resolve("7d", None, t).unwrap(),
            DateRange {
                from: date!(2026 - 03 - 08),
                to: date!(2026 - 03 - 14)
            }
        );
        assert_eq!(
            resolve("month", None, t).unwrap(),
            DateRange {
                from: date!(2026 - 03 - 01),
                to: date!(2026 - 03 - 31)
            }
        );
        assert_eq!(
            resolve("6mo", None, t).unwrap(),
            DateRange {
                from: date!(2025 - 09 - 01),
                to: date!(2026 - 02 - 28)
            }
        );
        assert_eq!(
            resolve("12mo", None, t).unwrap(),
            DateRange {
                from: date!(2025 - 03 - 01),
                to: date!(2026 - 02 - 28)
            }
        );
        assert_eq!(
            resolve("custom", Some("2026-01-01,2026-01-31"), t).unwrap(),
            DateRange {
                from: date!(2026 - 01 - 01),
                to: date!(2026 - 01 - 31)
            }
        );
        assert!(resolve("bogus", None, t).is_err());
    }
}
