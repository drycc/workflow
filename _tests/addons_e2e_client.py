#!/usr/bin/env python3
"""Drive Addon acceptance through workflow-cli and Kubernetes assertions."""

import argparse
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import tomllib


COMMAND = ["sh", "-c", "sleep 3600"]
DEFAULT_ENV = object()
PLAN_DEFAULTS = {
    "imagePullPolicy": "IfNotPresent",
    "replicas": 1,
    "persistence": {"enabled": False},
}
PLAN_OVERRIDES = {
    "resources": {
        "limits": {"cpu": "250m", "memory": "512Mi"},
        "requests": {"cpu": "125m", "memory": "256Mi"},
    },
    "service": {"enabled": True, "type": "ClusterIP"},
}


class CommandError(RuntimeError):
    """A failed external command with its combined output."""

    def __init__(self, command, returncode, output):
        self.command = command
        self.returncode = returncode
        self.output = output
        super().__init__(
            f"command exited {returncode}: {' '.join(command)}\n{output}"
        )

    @property
    def not_found(self):
        output = self.output.lower()
        return "notfound" in output or "not found" in output


def render_addon_toml(
        addon, repository, tag, replicas=2, env=DEFAULT_ENV,
        persistence_enabled=False, unsupported=False):
    """Render public snake_case TOML for a valid Generic workload."""
    if env is DEFAULT_ENV:
        env = {"e2eaddon": "present"}
    lines = [
        f"name = {json.dumps(addon)}",
        'kind = "Generic"',
        'plan = "micro"',
        "",
        "[parameters]",
        f"command = {json.dumps(COMMAND)}",
    ]
    if replicas is not None:
        lines.append(f"replicas = {replicas}")
    if unsupported:
        lines.append('unsupported = "rejected"')
    lines.extend([
        "",
        "[parameters.image]",
        f"repository = {json.dumps(repository)}",
        f"tag = {json.dumps(tag)}",
    ])
    if env:
        lines.extend(["", "[parameters.env]"])
        for key in sorted(env):
            lines.append(f"{json.dumps(key)} = {json.dumps(env[key])}")
    lines.extend([
        "",
        "[parameters.persistence]",
        f"enabled = {'true' if persistence_enabled else 'false'}",
        "",
        "[[parameters.ports]]",
        "container_port = 8080",
        'name = "http"',
        'protocol = "TCP"',
        "",
        "[[parameters.service.ports]]",
        "port = 8080",
        "target_port = 8080",
        'name = "http"',
        'protocol = "TCP"',
        "",
    ])
    return "\n".join(lines)


class AddonJourney:
    def __init__(self, app, addon, workdir, provider_repository):
        self.app = app
        self.addon = addon
        self.workdir = workdir
        self.provider_repository = provider_repository
        self.workdir.mkdir(parents=True, exist_ok=True)
        self.cli_path = str(Path(__file__).with_name("cli.sh"))
        self.command_number = 0
        self.app_created = False
        self.addon_attached = False
        repository, tag = self.busybox_image()
        self.repository = repository
        self.tag = tag
        self.initial_public = tomllib.loads(render_addon_toml(
            addon, repository, tag, replicas=2,
            env={"e2eaddon": "present"}, persistence_enabled=False,
        ))["parameters"]
        self.updated_public = tomllib.loads(render_addon_toml(
            addon, repository, tag, replicas=1, env={},
            persistence_enabled=False,
        ))["parameters"]
        self.initial_xr = {
            "command": COMMAND,
            "replicas": 2,
            "image": {"repository": repository, "tag": tag},
            "env": {"e2eaddon": "present"},
            "persistence": {"enabled": False},
            "ports": [{
                "containerPort": 8080, "name": "http", "protocol": "TCP",
            }],
            "service": {"ports": [{
                "port": 8080, "targetPort": 8080,
                "name": "http", "protocol": "TCP",
            }]},
        }
        self.updated_xr = dict(self.initial_xr)
        self.updated_xr["replicas"] = 1
        self.updated_xr.pop("env")

    @staticmethod
    def busybox_image():
        image = os.environ.get(
            "BUSYBOX_IMAGE", "docker.io/library/busybox:1.37",
        )
        slash = image.rfind("/")
        colon = image.rfind(":")
        if colon <= slash:
            raise AssertionError(
                f"BUSYBOX_IMAGE must include an explicit tag: {image}"
            )
        return image[:colon], image[colon + 1:]

    def run(self, command, check=True):
        self.command_number += 1
        completed = subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, check=False,
        )
        label = Path(command[0]).name
        artifact = self.workdir / f"{self.command_number:04d}-{label}.txt"
        artifact.write_text(
            (
                f"$ {' '.join(command)}\nexit={completed.returncode}\n"
                f"{completed.stdout}"
            ),
            encoding="utf-8",
        )
        if check and completed.returncode != 0:
            raise CommandError(command, completed.returncode, completed.stdout)
        return completed

    def cli(self, *args, check=True):
        return self.run([self.cli_path, *map(str, args)], check=check)

    def kubectl(self, *args, check=True):
        return self.run(["kubectl", *map(str, args)], check=check)

    def kubectl_json(self, *args):
        result = self.kubectl(*args, "-o", "json")
        try:
            return json.loads(result.stdout)
        except json.JSONDecodeError as error:
            raise AssertionError(
                f"kubectl returned invalid JSON for {args}: {result.stdout}"
            ) from error

    def write_config(self, name, **kwargs):
        path = self.workdir / name
        path.write_text(
            render_addon_toml(
                self.addon, self.repository, self.tag, **kwargs,
            ),
            encoding="utf-8",
        )
        return path

    def wait_until(self, description, callback, timeout=600):
        deadline = time.monotonic() + timeout
        last_error = None
        while True:
            try:
                value = callback()
                if value:
                    return value
            except (CommandError, json.JSONDecodeError) as error:
                last_error = error
            if time.monotonic() >= deadline:
                detail = f": {last_error}" if last_error else ""
                raise AssertionError(
                    f"timed out waiting for {description}{detail}"
                )
            time.sleep(2)

    def resource_if_present(self, resource, name, namespace=None):
        args = []
        if namespace:
            args.extend(["-n", namespace])
        args.extend(["get", resource, name])
        try:
            return self.kubectl_json(*args)
        except CommandError as error:
            if error.not_found:
                return None
            raise

    def wait_resource(self, resource, name, namespace=None):
        return self.wait_until(
            f"{resource}/{name}",
            lambda: self.resource_if_present(resource, name, namespace),
        )

    def wait_absent(self, resource, name, namespace=None, timeout=600):
        def absent():
            try:
                return self.resource_if_present(
                    resource, name, namespace,
                ) is None
            except CommandError:
                return False
        self.wait_until(
            f"{resource}/{name} to be absent", absent, timeout=timeout,
        )

    def wait_ready(self):
        self.wait_resource(
            "releases.helm.m.crossplane.io", self.addon, self.app,
        )
        self.kubectl(
            "-n", self.app, "wait",
            "--for=jsonpath={.status.atProvider.state}=deployed",
            f"releases.helm.m.crossplane.io/{self.addon}", "--timeout=10m",
        )
        self.wait_resource("generic.addons.drycc.dev", self.addon, self.app)
        self.kubectl(
            "-n", self.app, "wait", "--for=condition=Ready",
            f"generic.addons.drycc.dev/{self.addon}", "--timeout=10m",
        )
        self.wait_resource("statefulset", f"{self.addon}-generic", self.app)
        self.kubectl(
            "-n", self.app, "rollout", "status",
            f"statefulset/{self.addon}-generic", "--timeout=5m",
        )

    def assert_xr(self, expected_parameters):
        crd = self.kubectl_json("get", "crd", "generic.addons.drycc.dev")
        assert crd["spec"]["scope"] == "Namespaced", crd["spec"]
        assert crd["spec"]["names"]["kind"] == "Generic", crd["spec"]
        assert crd["spec"]["names"]["plural"] == "generic", crd["spec"]
        xr = self.kubectl_json(
            "-n", self.app, "get", "generic.addons.drycc.dev", self.addon,
        )
        assert xr["apiVersion"] == "addons.drycc.dev/v1", xr
        assert xr["kind"] == "Generic", xr
        assert xr["metadata"]["name"] == self.addon, xr
        assert xr["metadata"]["namespace"] == self.app, xr
        assert xr["spec"]["defaults"] == PLAN_DEFAULTS, xr["spec"]
        assert xr["spec"]["overrides"] == PLAN_OVERRIDES, xr["spec"]
        assert xr["spec"]["parameters"] == expected_parameters, xr["spec"]
        return xr

    def assert_release(self, initial):
        release = self.kubectl_json(
            "-n", self.app, "get", "releases.helm.m.crossplane.io", self.addon,
        )
        provider = release["spec"]["forProvider"]
        assert provider["chart"]["name"] == "provider-helm", provider
        assert provider["chart"]["repository"] == (
            self.provider_repository
        ), provider
        assert provider["plainHTTP"] is True, provider
        assert provider["values"]["addon"] == "generic", provider
        assert set(provider["values"]) == {"addon", "instance"}, provider
        instance = provider["values"]["instance"]
        assert instance["image"] == {
            "repository": self.repository, "tag": self.tag,
        }, instance
        assert instance["command"] == COMMAND, instance
        assert instance["imagePullPolicy"] == "IfNotPresent", instance
        assert instance["resources"] == PLAN_OVERRIDES["resources"], instance
        assert instance["persistence"]["enabled"] is False, instance
        assert instance["service"]["enabled"] is True, instance
        assert instance["service"]["type"] == "ClusterIP", instance
        assert (
            instance["service"]["ports"][0]["port"] == 8080
        ), instance
        assert instance["ports"][0]["containerPort"] == 8080, instance
        if initial:
            assert instance["replicas"] == 2, instance
            assert instance["env"] == {"e2eaddon": "present"}, instance
        else:
            assert instance["replicas"] == 1, instance
            assert "env" not in instance, instance
        assert release["status"]["atProvider"]["state"] == "deployed", release
        return release

    def deployed_helm_revision(self):
        result = self.run([
            "helm", "history", self.addon, "--namespace", self.app,
            "--output", "json",
        ])
        history = json.loads(result.stdout)
        return max(
            (
                int(entry["revision"])
                for entry in history
                if entry.get("status") == "deployed"
            ),
            default=0,
        )

    def update_is_deployed(self, initial_revision):
        release = self.resource_if_present(
            "releases.helm.m.crossplane.io", self.addon, self.app,
        )
        if not release:
            return False
        instance = (
            release.get("spec", {}).get("forProvider", {})
            .get("values", {}).get("instance", {})
        )
        state = release.get("status", {}).get("atProvider", {}).get("state")
        if not (
            instance.get("replicas") == 1
            and "env" not in instance
            and state == "deployed"
            and self.deployed_helm_revision() > initial_revision
        ):
            return False

        statefulset = self.resource_if_present(
            "statefulset", f"{self.addon}-generic", self.app,
        )
        if not statefulset:
            return False
        generation = statefulset.get("metadata", {}).get("generation", 0)
        status = statefulset.get("status", {})
        if status.get("observedGeneration", 0) < generation:
            return False
        if statefulset.get("spec", {}).get("replicas") != 1:
            return False
        if any(status.get(key) != 1 for key in (
            "replicas", "currentReplicas", "readyReplicas",
        )):
            return False
        containers = (
            statefulset.get("spec", {}).get("template", {})
            .get("spec", {}).get("containers", [])
        )
        if not containers:
            return False
        return not any(
            environment.get("name") == "e2eaddon"
            for container in containers
            for environment in container.get("env", [])
        )

    def wait_release_update(self, initial_revision):
        self.wait_until(
            "new deployed Helm revision and current Generic workload",
            lambda: self.update_is_deployed(initial_revision),
        )
        self.wait_ready()

    def discover_classes(self):
        listed = self.cli("addons", "classes").stdout
        assert any(
            line.split()[:2] == ["generic", "Generic"]
            for line in listed.splitlines()
        ), listed
        detailed = self.cli("addons", "classes", "generic").stdout
        document = tomllib.loads(detailed)
        assert document["kind"] == "Generic", document
        micro = next(
            plan for plan in document["plans"] if plan["name"] == "micro"
        )
        assert set(micro) == {
            "name", "description", "allow_create", "allow_update",
        }, micro
        assert "image.repository" in micro["allow_create"], micro
        assert "image.repository" not in micro["allow_update"], micro
        assert "image.tag" in micro["allow_update"], micro
        assert "replicas" in micro["allow_update"], micro

    def create_app(self):
        if self.resource_if_present("namespace", self.app):
            raise AssertionError(
                f"dedicated app namespace already exists: {self.app}"
            )
        self.app_created = True
        self.cli("create", self.app, "--no-remote")
        self.wait_resource("namespace", self.app)

    def apply_initial(self):
        config = self.write_config(
            "initial.toml", replicas=2, env={"e2eaddon": "present"},
            persistence_enabled=False,
        )
        self.addon_attached = True
        self.cli("addons", "apply", config, "-a", self.app)
        self.wait_ready()
        xr = self.assert_xr(self.initial_xr)
        self.assert_release(initial=True)
        service = self.kubectl_json(
            "-n", self.app, "get", "service", f"{self.addon}-generic",
        )
        port = service["spec"]["ports"][0]
        assert service["spec"]["type"] == "ClusterIP", service
        assert port["port"] == 8080 and port["targetPort"] == 8080, service
        return xr["metadata"]["uid"]

    def reject_invalid_updates(self, original_uid):
        invalid = self.write_config(
            "invalid.toml", replicas=2, env={"e2eaddon": "present"},
            persistence_enabled=False, unsupported=True,
        )
        result = self.cli(
            "addons", "apply", invalid, "-a", self.app, check=False,
        )
        assert result.returncode != 0, result.stdout
        assert (
            "unsupported" in result.stdout
            and "not allowed" in result.stdout
        ), result.stdout

        immutable = self.write_config(
            "immutable.toml", replicas=2, env={"e2eaddon": "present"},
            persistence_enabled=True,
        )
        result = self.cli(
            "addons", "apply", immutable, "-a", self.app, check=False,
        )
        assert result.returncode != 0, result.stdout
        assert "persistence.enabled" in result.stdout, result.stdout
        assert "immutable" in result.stdout, result.stdout
        xr = self.assert_xr(self.initial_xr)
        assert xr["metadata"]["uid"] == original_uid, xr

    def reapply_info_verbatim(self, original_uid):
        output = self.cli("addons", "info", self.addon, "-a", self.app).stdout
        info = tomllib.loads(output)
        assert info["name"] == self.addon, info
        assert info["kind"] == "Generic" and info["plan"] == "micro", info
        assert info["multiplier"] == 2, info
        assert info["parameters"] == self.initial_public, info
        assert "app" not in info, info
        path = self.workdir / "info-verbatim.toml"
        path.write_text(output, encoding="utf-8")
        self.cli("addons", "apply", path, "-a", self.app)
        self.wait_ready()
        xr = self.assert_xr(self.initial_xr)
        assert xr["metadata"]["uid"] == original_uid, xr

    def update_with_parameter_removal(self, original_uid):
        initial_revision = self.deployed_helm_revision()
        config = self.write_config(
            "updated.toml", replicas=1, env={}, persistence_enabled=False,
        )
        self.cli("addons", "apply", config, "-a", self.app)
        xr = self.assert_xr(self.updated_xr)
        assert xr["metadata"]["uid"] == original_uid, xr
        self.wait_release_update(initial_revision)
        self.assert_release(initial=False)
        output = self.cli("addons", "info", self.addon, "-a", self.app).stdout
        info = tomllib.loads(output)
        assert info["multiplier"] == 1, info
        assert info["parameters"] == self.updated_public, info

    def assert_connection(self):
        output = self.cli(
            "addons", "conn", self.addon, "-a", self.app,
        ).stdout
        values = {}
        for line in output.splitlines():
            fields = line.split(None, 1)
            if len(fields) == 2:
                values[fields[0]] = fields[1].strip()
        host = f"{self.addon}-generic.{self.app}.svc"
        assert values["host"] == host, values
        assert values["port"] == "8080", values
        assert values["containerPort"] == "8080", values
        xr = self.assert_xr(self.updated_xr)
        secret_name = f"{self.addon}-connection"
        assert xr["status"]["connectionSecretName"] == secret_name, xr
        secret = self.kubectl_json(
            "-n", self.app, "get", "secret", secret_name,
        )
        data = {
            key: base64.b64decode(value).decode("utf-8")
            for key, value in secret["data"].items()
        }
        assert data == {
            "host": host, "port": "8080", "containerPort": "8080",
        }, data

    def remove_and_destroy(self):
        result = self.cli(
            "destroy", "-a", self.app, "--confirm", self.app, check=False,
        )
        assert result.returncode != 0, result.stdout
        assert "addons attached" in result.stdout, result.stdout
        assert self.resource_if_present("namespace", self.app), result.stdout

        self.cli("addons", "remove", self.addon, "-a", self.app)
        self.wait_absent("generic.addons.drycc.dev", self.addon, self.app)
        self.wait_absent(
            "releases.helm.m.crossplane.io", self.addon, self.app,
        )
        self.wait_absent("statefulset", f"{self.addon}-generic", self.app)
        self.wait_absent("secret", f"{self.addon}-connection", self.app)
        self.addon_attached = False
        listed = self.cli("addons", "list", "-a", self.app).stdout
        assert "No addons found" in listed, listed

        self.cli("destroy", "-a", self.app, "--confirm", self.app)
        self.wait_absent("namespace", self.app)
        self.app_created = False

    def run_journey(self):
        self.discover_classes()
        self.create_app()
        original_uid = self.apply_initial()
        self.reject_invalid_updates(original_uid)
        self.reapply_info_verbatim(original_uid)
        self.update_with_parameter_removal(original_uid)
        self.assert_connection()
        self.remove_and_destroy()

    def cleanup(self):
        errors = []
        if self.addon_attached:
            result = self.cli(
                "addons", "remove", self.addon, "-a", self.app, check=False,
            )
            if (
                result.returncode
                and "not found" not in result.stdout.lower()
            ):
                errors.append(f"addon cleanup failed: {result.stdout}")
            else:
                try:
                    self.wait_absent(
                        "generic.addons.drycc.dev", self.addon, self.app,
                    )
                    self.addon_attached = False
                # Continue to App deletion after an Addon cleanup failure.
                except Exception as error:
                    errors.append(str(error))
        if self.app_created:
            result = self.cli(
                "destroy", "-a", self.app, "--confirm", self.app, check=False,
            )
            if (
                result.returncode
                and self.resource_if_present("namespace", self.app)
            ):
                errors.append(f"App cleanup failed: {result.stdout}")
            else:
                try:
                    self.wait_absent("namespace", self.app)
                    self.app_created = False
                except Exception as error:
                    errors.append(str(error))
        return errors

    def execute(self):
        primary = None
        try:
            self.run_journey()
        except BaseException as error:
            primary = error
        cleanup_errors = self.cleanup()
        if primary:
            for error in cleanup_errors:
                print(f"cleanup: {error}", file=sys.stderr)
            raise primary.with_traceback(primary.__traceback__)
        if cleanup_errors:
            raise AssertionError("; ".join(cleanup_errors))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True)
    parser.add_argument("--addon", required=True)
    parser.add_argument("--workdir", required=True, type=Path)
    parser.add_argument("--provider-repository", required=True)
    args = parser.parse_args()
    AddonJourney(
        args.app, args.addon, args.workdir, args.provider_repository,
    ).execute()
    print(f"Addon CLI acceptance passed for {args.app}/{args.addon}")


if __name__ == "__main__":
    main()
