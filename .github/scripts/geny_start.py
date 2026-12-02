import os
import sys
import time
import requests

email = os.environ.get('GENY_EMAIL')
password = os.environ.get('GENY_PASSWORD')

print("=" * 50)
print("Genymotion Device Starter")
print("=" * 50)

if not email or not password:
    print("ERROR: GENY_EMAIL or GENY_PASSWORD not set")
    sys.exit(1)

print(f"Email: {email}")

# Try multiple API endpoints
endpoints = [
    "https://cloud.geny.io/api/v1/users/login",
    "https://cloud.geny.io/api/v2/users/login",
]

token = None

for login_url in endpoints:
    print(f"\nTrying: {login_url}")
    try:
        resp = requests.post(login_url, json={"email": email, "password": password}, timeout=30)
        print(f"Status: {resp.status_code}")
        print(f"Response: {resp.text[:500]}")
        
        if resp.status_code == 200:
            try:
                data = resp.json()
                token = data.get('token') or data.get('access_token') or data.get('auth_token')
                if token:
                    print(f"Got token: {token[:30]}...")
                    break
            except Exception as e:
                print(f"JSON parse error: {e}")
                # Try to extract token from text
                if 'token' in resp.text:
                    print("Token might be in response text")
        else:
            print(f"Login failed with status {resp.status_code}")
    except Exception as e:
        print(f"Error: {e}")

if not token:
    print("\n" + "=" * 50)
    print("ERROR: Could not get token from Genymotion")
    print("=" * 50)
    print("\nPossible reasons:")
    print("1. Wrong email/password")
    print("2. Genymotion account not activated")
    print("3. API endpoint changed")
    print("4. Network issues")
    print("\nPlease check your credentials and try again.")
    sys.exit(1)

headers = {"Authorization": f"Bearer {token}"}

# Try to get devices
print("\n" + "=" * 50)
print("Getting devices...")
print("=" * 50)

device_urls = [
    "https://cloud.geny.io/api/v1/devices",
    "https://cloud.geny.io/api/v2/devices",
]

devices = None
for url in device_urls:
    print(f"\nTrying: {url}")
    try:
        resp = requests.get(url, headers=headers, timeout=30)
        print(f"Status: {resp.status_code}")
        print(f"Response: {resp.text[:500]}")
        
        if resp.status_code == 200:
            try:
                devices = resp.json()
                break
            except Exception as e:
                print(f"JSON parse error: {e}")
    except Exception as e:
        print(f"Error: {e}")

if not devices:
    print("Could not get devices list")
    sys.exit(1)

print(f"\nDevices response: {devices}")

# Save placeholder files (we'll use adb connect manually)
with open('geny_ip.txt', 'w') as f:
    f.write('127.0.0.1')
with open('geny_port.txt', 'w') as f:
    f.write('5555')

print("\n" + "=" * 50)
print("Genymotion setup complete")
print("=" * 50)
print("NOTE: You may need to manually connect via adb connect")
