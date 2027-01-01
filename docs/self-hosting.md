# Self-host Fusion Web Early Preview

Fusion Web Early Preview runs on infrastructure you control. There is no public hosted instance. The [Docker Compose example](../deploy/README.md) builds Fusion from source and exposes it on loopback. Bring a model server and configure authentication for shared use.

## Start locally

1. Copy [`.env.example`](../.env.example) to `.env` and set `AI_PROVIDER_KIND`, `AI_PROVIDER_ID`, `AI_BASE_URL`, and `AI_MODEL` for a model server reachable **from the container**. Ollama and LiteLLM can both serve an OpenAI-compatible `/v1` endpoint. Replace the example model name with one installed on your server. Keep `.env` out of Git.
2. From the repository root, run:

   ```bash
   docker compose -f deploy/compose.yaml up --build
   ```

3. Open `http://localhost:3000` and select the model in **Models**. The sample binds port 3000 to loopback and persists Fusion data in the named `fusion-data` volume.

`127.0.0.1` inside a container refers to the container. On macOS or Windows, a host-run model server may be reachable as `host.docker.internal`; for another machine, use an address that the container can reach. If you choose a different endpoint in the browser, add its exact host or host:port to `FUSION_PROVIDER_HOST_ALLOWLIST`. The deployment default `AI_BASE_URL` is already allowed.

## Projects and accounts

The Compose sample is for one local operator. Server-mounted project files and terminal actions require a signed-in identity by default. Reserve `FUSION_ALLOW_LOCAL_OWNER_MUTATIONS=true` for a trusted, single-user LAN installation. Before exposing a shared deployment, configure authentication, an exact access allowlist, HTTPS, backups, and secret management.

To use a mounted project, add a Compose mount such as `./workspace:/workspace` to the Fusion service and set `FUSION_WORKSPACE_ROOT=/workspace`. Then choose **Settings → Workspace connection → Server workspace**. Project file tools are confined to that root. Direct terminal input runs under the signed-in operator. Agent edits and commands still follow the configured review policy.

To enable WorkOS sign-in, set `WORKOS_CLIENT_ID`, `WORKOS_API_KEY`, `WORKOS_COOKIE_PASSWORD`, `NEXT_PUBLIC_WORKOS_REDIRECT_URI`, and `FUSION_PUBLIC_URL` in the deployment. Register the matching HTTPS callback and sign-out URLs in WorkOS, then restrict access with `FUSION_ACCESS_ALLOWED_EMAILS` or `FUSION_ACCESS_ALLOWED_USER_IDS`. The environment example lists the supported fields.

The named volume stores application state. Back up the volume and the encryption secret together so you can recover encrypted records. Store provider keys and account secrets in deployment secrets or the server environment. Adapt the [Compose example](../deploy/README.md) to your network and storage before offering access to others.

## Optional browser worker

The Compose sample does not start a browser worker. If you run one from `browser-broker/Dockerfile`, run `npm run build:browser` and rebuild its image whenever you update Fusion, and update the web server at the same time. The worker opens public websites only. To allow a private server you trust, set `FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST` to its `host` or `host:port`, separated by commas, for both the web server and the worker. A name that leads to a private address needs an entry too. Keep the worker on its own network, reachable only from the web server.

For a source checkout and tests, see [Development](development.md).
