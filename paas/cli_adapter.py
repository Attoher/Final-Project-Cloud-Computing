#!/usr/bin/env python3
"""Stable PaaS pipeline boundary. Implementation waits for Rahman's CLI contract."""
from dataclasses import dataclass
from typing import Optional


class ContractNotReady(Exception):
    pass


@dataclass(frozen=True)
class DeployResult:
    app: str
    image: str
    status: str
    url: Optional[str] = None
    job_url: Optional[str] = None


class RahmanCliAdapter:
    def __init__(self, executable=None):
        self.executable = executable

    def _unsupported(self, action):
        raise ContractNotReady(
            f"{action} is unavailable until Rahman confirms command names and machine-readable output"
        )

    def deploy(self, app, image, environment):
        return self._unsupported("deploy")

    def scale(self, app, replicas):
        return self._unsupported("scale")

    def logs(self, app):
        return self._unsupported("logs")

    def env(self, app, values):
        return self._unsupported("env")

    def delete(self, app):
        return self._unsupported("delete")

    def list(self):
        return self._unsupported("list")

    def status(self, app):
        return self._unsupported("status")

    def rollback(self, app, image):
        return self._unsupported("rollback")
