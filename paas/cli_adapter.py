#!/usr/bin/env python3
"""Safe subprocess adapter for the tenant PaaS CLI."""
import argparse
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass


class CliCommandError(RuntimeError):
    pass


@dataclass(frozen=True)
class DeployResult:
    app: str
    image: str
    status: str
    url: str


class RahmanCliAdapter:
    def __init__(self, executable=None, runner=subprocess.run):
        self.executable = executable or sys.executable
        self.runner = runner
        self.script = os.path.join(os.path.dirname(__file__), "paas.py")

    def _run(self, *arguments, capture_output=False):
        command = [self.executable, self.script, *arguments, "--non-interactive"]
        try:
            result = self.runner(command, check=False, text=True, capture_output=capture_output)
        except OSError as exc:
            raise CliCommandError(f"Unable to start the PaaS CLI: {exc}") from exc
        if result.returncode:
            raise CliCommandError(f"PaaS CLI exited with status {result.returncode}.")
        return result

    def deploy(self, app, image, allow_new_hosts=False, port=80, replicas=2, campus_port=None,
               mem=None, cpus=None, env=None):
        if not app or not image:
            raise ValueError("Both app and image are required for deployment.")
        arguments = ["deploy", app, image, "--port", str(port), "--replicas", str(replicas)]
        if campus_port is not None:
            arguments.extend(["--campus-port", str(campus_port)])
        if mem is not None:
            arguments.extend(["--mem", str(mem)])
        if cpus is not None:
            arguments.extend(["--cpus", str(cpus)])
        for item in env or []:
            arguments.extend(["--env", item])
        if allow_new_hosts:
            arguments.append("--allow-new-hosts")
        result = self._run(*arguments, capture_output=True)
        if result.stdout:
            print(result.stdout, end="")
        match = re.search(r"^URL (https?://\S+)$", result.stdout or "", re.MULTILINE)
        if not match:
            raise CliCommandError("PaaS CLI succeeded without reporting the routed campus URL.")
        return DeployResult(app=app, image=image, status="succeeded", url=match.group(1))

    def scale(self, app, replicas):
        self._run("scale", app, "--replicas", str(replicas))

    def logs(self, app):
        self._run("logs", app)

    def env(self, app, values):
        self._run("env", app, *values)

    def delete(self, app, yes=False):
        arguments = ["delete", app]
        if yes:
            arguments.append("--yes")
        self._run(*arguments)

    def list(self):
        result = self._run("list", "--json", capture_output=True)
        try:
            rows = json.loads(result.stdout)
        except (TypeError, ValueError) as exc:
            raise CliCommandError("PaaS CLI returned invalid JSON for list.") from exc
        if not isinstance(rows, list) or any(not isinstance(row, dict) for row in rows):
            raise CliCommandError("PaaS CLI returned an unexpected list format.")
        return rows

    def status(self, app):
        return next((row for row in self.list() if row.get("app") == app), None)

    def rollback(self, app, image):
        return self.deploy(app, image)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Run the PaaS CLI for automation.")
    subparsers = parser.add_subparsers(dest="action", required=True)
    deploy_parser = subparsers.add_parser("deploy")
    deploy_parser.add_argument("--app", required=True)
    deploy_parser.add_argument("--image", required=True)
    deploy_parser.add_argument("--port", type=int, default=80)
    deploy_parser.add_argument("--replicas", type=int, default=2)
    deploy_parser.add_argument("--campus-port", type=int)
    deploy_parser.add_argument("--mem", type=int)
    deploy_parser.add_argument("--cpus", type=float)
    deploy_parser.add_argument("--env", action="append", metavar="KEY=VALUE")
    deploy_parser.add_argument("--allow-new-hosts", action="store_true")
    args = parser.parse_args(argv)

    try:
        result = RahmanCliAdapter().deploy(
            args.app, args.image,
            allow_new_hosts=args.allow_new_hosts,
            port=args.port,
            replicas=args.replicas,
            campus_port=args.campus_port,
            mem=args.mem,
            cpus=args.cpus,
            env=args.env,
        )
    except (CliCommandError, ValueError) as exc:
        print(f"PaaS deployment failed: {exc}", file=sys.stderr)
        return 1
    print(f"Deployment succeeded for {result.app} ({result.image}) at {result.url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
