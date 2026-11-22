# SymDesk Server

Set `server_token` to a random value with at least 32 characters before starting the app. The vault, originals, index and durable OCR queue live below `/data` and survive restarts.

Expose TCP port `8787` only to your trusted LAN or VPN. Connect the SymDesk Mac and iOS apps with `http://HOME-ASSISTANT-IP:8787` and the same token. For access outside your LAN, put SymDesk behind HTTPS (for example a VPN or reverse proxy); never forward the plain HTTP port directly to the internet.

Keep `local_processing` disabled when Home Assistant runs on a small Raspberry Pi and start `symdesk worker` on a MacBook instead. Enable it to process OCR in the app container with Tesseract. Ollama must be reachable from this container when `worker_engine` is `ollama`.

## Brain memory sync (optional, off by default)

`memory_enabled` also serves Brain's memory sync API (`/api/sync/*`, `/api/set`, `/api/search`, ...) on the same listener, with its own authentication (JWT) that is separate from `server_token` and `worker_token` (every memory route needs it, `/api/status` included; an explicit `memory_enabled: false` beats `SYMDESK_SERVE_MEMORY`): neither of them opens the memory API, and a memory token opens none of the `/api/v1` routes. It is only served on a **loopback** listener, so it also needs `listen: 127.0.0.1:8787`; with any other address (including the default `0.0.0.0:8787`) the app refuses to start and says why. Loopback inside the app is not reachable from the LAN, so this release is meant for hosts where something on the same machine (a tunnel or a reverse proxy sending a loopback `Host`) fronts it; LAN and TLS access are a separate, later step. The memory database and its signing secret are kept below `/data/state` and are covered by the app's backup. See `docs/SELF_HOSTING.md` in the repository.
