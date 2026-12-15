//! Stats API v1 (`/api/v1/stats/*`) on Postgres.
//! Port of `Plausible.Stats.Legacy.*` for the core metrics. Query API v2 builds on the
//! same `Query` and SQL builder later.

pub mod period;
pub mod query;
pub mod sql;

pub use query::{Filter, Metric, Query, QueryError};
