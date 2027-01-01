#!/usr/bin/env python3
"""Migrate Ansible group_vars and host_vars YAML files to OpenBao KV v2.

Features:
- Migrates <source>/group_vars/* -> <mount>/data/<prefix>/group_vars/<name>
- Migrates <source>/host_vars/*  -> <mount>/data/<prefix>/host_vars/<name>
- Explicitly refuses to touch service_tokens.
- Decrypts whole-file ($ANSIBLE_VAULT) and inline (!vault) secrets using
  ansible-vault when --vault-password-file or ANSIBLE_VAULT_PASSWORD_FILE is set.
- Never prints, logs, or writes secret values to stdout/stderr.
- Supports --dry-run and --verify (recursive key/type/structure parity check).
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import ssl
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

import yaml

ALLOWED_SCOPES = ("group_vars", "host_vars")
VALID_EXTENSIONS = (".yml", ".yaml")


def resolve_token() -> str | None:
    for env_name in ("BAO_TOKEN", "VAULT_TOKEN"):
        val = os.environ.get(env_name, "").strip()
        if val:
            return val
    for path in ("~/.openbao-token", "~/.vault-token"):
        expanded = os.path.expanduser(path)
        if os.path.isfile(expanded):
            try:
                with open(expanded, "r", encoding="utf-8") as fh:
                    val = fh.read().strip()
                if val:
                    return val
            except OSError:
                continue
    return None


def build_ssl_context(cacert: str | None, skip_verify: bool) -> ssl.SSLContext:
    if skip_verify:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    if cacert:
        return ssl.create_default_context(cafile=cacert)
    return ssl.create_default_context()


def _decrypt_vault_string(ciphertext: str, vault_password_file: str | None) -> str:
    cmd = ["ansible-vault", "decrypt", "--output=-"]
    if vault_password_file:
        cmd.extend(["--vault-password-file", vault_password_file])
    proc = subprocess.run(
        cmd,
        input=ciphertext.encode("utf-8"),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"ansible-vault decrypt failed (exit {proc.returncode}); check ANSIBLE_VAULT_PASSWORD_FILE"
        )
    return proc.stdout.decode("utf-8")


def _make_yaml_loader(vault_password_file: str | None, dry_run: bool) -> type[yaml.SafeLoader]:
    class VaultAwareLoader(yaml.SafeLoader):
        pass

    def _vault_constructor(loader: yaml.SafeLoader, node: yaml.Node) -> str:
        raw = loader.construct_scalar(node)
        if dry_run:
            return "<VAULT_ENCRYPTED_PLACEHOLDER>"
        return _decrypt_vault_string(raw, vault_password_file)

    VaultAwareLoader.add_constructor("!vault", _vault_constructor)
    return VaultAwareLoader


def load_var_file(path: str, vault_password_file: str | None, dry_run: bool) -> dict[str, Any]:
    with open(path, "r", encoding="utf-8") as fh:
        content = fh.read()

    if content.startswith("$ANSIBLE_VAULT"):
        if dry_run:
            raise RuntimeError(f"{path} is whole-file vaulted; provide --vault-password-file to inspect")
        content = _decrypt_vault_string(content, vault_password_file)

    loader_cls = _make_yaml_loader(vault_password_file, dry_run=dry_run)
    parsed = yaml.load(content, Loader=loader_cls)
    if parsed is None:
        return {}
    if not isinstance(parsed, dict):
        raise ValueError(f"{path}: expected top-level mapping, got {type(parsed).__name__}")
    return parsed


def structure_signature(obj: Any) -> Any:
    """Return a value-free structural fingerprint for parity verification."""
    if isinstance(obj, dict):
        return {k: structure_signature(v) for k, v in sorted(obj.items())}
    if isinstance(obj, list):
        return [structure_signature(item) for item in obj]
    return type(obj).__name__


def discover_files(source_dir: str) -> list[tuple[str, str, str]]:
    """Return sorted list of (scope, entity_name, file_path)."""
    found: list[tuple[str, str, str]] = []
    for scope in ALLOWED_SCOPES:
        scope_dir = os.path.join(source_dir, scope)
        if not os.path.isdir(scope_dir):
            continue
        for entry in sorted(glob.glob(os.path.join(scope_dir, "*"))):
            if not os.path.isfile(entry):
                continue
            base = os.path.basename(entry)
            stem, ext = os.path.splitext(base)
            if ext.lower() not in VALID_EXTENSIONS:
                continue
            if stem == "service_tokens" or "/" in stem or ".." in stem:
                raise ValueError(f"Refusing invalid target name: {scope}/{stem}")
            found.append((scope, stem, entry))
    return found


def bao_request(
    method: str,
    url: str,
    token: str,
    ctx: ssl.SSLContext,
    payload: dict[str, Any] | None = None,
    timeout: int = 15,
) -> tuple[int, dict[str, Any] | None]:
    headers = {
        "X-Vault-Token": token,
        "Accept": "application/json",
    }
    body: bytes | None = None
    if payload is not None:
        body = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"

    req = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return 404, None
        raise RuntimeError(f"OpenBao {method} {url} failed with HTTP {exc.code} {exc.reason}") from None


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Migrate Ansible group_vars and host_vars into OpenBao KV v2 (never prints secrets)."
    )
    parser.add_argument(
        "--source",
        required=True,
        help="Inventory directory containing group_vars/ and host_vars/.",
    )
    parser.add_argument(
        "--addr",
        default=os.environ.get("BAO_ADDR")
        or os.environ.get("VAULT_ADDR")
        or "https://openbao.mesh.homelabb.cc",
        help="OpenBao base URL (default: env BAO_ADDR/VAULT_ADDR or https://openbao.mesh.homelabb.cc).",
    )
    parser.add_argument(
        "--mount",
        default=os.environ.get("OPENBAO_KV_MOUNT", "kv"),
        help="KV v2 mount name (default: kv).",
    )
    parser.add_argument(
        "--prefix",
        default=os.environ.get("OPENBAO_KV_PREFIX", "ansible"),
        help="KV v2 prefix inside mount (default: ansible).",
    )
    parser.add_argument(
        "--vault-password-file",
        default=os.environ.get("ANSIBLE_VAULT_PASSWORD_FILE"),
        help="Optional Ansible Vault password file for encrypted vars.",
    )
    parser.add_argument(
        "--cacert",
        default=os.environ.get("BAO_CACERT") or os.environ.get("VAULT_CACERT"),
        help="Optional CA bundle PEM path.",
    )
    parser.add_argument(
        "--skip-verify",
        action="store_true",
        default=(os.environ.get("BAO_SKIP_VERIFY") or "").lower() in {"1", "true", "yes"},
        help="Skip TLS verification (for local testing only).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Parse files and show target OpenBao paths and top-level keys without writing.",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Read back every target from OpenBao and verify recursive key/type parity.",
    )
    args = parser.parse_args()

    addr = args.addr.rstrip("/")
    mount = args.mount.strip("/")
    prefix = args.prefix.strip("/")
    if prefix.endswith("service_tokens") or "/service_tokens" in prefix:
        print("ERROR: Refusing to target service_tokens.", file=sys.stderr)
        return 2

    files = discover_files(args.source)
    if not files:
        print(f"No group_vars/ or host_vars/ YAML files found in {args.source}", file=sys.stderr)
        return 1

    token: str | None = None
    ctx = build_ssl_context(args.cacert, args.skip_verify)
    if not args.dry_run:
        token = resolve_token()
        if not token:
            print(
                "ERROR: No OpenBao token found (set BAO_TOKEN/VAULT_TOKEN or ~/.openbao-token).",
                file=sys.stderr,
            )
            return 2

    mismatches = 0
    for scope, name, path in files:
        target_path = f"{mount}/{prefix}/{scope}/{name}"
        api_url = f"{addr}/v1/{mount}/data/{prefix}/{scope}/{urllib.parse.quote(name, safe='')}"
        data = load_var_file(path, args.vault_password_file, dry_run=args.dry_run)
        keys = sorted(data.keys())

        if args.dry_run:
            print(f"[DRY-RUN] {path} -> {target_path} (keys={len(keys)}: {keys})")
            continue

        assert token is not None
        if not args.verify:
            bao_request("POST", api_url, token, ctx, payload={"data": data})
            print(f"[MIGRATED] {path} -> {target_path} (keys={len(keys)})")

        status, resp = bao_request("GET", api_url, token, ctx)
        if status == 404 or not resp:
            print(f"[VERIFY-FAIL] {target_path}: not found in OpenBao", file=sys.stderr)
            mismatches += 1
            continue

        remote_data = resp.get("data", {}).get("data")
        local_sig = structure_signature(data)
        remote_sig = structure_signature(remote_data)
        if local_sig != remote_sig:
            print(
                f"[VERIFY-FAIL] {target_path}: key/type structure mismatch "
                f"(local_keys={sorted(data.keys())}, remote_keys={sorted(remote_data.keys()) if isinstance(remote_data, dict) else type(remote_data).__name__})",
                file=sys.stderr,
            )
            mismatches += 1
        elif data != remote_data:
            print(f"[VERIFY-FAIL] {target_path}: value mismatch (values redacted)", file=sys.stderr)
            mismatches += 1
        else:
            print(f"[VERIFIED] {target_path} (keys={len(keys)}, exact match)")

    return 1 if mismatches else 0


if __name__ == "__main__":
    raise SystemExit(main())
