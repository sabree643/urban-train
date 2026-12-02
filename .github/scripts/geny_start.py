import os
import time
import requests
import json

email = os.environ.get('GENY_EMAIL')
password = os.environ.get('GENY_PASSWORD')

print("Starting Genymotion device...")

# Login
login_url = "https://cloud.geny.io/api/v1/users/login"
resp = requests.post(login_url, json={"email": email, "password": password})
print(f"Login: {resp.status_code}")

if resp.status_code != 200:
    print(f"Login failed: {resp.text}")
    exit(1)

token = resp.json().get('token')
print(f"Token: {token[:20]}...")

headers = {"Authorization": f"Bearer {token}"}

# Get available devices
devices_url = "https://cloud.geny.io/api/v1/devices"
resp = requests.get(devices_url, headers=headers)
print(f"Devices: {resp.status_code}")
print(resp.text)

# Start a device
start_url = "https://cloud.geny.io/api/v1/devices/start"
resp = requests.post(start_url, headers=headers, json={
    "template": "android-11",
    "name": "github-actions-unpack"
})
print(f"Start: {resp.status_code}")
print(resp.text)

# Save connection info
data = resp.json()
ip = data.get('ip', '')
port = data.get('port', 5555)

with open('geny_ip.txt', 'w') as f:
    f.write(ip)
with open('geny_port.txt', 'w') as f:
    f.write(str(port))

print(f"Device IP: {ip}")
print(f"Device Port: {port}")