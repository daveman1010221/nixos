{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };
    myNeovimOverlay = {
      url = "github:daveman1010221/nix-neovim";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-utils.url = "github:numtide/flake-utils";
      };
    };
    dotacatFast = {
      url = "github:daveman1010221/dotacat-fast";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };
    secrets-empty = {
      url   = "path:./secrets-empty.json";   # ← lives in repo
      flake = false;
    };
    sed-key = {
      url = "github:daveman1010221/sed-key";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    git-hooks = {
      url = "github:daveman1010221/git-hooks";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    # Secrets kept in the repo encrypted with age (rage): hosts/<host>/secrets.
    ragenix = {
      url = "github:yaxitech/ragenix";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        # its own pin is older than nixpkgs allows (stdenv.isLinux is gone)
        rust-overlay.follows = "rust-overlay";
      };
    };
  };

  # The audit package needs an overlay to get the permissions right for
  # the service to load the plug-ins.
  # (self: super: {
  #   audit = super.audit.overrideAttrs (oldAttrs: {
  #     postInstall = (oldAttrs.postInstall or "") + ''
  #       # Change permissions of all binaries in $bin/bin and $bin/sbin to 0750
  #       for dir in "$bin/bin"; do
  #         if [ -d "$dir" ]; then
  #           chmod 0750 "$dir"/*
  #         fi
  #       done
  #     '';
  #   });
  # })
  # (self: super: {
  #   srtp = super.srtp.overrideAttrs (oldAttrs: rec {
  #     doCheck = false;
  #     mesonFlags = [
  #       "-Dcrypto-library=openssl"
  #       "-Dcrypto-library-kdf=disabled"
  #       "-Ddoc=disabled"
  #       "-Dtests=${if doCheck then "enabled" else "disabled"}"
  #     ];
  #   });
  # })

  outputs = { self, nixpkgs, rust-overlay, myNeovimOverlay, dotacatFast, secrets-empty, sed-key, git-hooks, ragenix }:
  let
    lib = nixpkgs.lib;
    system = "x86_64-linux";

    pkgs = import nixpkgs { inherit system; };

    # list of host folders
    hostNames = builtins.attrNames (
      lib.filterAttrs 
        (_: t: t == "directory")
        (builtins.readDir ./hosts)
    );

    # ── discover built-in modules ───────────────────────────────────────
    moduleDir = ./flakes/modules;

    discoveredModules =
      lib.sort (a: b: (toString a) < (toString b))  # keep a reproducible order
        (lib.filter (p: lib.hasSuffix ".nix" (toString p))
          (lib.filesystem.listFilesRecursive moduleDir));

    # common modules for every machine
    commonModules = discoveredModules ++
      [
        # ./flakes/modules/base-desktop.nix ← when you split the giant block
      ];

    # ── discover global overlays (flakes/overlays) ───────────────────────
    overlayDir = ./flakes/overlays;

    discoveredOverlays =
      if builtins.pathExists overlayDir then
        lib.sort (a: b: (toString a) < (toString b))
          (lib.filter (p: lib.hasSuffix ".nix" (toString p))
            (lib.filesystem.listFilesRecursive overlayDir))
      else
        [ ];

    # overlays shared by all hosts
    commonOverlays = [
      rust-overlay.overlays.default
      myNeovimOverlay.overlays.default

      (final: prev: {
        sed-key = sed-key.packages.${prev.stdenv.hostPlatform.system}.default;
      })

    ]
    ++ (map (p: import p) discoveredOverlays);

    # helper function: overlayed nixpkgs for any host
    pkgsFor = extraOverlays: sys:
      import nixpkgs {
        system = sys;
        overlays = commonOverlays ++ extraOverlays;
        config = {
          allowUnfree = true;
          doCheck = false;  # This doesn't seem to help, at least in all circumstances. This disables running test during package builds, globally.
        };
      };

    # Helper to build a host
    mkHost = hostName:
      let
        hostDir   = ./hosts/${hostName};

        # ── gather host-specific modules ─────────────────────────────────
        hostModuleDir = hostDir + "/modules";

        # Decide which firewall file to use
        baseFirewall = ./firewall/nftables.nft;
        hostFirewall = hostDir + "/nftables.nft";
        firewallFile =
          if builtins.pathExists hostFirewall
          then hostFirewall else baseFirewall;

        hostModules =
          if builtins.pathExists hostModuleDir
          then
            lib.filter
              (p: lib.hasSuffix ".nix" p)
              (lib.filesystem.listFilesRecursive hostModuleDir)
          else
            [ ];

        # ── host-local pkgs auto-discovery (hosts/<host>/pkgs/*/default.nix) ──
        hostPkgsOverlay =
          let
            pkgsDir = hostDir + "/pkgs";

            pkgNames =
              if builtins.pathExists pkgsDir then
                builtins.attrNames (lib.filterAttrs (_: t: t == "directory") (builtins.readDir pkgsDir))
              else
                [ ];

            hasDefault = name: builtins.pathExists (pkgsDir + "/${name}/default.nix");

            usableNames = lib.filter hasDefault pkgNames;
          in
          (final: prev:
            builtins.listToAttrs (map (name: {
              name = lib.replaceStrings [ "-" ] [ "_" ] name;  # optional: avoid attr headaches
              value =
                final.callPackage (pkgsDir + "/${name}") {
                  # “nice-to-have” args that callPackage will only pass if the package asks for them
                  stdenv = final.llvmPackages.stdenv;
                  kernel = if final ? hardened_linux_kernel then final.hardened_linux_kernel.kernel else null;
                };
            }) usableNames));

        # ── gather host-specific overlays ────────────────────────────────
	hostOverlays =
	  let
	    overlayDir = hostDir + "/overlays";

	    # A host builds its own kernel when it names one: hosts/<host>/kernel-version.nix, with its .config in its
	    # overlays. The overlay is shared (flakes/kernel/custom-kernel.nix).
	    kernelVersionPath = hostDir + "/kernel-version.nix";
	    hasCustomKernel   = builtins.pathExists kernelVersionPath;
	    customKernelPath  = ./flakes/kernel/custom-kernel.nix;

	    hostKernelConfigPath = overlayDir + "/.config";
            mokPemPath  = "/boot/secrets/MOK.pem";
            mokPrivPath = "/boot/secrets/MOK.priv";

	    overlayFiles =
	      if builtins.pathExists overlayDir then
		lib.filter
		  (p:
		    lib.hasSuffix ".nix" (toString p)
		    && toString (dirOf p) == toString overlayDir)
		  (lib.filesystem.listFilesRecursive overlayDir)
	      else
		[ ];

	    assertKernelConfig =
	      lib.assertMsg (!hasCustomKernel || builtins.pathExists hostKernelConfigPath)
	        "Missing host kernel .config at ${toString hostKernelConfigPath} (required because kernel-version.nix exists)";

	    # assertMokFiles =
	    #   lib.assertMsg (!hasCustomKernel || (builtins.pathExists mokPemPath && builtins.pathExists mokPrivPath))
	    #     "Missing /boot/secrets/MOK.pem and/or /boot/secrets/MOK.priv (required because custom-kernel.nix exists)";

	    kernelInputs =
	      if hasCustomKernel then {
	        # A path, so linuxManualConfig can parse it without IFD.
	        myConfig = hostKernelConfigPath;
	        kernelVersion = import kernelVersionPath;

	        # pass paths only
	        inherit mokPemPath mokPrivPath;
	      } else
	        { };
	  in
	    (map (path: import path) overlayFiles)
	    ++ lib.optional hasCustomKernel
	      (import customKernelPath kernelInputs)
	    ++ [ hostPkgsOverlay ];

	pkgsForHost = pkgsFor hostOverlays system;

        # _ = lib.assertMsg (pkgsForHost ? hardened_linux_kernel)
          # "precisionws: hardened_linux_kernel missing from pkgsForHost. Either custom-kernel overlay not loaded or not an overlay.";


        myPackages = import (hostDir + /packages.nix) {
          pkgs = pkgsForHost;
          inherit rust-overlay dotacatFast system;
        };

        # read whatever the caller provided under the name `secrets-empty`
        secrets = builtins.fromJSON (builtins.readFile secrets-empty);

      in nixpkgs.lib.nixosSystem
      {
        inherit system;
        # <<< make the system use the overlayed set >>>
        pkgs = pkgsForHost;
        specialArgs = {
            inherit secrets pkgsFor myPackages self lib;
            pkgsForHost = pkgsForHost;   # the set we built above
            hostPkgs    = pkgsForHost;   # if something still expects plain ‘pkgs’
        };
        modules = commonModules ++ [
          (hostDir + /hardware-configuration.nix)        # or hardware-configuration.nix

          # age.secrets, decrypted at activation into /run/agenix; and the
          # ragenix command, to edit them.
          ragenix.nixosModules.default
          { environment.systemPackages = [ ragenix.packages.${system}.default ]; }

          ({ config, lib, pkgs, ... }: let

            staticFunctions =
              lib.mapAttrs'
                (fileName: _: {
                  name = "fish/vendor_functions.d/${fileName}";
                  value.source = pkgs.writeText fileName
                    (builtins.readFile (./shell/fish/functions/static + "/${fileName}"));
                })
                (lib.filterAttrs (n: _: lib.hasSuffix ".fish" n)
                  (builtins.readDir ./shell/fish/functions/static));

            templatedFunctions =
              lib.mapAttrs'
                (fileName: _:
                  let
                    name = lib.removeSuffix ".nix" fileName;
                    functionDef = import ./shell/fish/functions/templated/${fileName} {
                      inherit pkgs
                      manpackage
                      hostname
                      cowsayPath;
                    };
                  in {
                    name = "fish/vendor_functions.d/${name}.fish";
                    value = { text = functionDef; };
                  })
                (lib.filterAttrs (n: _: lib.hasSuffix ".nix" n)
                  (builtins.readDir ./shell/fish/functions/templated));

            cowsayPath = pkgs.cowsay;
            hostname = hostName;
            manpackage = pkgs.man;
            fisheyGrc = pkgs.fishPlugins.grc;
            bass = pkgs.fishPlugins.bass;
            starshipBin = "${pkgs.starship}/bin/starship";
            atuinBin = "${pkgs.atuin}/bin/atuin";

            # Shell code that is the same at every start, made once here rather than by every new fish: measured
            # 2026-12-05, atuin's, starship's and grc's set-up were most of an interactive fish's start-up.
            atuinInit = pkgs.runCommand "atuin-init.fish" { } ''
              HOME=$TMPDIR ${atuinBin} init fish \
                | sed 's/bind -M insert -k up/bind -M insert up/' > $out
            '';
            starshipInit = pkgs.runCommand "starship-init.fish" { } ''
              HOME=$TMPDIR PATH=${pkgs.starship}/bin ${starshipBin} init fish --print-full-init > $out
            '';
            # grc's wrappers, as its plugin makes them at every start, for the commands this system has: the plugin's
            # list, kept to those in the system's path (it asks `type -q` of each at start instead).
            grcWrappers = pkgs.runCommand "grc-wrappers.fish" { } ''
              touch $out
              if [ -x ${config.system.path}/bin/grc ]; then
                while read -r executable; do
                  if [ -n "$executable" ] && [ -e "${config.system.path}/bin/$executable" ]; then
                    printf 'function %s --wraps=%s\n    grc.wrap %s $argv\nend\n' \
                      "$executable" "$executable" "$executable" >> $out
                  fi
                done < ${fisheyGrc}/share/fish/vendor_conf.d/executables
              fi
            '';
            editor = myNeovimOverlay;
            fishShell = pkgs.fish;
            browser = "${pkgs.librewolf}/bin/librewolf";
          in {
            nixpkgs = {
              hostPlatform = lib.mkDefault "x86_64-linux";
            };

            nix = {
              settings = {
                extra-platforms = [ "aarch64-linux" ];

                keep-derivations = true;
                keep-outputs = false;

                substituters = [ ];

                trusted-public-keys = [ ];
                trusted-users = [ "root" "djshepard" ];

                "allowed-impure-host-deps" = [
                  "/boot/secrets/MOK.pem?"
                  "/boot/secrets/MOK.priv?"
                  "/boot/secrets/flakey.json?"
                ];

                # Make /boot visible inside the build sandbox when
                # present -- a trailing '?' marks this as optional, so
                # a build succeeds regardless of whether this
                # (external, sometimes-unmounted) volume is currently
                # attached, rather than hard-failing every single Nix
                # build on this machine whenever it isn't.
                "extra-sandbox-paths" = [
                  "/boot/secrets?"
                ];
              };
              extraOptions = ''
                experimental-features = nix-command flakes
              '';
              settings.experimental-features = [ "nix-command" "flakes" ];
            };

            environment = {
              etc = lib.mkMerge [
                (lib.mapAttrs (_: v: v) staticFunctions)
                (lib.mapAttrs (_: v: v) templatedFunctions)
                {
                  "fish/shellInit.fish".text = lib.mkForce (
                    import ./shell/fish/shellInit.nix {
                      inherit pkgs;
                    }
                  );
                }
                {
                  "fish/interactiveShellInit.fish".text =  lib.mkForce (
                    import ./shell/fish/interactiveShellInit.nix {
                      inherit
                        fisheyGrc
                        grcWrappers
                        bass
                        atuinInit
                        starshipInit
                        editor
                        fishShell
                        browser;
                    }
                  );
                }
                {
                  "nushell/env.nu".text = builtins.readFile ./shell/nushell/env.nu;
                  "nushell/config.nu".text = builtins.readFile ./shell/nushell/config.nu;
                }
                {
                  # The nftables firewall driver, as netavark is patched to build an `ip` table on a kernel without IPv6
                  # (hosts/*/overlays/netavark-nftables-without-ipv6.nix); its iptables driver needs xt_nat, which these
                  # kernels do not build.
                  "containers/containers.conf".text = lib.mkForce ''
                    [engine]
                    runtime = "runc"

                    [network]
                    firewall_driver = "nftables"
                  '';
                }
              ];

              # cosmic.excludePackages = [ pkgs.cosmic-settings-daemon pkgs.cosmic-applets ];

              systemPackages = myPackages.myPkgs;

              sessionVariables.COSMIC_DATA_CONTROL_ENABLED = 1;

              # Make Git use this directory system-wide
              sessionVariables.GIT_TEMPLATE_DIR = "/var/lib/git-templates";

            };

            networking = {
              hostName = hostName;
              firewall.enable = false;
              networkmanager = {
                enable = true;
                plugins = [
                  pkgs.networkmanager-openvpn
                ];

              };

              nftables = {
                checkRuleset = true;
                enable = true;
                flushRuleset = true;

                ruleset = builtins.readFile firewallFile;
              };
              useDHCP = lib.mkDefault true;
            };

            programs = {
              command-not-found.enable = false;
              nix-index.enable = true;
              nix-index.enableFishIntegration = true;

              fish = {
                enable = true;
                useBabelfish = true;
                #generateCompletions = false; # Hack...
                vendor = {
                  completions.enable = true;
                  config.enable = true;
                  functions.enable = true;
                };
                interactiveShellInit = ''
                  source /etc/fish/shellInit.fish
                  source /etc/fish/interactiveShellInit.fish
                  if not contains /etc/fish/vendor_functions.d $fish_function_path
                      set -a fish_function_path /etc/fish/vendor_functions.d
                  end
                '';
              };

              git = {
                enable = true;
                lfs.enable = true;
                package = pkgs.gitFull;

                # Point git at the templates we drop in /etc below.
                config.init.templatedir = "/var/lib/git-templates";
              };

              gnupg.agent = {
                enable = true;
                enableSSHSupport = true;
              };

              # Some programs need SUID wrappers, can be configured further or
              # are started in user sessions.
              mtr.enable = true;

              tmux = {
                enable = true;
                # What programs in a pane are told they run in: tmux's own type, which says what tmux really does
                # (italics included), never the outer terminal's.
                terminal = "tmux-256color";
                shortcut = "a";
                aggressiveResize = true;  # Disable for iTerm
                baseIndex = 1;
                newSession = true;
                historyLimit = 20000;

                # Stop tmux+escape craziness.
                escapeTime = 0;

                # Force tmux to use /tmp for sockets (WSL2 compat)
                secureSocket = true;

                plugins = with pkgs; [
                  tmuxPlugins.better-mouse-mode
                ];

                extraConfig = ''
                  set -g mouse on
                  set -g focus-events on

                  # True colour through to the outer terminal, whatever its type.
                  set -as terminal-features ",*:RGB"

                  # What kitty can do, declared so tmux uses it rather than guessing: synchronized output (each redraw
                  # drawn whole, no tearing under heavy output), hyperlinks, extended keys, curly underlines.
                  set -as terminal-features ",xterm-kitty:sync:hyperlinks:extkeys:usstyle:strikethrough:overline"
                  # Keys such as Shift+Enter and Ctrl+Enter reach programs as themselves.
                  set -s extended-keys on
                  # kitty's images from programs in a pane (kitten icat, Neovim image plugins). Safe now that kitty's
                  # remote control is off: passthrough would otherwise let any pane's output drive kitty.
                  set -g allow-passthrough on

                  set-environment -g COLORTERM "truecolor"

                  # easy-to-remember split pane commands
                  bind | split-window -h -c "#{pane_current_path}"
                  bind - split-window -v -c "#{pane_current_path}"
                  bind c new-window -c "#{pane_current_path}"
                '';
              };
              java.enable = true;

              seahorse.enable = true;

              xwayland.enable = true;
            };
            powerManagement = {
              enable = true;
            };
            security = {
              tpm2.applyUdevRules = true;
              # The "audit sub-system" must be enabled as a separate option from the
              # "audit sub-system's daemon", which is necessary to have a fucking audit
              # sub-system.
              # auditd.enable = true;

              # audit = {
              #   enable = true;

              #   backlogLimit = 8192;

              #   failureMode = "printk";

              #   rateLimit = 1000;

              #   # Define audit rules
              #   rules = [
              #     "-D"
              #     "-b 8192"
              #     "-f 2"
              #     "-a always,exit -F arch=b64 -F path=/etc/passwd -F perm=wa -F key=auth_changes"
              #     "-a always,exit -F arch=b64 -F path=/etc/group -F perm=wa -F key=auth_changes"
              #     "-a always,exit -F arch=b64 -F path=/etc/shadow -F perm=wa -F key=auth_changes"
              #     "-a always,exit -F arch=b64 -F path=/etc/sudoers -F perm=wa -F key=auth_changes"
              #     "-a always,exit -F arch=b64 -S execve -k exec_commands"
              #     "-a always,exit -F arch=b64 -S unlink,unlinkat,rename,renameat,rmdir -F auid>=1000 -F auid!=unset -k file_deletions"
              #     "-a always,exit -F arch=b64 -S open,openat,openat2 -F exit=-EACCES -k access"
              #     "-a always,exit -F arch=b64 -S open,openat,openat2 -F exit=-EPERM -k access"
              #     "-e 1"
              #     "-e 2"
              #   ];
              # };

              doas = {
                enable = true;
                wheelNeedsPassword = true;
              };

              # Configure PAM audit settings for specific services if necessary
              pam = {
                loginLimits = [
                  { domain = "*"; type = "-"; item = "memlock"; value = "unlimited"; }
                ];
                services = {
                  cosmic = {
                    enable = true;
                    text = ''
                      auth   optional pam_gnome_keyring.so
                      session optional pam_gnome_keyring.so auto_start
                    '';
                  };

                  login = {
                    # ttyAudit.enable = true;
                    setLoginUid = true;
                  };
                };
              };
            };

            services = {
              # Avahi is necessary for CUPS local network printer discovery,
              # probably some other stuff, too.
              avahi = {
                wideArea = false;  # Not sure about this one yet, but true is the default.
                enable = true;
                openFirewall = true;  # 5353
                nssmdns4 = true;

                # Which interfaces avahi uses is per host:
                # hosts/<host>/modules/services/avahi.nix
                settings = {
                  publish = {
                    disable-publishing = true;  # Don't publish unnecessarily.
                    publish-domain = false;     # Don't announce yourself on the LAN unless needed.

                    # Publish all local IP addresses. I assume this means only
                    # those of allowed interfaces.
                    publish-addresses = false;
                  };
                  server = {
                    allow-point-to-point = false;
                    domain-name = "local";
                    use-ipv4 = true;
                    use-ipv6 = false;
                  };
                };
              };
              blueman.enable = true;

              clamav = {
                scanner.enable = true;
                updater.enable = true;
                daemon.enable = true;
                daemon.settings = { };
                fangfrisch.enable = true;
                updater.settings = { };
                updater.interval = "hourly";
                updater.frequency = 12;
                scanner.scanDirectories = [
                  "/home"
                  "/var/lib"
                  "/tmp"
                  "/etc"
                  "/var/tmp"
                ];
                scanner.interval = "*-*-* 04:00:00";
                fangfrisch.settings = {
                  sanesecurity = {
                    enabled = "yes";
                    prefix = "https://mirror.rollernet.us/sanesecurity/";
                  };
                };
              };
              dbus.enable = true;

              desktopManager.cosmic.enable = true;
              desktopManager.cosmic.xwayland.enable = true;

              displayManager.cosmic-greeter.enable = true;

              dnsmasq.enable = false;

              # expressvpn.enable = true;

              flatpak.enable = true;

              fail2ban = {
                banaction = "nftables-multiport";
                bantime-increment.enable = true;
                bantime-increment.rndtime = "8m";
                enable = true;
                packageFirewall = "${pkgs.nftables}";

                jails = {
                  sshd = {
                    settings = {
                      action = ''nftables-allports[name=sshd]'';
                      bantime = "10m";
                      enabled = true;
                      filter = "sshd";
                      findtime = "10m";
                      logpath = "journalctl -u sshd -o cat";
                      maxretry = 5;
                    };
                  };
                };
              };

              # Always strikes me as an odd place for this attribute.
              fstrim.enable = true;

              # firmware update daemon
              fwupd.enable = true;

              gnome.gnome-keyring.enable = true;

              printing = {
                allowFrom = [ "localhost" ];
                browsing = false;
                defaultShared = false;
                drivers = with pkgs; [ gutenprint epson-escpr epson-escpr2 ];
                # drivers = with pkgs; [ gutenprint ];
                enable = true;
                listenAddresses = [ "localhost:631" ];
                logLevel = "debug";
                openFirewall = true;  # 631, not sure about the web interface yet
                startWhenNeeded = true;
                webInterface = true;
                cups-pdf.enable = true;
              };
              power-profiles-daemon.enable = true;
              upower.enable = true;

              locate.enable = true;
              locate.package = pkgs.plocate;

              lvm.enable = true;

              # Enable the OpenSSH daemon.
              openssh.enable = true;

              resolved.settings.Resolve.DNSStubListenerExtra = "127.0.0.1:5300";

              # udev.packages = [ pkgs.android-udev-rules ];
            };

            # Create a persistent git template directory under /var/lib
            systemd.tmpfiles.rules = [
              # Create directory if missing
              "d /var/lib/git-templates/hooks 0775 root users -"
              # Copy hook binary into it at boot
              "C /var/lib/git-templates/hooks/commit-msg 0775 root users - ${git-hooks.packages.${pkgs.stdenv.hostPlatform.system}.commit-msg-hook}/bin/commit-msg"
            ];

            systemd.user.services.xdg-desktop-portal-cosmic = {
              enable = true;
              description = "xdg-desktop-portal for COSMIC";
              wantedBy = [ "graphical-session.target" ];
              after = [ "xdg-desktop-portal.service" ];
              partOf = [ "graphical-session.target" ];

              serviceConfig = {
                ExecStart = "${myPackages.wrapped-portal}/bin/xdg-desktop-portal-cosmic-wrapper";
                Restart = "on-failure";
                RestartSec = 3;
              };
            };

            systemd = {
              services = {
                "user@".serviceConfig.Delegate = "cpu cpuset io memory pids";
              };
              tpm2.enable = false;
              # Override the auditd systemd service, so that we can actually configured
              # the daemon.
              # services.auditd = {
              #   description = "Linux Audit daemon";

              #   wantedBy = [ "sysinit.target" ];
              #   after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
              #   before = [ "sysinit.target" "shutdown.target" ];
              #   conflicts = [ "shutdown.target" ];

              #   environment = {
              #     LOCALE_ARCHIVE = "${pkgs.glibcLocales}/lib/locale/locale-archive";
              #     TZDIR = "${pkgs.tzdata}/share/zoneinfo";
              #   };

              #   preStart = "${pkgs.coreutils}/bin/mkdir -p /var/log/audit";
              # };
            };

            fonts.packages = with pkgs; [
              nerd-fonts.fira-code
              nerd-fonts.fira-mono
            ];

            # The monospace font terminals use unless told otherwise.
            fonts.fontconfig.defaultFonts.monospace = [ "FiraCode Nerd Font Mono" ];

            # Prevent all containers from restarting on boot
            systemd.services.docker = {
              # Inherit the default behavior first
              overrideStrategy = "asDropin"; # Makes it a drop-in override
              serviceConfig = {
                ExecStartPost = lib.mkAfter ''${pkgs.bash}/bin/bash -c "for n in $(docker ps -aq); do docker update --restart=no $n || true; done;"'';
              };
            };

	        systemd.services.wpa_supplicant.serviceConfig = {
	          PrivateMounts = lib.mkForce false;
	          PrivateTmp = lib.mkForce false;
	          ProtectSystem = lib.mkForce "no";
	          ProtectHome = lib.mkForce false;
	        };

            swapDevices = [
              {
                device = "/dev/nix/swap";
                discardPolicy = "both";
              }
            ];

            # system.activationScripts.userGitConfig = let
            #   userGitConfigs = [
            #     {
            #         user = "djshepard";
            #         name = "David Shepard";
            #         email = "daveman1010220@gmail.com";
            #         smtpPass = secrets.GIT_SMTP_PASS;
            #     }
            #   ];
            #   createGitConfigScript = userCfg:
            #     import ./activation_scripts/git_config.nix {
            #       inherit (userCfg) user name email smtpPass;
            #     };
            # in {
            #   text = lib.concatMapStringsSep "\n" createGitConfigScript userGitConfigs;
            #   deps = [ ];
            # };

            # Set timezone to US Eastern Standard Time
            time.timeZone = "America/New_York";

            # Define a user account. Don't forget to set a password with ‘passwd’.
            users.users.djshepard = {
              isNormalUser = true;
              description = "David Shepard";

              # 'mkpasswd'
              hashedPassword = ''$y$j9T$TsZjcgKr0u3TvD1.0de.W/$c/utzJh2Mkg.B38JKR7f3rQprgZ.RwNvUaoGfE/OD8D'';
              extraGroups = [ "wheel" "mlocate" "docker" "systemd-journal" "libvirtd" "kvm" "video" "render" ]; # Enable ‘sudo’ for the user.
              linger = true;
              shell = pkgs.fish;
              subUidRanges = [
                {
                  startUid = 100000;
                  count = 65536;
                }
              ];
              subGidRanges = [
                {
                  startGid = 100000;
                  count = 65536;
                }
              ];
            };

            users.groups.mlocate = {};

            # virtualisation = {
            #   containerd.enable = true;
            #   libvirtd.enable = true;
            #   podman = {
            #     enable = true;
            #   };
            #   docker = {
            #     enable = true;
            #     daemon.settings = {
            #         exec-opts = [ "native.cgroupdriver=cgroupfs" ];
            #         iptables = false;
            #         ip-forward = true;
            #         live-restore = false;
            #     };
            #   };
            # };
            virtualisation = {
              libvirtd.enable = true;
              podman = {
                enable = true;
              };
            };

            xdg.portal.enable = true;
            xdg.portal.extraPortals = [
              pkgs.xdg-desktop-portal-cosmic
            ];
            xdg.portal.config.common.default = "*";
            xdg.mime.defaultApplications = {
              "image/svg+xml" = "librewolf.desktop";
            };

            # System copy configuration
            system.copySystemConfiguration = false;

            # NixOS state version
            system.stateVersion = "24.05";
          })
        ]
        ++ hostModules;
      };
  in {
    nixosConfigurations =
      builtins.listToAttrs
        (map (hn: { name = hn; value = mkHost hn; }) hostNames);
  };
}
