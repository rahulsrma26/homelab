Vane (formerly Perplexica) — AI answering engine: it searches the web through SearXNG, reads the
results and answers with its sources. The models come from LiteLLM.

Services:
  vane  :3000  web UI and API

No login of its own: keep it on the LAN, or behind an auth proxy.

First start: Vane takes SearXNG and LiteLLM from .env (only then: later changes are made in
Settings). It lists no models from LiteLLM on its own: Settings → Models → OpenAI → add
  chat:      the model names in LiteLLM (assistant, capy-flash)
  embedding: embeddings (when assistant-agent runs its embedding server); else one of the
             Transformers models Vane runs on the CPU (downloaded on first use)
then pick the chat and embedding model in the setup screen.

Data: ./data (config.json: settings and providers, with LiteLLM's key; db.sqlite: chat history) and
./uploads (files attached to chats). To move it: stop it, copy both.

Check after install: tests/check (CI); a real search with sources: tests/check-search.
