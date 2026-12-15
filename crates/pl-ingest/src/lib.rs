//! Ultra-lean event ingestion: borrowed JSON parsing, zero-mmap `pread` GeoIP,
//! 3-tier fast-path/unloadable Matomo UA parsing, interned 96-byte sharded slab sessions,
//! and direct-to-COPY byte buffering.

pub mod channel;
pub mod city_overrides;
pub mod geo;
pub mod intern;
pub mod mmdb;
pub mod pipeline;
pub mod request;
pub mod sessions;
pub mod source;
pub mod ua;
pub mod ua_fast;
pub mod user_id;

pub use pipeline::{DropReason, Ingestor, Outcome, Salts, SiteMap};
pub use request::{parse_request, Request, RequestErrors};
