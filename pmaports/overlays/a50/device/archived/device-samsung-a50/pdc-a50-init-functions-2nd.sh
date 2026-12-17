#!/bin/sh
# Keep the installed initramfs package's filesystem helpers; override discovery
# of the A50 nested partition to grow, without forking the upstream package.
. /init_functions_2nd.upstream.sh
. /pdc-a50/grow-root.sh
