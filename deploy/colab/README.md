# JARVIS on Google Colab + Cloudflare Tunnel

For running the backend without your own PC. Open `JARVIS_on_Colab.ipynb` in Colab:
File → Open notebook → GitHub → `ThE-eTrON/JARVIS`, pick the branch, open `deploy/colab/JARVIS_on_Colab.ipynb`.

## What runs where

| Part | Where on the VM | Instead of (docker-compose.yml) |
|---|---|---|
| Ollama | `127.0.0.1:11434`, models in `/content/jarvis/ollama-models` | host Ollama |
| jv-brain | `127.0.0.1:8001`, user `jvbrain` | `brain` container |
| jv-api | `127.0.0.1:8000`, root | `api` container |
| cloudflared | outbound tunnel to Cloudflare → jv-api only | Tailscale |
| vault | `/content/jarvis/vault`, copied to Drive every 5 min and on Stop | `JARVIS_HOST_PATH` bind mount |

Only jv-api goes on the internet. Brain and Ollama listen on 127.0.0.1. Vectors use the SQLite
backend, so ChromaDB is not needed.

`jarvis_colab.sh` does all of this. The notebook passes it the Colab secrets (`userdata.get`).
You can also run it from a Colab terminal: `bash deploy/colab/jarvis_colab.sh up|status|invite|sync|stop`.

## Cloudflare

- **Named tunnel (stable URL):** create a tunnel in Zero Trust → Networks → Tunnels (remotely managed).
  Add a public hostname to `http://127.0.0.1:8000`, then put its token in the Colab secret `CF_TUNNEL_TOKEN`.
  The phone keeps the same server URL every session.
- **No token:** a quick tunnel gives a random `https://….trycloudflare.com` URL that changes each
  session. Each new URL means re-entering it in the app (devices stay registered as long as
  `JARVIS_JWT_SECRET` and the vault are the same).

## Security differences from Docker

- jv-brain can't see `Secrets/` and `system/`. In Docker an empty tmpfs covers both. Here the brain
  runs as its own user, and both folders are root-only (mode 700). `tools.safe_path()` is still the
  main guard.
- jv-api is reachable from the internet, not only from your tailnet. Auth (JWT, the one-time setup
  secret) and rate limits apply as usual. uvicorn trusts `X-Forwarded-For` only from cloudflared on
  127.0.0.1, so limits and the audit log see real client IPs. For an extra gate, put Cloudflare
  Access in front of the hostname. Its login page breaks the mobile app unless you use a service token.
- Register your first device right after the first start. Until then, anyone with the URL and the
  setup secret could do it.
- The vault is processed on a Google VM and kept in your Drive. Answers still come from the local
  model, and no vault text is sent to a cloud LLM API.

## Limits

- In the app, enter the tunnel URL exactly as printed (`https://…`, no port). App builds before this branch
  add `:8000` to a URL without a port; with those, type `https://…:443`.
- Cloudflare Tunnel buffers responses that are not `text/event-stream`, so chat answers arrive whole
  at the end instead of word by word.

- Colab ends sessions after about 12 h (free tier), or sooner when idle. Run Stop before you leave, or lose up to 5 minutes of changes.
- On every new VM, the first start reinstalls Ollama and Python deps and pulls the models (5 to 10 min).
- With a T4 the default model is `qwen3:8b`. Without a GPU it's `qwen3:4b`, and it's slow.
