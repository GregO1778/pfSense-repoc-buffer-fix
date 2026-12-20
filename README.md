# Repoc buffer patch tools

These tools prepare and install a local compatibility patch for the repository client included in pfSense CE. The patch raises inventory stdout from 256 KiB to 1 MiB and the initial POST form allocation from 4 KiB to 64 KiB. Existing binary signatures and instruction patterns determine whether the patch applies. Build `20261119.174039` is the known working reference.

## Build and install the patch

Extract the dynamic and static binaries from the trusted package for the firewall's exact installed repoc version. Keep both original binaries together in an input directory. On the firewall, obtain the package version with `/usr/local/sbin/pkg-static query '%v' pfSense-repoc`.

```powershell
python -m pip install pyelftools
python .\repoc-buffer-patch.py --build-id $version $buildDirectory
.\Install-RepocPatch.ps1 -FirewallHost $firewallHost -SshUser admin -BuildDirectory $buildDirectory
```

Set `$version`, `$buildDirectory`, and `$firewallHost` to your package version, extracted binary directory, and firewall hostname or IP. The patcher writes two patched binaries and a SHA-256 manifest. The installer verifies the installed and uploaded pair, checks the package version, and runs both staged executables with `-p` before replacing the installed pair.

Restore the verified originals for the same package version:

```powershell
.\Install-RepocPatch.ps1 -FirewallHost $firewallHost -SshUser admin -Rollback -BuildId $version
```

Backups are stored on the firewall at `/root/repoc-backup-<version>`. After installation, run `/usr/local/sbin/pfSense-upgrade -c` on the firewall to check the normal update path.

## GitHub Actions

**Check and package installer** validates the Python, PowerShell, and shell syntax and produces a checksummed artifact containing the installer tools. Obtain and patch your own package locally. The Git allowlist excludes input packages, executable binaries, captures, recovery keys, backups, and deployment settings.

**Build repoc buffer fix** runs on demand in GitHub Actions. Supply an HTTPS URL for a trusted repoc package, its independently verified SHA-256, and its exact package version. It verifies the package, extracts both repoc executables, and builds the dynamic and static variants. The downloadable report contains the build manifest and input and output hashes. Use the local instructions above to obtain the binaries and compare their hashes with the report.

GitHub runs these build checks on Linux. Test both patched binaries on a matching pfSense installation before deployment.
