# A50 runtime sources

`install-defaults.py` is installed as `/usr/libexec/pdc-a50-defaults-install` by
the device package. It applies the packaged defaults from
`/usr/share/pdc-a50-defaults`, merges the rc.conf fragment, and registers OpenRC
services. It never signals init or starts daemons.

`scripts/stage_a50_defaults.py` stages this source and the rootfs defaults into
the VM's device aport. It preserves existing dashboard/reboot hooks, adds
install and upgrade calls, updates local source checksums, and bumps pkgrel
when staging changes. Backups are outside pmaports in `recipe-backups/`.

Keep dashboard, framebuffer refresh, USB egress and recovery reboot sources in
their existing device port source lists. Do not maintain a second edited copy
here. No precompiled executable is needed for these Python sources.

