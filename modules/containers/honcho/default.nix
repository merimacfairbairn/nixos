{self, ...}: {
  # Honcho: self-hosted memory server for the Hermes agents (all profiles, all machines on the tailnet).
  # Sized for server01 (i5-6300U, 2 cores/4 threads, 7.6 GB RAM shared with immich and Home Assistant): about
  # 4.6 GB in total, every part memory-capped, the model servers at Nice 10.
  # Every model call stays on the user's machines. The LLM work goes to the PC's Strata; the 4B model here takes
  # over while the PC is off. Embeddings (a 0.6B model) always run here. Settings: ./config.toml.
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
    # The PC's Tailscale address and the port of its honcho-strata-proxy, which only lets server01 in.
    pcStrata = "100.79.145.12:8081";
    models = {
      llm = {
        alias = "honcho-llm";
        port = 8101;
        file = "Qwen3-4B-Instruct-2507-Q4_K_M.gguf";
        url = "https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/main/Qwen3-4B-Instruct-2507-Q4_K_M.gguf";
        sha256 = "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597";
        # 8k context, one slot, q8 KV cache: about 3.4 GB with the weights (file-backed, so reclaimable).
        # --cache-ram 0: llama-server otherwise keeps up to 8 GB of old prompts. On 2026-12-23 that had pushed 7.4 GB of
        # this process into swap, filled server01's swap and made every deriver call time out.
        # --reasoning-format none: with the default (auto) llama-server lets the model open with free text that it
        # files under reasoning_content, and the JSON grammar only starts after it. Given the deriver's long prompt
        # this Instruct model always opens with prose ("I need to extract ..."), so the grammar never started: every
        # call wrote 800 tokens, returned empty content and was retried (2026-12-23: 18 of 31 calls hit the cap,
        # ~29 % of the slot's time, and failed units lost their facts). With none, the first token is JSON.
        # --batch-size 512: llama-server notices a cancelled request (client gone) only between batches. With the
        # default 2048 an abandoned request kept the slot for 5-13 more minutes on this CPU (57 % of the slot's time
        # on 2026-12-23); 512 cuts that to about a minute. Prompt speed is unchanged (the physical batch is 512).
        flags = ["--cache-ram" "0" "--ctx-size" "8192" "--parallel" "1" "--flash-attn" "on" "--cache-type-k" "q8_0" "--cache-type-v" "q8_0" "--jinja" "--reasoning-format" "none" "--batch-size" "512"];
        memoryHigh = "3584M";
        memoryMax = "4G";
      };
      embed = {
        alias = "honcho-embed";
        port = 8102;
        file = "Qwen3-Embedding-0.6B-Q8_0.gguf";
        url = "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/main/Qwen3-Embedding-0.6B-Q8_0.gguf";
        sha256 = "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439";
        # A whole input must fit one micro-batch for pooled embeddings. config.toml caps inputs at 2000 tokens, but
        # Honcho counts them with OpenAI's tokenizer and this model needs up to 15 % more (2026-12-25: 2097 and 2059
        # tokens). With 2048 those chunks got HTTP 400, their messages never became searchable and Honcho retried
        # them for days. 2560 leaves 28 % headroom and costs about 200 MB, so the memory caps go up with it.
        flags = ["--cache-ram" "0" "--ctx-size" "2560" "--parallel" "1" "--batch-size" "2560" "--ubatch-size" "2560" "--embeddings" "--pooling" "last"];
        memoryHigh = "1100M";
        memoryMax = "1400M";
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
        # server01 has 7.6 GB shared with immich and Home Assistant: throttle, never crowd them out.
        MemoryHigh = m.memoryHigh;
        MemoryMax = m.memoryMax;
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

    # LLM router: the PC's Strata while it answers, else the small model here. The PC is often off, and Honcho's own
    # fallback only starts after two timed-out attempts (about 15 minutes), so the health check decides instead.
    services.haproxy = {
      enable = true;
      config = ''
        global
          maxconn 64
          log /dev/log local0 notice
        defaults
          mode http
          log global
          timeout connect 3s
          # One slow answer from the 4B model can take many minutes.
          timeout client 30m
          timeout server 30m
          timeout check 5s
        frontend honcho-in
          bind 127.0.0.1:8100
          default_backend honcho-llm
        backend honcho-llm
          option httpchk
          http-check send meth GET uri /v1/models ver HTTP/1.1 hdr Host 127.0.0.1:8080
          # Strata answers only to its own address (DNS rebinding protection); llama-server doesn't care.
          http-request set-header Host 127.0.0.1:8080
          option redispatch
          retries 2
          server pc ${pcStrata} check inter 10s fall 2 rise 2
          server here 127.0.0.1:${toString models.llm.port} backup
        # Memory questions (dialectic): the PC or nothing. This CPU can't answer them in time, see ./config.toml.
        frontend honcho-dialectic-in
          bind 127.0.0.1:8103
          default_backend honcho-dialectic
        backend honcho-dialectic
          option httpchk
          http-check send meth GET uri /v1/models ver HTTP/1.1 hdr Host 127.0.0.1:8080
          http-request set-header Host 127.0.0.1:8080
          server pc ${pcStrata} check inter 10s fall 2 rise 2
      '';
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
        extraOptions = ["--memory=512m"];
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
        extraOptions = ["--network=host" "--memory=768m"];
        dependsOn = ["honcho-postgres"];
      };
      honcho-deriver = {
        inherit image;
        entrypoint = "/app/.venv/bin/python";
        cmd = ["-m" "src.deriver"];
        volumes = [honchoConfig];
        extraOptions = ["--network=host" "--memory=768m"];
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
