# Changelog

Notable changes to this repository. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- `symdesk paperless migrate` follows a server-supplied `next` link only when its scheme
  and host are those of the configured instance; the port is set to the configured one,
  as before. Any other link is refused before a request is made, so the API token is never
  sent to another host. Each document download is bounded to 600 seconds overall, body
  included.
- `list_jobs` (MCP, the legacy alias of `desk_ingest_jobs`): a `limit` that is not an
  integer is now a tool error, as Go's decoder answers. It used to be ignored.
