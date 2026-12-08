#!/usr/bin/env python3
"""AppMan Recipe Catalog 构建、校验与 Ed25519 签名脚本。

遵循 recipe_todo_final_v2.md 与 recipe_todo_final_v2_codex.md 实现契约：
- 校验 Resources/UpdateRecipes/*.json（v2 schema、无重复 ID、无匹配冲突、仅 HTTPS、禁止 heuristic）
- 输出 recipes-bundle.json、recipes/<id>.json、manifest.json
- 使用 Ed25519 私钥对 manifest.json 原始 UTF-8 字节签名并输出 Base64 编码的 manifest.sig（解码后 64 字节）
- 发布前使用公钥自验签名，确保客户端 CryptoKit 可正常验签
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import hashlib
import json
import os
import re
import secrets
import shutil
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple
from urllib.parse import urlparse


CATALOG_SCHEMA_VERSION = 1
BUNDLE_SCHEMA_VERSION = 1
SUPPORTED_RECIPE_SCHEMA_VERSION = 2

VALID_SOURCE_TYPES = {
    "githubRelease",
    "sparkle",
    "electronUpdater",
    "json",
    "homebrewCask",
    "redirect",
    "html",
    "none",
}

DEFAULT_MAX_RECIPE_BYTES = 64 * 1024
DEFAULT_MAX_BUNDLE_BYTES = 5 * 1024 * 1024


# ---------------------------------------------------------------------------
# Pure-Python RFC 8032 Ed25519 (zero external dependencies; cryptography used
# if available, otherwise falls back to this verified RFC 8032 implementation).
# ---------------------------------------------------------------------------

_P = 2**255 - 19
_L = 2**252 + 27742317777372353535851937790883648493
_D = (-121665 * pow(121666, _P - 2, _P)) % _P
_I = pow(2, (_P - 1) // 4, _P)


def _ed_xrecover(y: int) -> int:
    xx = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P) % _P
    x = pow(xx, (_P + 3) // 8, _P)
    if (x * x - xx) % _P != 0:
        x = (x * _I) % _P
    if x % 2 != 0:
        x = _P - x
    return x


_BY = (4 * pow(5, _P - 2, _P)) % _P
_BX = _ed_xrecover(_BY)
_B = (_BX % _P, _BY % _P, 1, (_BX * _BY) % _P)
_IDENTITY = (0, 1, 1, 0)


def _ed_point_add(
    p1: Tuple[int, int, int, int], p2: Tuple[int, int, int, int]
) -> Tuple[int, int, int, int]:
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = ((y1 - x1) * (y2 - x2)) % _P
    b = ((y1 + x1) * (y2 + x2)) % _P
    c = (t1 * 2 * _D * t2) % _P
    d = (z1 * 2 * z2) % _P
    e = (b - a) % _P
    f = (d - c) % _P
    g = (d + c) % _P
    h = (b + a) % _P
    return ((e * f) % _P, (g * h) % _P, (f * g) % _P, (e * h) % _P)


def _ed_scalarmult(
    point: Tuple[int, int, int, int], scalar: int
) -> Tuple[int, int, int, int]:
    result = _IDENTITY
    addend = point
    k = scalar
    while k > 0:
        if k & 1:
            result = _ed_point_add(result, addend)
        addend = _ed_point_add(addend, addend)
        k >>= 1
    return result


def _ed_encode_point(point: Tuple[int, int, int, int]) -> bytes:
    x, y, z, _ = point
    zi = pow(z, _P - 2, _P)
    x = (x * zi) % _P
    y = (y * zi) % _P
    encoded = y | ((x & 1) << 255)
    return encoded.to_bytes(32, "little")


def _ed_decode_point(data: bytes) -> Tuple[int, int, int, int]:
    if len(data) != 32:
        raise ValueError("Ed25519 点长度必须为 32 字节")
    val = int.from_bytes(data, "little")
    y = val & ((1 << 255) - 1)
    sign = val >> 255
    if y >= _P:
        raise ValueError("无效的 Ed25519 点坐标")
    x = _ed_xrecover(y)
    if (x * x - ((y * y - 1) * pow(_D * y * y + 1, _P - 2, _P))) % _P != 0:
        raise ValueError("点不在 Ed25519 曲线上")
    if (x & 1) != sign:
        x = (-x) % _P
    return (x, y, 1, (x * y) % _P)


def _ed_clamp(seed: bytes) -> Tuple[int, bytes]:
    digest = hashlib.sha512(seed).digest()
    a_bytes = bytearray(digest[:32])
    a_bytes[0] &= 248
    a_bytes[31] &= 63
    a_bytes[31] |= 64
    return int.from_bytes(a_bytes, "little"), digest[32:]


def ed25519_public_key(private_seed: bytes) -> bytes:
    if len(private_seed) != 32:
        raise ValueError("Ed25519 私钥必须为 32 字节原始种子")
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
        from cryptography.hazmat.primitives import serialization

        key = Ed25519PrivateKey.from_private_bytes(private_seed)
        return key.public_key().public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )
    except ImportError:
        a, _ = _ed_clamp(private_seed)
        return _ed_encode_point(_ed_scalarmult(_B, a))


def ed25519_sign(private_seed: bytes, message: bytes) -> bytes:
    if len(private_seed) != 32:
        raise ValueError("Ed25519 私钥必须为 32 字节原始种子")
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

        return Ed25519PrivateKey.from_private_bytes(private_seed).sign(message)
    except ImportError:
        a, prefix = _ed_clamp(private_seed)
        pub = _ed_encode_point(_ed_scalarmult(_B, a))
        r = int.from_bytes(hashlib.sha512(prefix + message).digest(), "little") % _L
        r_encoded = _ed_encode_point(_ed_scalarmult(_B, r))
        h = (
            int.from_bytes(
                hashlib.sha512(r_encoded + pub + message).digest(), "little"
            )
            % _L
        )
        s = (r + h * a) % _L
        return r_encoded + s.to_bytes(32, "little")


def ed25519_verify(public_key: bytes, message: bytes, signature: bytes) -> bool:
    if len(public_key) != 32 or len(signature) != 64:
        return False
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

        Ed25519PublicKey.from_public_bytes(public_key).verify(signature, message)
        return True
    except ImportError:
        try:
            a_point = _ed_decode_point(public_key)
            r_bytes = signature[:32]
            r_point = _ed_decode_point(r_bytes)
            s = int.from_bytes(signature[32:], "little")
            if s >= _L:
                return False
            h = (
                int.from_bytes(
                    hashlib.sha512(r_bytes + public_key + message).digest(), "little"
                )
                % _L
            )
            left = _ed_scalarmult(_B, s)
            right = _ed_point_add(r_point, _ed_scalarmult(a_point, h))
            return _ed_encode_point(left) == _ed_encode_point(right)
        except Exception:
            return False
    except Exception:
        return False


# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------


def sanitize_recipe_filename(recipe_id: str) -> str:
    allowed = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    sanitized = "".join(ch if ch in allowed else "-" for ch in recipe_id)
    if not sanitized or sanitized in {".", ".."}:
        raise ValueError(f"非法的 Recipe ID 文件名: {recipe_id!r}")
    return f"{sanitized}.json"


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def iter_arch_string_values(value: Any, field: str, errors: List[str]) -> List[Tuple[str, str]]:
    if value is None:
        return []
    if isinstance(value, str):
        return [(field, value)]
    if isinstance(value, dict):
        result: List[Tuple[str, str]] = []
        for k, v in value.items():
            if not isinstance(k, str) or not isinstance(v, str):
                errors.append(f"{field} 的按架构映射必须全部为字符串")
                continue
            result.append((f"{field}.{k}", v))
        return result
    errors.append(f"{field} 必须为字符串或按架构字符串字典")
    return []


def validate_https_url(raw: str, field: str, errors: List[str]) -> None:
    stripped = raw.strip()
    if not stripped:
        errors.append(f"{field} 不能为空")
        return
    # Allow {version} placeholder in templated URLs before parsing.
    sample = stripped.replace("{version}", "1.0.0")
    parsed = urlparse(sample)
    if parsed.scheme.lower() != "https":
        errors.append(f"{field} 仅允许 https:// 协议: {raw!r}")
        return
    if not parsed.netloc:
        errors.append(f"{field} 缺少有效主机名: {raw!r}")


def validate_recipe_dict(
    recipe: Any,
    source_path: Path,
    max_recipe_bytes: int,
    raw_size: int,
) -> Tuple[Optional[Dict[str, Any]], List[str]]:
    errors: List[str] = []
    if not isinstance(recipe, dict):
        return None, [f"{source_path.name}: 顶层必须是 JSON 对象"]

    if raw_size > max_recipe_bytes:
        errors.append(f"文件体积 {raw_size} 字节超过上限 {max_recipe_bytes} 字节")

    schema_version = recipe.get("schemaVersion")
    if schema_version != SUPPORTED_RECIPE_SCHEMA_VERSION:
        errors.append(
            f"schemaVersion 必须为 {SUPPORTED_RECIPE_SCHEMA_VERSION}，实际为 {schema_version!r}"
        )

    recipe_id = recipe.get("id")
    if not isinstance(recipe_id, str) or not recipe_id.strip():
        errors.append("id 必须为非空字符串")

    name = recipe.get("name")
    if not isinstance(name, str) or not name.strip():
        errors.append("name 必须为非空字符串")

    revision = recipe.get("revision")
    if not isinstance(revision, int) or isinstance(revision, bool) or revision < 1:
        errors.append(f"revision 必须为 >= 1 的整数，实际为 {revision!r}")

    match = recipe.get("match")
    if not isinstance(match, dict):
        errors.append("match 必须为对象")
    else:
        bundle_id = match.get("bundleIdentifier")
        app_name = match.get("appName")
        if (not isinstance(bundle_id, str) or not bundle_id.strip()) and (
            not isinstance(app_name, str) or not app_name.strip()
        ):
            errors.append("match.bundleIdentifier 与 match.appName 不能同时为空")

    source = recipe.get("source")
    if not isinstance(source, dict):
        errors.append("source 必须为对象")
    else:
        source_type = source.get("type")
        if source_type == "heuristic":
            errors.append("远程 Registry 严格禁止 heuristic source")
        elif source_type not in VALID_SOURCE_TYPES:
            errors.append(f"不支持的 source.type: {source_type!r}")
        else:
            if source_type == "sparkle":
                for f, u in iter_arch_string_values(source.get("feedURL"), "source.feedURL", errors):
                    validate_https_url(u, f, errors)
            elif source_type in {"electronUpdater", "json", "redirect"}:
                for f, u in iter_arch_string_values(source.get("url"), "source.url", errors):
                    validate_https_url(u, f, errors)
            elif source_type == "html":
                checks = source.get("checks")
                if not isinstance(checks, list) or not checks:
                    errors.append("html source 必须包含非空 checks 数组")
                else:
                    for idx, check in enumerate(checks):
                        if not isinstance(check, dict):
                            errors.append(f"source.checks[{idx}] 必须为对象")
                            continue
                        for f, u in iter_arch_string_values(
                            check.get("url"), f"source.checks[{idx}].url", errors
                        ):
                            validate_https_url(u, f, errors)
                download = source.get("download")
                if download is not None:
                    if not isinstance(download, dict):
                        errors.append("source.download 必须为对象或 null")
                    elif download.get("url") is not None:
                        for f, u in iter_arch_string_values(
                            download.get("url"), "source.download.url", errors
                        ):
                            validate_https_url(u, f, errors)
            elif source_type == "githubRelease":
                repo = source.get("repo")
                if not isinstance(repo, str) or not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", repo):
                    errors.append(f"source.repo 格式非法: {repo!r}")
            elif source_type == "homebrewCask":
                token = source.get("token")
                if not isinstance(token, str) or not re.match(r"^[A-Za-z0-9@._+-]+$", token):
                    errors.append(f"source.token 格式非法: {token!r}")

    if recipe.get("packageURL") is not None:
        for f, u in iter_arch_string_values(recipe.get("packageURL"), "packageURL", errors):
            validate_https_url(u, f, errors)

    if recipe.get("updatePageURL") is not None:
        update_page = recipe.get("updatePageURL")
        if not isinstance(update_page, str):
            errors.append("updatePageURL 必须为字符串或 null")
        else:
            validate_https_url(update_page, "updatePageURL", errors)

    prefixed = [f"{source_path.name}: {msg}" for msg in errors]
    return (recipe if not prefixed else None), prefixed


def check_match_conflicts(recipes: List[Tuple[Path, Dict[str, Any]]]) -> List[str]:
    errors: List[str] = []
    seen_ids: Dict[str, Path] = {}
    seen_filenames: Dict[str, str] = {}
    bundle_entries: Dict[str, List[Tuple[Optional[str], str, Path]]] = {}
    name_only_entries: Dict[str, List[Tuple[Optional[str], str, Path]]] = {}

    for path, recipe in recipes:
        recipe_id = recipe["id"]
        if recipe_id in seen_ids:
            errors.append(
                f"重复的 Recipe ID {recipe_id!r}: {seen_ids[recipe_id].name} 与 {path.name}"
            )
        else:
            seen_ids[recipe_id] = path

        out_name = sanitize_recipe_filename(recipe_id)
        if out_name in seen_filenames and seen_filenames[out_name] != recipe_id:
            errors.append(
                f"输出文件名冲突 {out_name!r}: {seen_filenames[out_name]!r} 与 {recipe_id!r}"
            )
        else:
            seen_filenames[out_name] = recipe_id

        match = recipe["match"]
        bundle_id = match.get("bundleIdentifier")
        app_name = match.get("appName")
        team_id = match.get("teamIdentifier")
        norm_team = team_id.strip().upper() if isinstance(team_id, str) and team_id.strip() else None

        if isinstance(bundle_id, str) and bundle_id.strip():
            key = bundle_id.strip().lower()
            for existing_team, existing_id, existing_path in bundle_entries.get(key, []):
                if existing_team == norm_team or existing_team is None or norm_team is None:
                    errors.append(
                        f"bundleIdentifier 匹配冲突 ({bundle_id}): {existing_id} ({existing_path.name}) 与 {recipe_id} ({path.name})"
                    )
            bundle_entries.setdefault(key, []).append((norm_team, recipe_id, path))
        elif isinstance(app_name, str) and app_name.strip():
            key = app_name.strip().lower()
            for existing_team, existing_id, existing_path in name_only_entries.get(key, []):
                if existing_team == norm_team or existing_team is None or norm_team is None:
                    errors.append(
                        f"appName 匹配冲突 ({app_name}): {existing_id} ({existing_path.name}) 与 {recipe_id} ({path.name})"
                    )
            name_only_entries.setdefault(key, []).append((norm_team, recipe_id, path))

    return errors


def canonical_json_bytes(obj: Any) -> bytes:
    return (json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=False) + "\n").encode("utf-8")


def load_disabled_ids(args: argparse.Namespace) -> Set[str]:
    disabled: Set[str] = set()
    for raw in args.disabled_id or []:
        for part in raw.split(","):
            stripped = part.strip()
            if stripped:
                disabled.add(stripped)
    if args.disabled_file:
        data = json.loads(Path(args.disabled_file).read_text(encoding="utf-8"))
        if isinstance(data, list):
            for item in data:
                if isinstance(item, str) and item.strip():
                    disabled.add(item.strip())
        elif isinstance(data, dict) and isinstance(data.get("disabled"), list):
            for item in data["disabled"]:
                if isinstance(item, str) and item.strip():
                    disabled.add(item.strip())
        else:
            raise ValueError("--disabled-file 必须为 JSON 字符串数组或包含 disabled 数组的对象")
    return disabled


def load_private_key_bytes(args: argparse.Namespace) -> Optional[bytes]:
    raw_b64: Optional[str] = None
    if args.private_key_base64:
        raw_b64 = args.private_key_base64.strip()
    elif args.private_key_file:
        raw_b64 = Path(args.private_key_file).read_text(encoding="utf-8").strip()
    elif args.private_key_env and os.environ.get(args.private_key_env):
        raw_b64 = os.environ[args.private_key_env].strip()

    if not raw_b64:
        return None
    key_bytes = base64.b64decode(raw_b64)
    if len(key_bytes) != 32:
        raise ValueError(f"Ed25519 私钥解码后必须为 32 字节，实际为 {len(key_bytes)} 字节")
    return key_bytes


def build_catalog(args: argparse.Namespace) -> int:
    if args.generate_keypair:
        seed = secrets.token_bytes(32)
        pub = ed25519_public_key(seed)
        print(f"PRIVATE_KEY_BASE64={base64.b64encode(seed).decode('ascii')}")
        print(f"PUBLIC_KEY_BASE64={base64.b64encode(pub).decode('ascii')}")
        return 0

    recipes_dir = Path(args.recipes_dir)
    if not recipes_dir.is_dir():
        print(f"错误: Recipe 目录不存在: {recipes_dir}", file=sys.stderr)
        return 2

    json_files = sorted(recipes_dir.glob("*.json"))
    if not json_files:
        print(f"错误: Recipe 目录中没有 .json 文件: {recipes_dir}", file=sys.stderr)
        return 2

    all_errors: List[str] = []
    valid_recipes: List[Tuple[Path, Dict[str, Any]]] = []

    for path in json_files:
        raw_bytes = path.read_bytes()
        try:
            parsed = json.loads(raw_bytes.decode("utf-8"))
        except Exception as exc:
            all_errors.append(f"{path.name}: JSON 解析失败: {exc}")
            continue
        recipe, errs = validate_recipe_dict(parsed, path, args.max_recipe_size, len(raw_bytes))
        if errs:
            all_errors.extend(errs)
        elif recipe is not None:
            valid_recipes.append((path, recipe))

    all_errors.extend(check_match_conflicts(valid_recipes))

    if all_errors:
        print("Recipe 校验失败：", file=sys.stderr)
        for err in all_errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    if args.check_only:
        print(f"校验通过：共 {len(valid_recipes)} 条 v2 Recipe，无格式或匹配冲突。")
        return 0

    disabled_ids = load_disabled_ids(args)

    previous_manifest: Optional[Dict[str, Any]] = None
    previous_manifest_bytes: Optional[bytes] = None
    previous_revisions: Dict[str, int] = {}
    if args.previous_manifest:
        prev_path = Path(args.previous_manifest)
        if prev_path.is_file():
            previous_manifest_bytes = prev_path.read_bytes()
            previous_manifest = json.loads(previous_manifest_bytes.decode("utf-8"))
            for entry in previous_manifest.get("recipes", []):
                if isinstance(entry, dict) and isinstance(entry.get("id"), str):
                    rev = entry.get("revision")
                    if isinstance(rev, int):
                        previous_revisions[entry["id"]] = rev

    catalog_revision = args.catalog_revision
    if catalog_revision is None:
        if previous_manifest and isinstance(previous_manifest.get("catalogRevision"), int):
            catalog_revision = previous_manifest["catalogRevision"] + 1
        else:
            catalog_revision = 1
    if catalog_revision < 1:
        print("错误: --catalog-revision 必须 >= 1", file=sys.stderr)
        return 2

    if previous_manifest and isinstance(previous_manifest.get("catalogRevision"), int):
        prev_rev = previous_manifest["catalogRevision"]
        if catalog_revision < prev_rev:
            print(
                f"错误: catalogRevision ({catalog_revision}) 小于上一版本 ({prev_rev})，禁止回滚",
                file=sys.stderr,
            )
            return 1

    # Sort deterministically by recipe id
    valid_recipes.sort(key=lambda item: item[1]["id"])
    by_id: Dict[str, Dict[str, Any]] = {r["id"]: r for _, r in valid_recipes}

    active_recipes_for_bundle: List[Dict[str, Any]] = []
    manifest_entries: List[Dict[str, Any]] = []
    recipe_file_payloads: Dict[str, bytes] = {}

    all_ids = sorted(set(by_id.keys()) | disabled_ids)
    for recipe_id in all_ids:
        if recipe_id in disabled_ids:
            rev = by_id[recipe_id]["revision"] if recipe_id in by_id else previous_revisions.get(recipe_id, 1)
            manifest_entries.append(
                {
                    "id": recipe_id,
                    "schemaVersion": SUPPORTED_RECIPE_SCHEMA_VERSION,
                    "revision": rev,
                    "path": None,
                    "sha256": None,
                    "size": 0,
                    "minClientSchema": SUPPORTED_RECIPE_SCHEMA_VERSION,
                    "status": "disabled",
                }
            )
            continue

        recipe = by_id[recipe_id]
        filename = sanitize_recipe_filename(recipe_id)
        rel_path = f"recipes/{filename}"
        payload = canonical_json_bytes(recipe)
        if len(payload) > args.max_recipe_size:
            print(
                f"错误: {recipe_id} 序列化后体积 {len(payload)} 字节超过上限 {args.max_recipe_size}",
                file=sys.stderr,
            )
            return 1
        recipe_file_payloads[rel_path] = payload
        active_recipes_for_bundle.append(recipe)
        manifest_entries.append(
            {
                "id": recipe_id,
                "schemaVersion": SUPPORTED_RECIPE_SCHEMA_VERSION,
                "revision": recipe["revision"],
                "path": rel_path,
                "sha256": sha256_hex(payload),
                "size": len(payload),
                "minClientSchema": SUPPORTED_RECIPE_SCHEMA_VERSION,
                "status": "active",
            }
        )

    bundle_obj = {
        "schemaVersion": BUNDLE_SCHEMA_VERSION,
        "recipes": active_recipes_for_bundle,
    }
    bundle_bytes = canonical_json_bytes(bundle_obj)
    if len(bundle_bytes) > args.max_bundle_size:
        print(
            f"错误: recipes-bundle.json 体积 {len(bundle_bytes)} 字节超过上限 {args.max_bundle_size}",
            file=sys.stderr,
        )
        return 1

    generated_at = args.generated_at or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest_obj = {
        "catalogSchemaVersion": CATALOG_SCHEMA_VERSION,
        "catalogRevision": catalog_revision,
        "generatedAt": generated_at,
        "bundle": {
            "path": "recipes-bundle.json",
            "sha256": sha256_hex(bundle_bytes),
            "size": len(bundle_bytes),
        },
        "recipes": manifest_entries,
    }
    manifest_bytes = canonical_json_bytes(manifest_obj)

    if (
        previous_manifest is not None
        and previous_manifest_bytes is not None
        and previous_manifest.get("catalogRevision") == catalog_revision
    ):
        if sha256_hex(manifest_bytes) != sha256_hex(previous_manifest_bytes):
            print(
                f"错误: catalogRevision ({catalog_revision}) 与上一版本相同但 manifest 内容摘要不一致",
                file=sys.stderr,
            )
            return 1

    private_key = load_private_key_bytes(args)
    if private_key is None and not args.allow_unsigned:
        print(
            "错误: 未提供 Ed25519 私钥（请设置环境变量 APPMAN_RECIPE_SIGNING_PRIVATE_KEY 或传入 --private-key-file/--private-key-base64，或显式传 --allow-unsigned 仅用于本地调试）",
            file=sys.stderr,
        )
        return 2

    sig_text: Optional[str] = None
    pub_b64: Optional[str] = None
    if private_key is not None:
        signature = ed25519_sign(private_key, manifest_bytes)
        derived_pub = ed25519_public_key(private_key)
        expected_pub = (
            base64.b64decode(args.public_key_base64.strip())
            if args.public_key_base64
            else derived_pub
        )
        if expected_pub != derived_pub:
            print("错误: 传入的 --public-key-base64 与私钥不匹配", file=sys.stderr)
            return 1
        if not ed25519_verify(expected_pub, manifest_bytes, signature):
            print("错误: manifest.sig 自验签失败", file=sys.stderr)
            return 1
        sig_text = base64.b64encode(signature).decode("ascii") + "\n"
        pub_b64 = base64.b64encode(derived_pub).decode("ascii")

    # Stage into temp dir and replace output dir atomically
    output_dir = Path(args.output_dir).resolve()
    output_dir.parent.mkdir(parents=True, exist_ok=True)
    staging_dir = Path(tempfile.mkdtemp(prefix=".recipe-catalog-staging-", dir=str(output_dir.parent)))
    try:
        (staging_dir / "recipes").mkdir(parents=True, exist_ok=True)
        for rel_path, payload in recipe_file_payloads.items():
            (staging_dir / rel_path).write_bytes(payload)
        (staging_dir / "recipes-bundle.json").write_bytes(bundle_bytes)
        (staging_dir / "manifest.json").write_bytes(manifest_bytes)
        if sig_text is not None:
            (staging_dir / "manifest.sig").write_text(sig_text, encoding="utf-8")

        backup_dir: Optional[Path] = None
        if output_dir.exists():
            backup_dir = output_dir.parent / f".{output_dir.name}.backup-{secrets.token_hex(4)}"
            os.replace(output_dir, backup_dir)
        try:
            os.replace(staging_dir, output_dir)
        except Exception:
            if backup_dir and backup_dir.exists() and not output_dir.exists():
                os.replace(backup_dir, output_dir)
            raise
        if backup_dir and backup_dir.exists():
            shutil.rmtree(backup_dir, ignore_errors=True)
    except Exception:
        shutil.rmtree(staging_dir, ignore_errors=True)
        raise

    print(
        f"构建完成: catalogRevision={catalog_revision}, active={len(active_recipes_for_bundle)}, "
        f"disabled={len(disabled_ids)}, bundle={len(bundle_bytes)} bytes, output={output_dir}"
    )
    if pub_b64:
        print(f"已生成并自验 manifest.sig（公钥 Base64: {pub_b64}）")
    return 0


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="校验、打包并 Ed25519 签名 AppMan 静态 Recipe Registry"
    )
    parser.add_argument(
        "--recipes-dir",
        default="Resources/UpdateRecipes",
        help="输入 Recipe JSON 目录（默认 Resources/UpdateRecipes）",
    )
    parser.add_argument(
        "--output-dir",
        default="dist/recipe-catalog",
        help="输出静态目录（默认 dist/recipe-catalog）",
    )
    parser.add_argument(
        "--catalog-revision",
        type=int,
        default=None,
        help="Registry catalogRevision（必须单调递增）",
    )
    parser.add_argument(
        "--previous-manifest",
        default=None,
        help="上一版 manifest.json 路径，用于防回滚与同版本摘要校验",
    )
    parser.add_argument(
        "--generated-at",
        default=None,
        help="固定 generatedAt ISO8601 UTC 时间戳（用于可重复构建或测试）",
    )
    parser.add_argument(
        "--disabled-id",
        action="append",
        default=[],
        help="需要热下线（status=disabled）的 Recipe ID，可重复传入或用逗号分隔",
    )
    parser.add_argument(
        "--disabled-file",
        default=None,
        help="包含 disabled Recipe ID 列表的 JSON 文件路径",
    )
    parser.add_argument(
        "--private-key-env",
        default="APPMAN_RECIPE_SIGNING_PRIVATE_KEY",
        help="存放 Base64 32 字节 Ed25519 私钥的环境变量名",
    )
    parser.add_argument(
        "--private-key-file",
        default=None,
        help="存放 Base64 32 字节 Ed25519 私钥的文件路径",
    )
    parser.add_argument(
        "--private-key-base64",
        default=None,
        help="直接传入 Base64 32 字节 Ed25519 私钥（仅建议测试使用）",
    )
    parser.add_argument(
        "--public-key-base64",
        default=None,
        help="可选：校验私钥对应的预期 Base64 32 字节公钥",
    )
    parser.add_argument(
        "--max-recipe-size",
        type=int,
        default=DEFAULT_MAX_RECIPE_BYTES,
        help=f"单条 Recipe 最大字节数（默认 {DEFAULT_MAX_RECIPE_BYTES}）",
    )
    parser.add_argument(
        "--max-bundle-size",
        type=int,
        default=DEFAULT_MAX_BUNDLE_BYTES,
        help=f"recipes-bundle.json 最大字节数（默认 {DEFAULT_MAX_BUNDLE_BYTES}）",
    )
    parser.add_argument(
        "--check-only",
        action="store_true",
        help="仅校验 Recipe 合法性与匹配冲突，不写出产物",
    )
    parser.add_argument(
        "--allow-unsigned",
        action="store_true",
        help="允许无私钥时跳过签名（仅用于本地调试）",
    )
    parser.add_argument(
        "--generate-keypair",
        action="store_true",
        help="生成一对新的 Ed25519 Base64 密钥并退出",
    )
    return parser.parse_args(argv)


if __name__ == "__main__":
    sys.exit(build_catalog(parse_args()))
