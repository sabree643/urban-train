import os
import sys
import json
import time
import requests

email = os.environ.get('GENY_EMAIL')
password = os.environ.get('GENY_PASSWORD')

print("=" * 60)
print("Genymotion Device Starter")
print("=" * 60)

if not email or not password:
    print("ERROR: GENY_EMAIL or GENY_PASSWORD not set")
    sys.exit(1)

print(f"Email: {email}")

# Genymotion 正确的 API 端点
BASE_URL = "https://cloud.geny.io"

# 第一步：登录获取 token
login_data = {
    "email": email,
    "password": password
}

print("\n[Step 1] Logging in...")
try:
    resp = requests.post(
        f"{BASE_URL}/api/v1/users/login",
        json=login_data,
        headers={"Content-Type": "application/json"},
        timeout=30
    )
    print(f"Status: {resp.status_code}")
    print(f"Headers: {dict(resp.headers)}")
    print(f"Response (first 500 chars): {resp.text[:500]}")
    
    if resp.status_code != 200:
        print(f"Login failed with status {resp.status_code}")
        # 尝试检查是否是 HTML 响应
        if '<html' in resp.text.lower() or '<!doctype' in resp.text.lower():
            print("ERROR: Got HTML response instead of JSON")
            print("This means the API endpoint is wrong or requires different auth")
        sys.exit(1)
    
    try:
        data = resp.json()
        print(f"JSON response: {json.dumps(data, indent=2)[:500]}")
    except json.JSONDecodeError as e:
        print(f"JSON decode error: {e}")
        print("Response is not valid JSON")
        sys.exit(1)
    
    # 尝试不同的 token 字段名
    token = data.get('token') or data.get('access_token') or data.get('auth_token') or data.get('id_token')
    
    if not token:
        print("No token found in response")
        print(f"Available keys: {list(data.keys())}")
        sys.exit(1)
    
    print(f"Token obtained: {token[:30]}...")
    
except requests.exceptions.RequestException as e:
    print(f"Request error: {e}")
    sys.exit(1)

# 第二步：获取设备列表
print("\n[Step 2] Getting devices...")
headers = {
    "Authorization": f"Bearer {token}",
    "Content-Type": "application/json"
}

try:
    resp = requests.get(
        f"{BASE_URL}/api/v1/devices",
        headers=headers,
        timeout=30
    )
    print(f"Status: {resp.status_code}")
    print(f"Response (first 500 chars): {resp.text[:500]}")
    
    if resp.status_code != 200:
        print(f"Failed to get devices: {resp.status_code}")
        sys.exit(1)
    
    devices = resp.json()
    print(f"Devices: {json.dumps(devices, indent=2)[:1000]}")
    
except Exception as e:
    print(f"Error getting devices: {e}")
    sys.exit(1)

# 第三步：尝试启动设备
print("\n[Step 3] Starting device...")

# 尝试不同的启动方式
start_endpoints = [
    "/api/v1/devices/start",
    "/api/v1/device/start",
    "/api/v1/instances",
]

for endpoint in start_endpoints:
    print(f"\nTrying endpoint: {endpoint}")
    try:
        resp = requests.post(
            f"{BASE_URL}{endpoint}",
            headers=headers,
            json={"os_version": "11.0"},
            timeout=30
        )
        print(f"Status: {resp.status_code}")
        print(f"Response: {resp.text[:500]}")
        
        if resp.status_code in [200, 201]:
            result = resp.json()
            print(f"Success! Response: {json.dumps(result, indent=2)[:500]}")
            break
    except Exception as e:
        print(f"Error: {e}")

# 保存连接信息（需要手动从 Genymotion 控制台获取）
print("\n" + "=" * 60)
print("IMPORTANT: Genymotion API 需要手动配置")
print("=" * 60)
print("""
由于 Genymotion Cloud API 的限制，建议：

1. 登录 https://cloud.geny.io
2. 手动启动一个设备
3. 获取设备的 IP 和端口
4. 在 GitHub Secrets 中添加：
   - GENY_DEVICE_IP
   - GENY_DEVICE_PORT
5. 使用 adb connect 连接

或者使用 Genymotion 的 GUI 客户端。
""")

# 创建占位文件
with open('geny_ip.txt', 'w') as f:
    f.write('PLEASE_SET_MANUALLY')
with open('geny_port.txt', 'w') as f:
    f.write('5555')

print("Done!")
