#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# cmu_ssh_remote.sh
#
# Runs on the CMU150 over the serial console (or any root shell).
#   - stops the stock firewall
#   - installs /tmp/cmu_ssh_key.pub into /config-mfg/authorized_keys
#     (persisted in the config partition and activated immediately)
#
# Usage: sh cmu_ssh_remote.sh [do_firewall=1] [do_key=1]

PATH=/sbin:/usr/sbin:/bin:/usr/bin
DO_FW=${1:-1}
DO_KEY=${2:-1}
umask 077

echo "[CMU_SSH] begin"

SCRIPT_DIR=""
for d in /*/scripts; do
    if [ -d "$d" ] && [ -x "$d/config-update.sh" ]; then
        SCRIPT_DIR="$d"
        break
    fi
done

if [ "$DO_FW" = "1" ]; then
    FW_SCRIPT=""
    if [ -n "$SCRIPT_DIR" ]; then
        for f in "$SCRIPT_DIR"/*-fw.sh; do
            if [ -x "$f" ]; then
                FW_SCRIPT="$f"
                break
            fi
        done
    fi
    if [ -n "$FW_SCRIPT" ]; then
        "$FW_SCRIPT" stop >/tmp/cmu_fw_stop.log 2>&1
        FW_RC=$?
    else
        FW_RC=127
    fi
    echo "FW_RC=$FW_RC"
    iptables -L -n 2>/dev/null | awk '
        /^Chain INPUT/ || /^Chain FORWARD/ || /^Chain OUTPUT/ { print "FW_CHAIN " $0 }
    '
fi

if [ "$DO_KEY" = "1" ]; then
    if [ ! -f /tmp/cmu_ssh_key.pub ]; then
        echo "KEY_STATUS=no_key_file"
    else
        PUBKEY=$(tr -d '\r\n' < /tmp/cmu_ssh_key.pub)
        if [ -z "$PUBKEY" ]; then
            echo "KEY_STATUS=empty_key_file"
        elif grep -Fqx "$PUBKEY" /config-mfg/authorized_keys 2>/dev/null; then
            echo "KEY_STATUS=already_present"
        else
            KEY_TMP="/tmp/authorized_keys.$$"
            KEY_READY=0

            if [ -e /config-mfg/authorized_keys ]; then
                if cp /config-mfg/authorized_keys "$KEY_TMP" 2>/tmp/cmu_key_read.log; then
                    KEY_READY=1
                else
                    echo "KEY_STATUS=read_failed"
                    tail -n 20 /tmp/cmu_key_read.log 2>/dev/null
                fi
            else
                if : > "$KEY_TMP"; then
                    KEY_READY=1
                else
                    echo "KEY_STATUS=temp_failed"
                fi
            fi

            if [ "$KEY_READY" = "1" ]; then
                if printf '\n%s\n' "$PUBKEY" >> "$KEY_TMP" && \
                   grep -Fqx "$PUBKEY" "$KEY_TMP"; then
                    # Persist into the config partition for subsequent boots.
                    if [ -z "$SCRIPT_DIR" ]; then
                        echo "KEY_PERSIST=helper_missing"
                    else
                        "$SCRIPT_DIR/config-update.sh" --clean >/tmp/cmu_config_clean.log 2>&1 || true
                        if "$SCRIPT_DIR/config-update.sh" --start >/tmp/cmu_config_start.log 2>&1; then
                            if mkdir -p /tmp/configtmp && \
                               cp "$KEY_TMP" /tmp/configtmp/authorized_keys && \
                               chmod 644 /tmp/configtmp/authorized_keys && \
                               [ "$(cat "$KEY_TMP")" = "$(cat /tmp/configtmp/authorized_keys)" ]; then
                                if "$SCRIPT_DIR/config-update.sh" --commit >/tmp/cmu_config_commit.log 2>&1; then
                                    echo "KEY_PERSIST=committed"
                                else
                                    echo "KEY_PERSIST=commit_failed"
                                    tail -n 20 /tmp/cmu_config_commit.log 2>/dev/null
                                fi
                            else
                                echo "KEY_PERSIST=stage_failed"
                            fi
                        else
                            echo "KEY_PERSIST=start_failed"
                            tail -n 20 /tmp/cmu_config_start.log 2>/dev/null
                        fi
                    fi

                    # Make the key usable without a reboot.
                    if mount -o bind "$KEY_TMP" /config-mfg/authorized_keys 2>/tmp/cmu_key_mount.log; then
                        echo "KEY_ACTIVE=bind_mount"
                    elif umount /config-mfg 2>/dev/null && mount -t squashfs -o ro /dev/mtdblock5 /config-mfg 2>/dev/null && grep -Fqx "$PUBKEY" /config-mfg/authorized_keys; then
                        echo "KEY_ACTIVE=remount"
                    else
                        echo "KEY_ACTIVE=failed"
                        cat /tmp/cmu_key_mount.log 2>/dev/null
                    fi
                else
                    echo "KEY_STATUS=stage_failed"
                fi
            fi
        fi
    fi
fi

for IFACE in wlan0 usb0 eth0; do
    IP=$(ifconfig "$IFACE" 2>/dev/null | awk '/inet addr:/{sub("addr:", "", $2); print $2; exit}')
    if [ -n "$IP" ]; then
        echo "CMU_IFACE=$IFACE CMU_IP=$IP"
    fi
done

echo "[CMU_SSH] end"
