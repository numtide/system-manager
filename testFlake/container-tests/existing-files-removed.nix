# Test that activating a generation which no longer declares a replaced
# /etc file restores the original from its backup, as deactivation does.
# Rolling back to an older generation runs that generation's activation,
# so this also covers rollback.
{
  forEachDistro,
  system-manager,
  system,
  ...
}:

let
  withoutReplaced = system-manager.lib.makeSystemConfig {
    modules = [
      {
        nixpkgs.hostPlatform = system;
        system-manager.allowAnyDistro = true;
        environment.etc."kept-test".text = "kept\n";
      }
    ];
  };
in

forEachDistro "existing-files-removed" {
  modules = [
    {
      environment.etc = {
        "kept-test".text = "kept\n";
        "force-copy-test" = {
          text = "managed copy content\n";
          mode = "0644";
          replaceExisting = true;
        };
        "force-symlink-test" = {
          text = "managed symlink content\n";
          replaceExisting = true;
        };
      };
    }
  ];
  extraPathsToRegister = [ withoutReplaced ];
  testScriptFunction =
    { toplevel, ... }:
    ''
      start_all()
      machine.wait_for_unit("multi-user.target")

      machine.succeed("echo -n 'original copy content' > /etc/force-copy-test")
      machine.succeed("echo -n 'original symlink content' > /etc/force-symlink-test")

      with subtest("activation backs up the replaced files"):
          machine.activate()
          machine.succeed("test -e /etc/force-copy-test.system-manager-backup")
          machine.succeed("test -e /etc/force-symlink-test.system-manager-backup")

      with subtest("activating a generation without them restores the originals"):
          machine.activate("${withoutReplaced}")
          restored_copy = machine.succeed("cat /etc/force-copy-test")
          assert restored_copy == "original copy content", f"Expected restored original, got: {restored_copy}"
          restored_symlink = machine.succeed("cat /etc/force-symlink-test")
          assert restored_symlink == "original symlink content", f"Expected restored original, got: {restored_symlink}"
          machine.fail("test -L /etc/force-symlink-test")
          machine.fail("test -e /etc/force-copy-test.system-manager-backup")
          machine.fail("test -e /etc/force-symlink-test.system-manager-backup")
          kept = machine.succeed("cat /etc/kept-test").strip()
          assert kept == "kept", f"Expected kept file, got: {kept}"

      with subtest("activating the first generation again backs them up again"):
          machine.activate()
          managed_copy = machine.succeed("cat /etc/force-copy-test").strip()
          assert managed_copy == "managed copy content", f"Expected managed copy, got: {managed_copy}"
          backup_copy = machine.succeed("cat /etc/force-copy-test.system-manager-backup")
          assert backup_copy == "original copy content", f"Expected original backup, got: {backup_copy}"
    '';
}
