# Issue #43: kernel printk を NAS で受け取る汎用 UDP listener (port 6666)。
# journalctl -u netconsole-receiver -f で観測可能。
#
# 経緯:
# - 当初は Talos の kernel arg `netconsole=...` で kernel printk を直送する想定
#   だったが、Talos kernel の built-in netconsole は fs_initcall タイミングで
#   init するため end0 NIC driver の probe 完了前で失敗 (memory
#   feedback_talos_netconsole.md 参照)。Talos からの netconsole は不可。
# - 受信側のこのサービスは動作確認済 (Mac から `nc -u 192.168.1.103 6666` で疎通)。
# - 将来的に UART → USB-UART → NAS で UDP 転送する経路や、別ノードからの
#   ログ送信先として再利用可能なため module は残してある。
{ pkgs, ... }:

let
  port = 6666;
  receiver = pkgs.writers.writePython3 "netconsole-receiver" { } ''
    import socket
    import sys

    # 源 IP → ホスト名のマッピング (見やすさのため)
    ip2host = {
        "192.168.1.100": "pi5-cp",
        "192.168.1.101": "pi5-w1",
        "192.168.1.102": "pi5-w2",
    }

    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", ${toString port}))
    sys.stderr.write("netconsole-receiver listening on UDP :${toString port}\n")
    sys.stderr.flush()

    while True:
        data, addr = s.recvfrom(65536)
        host = ip2host.get(addr[0], addr[0])
        msg = data.decode(errors="replace").rstrip("\n")
        # 1 packet = 1 printk lines (改行込み複数行のこともある)
        for line in msg.splitlines() or [""]:
            print(f"[{host}] {line}", flush=True)
  '';
in
{
  systemd.services.netconsole-receiver = {
    description = "Netconsole UDP receiver for Talos kernel printk";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    serviceConfig = {
      ExecStart = "${receiver}";
      Restart = "always";
      RestartSec = "5s";

      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      RestrictNamespaces = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictRealtime = true;

      StandardOutput = "journal";
      StandardError = "journal";
      SyslogIdentifier = "netconsole";
    };
  };

  networking.firewall.allowedUDPPorts = [ port ];
}
