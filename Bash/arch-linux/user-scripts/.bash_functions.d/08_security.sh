#!/usr/bin/env bash
# 08_security.sh
# Generates SSH keys, derives public keys, clears shell history, and reports firewall blocks.

## SSH-KEYGEN ##

# Create a new private and public SSH key pair
new_key() {
    local bits comment name pass type
    clear

    echo "Encryption type: [[ rsa | dsa | ecdsa ]]"
    echo
    read -rp "Your choice: " type
    clear

    echo "[i] Choose the key bit size"
    echo "[i] Values encased in \"()\" are recommended"
    echo

    if [[ "$type" == "rsa" ]]; then
        echo "[i] rsa: [[ 512 | 1024 | (2048) | 4096 ]]"
        echo
    elif [[ "$type" == "dsa" ]]; then
        echo "[i] dsa: [[ (1024) | 2048 ]]"
        echo
    elif [[ "$type" == "ecdsa" ]]; then
        echo "[i] ecdsa: [[ (256) | 384 | 521 ]]"
        echo
    fi

    read -rp "Your choice: " bits
    clear

    echo "[i] Choose a password"
    echo "[i] For no password just press enter"
    echo
    read -rsp "Your choice: " pass
    echo
    clear

    echo "[i] For no comment just press enter"
    read -rp "Your choice: " comment
    clear

    echo "[i] Enter the ssh key name"
    read -rp "Your choice: " name
    clear

    echo "[i] Your choices"
    echo "[i] Type: $type"
    echo "[i] bits: $bits"
    echo "[i] Password: <hidden>"
    echo "[i] comment: $comment"
    echo "[i] Key name: $name"
    echo
    read -rp "Press enter to continue or ^c to exit"
    clear

    ssh-keygen -q -b "$bits" -t "$type" -N "$pass" -C "$comment" -f "$name"

    chmod 600 "$PWD/$name"
    chmod 644 "$PWD/$name.pub"
    clear

    echo "File: $PWD/$name"
    cat "$PWD/$name"

    echo
    echo "File: $PWD/$name.pub"
    cat "$PWD/$name.pub"
    echo
}

# Export the public SSH key stored inside a private SSH key
keytopub() {
    local opub okey
    clear; ls -1AhFv --color --group-directories-first

    echo "Enter the full paths for each file"
    echo
    read -rp "Private key: " okey
    read -rp "Public key: " opub
    echo
    if [[ -f "$okey" ]]; then
        chmod 600 "$okey"
    else
        echo "Warning: FILE missing = $okey"
        read -rp "Press Enter to exit."
        return 1
    fi
    ssh-keygen -b "4096" -y -f "$okey" > "$opub"
    chmod 644 "$opub"
    cp -f "$opub" "$HOME/.ssh/authorized_keys"
    chmod 600 "$HOME/.ssh/authorized_keys"
    unset okey opub
}

# Clear Bash History
clearh() {
    local green='\033[0;32m' reset='\033[0m'
    history -c
    clear; ls -1AhFv
    echo -e "\n${green}Bash History Cleared${reset}"
}

## FIREWALL ##

# Show whether ufw is running and what it has blocked today
fwa() {
    local green='\033[0;32m' yellow='\033[0;33m' red='\033[0;31m' bold='\033[1m' reset='\033[0m'
    local log count fw_ok=1
    clear
    echo -e "${bold}Firewall report for $(date '+%A, %B %-d, %Y')${reset}"
    echo

    if [[ "$(systemctl is-active ufw)" == "active" ]]; then
        echo -e "  Firewall:  ${green}ON${reset}"
    else
        fw_ok=0
        echo -e "  Firewall:  ${red}OFF${reset}   turn it on with: sudo systemctl enable --now ufw"
    fi

    # -q hides journald's warnings about old corrupted journal files.
    log="$(journalctl -k -g 'UFW BLOCK' --since today -o short-iso --no-pager -q 2>/dev/null)"

    if [[ -z "$log" ]]; then
        echo -e "  Blocked:   ${green}nothing today${reset}"
    else
        count=$(wc -l <<< "$log")
        echo -e "  Blocked:   ${yellow}${count} incoming connection attempt(s) today${reset}"
        echo
        echo -e "${bold}  Count  From                                     Proto  Port${reset}"
        awk '{
            src = "-"; proto = "-"; dpt = "-"
            for (i = 1; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "SRC") src = kv[2]
                else if (kv[1] == "PROTO") proto = kv[2]
                else if (kv[1] == "DPT") dpt = kv[2]
            }
            print src, proto, dpt
        }' <<< "$log" | sort | uniq -c | sort -rn | head -10 |
            awk '{ printf "  %5d  %-40s %-6s %s\n", $1, $2, $3, $4 }'
        echo
        echo -e "${bold}  Latest$(printf '%*s' 20 '')From${reset}"
        tail -5 <<< "$log" | awk '{
            src = "-"
            for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "SRC") src = kv[2] }
            t = substr($1, 1, 19); sub("T", " ", t)
            printf "  %-25s %s\n", t, src
        }'
    fi

    echo
    if [[ "$fw_ok" -eq 1 && -z "$log" ]]; then
        echo -e "${green}No issues.${reset}"
    elif [[ "$fw_ok" -eq 1 ]]; then
        echo -e "${green}No issues.${reset} The firewall stopped every attempt listed above."
    else
        echo -e "${red}Issue: the firewall is not running.${reset}"
        return 1
    fi
}
