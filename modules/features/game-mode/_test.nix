{self}: {
  name = "game-mode";
  nodes.machine = {
    lib,
    pkgs,
    ...
  }: let
    # Stands in for an AI server. imgproxy also does what the real one does when stopped mid-picture: start Strata.
    fake = extra: {
      wantedBy = ["default.target"];
      serviceConfig =
        {ExecStart = "${pkgs.coreutils}/bin/sleep infinity";}
        // extra;
    };
  in {
    imports = [self.modules.nixos.gameMode];
    options.preferences.mainUser.username = lib.mkOption {default = "alice";};
    config = {
      users.users.alice = {
        isNormalUser = true;
        linger = true;
        uid = 1000;
      };
      systemd.user.services = {
        strata = fake {};
        daedalus-imgproxy = fake {ExecStopPost = "${pkgs.systemd}/bin/systemctl --user --no-block start strata.service";};
        llama-fim = {serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";}; # not running before the game
        hermes-gateway = fake {};
        hermes-bot-screen = fake {};
      };
      # Same command line as a game started by Steam
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "fake-steam-game" ''
          mkdir -p /tmp/ubuntu12_32
          printf '#!%s\nsleep "''${@: -1}"\n' ${pkgs.runtimeShell} > /tmp/ubuntu12_32/reaper
          chmod +x /tmp/ubuntu12_32/reaper
          exec /tmp/ubuntu12_32/reaper SteamLaunch AppId=105600 -- "$1"
        '')
      ];
    };
  };

  testScript = ''
    def user(cmd):
        return f"su - alice -c 'XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus {cmd}'"

    def state(unit):
        return machine.execute(user(f"systemctl --user is-active {unit}"))[1].strip()

    def expect(**want):
        for name, value in want.items():
            unit = name.replace("_", "-")
            assert state(unit) == value, f"{unit}: {state(unit)}, wanted {value}"

    def on():
        machine.wait_until_succeeds("test -e /run/user/1000/game-mode/active", timeout=30)
        machine.wait_until_succeeds(user("systemctl --user is-active game-mode"), timeout=30)
        expect(strata="inactive", daedalus_imgproxy="inactive", llama_fim="inactive", hermes_gateway="active")

    def off():
        machine.wait_until_fails("test -e /run/user/1000/game-mode/active", timeout=60)
        machine.wait_until_succeeds(user("systemctl --user is-active strata daedalus-imgproxy"), timeout=30)
        expect(llama_fim="inactive", hermes_gateway="active")

    machine.wait_for_unit("multi-user.target")
    machine.wait_until_succeeds(user("systemctl --user is-active strata daedalus-imgproxy game-mode-watch"), timeout=60)

    with subtest("a Steam game switches it on and off by itself"):
        machine.succeed(user("systemd-run --user --unit=game fake-steam-game 25"))
        on()
        weight = machine.succeed(user("systemctl --user show hermes-gateway -p CPUWeight --value")).strip()
        assert weight == "20", weight

    with subtest("nothing can start the AI servers during a game"):
        machine.execute(user("systemctl --user start strata"))
        machine.sleep(2)
        expect(strata="inactive")

    with subtest("everything that ran before comes back, and only that"):
        off()
        weight = machine.succeed(user("systemctl --user show hermes-gateway -p CPUWeight --value")).strip()
        assert weight == "100", weight

    with subtest("by hand"):
        machine.succeed(user("game-mode on"))
        on()
        print(machine.succeed(user("game-mode status")))
        machine.succeed(user("game-mode off"))
        off()

    with subtest("GameMode crashes in the middle of a game"):
        machine.succeed(user("game-mode on"))
        on()
        machine.succeed("systemctl --user --machine=alice@ kill -s KILL gamemoded; pkill -KILL -f \'[g]amemoded -r\' || true")
        machine.succeed(user("systemctl --user stop game-mode-manual"))
        off()
  '';
}
