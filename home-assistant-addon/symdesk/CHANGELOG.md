# Changelog

## Unreleased

- New option `memory_enabled` (default off): also serve Brain's memory sync API on the same listener. Loopback listener only (`listen: 127.0.0.1:8787`); any other address refuses to start. Separate authentication from `server_token`/`worker_token`.

## 0.7.0

- Initial experimental Home Assistant app for the SymDesk self-hosted server.
- Persistent vault, original archive, FTS index and durable OCR queue in `/data`.
- Optional in-container Tesseract and remote Mac/Linux Ollama workers.
