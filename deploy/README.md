# Web companion with Docker Compose

From the repository root, run `docker compose -f deploy/compose.yaml up --build`. Open http://localhost:3000. The sample listens on loopback and stores its data in the `fusion-data` volume.

Copy `.env.example` to `.env` to set up a model provider and other options. Enter the actual model URL for your deployment. If you configure an HTTPS reverse proxy, set `FUSION_PUBLIC_URL` to the address visitors use, such as `https://fusion.example.com`, and configure authentication before exposing the service.
