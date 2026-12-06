#!/usr/bin/env python3

import subprocess
import time
import sys
import argparse
import getpass
import os

DEFAULT_PORT = '22'

def parse_arguments():
    parser = argparse.ArgumentParser(
        description='This script reboots a router via SSH and monitors its status by checking when it comes back online after the reboot.')
    parser.add_argument('-i', '--ip', default=os.getenv('ROUTER_SSH_HOST'), required=not os.getenv('ROUTER_SSH_HOST'), help='Router address, or set ROUTER_SSH_HOST.')
    parser.add_argument('-u', '--username', default=os.getenv('ROUTER_SSH_USER', 'admin'), help='SSH user, or set ROUTER_SSH_USER.')
    parser.add_argument('-p', '--password', default=os.getenv('ROUTER_SSH_PASSWORD'), help='SSH password. Defaults to ROUTER_SSH_PASSWORD or a hidden prompt.')
    parser.add_argument('-P', '--port', default=DEFAULT_PORT, help='SSH port number.')
    return parser.parse_args()

def clear_screen():
    subprocess.call('clear' if sys.platform == 'linux' else 'cls', shell=True)

def ping_router(ip):
    """Attempt to ping the router once with a timeout to return True if successful."""
    try:
        # Adjust the timeout value to ensure rapid ping checks
        subprocess.run(['ping', '-c', '1', '-W', '1', ip], check=True, stdout=subprocess.DEVNULL)
        return True
    except subprocess.CalledProcessError:
        return False

def reboot_router(ip, username, password, port):
    try:
        subprocess.run(
            ['sshpass', '-e', 'ssh', '-p', port, '--', f'{username}@{ip}', 'reboot'],
            check=True,
            env={**os.environ, 'SSHPASS': password},
        )
        return True
    except subprocess.CalledProcessError:
        return False

def countdown_and_monitor(ip, start_time=350, monitor_start=250):
    for i in range(start_time, -1, -1):
        clear_screen()
        print(f"Router will restart in {i} seconds")
        time.sleep(1)
        if i <= monitor_start and ping_router(ip):
            clear_screen()
            print("The router is back online.")
            return
    clear_screen()
    print("Router should be back online now.")

if __name__ == "__main__":
    args = parse_arguments()
    password = args.password or getpass.getpass("Router SSH password: ")
    if reboot_router(args.ip, args.username, password, args.port):
        print("Reboot command sent successfully. Monitoring for restart...")
        countdown_and_monitor(args.ip)
    else:
        print("Failed to send reboot command. Check your SSH settings and credentials.")
