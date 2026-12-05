{ pkgs, lib, config, ... }:

let
  netns = "warp";
  veth-outer = "warp-veth-outer";
  veth-inner = "warp-veth-inner";
  veth-outer-ip = "10.111.111.0";
  veth-inner-ip = "10.111.111.1";
  veth-outer-ip6 = "fd00:cf::0";
  veth-inner-ip6 = "fd00:cf::1";
in {
  systemd.services.cf-warp-netns = let
    script-up = with pkgs; writeShellApplication {
      name = "cf-warp-netns-up.sh";
      runtimeInputs = [ iproute2 nftables sysctl ];
      text = ''
        ip netns add "${netns}"
        ip netns exec "${netns}" sysctl -w net.ipv4.ip_forward=1
        ip netns exec "${netns}" sysctl -w net.ipv6.conf.all.forwarding=1
        ip -n "${netns}" link set lo up

        ip link add "${veth-outer}" type veth peer name "${veth-inner}"
        ip link set "${veth-inner}" netns "${netns}"

        ip link set "${veth-outer}" up
        ip addr add "${veth-outer-ip}/31" dev "${veth-outer}"
        ip -6 addr add "${veth-outer-ip6}/127" dev "${veth-outer}"

        ip -n "${netns}" link set "${veth-inner}" up
        ip -n "${netns}" addr add "${veth-inner-ip}/31" dev "${veth-inner}"
        ip -n "${netns}" -6 addr add "${veth-inner-ip6}/127" dev "${veth-inner}"

        ip -n "${netns}" route add default via "${veth-outer-ip}" dev "${veth-inner}"
        ip -n "${netns}" -6 route add default via "${veth-outer-ip6}" dev "${veth-inner}"

        ip -n "${netns}" rule add iif "${veth-inner}" lookup 0x100cf
        ip -n "${netns}" -6 rule add iif "${veth-inner}" lookup 0x100cf

        ip netns exec "${netns}" nft -f - <<'EOF'
        table inet nat {
          chain postrouting {
            type nat hook postrouting priority srcnat;
            oifname "CloudflareWARP" masquerade
          }
        }
        EOF

        ip route add default via "${veth-inner-ip}" dev "${veth-outer}" table 0xcfcf
        ip rule add fwmark 0xcfcf lookup 0xcfcf
        ip -6 route add default via "${veth-inner-ip6}" dev "${veth-outer}" table 0xcfcf
        ip -6 rule add fwmark 0xcfcf lookup 0xcfcf
      '';
    };
    script-down = with pkgs; writeShellApplication {
      name = "cf-warp-netns-down.sh";
      runtimeInputs = [ iproute2 ];
      text = ''
        ip link delete "${veth-outer}" || true
        ip netns delete "${netns}" || true
        ip route del default via "${veth-inner-ip}" dev "${veth-outer}" table 0xcfcf || true
        ip rule del fwmark 0xcfcf lookup 0xcfcf || true
        ip -6 route del default via "${veth-inner-ip6}" dev "${veth-outer}" table 0xcfcf || true
        ip -6 rule del fwmark 0xcfcf lookup 0xcfcf || true
      '';
    };
  in {
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    wants = [ "network.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      ExecStart = lib.getExe script-up;
      ExecStopPost = lib.getExe script-down;
    };
  };

  networking.nftables.tables.warp = {
    family = "inet";
    content = ''
      chain postrouting {
        type nat hook postrouting priority srcnat;
        ip saddr ${veth-inner-ip} oifname "ens3" masquerade
        ip6 saddr ${veth-inner-ip6} oifname "ens3" masquerade
      }
    '';
  };
  networking.firewall.trustedInterfaces = [ veth-outer ];
  networking.firewall.extraReversePathFilterRules = ''
    ct state established,related accept
  '';

  systemd.services.cf-warp = let
    settings-json = pkgs.writeText "warp-settings.json" ''
      {
        "version": 1,
        "always_on": true,
        "dns_log_until": null,
        "qlog_log_until": null
      }
    '';
    script-up = with pkgs; writeShellApplication {
      name = "cf-warp-up.sh";
      runtimeInputs = [ iproute2 nftables cloudflare-warp coreutils ];
      text = ''
        echo 'nameserver 1.1.1.1' >/etc/resolv.conf
        ln -s ${nftables}/bin/nft /usr/sbin/nft
        exec warp-svc
      '';
    };
  in {
    after = [ "cf-warp-netns.service" ];
    requires = [ "cf-warp-netns.service" ];
    bindsTo = [ "cf-warp-netns.service" ];
    partOf = [ "cf-warp-netns.service" ];
    wantedBy = [ "multi-user.target" ];

    unitConfig = {
      StopPropagatedFrom = [ "cf-warp-netns.service" ];
    };

    serviceConfig = {
      Type = "simple";
      ExecStart = lib.getExe script-up;
      Restart = "always";
      RestartSec = 5;
      #LogNamespace = "warp";
      LogLevelMax = "warning";

      NetworkNamespacePath = "/run/netns/warp";

      StateDirectory = "cloudflare-warp";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "cloudflare-warp";
      RuntimeDirectoryMode = "0700";
      LogsDirectory = "cloudflare-warp";
      LogsDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/cloudflare-warp";

      LoadCredential = [
        "reg.json:${config.sops.secrets."warp/reg.json".path}"
      ];
      BindReadOnlyPaths = [
        "${settings-json}:/var/lib/cloudflare-warp/settings.json"
        "/run/credentials/cf-warp.service/reg.json:/var/lib/cloudflare-warp/reg.json"
      ];

      # warp will refuse to connect if it fails to overwrite /etc/resolv.conf,
      # so give it a tiny writable tmpfs in place of /etc to make it happy.
      # it also seems to hardcode /usr/sbin/nft as nft binary path
      TemporaryFileSystem = [
        "/etc:rw,size=4096,mode=777"
        "/usr/sbin:rw,size=4096,mode=777"
      ];

      DynamicUser = true;
      # These are implied by DynamicUser=true
      #RemoveIPC = true;
      #PrivateTmp = "disconnected";
      #NoNewPrivileges = true;
      #RestrictSUIDSGID = true;
      #ProtectSystem = "strict";

      CapabilityBoundingSet = "CAP_NET_ADMIN CAP_NET_BIND_SERVICE";
      AmbientCapabilities = "CAP_NET_ADMIN CAP_NET_BIND_SERVICE";
      ProtectHome = true;
      ProtectProc = "invisible";
      ProtectHostname = "yes:debian";
      ProtectClock = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = "strict";
      RestrictAddressFamilies = "AF_UNIX AF_INET AF_INET6 AF_NETLINK";
      LockPersonality = true;
      PrivateIPC = true;

      # Warp needs access to TUN
      #PrivateDevices = true;
      # Gives "Failed to allocate user namespace: Operation not permitted" if set
      #PrivatePIDs = true;
      # Gives EPERM on nft/netlink stuff, probably isn't compatible with NetworkNamespacePath=
      #PrivateUsers = "full";

      DevicePolicy = "closed";
      DeviceAllow = "/dev/net/tun rw";
      SystemCallFilter = "@system-service";
    };
  };

  # warp-svc has a memleak, so restart it every day at 5am as a workaround
  systemd.timers.cf-warp-restart = {
    enable = false; # too annoying, maybe add a ram usage condition?
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 05:00:00 Europe/Samara";
    };
  };
  systemd.services.cf-warp-restart = {
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl restart cf-warp.service";
    };
  };

  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
    "cloudflare-warp"
  ];
}

