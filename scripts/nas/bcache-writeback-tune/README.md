# NAS bcache writeback tuning

**Run on:** ZL-NAS (`zl-nas`), from the Mac. The NAS is not in ansible, so nothing deploys these files for you.

**What:** a systemd timer that sets the writeback values of the bcache device under `/zettos/pool/1`, 2 minutes after boot and every 5 minutes. If a value differs, the script writes it and tries to log the write with the tag `bcache-writeback-tune`. A failed log call does not fail the run. The same script checks the values.

| Setting | ZettOS default | Set to |
|---|---|---|
| `writeback_percent` (dirty-data target) | 10: 93.1 GB on the 1 TB cache | 1: 9.3 GB |
| `writeback_rate_minimum` (lowest requested flush rate) | 8 sectors/s = 4 KiB/s | 8192 sectors/s = 4 MiB/s |

**Why:** if dirty data is below the target, bcache flushes at the minimum rate. On 2026-12-02 it flushed at the 4 KiB/s default with 1.1 GB unwritten, and a cache removal waited for it. If that rate had held, the flush would have taken about 3 days. The target is not a cap: if writes arrive faster than the flush, more data waits on the SSDs. sysfs values reset at boot, and ZettOS does not set these.

**Install or reinstall.** This needs your sudo password on the NAS, so use a real terminal, not the Claude Code `!` prefix:

```bash
ssh zl-nas 'mkdir -p ~/bcache-tune'
scp scripts/nas/bcache-writeback-tune/* zl-nas:bcache-tune/
ssh -t zl-nas 'cd ~/bcache-tune && sudo bash install.sh'
```

The first version of `install.sh` ran on 2026-12-02. This version has not run as root yet.

`install.sh` puts the script in `/etc/homelab/` and the units in `/etc/systemd/system/`. Then it enables the timer, runs the service once and runs the check below. `/etc` survived the ZettOS 1.14.0–1.14.2 updates. A reinstall of ZettOS removes these three files.

**Check** after each ZettOS update:

```bash
ssh zl-nas '/etc/homelab/bcache-writeback-tune.sh check'; echo "exit $?"
```

| Exit | Means |
|---|---|
| 0 | the timer is active and enabled for boot, the service's `Result` is `success`, the cache state is `clean` or `dirty`, and both values hold |
| 1 with `cache=inconsistent` | bcache reports a cache fault. Do not reinstall and do not remove the cache: contact Zettlab first, as they asked on 2026-12-02 |
| 1 with `cache=no cache` | the pool runs without a cache. Expected after you remove the cache in the ZettOS UI; the pool stays on the bcache device |
| 1 with `is not on bcache` | `/zettos/pool/1` is absent, not mounted, or mounted from a device other than bcache. Check in the ZettOS UI that Pool 1 is mounted |
| 1 with another `cache=` state | an unfamiliar bcache state. Investigate before you reinstall |
| 1 with a `result=` other than `success` | the last run failed. Read `journalctl -u bcache-writeback-tune.service` before you reinstall |
| 1, any other line | the timer, its boot setting or a value is wrong: reinstall |
| 2 | a probe failed: `mountpoint`, `findmnt`, `systemctl` or a sysfs read. The error names it. Investigate before you reinstall |
| 127 | the script is missing: reinstall |
| 255 | ssh could not connect or log in. It says nothing about the timer |

**If you set `writeback_percent` by hand**, for example to 0 to flush the cache fast, stop the timer first: `sudo systemctl stop bcache-writeback-tune.timer bcache-writeback-tune.service`. Otherwise its next run sets the value back within 5 minutes. Afterwards, run `sudo systemctl enable --now bcache-writeback-tune.timer`. Neither command has run yet. On 2026-12-02, before the timer existed, `writeback_percent` 0 flushed 1.1 GB in 45 s.
