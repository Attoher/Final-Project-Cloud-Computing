import contextlib
import io
import os
import urllib.request
import urllib.parse
import json
import getpass
import argparse
import time
import re
import sys


def api_url():
    return os.environ.get("VDC_API", "http://127.0.0.1:36100").rstrip("/")


def containers_url():
    return os.environ.get("VDC_CONTAINERS", "http://127.0.0.1:8091").rstrip("/")

def login():
    username = os.environ.get("VDC_USER")
    password = os.environ.get("VDC_PASS")
    if not username:
        username = input("Username: ")
    if not password:
        password = getpass.getpass("Password: ")

    data = urllib.parse.urlencode({
        "username": username,
        "password": password
    }).encode()

    url = api_url() + "/auth/token"

    response = urllib.request.urlopen(url, data=data, timeout=10)
    result = json.loads(response.read().decode())

    return result["access_token"]

def list_containers(token):
    url = containers_url() + "/addon/containers"

    request = urllib.request.Request(url)
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())

    return result

def create_container(token, payload):
    url = containers_url() + "/addon/containers"

    data = json.dumps(payload).encode()

    request = urllib.request.Request(url, data=data)
    request.add_header("Authorization", "Bearer " + token)
    request.add_header("Content-Type", "application/json")

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())

    return result

def deploy_container(token, app, image_arg, package_arg, env_arg):
    url = "http://127.0.0.1:8091/addon/containers"

    if app is None:
        name = input("Nama container: ")
    else:
        name = app

    print("Nama container:", name)

    if image_arg is None:
        print("\nPilihan Docker image:")
        print("1. Nginx")
        print("2. Apache")

        choice = input("Pilih image (1/2): ")

        if choice == "1":
            image = "nginx:alpine"
        elif choice == "2":
            image = "httpd:alpine"
        else:
            print("Pilihan tidak valid")
            return None
    else:
        image = image_arg

    print("Docker image:", image)
    
    resources = get_resources(token)
    print("\nResource yang tersedia:")
    
    print(json.dumps(resources, indent=4))

    if package_arg is None:
        print("1. Small  - 0.5 CPU / 256 MB")
        print("2. Medium - 1.0 CPU / 512 MB")
        print("3. Large  - 1.5 CPU / 768 MB")

        package = input("Pilih paket (1/2/3): ")
    else:
        package = package_arg

    if package in ["1", "small"]:
        cpus = 0.5
        mem_mb = 256
    elif package in ["2", "medium"]:
        cpus = 1.0
        mem_mb = 512
    elif package in ["3", "large"]:
        cpus = 1.5
        mem_mb = 768
    else:
        print("Paket tidak valid")
        return None

    host_available = False

    for host in resources:
        if host["status"] == "ready" and host["free_mb"] >= mem_mb:
            host_available = True
            break

    if not host_available:
        config = get_config(token)

        if len(resources) >= config["max_hosts"]:
            print("Kapasitas dan jumlah host maksimal tercapai.")
            return None

        print("RAM host tidak mencukupi.")
        print("CaaS mungkin perlu membuat host baru.")

        confirm = input("Lanjutkan deployment? (y/n): ")

        if confirm.lower() != "y":
            print("Deployment dibatalkan.")
            return None

    env = {}

    if env_arg is None:
        choice = input("Tambahkan environment variable? (y/n): ")

        if choice.lower() == "y":
            while True:
                key = input("Nama variable: ")
                value = input("Value: ")

                env[key] = value

                lanjut = input("Tambah variable lagi? (y/n): ")

                if lanjut.lower() != "y":
                    break
    else:
        for item in env_arg:
            if "=" not in item:
                print("Format env harus KEY=VALUE")
                return None

            key, value = item.split("=", 1)

            if not key:
                print("Nama variable tidak boleh kosong")
                return None

            env[key] = value

    payload = {
        "name": name,
        "image": image,
        "cpus": cpus,
        "mem_mb": mem_mb,
        "ports": [80],
        "expose": "internal",
        "env": env
    }

    return create_container(token, payload)

def remove_container(token, name):
    url = containers_url() + "/addon/containers/" + name

    request = urllib.request.Request(url, method="DELETE")
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    return json.loads(response.read().decode())

def delete_container(token, name=None, confirm=True):
    name = name or input("Nama container: ")

    if not re.fullmatch(r"[a-z][a-z0-9-]{0,30}", name):
        print("Nama container tidak valid.")
        return None

    if name in ["hosts", "stacks", "jobs", "config"]:
        print("Nama tersebut tidak diperbolehkan.")
        return None

    confirm_answer = "y" if not confirm else input(f"Yakin menghapus {name}? (y/n): ")

    if confirm_answer.lower() != "y":
        print("Penghapusan dibatalkan")
        return None
    else: 
        url = containers_url() + "/addon/containers/" + name

    request = urllib.request.Request(url, method="DELETE")
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())
    return result

def check_job(token, status_url):
    url = containers_url() + status_url

    request = urllib.request.Request(url)
    request.add_header("Authorization", "Bearer " + token)
    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())
    return result

def monitor_job(token, status_url):
    for i in range(60):
        job = check_job(token, status_url)

        print("Status:", job["state"])

        if job["state"] == "finished" or job["error"]:
            return job

        time.sleep(2)

    print("Batas pengecekan tercapai")
    return None

def get_resources(token):
    url = containers_url() + "/addon/containers/hosts"

    request = urllib.request.Request(url)
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())

    return result

def get_history(token):
    url = containers_url() + "/addon/containers/jobs"

    request = urllib.request.Request(url)
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())

    return result

def get_config(token):
    url = containers_url() + "/addon/containers/config"

    request = urllib.request.Request(url)
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())

    return result

def get_logs(token, name=None):
    name = name or input("Nama container: ")

    url = "http://127.0.0.1:8091/addon/containers/" + name + "/logs"

    request = urllib.request.Request(url)
    request.add_header("Authorization", "Bearer " + token)

    response = urllib.request.urlopen(request, timeout=10)
    result = json.loads(response.read().decode())

    return result

def scale_app(token, app, replicas, confirm=True):
    if app is None:
        print("Nama aplikasi wajib diisi.")
        return False

    if replicas is None or replicas < 1:
        print("Jumlah replica minimal 1.")
        return False

    print("Nama aplikasi:", app)
    print("Target replica:", replicas)

    containers = list_containers(token)

    app_containers = []

    for container in containers:
        name = container["name"]

        if name == app or re.fullmatch(
            re.escape(app) + r"-r[0-9]+", name
        ):
            app_containers.append(container)

    if not app_containers:
        print("Aplikasi tidak ditemukan.")
        return False

    current = len(app_containers)
    difference = replicas - current

    print("Jumlah container:", current)

    if difference > 0:
        print("Perlu menambah", difference, "replica")

        original = app_containers[0]

        print("\nKonfigurasi replica:")
        print("Image:", original["image"])
        print("CPU:", original["cpus"])
        print("RAM:", original["mem_mb"])
        print("Jumlah env:", len(original["env"]))
        print("Expose:", original["expose"])

        for i in range(current + 1, replicas + 1):
            payload = {
                "name": f"{app}-r{i}",
                "image": original["image"],
                "cpus": original["cpus"],
                "mem_mb": original["mem_mb"],
                "command": original["command"],
                "ports": [
                    {
                        "port": p["port"],
                        "protocol": p["protocol"]
                    }
                    for p in original["ports"]
                ],
                "expose": "internal",
                "env": original["env"]
            }

            print("Membuat replica:", payload["name"])

            result = create_container(token, payload)
            job = monitor_job(token, result["status_url"])

            if job is None:
                print("Deployment belum terkonfirmasi.")
                return False

            if job["error"]:
                print("Deployment gagal:", job["error"])
                return False

            print("Replica berhasil dibuat:", payload["name"])

    elif difference < 0:
        candidates = []

        for container in app_containers:
            if container["name"] != app:
                candidates.append(container)

        candidates.sort(
            key=lambda c: int(c["name"].rsplit("-r", 1)[1]),
            reverse=True
        )

        targets = candidates[:abs(difference)]

        if len(targets) != abs(difference):
            print("Jumlah replica yang dapat dihapus tidak mencukupi.")
            return False

        for container in targets:
            print("Target penghapusan:", container["name"])

        confirm_answer = input("Lanjutkan scaling down? (y/n): ") if confirm else "y"

        if confirm_answer.lower() != "y":
            return False

        for container in targets:
            name = container["name"]

            result = remove_container(token, name)
            job = monitor_job(token, result["status_url"])

            if job is None:
                print("Penghapusan belum terkonfirmasi.")
                return False

            if job["error"]:
                print("Penghapusan gagal:", job["error"])
                return False

            print("Replica berhasil dihapus:", name)
    else:
        print("Jumlah replica sudah sesuai")
    return True

def build_parser():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["list", "deploy", "delete", "info", "history", "logs", "scale"])
    parser.add_argument("app", nargs="?")
    parser.add_argument("image", nargs="?")
    parser.add_argument("--package", choices=["small", "medium", "large"])
    parser.add_argument("--env", action="append")
    parser.add_argument("--replicas", type=int)
    parser.add_argument("--yes", action="store_true", help="skip destructive confirmation")
    parser.add_argument("--json", action="store_true", help="print one JSON result")
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    token = None
    try:
        token = login()
        captured = io.StringIO()
        with contextlib.redirect_stdout(captured):
            if args.action == "list":
                result = list_containers(token)
            elif args.action == "deploy":
                if args.json and (not args.app or not args.image):
                    raise ValueError("app name and image are required")
                result = deploy_container(token, args.app, args.image, args.package, args.env)
                if result is None:
                    raise RuntimeError("Deployment tidak dapat dibuat")
                if result is not None:
                    job = monitor_job(token, result["status_url"])
                    if job is None:
                        raise TimeoutError("Deployment belum terkonfirmasi")
                    if job.get("error"):
                        raise RuntimeError(f"Deployment gagal: {job['error']}")
                    result = {"create": result, "job": job}
            elif args.action == "delete":
                if not args.app:
                    raise ValueError("app/container name is required")
                result = delete_container(token, args.app, confirm=not (args.yes or args.json))
                if result is not None:
                    job = monitor_job(token, result["status_url"])
                    if job is None:
                        raise TimeoutError("Penghapusan belum terkonfirmasi")
                    if job.get("error"):
                        raise RuntimeError(f"Penghapusan gagal: {job['error']}")
                    result = {"delete": result, "job": job}
            elif args.action == "info":
                result = {"hosts": get_resources(token), "config": get_config(token)}
            elif args.action == "history":
                result = get_history(token)
            elif args.action == "logs":
                if not args.app:
                    raise ValueError("app/container name is required")
                result = get_logs(token, args.app)
            elif args.action == "scale":
                if not args.app or args.replicas is None:
                    raise ValueError("app name and --replicas are required")
                if not scale_app(token, args.app, args.replicas, confirm=not (args.yes or args.json)):
                    raise RuntimeError("Scale gagal")
                result = {"app": args.app, "replicas": args.replicas}

        if args.json:
            print(json.dumps(result))
        else:
            print(captured.getvalue(), end="")
            if args.action == "list":
                for container in result:
                    print("Nama:", container["name"])
                    print("Image:", container["image"])
                    print("Status:", container["status"])
                    print("--------------------")
            else:
                print(json.dumps(result, indent=2))
        return 0

    except urllib.error.HTTPError as e:
        detail = e.reason
        try:
            detail = json.loads(e.read().decode()).get("detail", detail)
        except (json.JSONDecodeError, AttributeError):
            pass
        print(json.dumps({"error": f"HTTP Error: {e.code}", "detail": detail}) if args.json
              else f"HTTP Error: {e.code}\nDetail: {detail}", file=sys.stderr)
        return e.code
    except (urllib.error.URLError, TimeoutError, ValueError, KeyError, RuntimeError) as e:
        message = str(getattr(e, "reason", e))
        print(json.dumps({"error": message}) if args.json else f"Gagal terhubung ke server: {message}",
              file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())