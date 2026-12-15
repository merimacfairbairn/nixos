{self, ...}: {
  # Honcho: self-hosted memory server for the Hermes agents (all profiles, all machines on the tailnet).
  # Every model call stays on this box: two CPU llama.cpp servers (a 4B instruct model for the deriver,
  # dialectic, summaries and dreams; a 0.6B embedding model). Settings: ./config.toml.
  # Hermes side: `hermes plugins install honcho`, then baseUrl http://server01.<tailnet>:8000 (see the
  # runbook in the agent-workspace vault).
  flake.modules.nixos.containerHoncho = {
    config,
    lib,
    pkgs,
    ...
  }: let
    dir = "/var/lib/honcho";
    # `latest` on 2026-12-15, pinned by digest; update both together.
    image = "ghcr.io/plastic-labs/honcho:latest@sha256:9f481b15f8ffe7f86a02ab5923c1996a12338a757079015519ced0d6ba3d9b61";
    apiPort = 8000;
    models = {
      llm = {
        alias = "honcho-llm";
        port = 8101;
        file = "Qwen3-4B-Instruct-2507-Q4_K_M.gguf";
        url = "https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/main/Qwen3-4B-Instruct-2507-Q4_K_M.gguf";
        sha256 = "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597";
        flags = ["--ctx-size" "16384" "--jinja"];
      };
      embed = {
        alias = "honcho-embed";
        port = 8102;
        file = "Qwen3-Embedding-0.6B-Q8_0.gguf";
        url = "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/main/Qwen3-Embedding-0.6B-Q8_0.gguf";
        sha256 = "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439";
        flags = ["--ctx-size" "8192" "--embeddings" "--pooling" "last"];
      };
    };
    honchoConfig = "${./config.toml}:/app/config.toml:ro";
    llamaService = m: {
      description = "Honcho local model ${m.alias} (llama.cpp, CPU)";
      wantedBy = ["multi-user.target"];
      requires = ["honcho-models.service"];
      after = ["honcho-models.service"];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs ([
            "${pkgs.llama-cpp}/bin/llama-server"
            "--model"
            "${dir}/models/${m.file}"
            "--alias"
            m.alias
            "--host"
            "127.0.0.1"
            "--port"
            (toString m.port)
          ]
          ++ m.flags);
        DynamicUser = true;
        ReadOnlyPaths = ["${dir}/models"];
        Restart = "on-failure";
        RestartSec = 10;
        Nice = 10;
      };
    };
  in {
    systemd.tmpfiles.rules = [
      "d ${dir} 0755 root root -"
      "d ${dir}/models 0755 root root -"
      "d ${dir}/postgres 0700 999 999 -"
    ];

    systemd.services.honcho-models = {
      description = "Download and verify Honcho's local models";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"];
      after = ["network-online.target"];
      path = [pkgs.curl pkgs.coreutils];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = lib.concatMapStrings (m: ''
        target=${dir}/models/${m.file}
        if [ ! -f "$target" ]; then
          curl -fL --retry 5 --retry-delay 10 -o "$target.part" ${lib.escapeShellArg m.url}
          echo "${m.sha256}  $target.part" | sha256sum -c --quiet
          mv "$target.part" "$target"
        fi
      '') (lib.attrValues models);
    };

    systemd.services.honcho-llm = llamaService models.llm;
    systemd.services.honcho-embed = llamaService models.embed;

    virtualisation.oci-containers.containers = {
      honcho-postgres = {
        image = "docker.io/pgvector/pgvector:pg15";
        environment = {
          POSTGRES_PASSWORD = "honcho"; # bound to 127.0.0.1 only
          PGDATA = "/var/lib/postgresql/data/pgdata";
        };
        cmd = ["postgres" "-c" "max_connections=200"];
        ports = ["127.0.0.1:5433:5432"];
        volumes = [
          "${dir}/postgres:/var/lib/postgresql/data"
          "${./init.sql}:/docker-entrypoint-initdb.d/init.sql:ro"
        ];
      };
      honcho-api = {
        inherit image;
        entrypoint = "sh";
        # Upstream's docker/entrypoint.sh minus nothing plus one step: the migrations create vector(1536)
        # columns, and configure_embeddings.py resizes them to the local embedder's 1024 (a no-op once they
        # match). The API refuses to start on a mismatch.
        cmd = [
          "-c"
          "/app/.venv/bin/python scripts/provision_db.py && /app/.venv/bin/python scripts/configure_embeddings.py --yes && exec /app/.venv/bin/fastapi run --host 0.0.0.0 --workers 1 src/main.py"
        ];
        volumes = [honchoConfig];
        extraOptions = ["--network=host"];
        dependsOn = ["honcho-postgres"];
      };
      honcho-deriver = {
        inherit image;
        entrypoint = "/app/.venv/bin/python";
        cmd = ["-m" "src.deriver"];
        volumes = [honchoConfig];
        extraOptions = ["--network=host"];
        dependsOn = ["honcho-api"];
      };
    };

    systemd.services.docker-honcho-deriver = {
      after = ["honcho-llm.service" "honcho-embed.service"];
      wants = ["honcho-llm.service" "honcho-embed.service"];
    };

    # Tailnet only: the LAN never sees Honcho (host-network containers obey the NixOS firewall).
    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [apiPort];
  };
}
