#!/bin/sh
set -eu
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

date -u
uname -r
uptime
redis-server --version
[ "$(redis-cli ping)" = PONG ]
echo "Redis: PONG"
mariadb --protocol=socket -u root -NBe "SELECT CONCAT('MariaDB query OK: ', VERSION());"
rc-service redis status
rc-service mariadb status
ls -l /etc/runlevels/default/redis /etc/runlevels/default/mariadb
df -h /
echo SERVER_VERIFICATION_PASSED
