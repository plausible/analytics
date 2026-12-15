//! The `imported_*` tables: one spec drives the export column order, the CSV import
//! column set and the Postgres `COPY` column list.
//!
//! Column orders are those of upstream's export queries (`Plausible.Exports`), which are
//! also the `input_structures` of `Plausible.Imported.CSVImporter`.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// ClickHouse `Date`; `YYYY-MM-DD`, quoted on export.
    Date,
    /// ClickHouse `String`; always quoted on export.
    Str,
    /// ClickHouse `UInt64`/`UInt32`; never quoted on export.
    Int,
}

#[derive(Debug)]
pub struct Table {
    pub name: &'static str,
    pub columns: &'static [(&'static str, Kind)],
    /// Upstream exports this file but the CSV importer skips it.
    pub import: bool,
}

use Kind::{Date as D, Int as I, Str as S};

pub const VISITORS: Table = Table {
    name: "imported_visitors",
    columns: &[
        ("date", D),
        ("visitors", I),
        ("pageviews", I),
        ("bounces", I),
        ("visits", I),
        ("visit_duration", I),
    ],
    import: true,
};

pub const SOURCES: Table = Table {
    name: "imported_sources",
    columns: &[
        ("date", D),
        ("source", S),
        ("referrer", S),
        ("utm_source", S),
        ("utm_medium", S),
        ("utm_campaign", S),
        ("utm_content", S),
        ("utm_term", S),
        ("pageviews", I),
        ("visitors", I),
        ("visits", I),
        ("visit_duration", I),
        ("bounces", I),
    ],
    import: true,
};

/// Pages with the time-on-page columns. Sites with `legacy_time_on_page_cutoff = NULL`
/// export only the first 8 columns (see [`PAGES_LEGACY_COLUMNS`]).
pub const PAGES: Table = Table {
    name: "imported_pages",
    columns: &[
        ("date", D),
        ("hostname", S),
        ("page", S),
        ("visits", I),
        ("visitors", I),
        ("pageviews", I),
        ("total_scroll_depth", I),
        ("total_scroll_depth_visits", I),
        ("total_time_on_page", I),
        ("total_time_on_page_visits", I),
    ],
    import: true,
};
pub const PAGES_LEGACY_COLUMNS: usize = 8;

pub const ENTRY_PAGES: Table = Table {
    name: "imported_entry_pages",
    columns: &[
        ("date", D),
        ("entry_page", S),
        ("visitors", I),
        ("entrances", I),
        ("visit_duration", I),
        ("bounces", I),
        ("pageviews", I),
    ],
    import: true,
};

pub const EXIT_PAGES: Table = Table {
    name: "imported_exit_pages",
    columns: &[
        ("date", D),
        ("exit_page", S),
        ("visitors", I),
        ("visit_duration", I),
        ("exits", I),
        ("bounces", I),
        ("pageviews", I),
    ],
    import: true,
};

pub const CUSTOM_EVENTS: Table = Table {
    name: "imported_custom_events",
    columns: &[
        ("date", D),
        ("name", S),
        ("link_url", S),
        ("path", S),
        ("visitors", I),
        ("events", I),
    ],
    import: true,
};

pub const LOCATIONS: Table = Table {
    name: "imported_locations",
    columns: &[
        ("date", D),
        ("country", S),
        ("region", S),
        ("city", I),
        ("visitors", I),
        ("visits", I),
        ("visit_duration", I),
        ("bounces", I),
        ("pageviews", I),
    ],
    import: true,
};

pub const DEVICES: Table = Table {
    name: "imported_devices",
    columns: &[
        ("date", D),
        ("device", S),
        ("visitors", I),
        ("visits", I),
        ("visit_duration", I),
        ("bounces", I),
        ("pageviews", I),
    ],
    import: true,
};

pub const BROWSERS: Table = Table {
    name: "imported_browsers",
    columns: &[
        ("date", D),
        ("browser", S),
        ("browser_version", S),
        ("visitors", I),
        ("visits", I),
        ("visit_duration", I),
        ("bounces", I),
        ("pageviews", I),
    ],
    import: true,
};

pub const OPERATING_SYSTEMS: Table = Table {
    name: "imported_operating_systems",
    columns: &[
        ("date", D),
        ("operating_system", S),
        ("operating_system_version", S),
        ("visitors", I),
        ("visits", I),
        ("visit_duration", I),
        ("bounces", I),
        ("pageviews", I),
    ],
    import: true,
};

pub const CUSTOM_PROPS: Table = Table {
    name: "imported_custom_props",
    columns: &[
        ("date", D),
        ("property", S),
        ("value", S),
        ("visitors", I),
        ("events", I),
    ],
    import: false,
};

/// Export archive order. Upstream builds a small Elixir map keyed by file name, which
/// iterates in sorted key order, so the zip entries are alphabetical.
pub const EXPORTED: [&Table; 11] = [
    &BROWSERS,
    &CUSTOM_EVENTS,
    &CUSTOM_PROPS,
    &DEVICES,
    &ENTRY_PAGES,
    &EXIT_PAGES,
    &LOCATIONS,
    &OPERATING_SYSTEMS,
    &PAGES,
    &SOURCES,
    &VISITORS,
];

/// Tables stored in Postgres (`Plausible.Imported.tables/0`, the order upstream purges in).
pub const STORED: [&Table; 10] = [
    &VISITORS,
    &SOURCES,
    &PAGES,
    &ENTRY_PAGES,
    &EXIT_PAGES,
    &CUSTOM_EVENTS,
    &LOCATIONS,
    &DEVICES,
    &BROWSERS,
    &OPERATING_SYSTEMS,
];

pub fn by_name(name: &str) -> Option<&'static Table> {
    EXPORTED.iter().copied().find(|t| t.name == name)
}

/// Columns stored in Postgres beyond the CSV ones. `channel` exists only on
/// `imported_sources` and is filled by the GA4 importer.
pub fn extra_stored_columns(t: &Table) -> &'static [&'static str] {
    if t.name == SOURCES.name {
        &["channel"]
    } else if t.name == PAGES.name {
        &["exits"]
    } else {
        &[]
    }
}
