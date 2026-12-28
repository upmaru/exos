{ config, lib, pkgs, ... }:

# The only way from a gateway to ExOS and its providers. A Caddy of its own, apart from
# the ingress one: its routes are built into the store and nothing can change them while
# it runs. Import it together with the modules of ExOS and of the providers.
let
  inherit (lib) mkOption types;

  cfg = config.services.exos;
  user = "exos-router";
  clients = "exos-router-clients";
  directory = "/run/exos-router";
  core = "unix/${config.systemd.services.exos.environment.EXOS_HTTP_SOCKET}";

  routed = lib.filterAttrs (_: provider: provider.enable && provider.label != null) cfg.providers;
  byLabel = lib.groupBy (name: routed.${name}.label) (lib.attrNames routed);

  # What core tells the router about an admitted request.
  identity = [
    "Exos-Principal"
    "Exos-Gateway"
    "Exos-Scopes"
    "Exos-Target"
    "Exos-Assertion-Id"
    "Exos-Journal-Sequence"
  ];
  # The fingerprint of a client with a certificate, and the public key for the end record
  # of a streamed body. Any other request does not get the header at all.
  optional = [ "Exos-Client-Sha256" "Exos-Gateway-Key" ];
  admitted = name: "{http.reverse_proxy.header.${name}}";

  json = status: body: {
    handler = "static_response";
    status_code = status;
    headers.Content-Type = [ "application/json" ];
    body = builtins.toJSON body;
  };
  refusal = status: code: retryable: message:
    json status { error = { inherit code message retryable; }; };
  unavailable = refusal 503 "exos_unavailable" true "ExOS is not available, so nothing was forwarded";

  proxy = dial: settings: lib.recursiveUpdate {
    handler = "reverse_proxy";
    upstreams = [ { inherit dial; } ];
    transport = {
      protocol = "http";
      # Caddy would otherwise ask for gzip by itself and change the answer.
      compression = false;
      # Go repeats some requests when a kept connection turns out to be closed. A new
      # connection for each request means that none is ever sent twice.
      keep_alive.enabled = false;
    };
  } settings;

  # Passes everything on as it comes, in both directions.
  forward = dial: proxy dial { flush_interval = -1; };

  # Core gets a fixed request with nothing of the caller's. It refuses that with 400 when
  # it could admit a real one, and with 503 without keys. It journals neither.
  ready = proxy core {
    rewrite = { method = "GET"; uri = "/admission"; };
    headers.request = { delete = [ "*" ]; set.Host = [ "localhost" ]; };
    transport = { dial_timeout = "500ms"; response_header_timeout = "500ms"; };
    handle_response = [
      { match.status_code = [ 400 ]; routes = [ { handle = [ (json 200 { protocol = "exos-router/1"; }) ]; } ]; }
      { routes = [ { handle = [ unavailable ]; } ]; }
    ];
  };

  # Any answer but 204 goes back to the caller as it is, and the routes after this one
  # never run.
  admission = proxy core {
    rewrite = { method = "GET"; uri = "/admission"; };
    headers.request.set = {
      X-Forwarded-Method = [ "{http.request.method}" ];
      X-Forwarded-Host = [ "{http.request.hostport}" ];
      X-Forwarded-Uri = [ "{http.request.uri}" ];
    };
    # Longer than core waits for its journal.
    transport.response_header_timeout = "10s";
    handle_response = [
      {
        match.status_code = [ 204 ];
        routes = [
          {
            handle = [
              { handler = "vars"; exos_admitted = "yes"; }
              { handler = "headers"; request.set = lib.genAttrs identity (name: [ (admitted name) ]); }
            ];
          }
        ] ++ map (name: {
          match = [ { not = [ { vars.${admitted name} = [ "" ]; } ]; } ];
          handle = [ { handler = "headers"; request.set.${name} = [ (admitted name) ]; } ];
        }) optional;
      }
    ];
  };

  settings = {
    admin = { disabled = true; config.persist = false; };
    # Caddy logs failed requests with their query and headers, which can hold secrets
    # and an assertion. The error itself stays in the log.
    logging.logs.default.encoder = {
      format = "filter";
      wrap.format = "json";
      fields.request.filter = "delete";
    };
    apps.http = {
      # Without it a stop waits for every open stream.
      grace_period = "5s";
      servers.router = {
        listen = [ "unix/${cfg.router.socket}|0660" ];
        protocols = [ "h1" ];
        automatic_https.disable = true;
        # Caddy's 16 KiB are less than the largest assertion and path that core accepts.
        max_header_bytes = 65536;
        # Caddy would end an upload or an answer that stalls for a minute, which `docker
        # logs | less` does. Only trusted gateways connect here.
        read_idle_timeout = -1;
        write_idle_timeout = -1;
        routes = [
          {
            # The path matcher would also accept other spellings and a query.
            match = [ {
              method = [ "GET" ];
              host = [ "localhost" ];
              vars."{http.request.uri}" = [ "/ready" ];
            } ];
            handle = [ ready ];
            terminal = true;
          }
          {
            # Core calls providers here, on the same sockets.
            match = [ { path = [ "/provider" "/provider/*" ]; } ];
            handle = [ (refusal 404 "unknown_route" false "the router does not serve this path") ];
            terminal = true;
          }
          {
            handle = [
              { handler = "headers"; request.delete = identity ++ optional ++ [ "X-Forwarded-*" ]; }
              admission
            ];
          }
        ] ++ lib.mapAttrsToList (_: provider: {
          match = [ { host = [ "${provider.label}.${cfg.router.domain}" ]; } ];
          handle = [ (forward "unix/${provider.socket}") ];
          terminal = true;
        }) routed ++ [ { handle = [ (forward core) ]; } ];

        errors.routes = [
          {
            # Whatever failed after admission may have reached the receiver.
            match = [ { vars.exos_admitted = [ "yes" ]; } ];
            handle = [ (refusal 502 "outcome_unknown" false "the request was forwarded and not answered, so it may have taken effect") ];
            terminal = true;
          }
          { handle = [ unavailable ]; }
        ];
      };
    };
  };
in
{
  options.services.exos = {
    router = {
      enable = lib.mkEnableOption "the router that admits every gateway request";

      domain = mkOption {
        type = types.strMatching "[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?";
        example = "macus.internal";
        description = ''
          The domain of the seed, in lower case. A provider with a `label` is served at
          `<label>.<domain>`, and every other host is ExOS itself. ExOS refuses all
          requests if the seed names another domain.
        '';
      };

      socket = mkOption {
        type = types.str;
        readOnly = true;
        default = "${directory}/router.sock";
        description = ''
          The socket for gateways. Only members of the group `${clients}` can connect.
        '';
      };
    };

    providers = mkOption {
      type = types.attrsOf (types.submodule ({ config, ... }: {
        config = lib.mkIf (cfg.router.enable && config.label != null) { clients = [ user ]; };
      }));
    };
  };

  config = lib.mkIf cfg.router.enable {
    assertions = [
      {
        assertion = cfg.enable;
        message = "services.exos.router needs services.exos.enable.";
      }
      {
        # The router answers GET /ready there without an assertion.
        assertion = cfg.router.domain != "localhost";
        message = "services.exos.router.domain cannot be localhost.";
      }
    ] ++ lib.mapAttrsToList (label: names: {
      assertion = lib.length names == 1;
      message = "services.exos.router: ${lib.concatStringsSep " and " names} have the same label, ${label}.";
    }) byLabel;

    users.groups.${clients} = { };
    users.groups.exos.members = [ user ];
    users.users.${user} = { isSystemUser = true; group = clients; };

    systemd.services.exos-router = {
      description = "ExOS router";
      wantedBy = [ "multi-user.target" ];
      # Caddy writes its instance ID and an empty certificate store.
      environment = { HOME = "/tmp"; XDG_CONFIG_HOME = "/tmp"; XDG_DATA_HOME = "/tmp"; };
      serviceConfig = {
        Type = "notify";
        ExecStart = "${lib.getExe pkgs.caddy} run --config ${(pkgs.formats.json { }).generate "exos-router.json" settings}";
        User = user;
        Group = clients;
        Restart = "on-failure";
        RestartSec = "2s";
        RuntimeDirectory = "exos-router";
        RuntimeDirectoryMode = "0750";
        UMask = "0077";
        NoNewPrivileges = true;
        AmbientCapabilities = "";
        CapabilityBoundingSet = "";
        # Unix sockets are all it needs.
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
      };
    };
  };
}
