#!/usr/bin/env bash





# Set MCRCON_HOST, MCRCON_PORT and MCRCON_PASS for stop or restart.
SCRIPT="${MINECRAFT_START_SCRIPT:-start.sh}"

clear
echo -e "Minecraft Server Launcher\\n"
echo '[1] Start Server'
echo '[2] Stop Server'
echo '[3] Restart Server'
echo -e "[4] Exit\\n"
read -rp 'Enter a number: ' i
clear

if [[ $i == [23] ]]; then
    if [[ -z ${MCRCON_HOST:-} || -z ${MCRCON_PASS:-} ]]; then
        printf '%s\n' 'Set MCRCON_HOST and MCRCON_PASS before stopping or restarting the server.' >&2
        exit 1
    fi
fi

if [[ $i -eq 1 ]]; then
    echo -e "[i] Executing command: screen -d -m -S mc ./$SCRIPT\\n    - Please wait for the server to completely load before reconnecting.\\n"
    screen -d -m -S mc "./$SCRIPT"
    echo
elif [[ $i -eq 2 ]]; then
    mcrcon -w 2 "say The server is stopping in 30 seconds!"
    mcrcon -w 2 "say Please save all work!"
    echo -e "[i] Server stopping in 30 seconds...\\n    - Warning users to save their work within 30 seconds..." && \
    echo -e "[i] Warning users to save their work within 30 seconds..."
    sleep 15
    echo -e "[i] Server stopping in 15 seconds...\\n    - Warning users to save their work within 15 seconds..."
    mcrcon -w 2 "say The server is stopping in 15 seconds!"
    mcrcon -w 2 "say Please save all work NOW!"
    sleep 10
    echo -e "[i] Server stopping in  5 seconds...\\n    - Warning users to save their work within  5 seconds..."
    mcrcon -w 2 "say The server is stopping in 5 seconds!"
    mcrcon -w 2 "say Please save all work NOW!"
    sleep 5
    echo -e "[i] Server stopping..."
    mcrcon -w 2 "say Server stopping!" save-all stop && \
    sudo killall -9 java && \
    echo -e "[i] The server has stopped.\\n"
elif [[ $i -eq 3 ]]; then
    echo -e "[i] Server restarting in 30 seconds...\\n    - Warning users to save their work within 30 seconds..."
    mcrcon -w 2 "say The server is restarting in 30 seconds!"
    mcrcon -w 2 "say Please save all work!"
    sleep 15
    echo -e "[i] Server restarting in 15 seconds...\\n    - Warning users to save their work within 15 seconds..."
    mcrcon -w 2 "say The server is restarting in 15 seconds!"
    mcrcon -w 2 "say Please save all work NOW!"
    sleep 10
    echo -e "[i] Server restarting in  5 seconds...\\n    - Warning users to save their work within  5 seconds..."
    mcrcon -w 2 "say The server is restarting in 5 seconds!"
    mcrcon -w 2 "say Please save all work NOW!"
    sleep 5
    echo -e "[i] Server restarting...\\n"
    mcrcon -w 2 "say Server restarting!" save-all stop && \
    sudo killall -9 java && \
    echo -e "[i] Executing command: screen -d -m -S mc ./$SCRIPT\\n    - Please wait for the server to completely load before reconnecting.\\n"
    screen -d -m -S mc "./$SCRIPT"
    echo
elif [[ $i -eq 4 ]]; then
    clear; ls -1AXhF --group-directories-first --color
fi
