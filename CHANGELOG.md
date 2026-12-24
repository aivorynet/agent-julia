# Changelog

All notable changes to the AIVory Monitor Julia Agent will be documented in this file.

This project adheres to [Semantic Versioning](https://semver.org/).

## [0.2.0] - 2026-12-23

### Added
- Uncaught errors of a script are captured at process exit
- `AIVoryMonitor.flush(timeout = 3.0)`
- Removal of secrets from messages, variables and context before the send

### Changed
- Reconnect has no attempt limit (backoff up to 60 s); only a rejected key or shutdown stops it
- The queue holds 100 messages
- Default variable depth is 3, with a limit of 1000 values
- Variable capture does not call `repr` on host objects

### Fixed
- A message could leave the queue before it was sent
- Nested arrays and structs in variables raised an error
- `init` failed shortly after a system start

## [0.1.1] - 2026-02-27

### Changed
- Updated WebSocket endpoint to `wss://api.aivory.net/monitor/agent`

## [0.1.0] - 2026-02-16

### Added
- Exception capture via try/catch patterns
- Base.atexit hook for shutdown reporting
- WebSocket transport via HTTP.jl
- Configurable sampling rate and capture depth
- Environment variable configuration
- Julia 1.6+ support
