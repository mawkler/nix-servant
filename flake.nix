{
  description = "nix-serve binary caches between LAN machines, started on demand";

  # No inputs: the module builds with the system's own pkgs
  outputs = _: {
    nixosModules.default =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.services.nix-servant;
        port = toString config.services.nix-serve.port;
        # The full path, so it matches the `passwordless` sudo rule exactly
        systemctl = "${config.systemd.package}/bin/systemctl";
        cacheUrls = map (host: "http://${host}.local:${port}") (
          lib.filter (host: host != config.networking.hostName) cfg.hosts
        );

        # `nix-servant serve`/`stop` toggles this host's cache. `nix-servant dine`
        # opens a shell (or runs a command) that uses the caches of the hosts that are up
        nix-servant =
          pkgs.writers.writeFishBin "nix-servant" # fish
            ''
              switch "$argv[1]"
                  case serve
                      argparse --max-args 0 log -- $argv[2..]; or exit 1
                      sudo ${systemctl} start nix-serve; or exit 1
                      echo "Serving http://${config.networking.hostName}.local:${port}"
                      # nix-serve logs every request to the journal. `--lines 0` skips earlier runs
                      if set -q _flag_log
                          exec ${config.systemd.package}/bin/journalctl --follow --lines 0 --output cat --unit nix-serve
                      end
                  case stop
                      sudo ${systemctl} stop nix-serve
                  case dine
                      for url in ${toString cacheUrls}
                          if ${lib.getExe pkgs.curl} --silent --fail --max-time 2 $url/nix-cache-info >/dev/null
                              set -a urls $url
                          end
                      end
                      if not set -q urls[1]
                          echo "No binary cache is up, tried: ${toString cacheUrls}" >&2
                          exit 1
                      end
                      echo "Using binary caches: $urls"
                      # Picked up by every `nix` command, which forwards it to the daemon
                      set -gx NIX_CONFIG "$NIX_CONFIG"\n"extra-substituters = $urls"
                      if set -q argv[2]
                          exec $argv[2..]
                      else
                          exec $SHELL
                      end
                  case ssh
                      argparse --max-args 0 'h/host=' 'c/command=' -- $argv[2..]; or exit 1
                      if not set -q _flag_host; or not set -q _flag_command
                          echo "Usage: nix-servant ssh --host <host> --command <command>" >&2
                          exit 1
                      end
                      # Leave the cache running afterwards if it already was
                      if not ${systemctl} is-active --quiet nix-serve
                          sudo ${systemctl} start nix-serve; or exit 1
                          set started
                      end
                      # The remote login shell parses this line. `string escape` quotes the
                      # way fish does, which bash also accepts unless it contains ' or \.
                      # `-t` allocates a TTY so sudo can prompt for a password
                      ssh -t $_flag_host nix-servant dine '$SHELL' -c (string escape -- $_flag_command)
                      set ssh_status $status
                      if set -q started
                          sudo ${systemctl} stop nix-serve
                      end
                      exit $ssh_status
                  case status ""
                      if ${systemctl} is-active --quiet nix-serve
                          set serving
                          echo "Serving http://${config.networking.hostName}.local:${port}"
                      end
                      # `dine` leaves the caches it uses in NIX_CONFIG
                      for url in ${toString cacheUrls}
                          if string match -q -- "*$url*" "$NIX_CONFIG"
                              set -a dining $url
                          end
                      end
                      if set -q dining[1]
                          echo "Dining from $dining"
                      else if not set -q serving
                          echo "Idle"
                      end
                  case '*'
                      echo "Usage: nix-servant [status] | serve [--log] | stop | dine [command...] | ssh --host <host> --command <command>" >&2
                      exit 1
              end
            '';
      in
      {
        options.services.nix-servant = {
          enable = lib.mkEnableOption "nix-serve binary caches between LAN machines, started on demand";
          hosts = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Hostnames of all the machines, reached as `<host>.local`. This one is skipped";
          };
          passwordless = lib.mkEnableOption "`nix-servant serve`/`stop` without a password, for users in `wheel`";
        };

        config = lib.mkIf cfg.enable {
          # Server. Off by default; toggled with `nix-servant serve`/`stop`
          services.nix-serve = {
            enable = true;
            openFirewall = true;
            # A faster drop-in replacement. Override with `services.nix-serve.package`
            package = lib.mkDefault pkgs.nix-serve-ng;
            # Override with `services.nix-serve.secretKeyFile`
            secretKeyFile = lib.mkDefault "/etc/nix/cache.sec";
          };

          # Don't start nix-serve at boot
          systemd.services.nix-serve.wantedBy = lib.mkForce [ ];

          # So hosts can reach each other via `<hostname>.local`. A default, so it
          # can be turned off where something else handles mDNS
          services.avahi = {
            enable = lib.mkDefault true;
            nssmdns4 = true;
          };

          environment.systemPackages = [ nix-servant ];

          # Lets `wheel` run exactly `systemctl start/stop nix-serve` as root without a password.
          # Set for both sudo implementations, since only the enabled one reads its rules
          security =
            let
              rules = lib.mkIf cfg.passwordless [
                {
                  groups = [ "wheel" ];
                  commands =
                    map
                      (verb: {
                        command = "${systemctl} ${verb} nix-serve";
                        options = [ "NOPASSWD" ];
                      })
                      [
                        "start"
                        "stop"
                      ];
                }
              ];
            in
            {
              sudo.extraRules = rules;
              sudo-rs.extraRules = rules;
            };

          # Client. Opt-in with `nix-servant dine`, since the other hosts are usually off
          nix.settings.trusted-substituters = cacheUrls;
        };
      };
  };
}
