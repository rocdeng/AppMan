#!/usr/bin/env python3
"""复现 UpdateRecipeRunner 的匹配与抓取逻辑，用于本地验证 UpdateRecipes 规则。

用法：
  python3 Scripts/recipe_probe.py                 # 检查所有 recipe
  python3 Scripts/recipe_probe.py claude lark     # 只检查指定 recipe 文件名片段
  python3 Scripts/recipe_probe.py --status manual # 只检查缓存中处于某类状态的 App
"""

from __future__ import annotations

import json
import os
import re
import ssl
import sys
import urllib.request
from functools import cmp_to_key
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
RECIPE_DIR = REPO / "Resources" / "UpdateRecipes"
CACHE = Path.home() / "Library/Application Support/AppMan/apps-cache.json"
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


def fetch(url: str, timeout: int = 30) -> str:
    request = urllib.request.Request(url, headers={"User-Agent": "AppMan"})
    with urllib.request.urlopen(request, timeout=timeout, context=CTX) as response:
        return response.read().decode("utf-8", errors="replace")


# --- 版本号比较：模拟 NSString.compare(options: .numeric) ---
def split_numeric(value: str):
    return [int(part) if part.isdigit() else part for part in re.findall(r"\d+|\D+", value)]


def numeric_cmp(first: str, second: str) -> int:
    left, right = split_numeric(first), split_numeric(second)
    for a, b in zip(left, right):
        if a == b:
            continue
        if isinstance(a, int) and isinstance(b, int):
            return -1 if a < b else 1
        return -1 if str(a) < str(b) else 1
    return (len(left) > len(right)) - (len(left) < len(right))


def max_version(versions):
    return max(versions, key=cmp_to_key(numeric_cmp)) if versions else None


PACKAGE_EXTENSIONS = {"dmg", "pkg", "zip"}


def is_package_url(url: str) -> bool:
    path = url.split("?")[0].split("#")[0].lower()
    return path.rsplit(".", 1)[-1] in PACKAGE_EXTENSIONS if "." in path else False


def extract_versions(text: str, extract: dict):
    pattern = extract["pattern"]
    group = extract.get("versionGroup", 1)
    try:
        regex = re.compile(pattern)
    except re.error as error:
        return [], f"正则无效: {error}"
    found = []
    for match in regex.finditer(text):
        if match.re.groups >= group:
            value = match.group(group)
            if value:
                found.append(value)
    return found, None


def explicit_download(recipe: dict, version: str):
    download = recipe.get("download")
    if not download:
        return None, "recipe 未定义 download"
    if download.get("url"):
        return download["url"], None
    source = download.get("sourceURL")
    if not source and download.get("sourceURLTemplate"):
        source = download["sourceURLTemplate"].replace("{version}", version)
    pattern = download.get("pattern")
    if not source or not pattern:
        return None, "download 缺少 sourceURL/pattern"
    try:
        text = fetch(source)
    except Exception as error:  # noqa: BLE001
        return None, f"download 源抓取失败: {error}"
    group = download.get("urlGroup", 1)
    candidates = []
    for match in re.finditer(pattern, text):
        if match.re.groups >= group:
            raw = match.group(group).replace("&amp;", "&")
            if raw.startswith("//"):
                raw = "https:" + raw
            elif raw.startswith("/"):
                root = re.match(r"https?://[^/]+", source)
                raw = (root.group(0) if root else "") + raw
            candidates.append(raw)
    if not candidates:
        return None, "download 正则未命中"
    forms = {version, version.replace(".", "_"), version.replace(".", "")}

    def score(candidate: str) -> int:
        name = candidate.rsplit("/", 1)[-1].lower()
        value = 0
        if any(form.lower() in name for form in forms):
            value += 20
        if any(key in name for key in ("arm64", "aarch64", "universal", "apple-silicon")):
            value += 40
        elif any(key in name for key in ("x64", "x86_64", "amd64", "intel")):
            value -= 30
        if name.endswith(".dmg"):
            value += 2
        return value

    return max(candidates, key=score), None


def run_recipe(recipe: dict):
    versions = []
    notes = []
    for check in recipe.get("checks", []):
        url = check["url"]
        try:
            text = fetch(url)
        except Exception as error:  # noqa: BLE001
            notes.append(f"抓取失败 {url} -> {error}")
            continue
        found, problem = extract_versions(text, check["extract"])
        if problem:
            notes.append(f"{url} -> {problem}")
        elif not found:
            notes.append(f"{url} -> 正则未命中")
        versions.extend(found)
    latest = max_version(versions)
    package = None
    if latest:
        package, problem = explicit_download(recipe, latest)
        if problem:
            notes.append(problem)
    return latest, package, notes


def load_recipes():
    recipes = []
    for path in sorted(RECIPE_DIR.glob("*.json")):
        recipes.append((path, json.loads(path.read_text())))
    return recipes


def load_apps():
    if not CACHE.exists():
        return []
    return json.loads(CACHE.read_text())["apps"]


def match(recipe: dict, app: dict) -> bool:
    criteria = recipe.get("match", {})
    bundle = criteria.get("bundleIdentifier")
    if bundle and bundle != app.get("bundleIdentifier"):
        return False
    name = criteria.get("appName")
    if name and name.lower() != app.get("name", "").lower():
        return False
    return bool(bundle or name)


def main() -> None:
    argv = sys.argv[1:]
    status_filter = None
    if "--status" in argv:
        index = argv.index("--status")
        status_filter = argv[index + 1]
        del argv[index : index + 2]
    args = [arg for arg in argv if not arg.startswith("--")]

    recipes = load_recipes()
    apps = load_apps()

    if status_filter:
        wanted = set()
        for app in apps:
            status = app.get("updateStatus")
            key = list(status.keys())[0] if isinstance(status, dict) else status
            if key == status_filter:
                wanted.add(app.get("bundleIdentifier"))
                wanted.add(app.get("name", "").lower())
        recipes = [
            (path, recipe)
            for path, recipe in recipes
            if recipe.get("match", {}).get("bundleIdentifier") in wanted
            or (recipe.get("match", {}).get("appName") or "").lower() in wanted
        ]

    if args:
        recipes = [(path, recipe) for path, recipe in recipes if any(arg in path.name for arg in args)]

    for path, recipe in recipes:
        installed = None
        source = recipe.get("installedVersionSource") or "shortVersion"
        for app in apps:
            if match(recipe, app):
                installed = app.get(source)
                break
        latest, package, notes = run_recipe(recipe)
        verdict = "?"
        if latest and installed:
            verdict = "有更新" if numeric_cmp(latest, installed) > 0 else "最新"
        elif latest:
            verdict = "已取到版本"
        else:
            verdict = "失败"
        print(f"[{verdict}] {path.name}: 已装={installed} 最新={latest}")
        if package:
            print(f"    包: {package}{'' if is_package_url(package) else '  (非安装包扩展名)'}")
        for note in notes:
            print(f"    - {note}")


if __name__ == "__main__":
    main()
