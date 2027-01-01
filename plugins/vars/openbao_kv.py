# Copyright: Homelab ansible-deploy
# GNU General Public License v3.0+ (see https://www.gnu.org/licenses/gpl-3.0.txt)

from __future__ import annotations

DOCUMENTATION = r"""
    name: openbao_kv
    version_added: "2.16"
    short_description: Load Ansible group_vars and host_vars from OpenBao KV v2
    description:
      - Reads C(group_vars/<group>) and C(host_vars/<host>) secrets from an
        OpenBao (or Vault-compatible) KV v2 secrets engine under
        C(<mount>/<prefix>/group_vars/<group>) and
        C(<mount>/<prefix>/host_vars/<host>).
      - Preserves Ansible host/group precedence and nested YAML/JSON structures
        (dicts, lists, booleans, numbers, nulls) identically to YAML files.
      - Never reads or modifies C(<mount>/<prefix>/service_tokens).
      - Never logs or prints secret values.
      - When no token is available and C(strict) is false (the default), the
        plugin emits a single warning and returns empty dicts so CI commands
        such as C(ansible-lint) and C(ansible-playbook --syntax-check) work
        without OpenBao credentials.
    options:
      enabled:
        description: Enable or disable OpenBao KV variable loading.
        type: bool
        default: true
        env:
          - name: ANSIBLE_OPENBAO_KV_ENABLED
        ini:
          - section: openbao_kv
            key: enabled
      strict:
        description: Fail with an error if OpenBao is unreachable or auth fails.
        type: bool
        default: false
        env:
          - name: ANSIBLE_OPENBAO_KV_STRICT
        ini:
          - section: openbao_kv
            key: strict
      addr:
        description: OpenBao server base URL.
        type: str
        default: https://openbao.mesh.homelabb.cc
        env:
          - name: BAO_ADDR
          - name: VAULT_ADDR
        ini:
          - section: openbao_kv
            key: addr
      mount:
        description: KV v2 secrets engine mount path.
        type: str
        default: kv
        env:
          - name: OPENBAO_KV_MOUNT
        ini:
          - section: openbao_kv
            key: mount
      prefix:
        description: Prefix inside the KV v2 mount containing group_vars/ and host_vars/.
        type: str
        default: ansible
        env:
          - name: OPENBAO_KV_PREFIX
        ini:
          - section: openbao_kv
            key: prefix
      timeout:
        description: HTTP request timeout in seconds.
        type: int
        default: 10
        env:
          - name: OPENBAO_KV_TIMEOUT
        ini:
          - section: openbao_kv
            key: timeout
      stage:
        description: Control when this vars plugin runs.
        choices: ['all', 'inventory', 'task']
        default: inventory
        ini:
          - section: vars_openbao_kv
            key: stage
        env:
          - name: ANSIBLE_VARS_PLUGIN_STAGE
"""

import json
import os
import ssl
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

from ansible.errors import AnsibleParserError
from ansible.inventory.group import Group
from ansible.inventory.host import Host
from ansible.plugins.vars import BaseVarsPlugin
from ansible.utils.display import Display

display = Display()

# Scopes this plugin is allowed to read. Explicitly excludes service_tokens.
ALLOWED_SCOPES = frozenset({"group_vars", "host_vars"})

# Process-wide caches so repeated get_vars calls do not re-fetch secrets.
_CACHE: dict[tuple[str, str, str, str, str], dict[str, Any]] = {}
_INDEX_CACHE: dict[tuple[str, str, str, str], set[str] | None] = {}
_WARNED_KEYS: set[str] = set()


def _warn_once(key: str, message: str) -> None:
    if key not in _WARNED_KEYS:
        _WARNED_KEYS.add(key)
        display.warning(message)


def _str_to_bool(value: Any, default: bool = False) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    return str(value).strip().lower() in {"1", "true", "yes", "on"}


def _resolve_token() -> tuple[str | None, str | None]:
    """Return (token, source_label) without exposing the token value."""
    for env_name in ("BAO_TOKEN", "VAULT_TOKEN"):
        val = os.environ.get(env_name, "").strip()
        if val:
            return val, f"env:{env_name}"

    for token_path in ("~/.openbao-token", "~/.vault-token"):
        expanded = os.path.expanduser(token_path)
        if os.path.isfile(expanded):
            try:
                with open(expanded, "r", encoding="utf-8") as fh:
                    val = fh.read().strip()
            except OSError:
                continue
            if val:
                return val, f"file:{token_path}"

    return None, None


def _build_ssl_context() -> ssl.SSLContext:
    skip_verify = _str_to_bool(
        os.environ.get("BAO_SKIP_VERIFY") or os.environ.get("VAULT_SKIP_VERIFY"),
        default=False,
    )
    if skip_verify:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx

    cacert = (os.environ.get("BAO_CACERT") or os.environ.get("VAULT_CACERT") or "").strip()
    if cacert:
        return ssl.create_default_context(cafile=cacert)

    return ssl.create_default_context()


def _normalize_segment(value: str) -> str:
    return value.strip().strip("/")


def _http_get_json(
    url: str,
    token: str,
    timeout: int,
    ctx: ssl.SSLContext,
) -> tuple[int, dict[str, Any] | None]:
    req = urllib.request.Request(
        url,
        method="GET",
        headers={
            "X-Vault-Token": token,
            "Accept": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return 404, None
        raise


class VarsModule(BaseVarsPlugin):
    """Loads group_vars and host_vars from OpenBao KV v2."""

    REQUIRES_ENABLED = True

    def _list_scope_keys(
        self,
        addr: str,
        mount: str,
        prefix: str,
        scope: str,
        token: str,
        timeout: int,
        ctx: ssl.SSLContext,
    ) -> set[str] | None:
        """List available keys in a scope via KV v2 metadata endpoint.

        Returns None if listing is forbidden/unavailable so callers can fall
        back to direct GET per entity name.
        """
        cache_key = (addr, mount, prefix, scope)
        if cache_key in _INDEX_CACHE:
            return _INDEX_CACHE[cache_key]

        path = "/".join(p for p in (mount, "metadata", prefix, scope) if p)
        url = f"{addr}/v1/{path}?list=true"
        try:
            status, payload = _http_get_json(url, token, timeout, ctx)
        except urllib.error.HTTPError as exc:
            if exc.code in (403, 405):
                display.vvv(f"openbao_kv: list denied ({exc.code}) for {path}; falling back to direct GET")
                _INDEX_CACHE[cache_key] = None
                return None
            raise

        if status == 404 or not payload:
            _INDEX_CACHE[cache_key] = set()
            return _INDEX_CACHE[cache_key]

        keys = set()
        raw_keys = payload.get("data", {}).get("keys", [])
        if isinstance(raw_keys, list):
            for item in raw_keys:
                if isinstance(item, str) and not item.endswith("/"):
                    keys.add(item)
        _INDEX_CACHE[cache_key] = keys
        display.vvv(f"openbao_kv: indexed {len(keys)} entries under {mount}/{prefix}/{scope}")
        return keys

    def _fetch_secret(
        self,
        addr: str,
        mount: str,
        prefix: str,
        scope: str,
        name: str,
        token: str,
        timeout: int,
        ctx: ssl.SSLContext,
        strict: bool,
    ) -> dict[str, Any]:
        if scope not in ALLOWED_SCOPES:
            raise AnsibleParserError(f"openbao_kv: forbidden scope '{scope}'")
        if "/" in name or ".." in name or name == "service_tokens":
            raise AnsibleParserError(f"openbao_kv: invalid entity name '{name}'")

        cache_key = (addr, mount, prefix, scope, name)
        if cache_key in _CACHE:
            return _CACHE[cache_key]

        encoded_name = urllib.parse.quote(name, safe="")
        path = "/".join(p for p in (mount, "data", prefix, scope, encoded_name) if p)
        url = f"{addr}/v1/{path}"

        try:
            status, payload = _http_get_json(url, token, timeout, ctx)
        except urllib.error.HTTPError as exc:
            msg = f"openbao_kv: HTTP {exc.code} reading {mount}/{prefix}/{scope}/{name}"
            if strict:
                raise AnsibleParserError(msg) from None
            _warn_once(f"http:{exc.code}:{scope}", f"{msg}; skipping (set ANSIBLE_OPENBAO_KV_STRICT=true to fail)")
            return {}
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            msg = f"openbao_kv: connection error reading {addr} ({type(exc).__name__})"
            if strict:
                raise AnsibleParserError(msg) from None
            _warn_once("conn", f"{msg}; skipping OpenBao vars")
            return {}
        except json.JSONDecodeError:
            msg = f"openbao_kv: invalid JSON response from {mount}/{prefix}/{scope}/{name}"
            if strict:
                raise AnsibleParserError(msg) from None
            _warn_once(f"json:{scope}:{name}", msg)
            return {}

        if status == 404 or not payload:
            _CACHE[cache_key] = {}
            return {}

        inner = payload.get("data", {}).get("data")
        if inner is None:
            _CACHE[cache_key] = {}
            return {}
        if not isinstance(inner, dict):
            msg = f"openbao_kv: expected object at {mount}/{prefix}/{scope}/{name}, got {type(inner).__name__}"
            if strict:
                raise AnsibleParserError(msg)
            _warn_once(f"type:{scope}:{name}", msg)
            return {}

        display.vvv(
            f"openbao_kv: loaded {len(inner)} top-level keys from {mount}/{prefix}/{scope}/{name}"
        )
        _CACHE[cache_key] = inner
        return inner

    def get_vars(
        self,
        loader: Any,
        path: str,
        entities: Host | Group | list[Host | Group],
        cache: bool = True,
    ) -> dict[str, Any]:
        super().get_vars(loader, path, entities)

        if not _str_to_bool(self.get_option("enabled"), default=True):
            return {}

        if not isinstance(entities, list):
            entities = [entities]

        strict = _str_to_bool(self.get_option("strict"), default=False)
        token, token_source = _resolve_token()
        if not token:
            msg = (
                "openbao_kv: no OpenBao token found (checked BAO_TOKEN, VAULT_TOKEN, "
                "~/.openbao-token, ~/.vault-token); skipping OpenBao vars"
            )
            if strict:
                raise AnsibleParserError(msg)
            _warn_once("no_token", msg)
            return {}

        addr = str(self.get_option("addr") or "https://openbao.mesh.homelabb.cc").rstrip("/")
        mount = _normalize_segment(str(self.get_option("mount") or "kv"))
        prefix = _normalize_segment(str(self.get_option("prefix") or "ansible"))
        timeout = int(self.get_option("timeout") or 10)
        ctx = _build_ssl_context()

        display.vvv(f"openbao_kv: using {addr} ({mount}/{prefix}/*) with token from {token_source}")

        data: dict[str, Any] = {}
        for entity in entities:
            if isinstance(entity, Host):
                scope = "host_vars"
            elif isinstance(entity, Group):
                scope = "group_vars"
            else:
                continue

            name = entity.name
            if not name or name.startswith(".") or name == "service_tokens":
                continue

            try:
                index = self._list_scope_keys(addr, mount, prefix, scope, token, timeout, ctx)
            except urllib.error.HTTPError as exc:
                msg = f"openbao_kv: HTTP {exc.code} listing {mount}/{prefix}/{scope}"
                if strict:
                    raise AnsibleParserError(msg) from None
                _warn_once(f"http:{exc.code}:list:{scope}", f"{msg}; skipping OpenBao vars")
                continue
            except (urllib.error.URLError, TimeoutError, OSError) as exc:
                msg = f"openbao_kv: connection error contacting {addr} ({type(exc).__name__})"
                if strict:
                    raise AnsibleParserError(msg) from None
                _warn_once("conn", f"{msg}; skipping OpenBao vars")
                return {}

            if index is not None and name not in index:
                continue

            secret_data = self._fetch_secret(
                addr=addr,
                mount=mount,
                prefix=prefix,
                scope=scope,
                name=name,
                token=token,
                timeout=timeout,
                ctx=ctx,
                strict=strict,
            )
            if secret_data:
                data.update(secret_data)

        return data
