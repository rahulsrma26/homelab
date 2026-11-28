LiteLLM — one OpenAI-compatible endpoint for the local LLM servers. Clients send one key and ask
for a model by name; LiteLLM sends the request to the server that has it, and to a fallback while
that server is away.

Services:
  litellm  :4000  OpenAI-compatible API (/v1/chat/completions, /v1/embeddings, /v1/models)

Models (config/config.yaml):
  assistant   assistant-agent's chat model (llama.cpp)
  embeddings  assistant-agent's embedding server (only when it runs one: embeddings=embeddinggemma-2)
  capy-flash  capy-flash; falls back to assistant while it's unreachable (e.g. its GPU is in use elsewhere)
  default     the main model for clients: capy-flash, with the same fallback to assistant
A server that fails is skipped for 60 s, then tried again.

No database: one key (LITELLM_MASTER_KEY) for every client, no per-app keys, no usage records,
no admin UI. Clients use http://<this host>:4000/v1 and that key; nothing else needs keeping.

Before deployment:
  .env — the hosts and ports of assistant-agent and capy-flash, capy-flash's API_KEY and MODEL_ID
  firewall — this guest to the model servers' ports; only the clients to port 4000
Another server: a model_list entry in config/config.yaml (os.environ/NAME values come from
.env: add the NAME to docker-compose.yml's environment too), then labber litellm rebuild.

Check after install: tests/check (CI runs it against a stand-in server).
