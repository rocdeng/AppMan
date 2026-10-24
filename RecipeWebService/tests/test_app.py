import contextlib
import io
import json
import sqlite3
import tempfile
import threading
import unittest
from pathlib import Path
from urllib.request import Request, urlopen

from RecipeWebService.app import (
    GENERATION_SCHEMA_PATH,
    RecipeGenerator,
    RecipeHTTPServer,
    RecipeRepository,
    RecipeRequest,
    RecipeService,
    RecipeValidationError,
    make_handler,
    normalize_recipe,
    validate_recipe,
)


def make_recipe(
    recipe_id: str = "com.example.demo",
    name: str = "Demo",
    bundle_id: str | None = "com.example.demo",
    source: dict | None = None,
) -> dict:
    return {
        "schemaVersion": 2,
        "id": recipe_id,
        "name": name,
        "revision": 1,
        "baseRevision": None,
        "notes": "测试规则",
        "match": {
            "bundleIdentifier": bundle_id,
            "appName": name,
            "teamIdentifier": None,
        },
        "installedVersion": None,
        "source": source
        or {
            "type": "html",
            "checks": [{"url": "https://example.com/releases", "pattern": "version ([0-9.]+)"}],
            "select": "first",
            "download": None,
        },
        "packageURL": None,
        "updatePageURL": "https://example.com/download",
    }


SOURCES = {
    "githubRelease": {
        "type": "githubRelease",
        "repo": "example/demo",
        "tagPattern": None,
        "asset": {"arm64": "arm64\\.dmg$", "x86_64": "x64\\.dmg$"},
    },
    "sparkle": {"type": "sparkle", "feedURL": "https://example.com/appcast.xml", "asset": None},
    "electronUpdater": {
        "type": "electronUpdater",
        "url": "https://example.com/latest-mac.yml",
        "asset": None,
    },
    "json": {
        "type": "json",
        "url": "https://example.com/latest.json",
        "version": "Releases[Platform=MacOS].ProductVersion",
        "versionPattern": "^([0-9.]+)",
        "download": "data.url",
    },
    "homebrewCask": {"type": "homebrewCask", "token": "demo"},
    "redirect": {
        "type": "redirect",
        "url": "https://example.com/download/latest",
        "versionPattern": None,
    },
    "html": {
        "type": "html",
        "checks": [{"url": "https://example.com/download", "pattern": "Demo-([0-9.]+)\\.dmg"}],
        "select": "max",
        "download": {
            "url": "https://example.com/download/{version}",
            "pattern": "(https://example\\.com/Demo-[0-9.]+\\.dmg)",
        },
    },
    "none": {"type": "none", "reason": "noPublicChannel"},
}


class StubGenerator(RecipeGenerator):
    def __init__(self, recipe: dict):
        self.recipe = recipe
        self.calls: list[RecipeRequest] = []

    def generate(self, request: RecipeRequest) -> dict:
        self.calls.append(request)
        return self.recipe


class RecipeRepositoryTests(unittest.TestCase):
    def test_existing_path_only_database_is_migrated(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            database = root / "recipes.sqlite3"
            built_in.mkdir()
            generated.mkdir()
            (built_in / "demo.json").write_text(
                json.dumps(make_recipe()), encoding="utf-8"
            )
            with sqlite3.connect(database) as connection:
                connection.execute(
                    """
                    CREATE TABLE recipes (
                        id TEXT PRIMARY KEY,
                        name TEXT NOT NULL,
                        normalized_name TEXT NOT NULL,
                        bundle_identifier TEXT,
                        normalized_bundle_identifier TEXT,
                        official_host TEXT,
                        source TEXT NOT NULL,
                        source_path TEXT NOT NULL,
                        updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
                    )
                    """
                )

            repository = RecipeRepository([built_in], generated, database)
            result = repository.find(RecipeRequest("Demo", "com.example.demo", None))

            self.assertIsNotNone(result)
            with sqlite3.connect(database) as connection:
                stored_json = connection.execute(
                    "SELECT recipe_json FROM recipes WHERE id = ?",
                    ("com.example.demo",),
                ).fetchone()[0]
            self.assertEqual(json.loads(stored_json), make_recipe())

    def test_database_stores_recipe_path_and_json_body(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            recipe_path = built_in / "demo.json"
            recipe_path.write_text(json.dumps(make_recipe()), encoding="utf-8")

            repository = RecipeRepository([built_in], generated)
            with sqlite3.connect(repository.database_path) as connection:
                columns = {
                    row[1] for row in connection.execute("PRAGMA table_info(recipes)")
                }
                stored_path = connection.execute(
                    "SELECT source_path FROM recipes WHERE id = ?",
                    ("com.example.demo",),
                ).fetchone()[0]
                stored_file_name = connection.execute(
                    "SELECT file_name FROM recipes WHERE id = ?",
                    ("com.example.demo",),
                ).fetchone()[0]
                stored_json = connection.execute(
                    "SELECT recipe_json FROM recipes WHERE id = ?",
                    ("com.example.demo",),
                ).fetchone()[0]

            self.assertIn("recipe_json", columns)
            self.assertEqual(stored_path, str(recipe_path))
            self.assertEqual(stored_file_name, "demo.json")
            self.assertEqual(json.loads(stored_json), make_recipe())

    def test_missing_json_file_is_restored_from_database_body(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            generated = root / "generated"
            database = root / "recipes.sqlite3"
            repository = RecipeRepository([], generated, database)
            missing_path = root / "cdn" / "demo.json"
            recipe = make_recipe()
            with repository._connect() as connection:
                repository._upsert(connection, recipe, missing_path, "generated")

            restored_repository = RecipeRepository([], generated, database)
            record = restored_repository.find(
                RecipeRequest("Demo", "com.example.demo", None)
            )

            self.assertIsNotNone(record)
            self.assertTrue(missing_path.is_file())
            self.assertEqual(json.loads(missing_path.read_text()), recipe)

    def test_query_uses_database_without_rescanning_or_rereading_files(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            recipe_path = built_in / "demo.json"
            recipe_path.write_text(
                json.dumps(make_recipe()), encoding="utf-8"
            )
            repository = RecipeRepository([built_in], generated)
            repository._read_directory = lambda *_: self.fail("查询时不应扫描目录")
            recipe_path.write_text("{broken", encoding="utf-8")

            result = repository.find(RecipeRequest("Demo", "com.example.demo", None))

            self.assertIsNotNone(result)

    def test_bundle_identifier_has_priority_over_name(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            (built_in / "demo.json").write_text(
                json.dumps(make_recipe()), encoding="utf-8"
            )

            repository = RecipeRepository([built_in], generated)
            result = repository.find(
                RecipeRequest("Wrong Name", "com.example.demo", None)
            )

            self.assertIsNotNone(result)
            self.assertEqual(result.recipe["id"], "com.example.demo")

    def test_generated_recipe_overrides_built_in_recipe_with_same_id(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            (built_in / "demo.json").write_text(
                json.dumps(make_recipe(name="Old Demo")), encoding="utf-8"
            )
            (generated / "demo.json").write_text(
                json.dumps(make_recipe(name="New Demo")), encoding="utf-8"
            )

            recipes = RecipeRepository([built_in], generated).load()

            self.assertEqual(len(recipes), 1)
            self.assertEqual(recipes[0].recipe["name"], "New Demo")
            self.assertEqual(recipes[0].source, "generated")

    def test_name_and_website_can_match_without_bundle_identifier(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            recipe = make_recipe(bundle_id=None)
            (built_in / "demo.json").write_text(json.dumps(recipe), encoding="utf-8")

            result = RecipeRepository([built_in], generated).find(
                RecipeRequest("demo", None, "https://www.example.com/products/demo")
            )

            self.assertIsNotNone(result)

    def test_name_does_not_hide_conflicting_bundle_identifier(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            (built_in / "demo.json").write_text(
                json.dumps(make_recipe()), encoding="utf-8"
            )

            result = RecipeRepository([built_in], generated).find(
                RecipeRequest("Demo", "com.example.other", None)
            )

            self.assertIsNone(result)


class RecipeValidationTests(unittest.TestCase):
    def test_valid_recipe_is_accepted_for_every_source_type(self) -> None:
        for name, source in SOURCES.items():
            with self.subTest(source=name):
                validate_recipe(make_recipe(source=source))

    def test_heuristic_source_is_rejected(self) -> None:
        source = {"type": "heuristic", "url": "https://example.com/download", "detector": None}
        with self.assertRaisesRegex(RecipeValidationError, "heuristic"):
            validate_recipe(make_recipe(source=source))

    def test_unknown_source_type_is_rejected(self) -> None:
        with self.assertRaises(RecipeValidationError):
            validate_recipe(make_recipe(source={"type": "magic"}))

    def test_schema_version_other_than_2_is_rejected(self) -> None:
        for version in (1, 3, None, "2", True):
            with self.subTest(version=version):
                recipe = make_recipe()
                recipe["schemaVersion"] = version
                with self.assertRaises(RecipeValidationError):
                    validate_recipe(recipe)

    def test_v1_recipe_is_rejected(self) -> None:
        v1 = {
            "id": "com.example.demo",
            "name": "Demo",
            "match": {"bundleIdentifier": "com.example.demo", "appName": "Demo", "officialHost": "example.com"},
            "checks": [],
            "download": None,
        }
        with self.assertRaises(RecipeValidationError):
            validate_recipe(v1)

    def test_invalid_top_level_fields_are_rejected(self) -> None:
        mutations = {
            "revision 0": ("revision", 0),
            "revision string": ("revision", "1"),
            "baseRevision set": ("baseRevision", 1),
            "notes number": ("notes", 3),
            "installedVersion": ("installedVersion", "marketingVersion"),
            "updatePageURL": ("updatePageURL", "ftp://example.com/app"),
            "packageURL": ("packageURL", "not a url"),
            "packageURL arch": ("packageURL", {"ppc": "https://example.com/a.dmg"}),
        }
        for label, (key, value) in mutations.items():
            with self.subTest(label):
                recipe = make_recipe()
                recipe[key] = value
                with self.assertRaises(RecipeValidationError):
                    validate_recipe(recipe)

    def test_match_requires_bundle_identifier_or_app_name(self) -> None:
        recipe = make_recipe()
        recipe["match"] = {"bundleIdentifier": None, "appName": None, "teamIdentifier": "ABCDE12345"}
        with self.assertRaises(RecipeValidationError):
            validate_recipe(recipe)
        recipe["match"] = {"bundleIdentifier": None, "appName": "Demo", "teamIdentifier": "ABCDE12345"}
        validate_recipe(recipe)

    def test_package_url_accepts_version_placeholder_and_arch_object(self) -> None:
        recipe = make_recipe()
        recipe["packageURL"] = {
            "arm64": "https://example.com/Demo-{version}-arm64.dmg",
            "x86_64": "https://example.com/Demo-{version}-x64.dmg",
        }
        validate_recipe(recipe)

    def test_invalid_regex_is_rejected(self) -> None:
        sources = {
            "html check": {**SOURCES["html"], "checks": [{"url": "https://example.com", "pattern": "([0-9"}]},
            "html download": {**SOURCES["html"], "download": {"url": None, "pattern": "(unclosed"}},
            "github asset": {**SOURCES["githubRelease"], "asset": "["},
            "github tagPattern": {**SOURCES["githubRelease"], "tagPattern": "("},
            "json versionPattern": {**SOURCES["json"], "versionPattern": "(["},
            "sparkle asset arch": {**SOURCES["sparkle"], "asset": {"arm64": "*bad", "x86_64": None}},
        }
        for label, source in sources.items():
            with self.subTest(label):
                with self.assertRaises(RecipeValidationError):
                    validate_recipe(make_recipe(source=source))

    def test_version_patterns_require_a_capture_group(self) -> None:
        sources = {
            "html check": {**SOURCES["html"], "checks": [{"url": "https://example.com", "pattern": "v[0-9.]+"}]},
            "html download": {**SOURCES["html"], "download": {"url": None, "pattern": "https://[^\"]+\\.dmg"}},
            "github tagPattern": {**SOURCES["githubRelease"], "tagPattern": "v[0-9.]+"},
            "json versionPattern": {**SOURCES["json"], "versionPattern": "[0-9.]+"},
            "redirect versionPattern": {**SOURCES["redirect"], "versionPattern": "[0-9.]+"},
        }
        for label, source in sources.items():
            with self.subTest(label):
                with self.assertRaises(RecipeValidationError):
                    validate_recipe(make_recipe(source=source))

    def test_asset_pattern_does_not_need_a_capture_group(self) -> None:
        validate_recipe(make_recipe(source={**SOURCES["sparkle"], "asset": "\\.dmg$"}))

    def test_source_urls_must_be_http(self) -> None:
        sources = {
            "sparkle": {**SOURCES["sparkle"], "feedURL": "file:///tmp/appcast.xml"},
            "electron": {**SOURCES["electronUpdater"], "url": "latest-mac.yml"},
            "json": {**SOURCES["json"], "url": {"arm64": "ftp://example.com/a.json"}},
            "redirect": {**SOURCES["redirect"], "url": ""},
            "html check": {**SOURCES["html"], "checks": [{"url": "example.com", "pattern": "([0-9.]+)"}]},
            "html download": {
                **SOURCES["html"],
                "download": {"url": "javascript:alert(1)", "pattern": "(.+)"},
            },
        }
        for label, source in sources.items():
            with self.subTest(label):
                with self.assertRaises(RecipeValidationError):
                    validate_recipe(make_recipe(source=source))

    def test_source_fields_are_validated(self) -> None:
        sources = {
            "github repo": {**SOURCES["githubRelease"], "repo": "not-a-repo"},
            "json empty version path": {**SOURCES["json"], "version": ""},
            "json empty download path": {**SOURCES["json"], "download": " "},
            "cask token": {**SOURCES["homebrewCask"], "token": "bad token"},
            "none reason": {"type": "none", "reason": "whatever"},
            "html select": {**SOURCES["html"], "select": "last"},
            "html empty checks": {**SOURCES["html"], "checks": []},
        }
        for label, source in sources.items():
            with self.subTest(label):
                with self.assertRaises(RecipeValidationError):
                    validate_recipe(make_recipe(source=source))

    def test_json_path_may_start_with_dollar(self) -> None:
        validate_recipe(make_recipe(source={**SOURCES["json"], "version": "$.data.version", "download": None}))

    def test_arch_object_nulls_are_stripped_before_saving(self) -> None:
        recipe = make_recipe(
            source={
                **SOURCES["githubRelease"],
                "asset": {"arm64": "arm64\\.dmg$", "x86_64": None, "default": None},
            }
        )
        recipe["packageURL"] = {"arm64": "https://example.com/a.dmg", "x86_64": None, "default": None}

        normalized = normalize_recipe(recipe)

        self.assertEqual(normalized["source"]["asset"], {"arm64": "arm64\\.dmg$"})
        self.assertEqual(normalized["packageURL"], {"arm64": "https://example.com/a.dmg"})
        self.assertIsNone(normalized["source"]["tagPattern"])
        validate_recipe(normalized)

    def test_normalize_covers_html_checks_and_download(self) -> None:
        source = {
            "type": "html",
            "checks": [
                {
                    "url": {"arm64": "https://example.com/arm", "x86_64": None, "default": None},
                    "pattern": {"arm64": "a([0-9.]+)", "x86_64": None, "default": "b([0-9.]+)"},
                }
            ],
            "select": "first",
            "download": {
                "url": {"arm64": None, "x86_64": None, "default": None},
                "pattern": {"arm64": "(https://example.com/a.dmg)", "x86_64": None, "default": None},
            },
        }

        normalized = normalize_recipe(make_recipe(source=source))

        check = normalized["source"]["checks"][0]
        self.assertEqual(check["url"], {"arm64": "https://example.com/arm"})
        self.assertEqual(check["pattern"], {"arm64": "a([0-9.]+)", "default": "b([0-9.]+)"})
        self.assertIsNone(normalized["source"]["download"]["url"])
        self.assertEqual(
            normalized["source"]["download"]["pattern"], {"arm64": "(https://example.com/a.dmg)"}
        )
        validate_recipe(normalized)

    def test_arch_object_with_only_nulls_is_not_accepted_for_required_fields(self) -> None:
        source = {
            **SOURCES["sparkle"],
            "feedURL": {"arm64": None, "x86_64": None, "default": None},
        }
        with self.assertRaises(RecipeValidationError):
            validate_recipe(normalize_recipe(make_recipe(source=source)))

    def test_unnormalized_arch_null_is_rejected_by_validator(self) -> None:
        recipe = make_recipe()
        recipe["packageURL"] = {"arm64": "https://example.com/a.dmg", "x86_64": None}
        with self.assertRaises(RecipeValidationError):
            validate_recipe(recipe)

    def test_request_website_must_match_a_recipe_host(self) -> None:
        request = RecipeRequest("Demo", "com.example.demo", "https://other.org/demo")
        with self.assertRaisesRegex(RecipeValidationError, "官网"):
            validate_recipe(make_recipe(), request=request)

    def test_request_website_matches_source_host(self) -> None:
        recipe = make_recipe(source=SOURCES["sparkle"])
        recipe["updatePageURL"] = None
        validate_recipe(recipe, RecipeRequest("Demo", None, "https://www.example.com/demo"))

    def test_request_website_matches_github_for_github_release(self) -> None:
        recipe = make_recipe(source=SOURCES["githubRelease"])
        recipe["updatePageURL"] = None
        validate_recipe(recipe, RecipeRequest("Demo", None, "https://github.com/example/demo"))

    def test_generated_recipe_must_not_invent_team_identifier(self) -> None:
        recipe = make_recipe()
        recipe["match"]["teamIdentifier"] = "ABCDE12345"
        with self.assertRaises(RecipeValidationError):
            validate_recipe(recipe, RecipeRequest("Demo", "com.example.demo", None))


class RecipeSchemaTests(unittest.TestCase):
    def setUp(self) -> None:
        self.schema = json.loads(GENERATION_SCHEMA_PATH.read_text(encoding="utf-8"))

    def test_every_object_is_strict(self) -> None:
        def walk(node: object) -> None:
            if isinstance(node, dict):
                if "properties" in node:
                    self.assertIs(node.get("additionalProperties"), False)
                    self.assertEqual(sorted(node["required"]), sorted(node["properties"]))
                for value in node.values():
                    walk(value)
            elif isinstance(node, list):
                for value in node:
                    walk(value)

        walk(self.schema)

    def test_source_variants_exclude_heuristic(self) -> None:
        types = [
            variant["properties"]["type"]["enum"][0]
            for variant in self.schema["properties"]["source"]["anyOf"]
        ]
        self.assertEqual(
            sorted(types),
            sorted(SOURCES),
        )

    def test_top_level_keys_match_swift_coding_keys(self) -> None:
        self.assertEqual(
            set(self.schema["required"]),
            {
                "schemaVersion", "id", "name", "revision", "baseRevision", "notes",
                "match", "installedVersion", "source", "packageURL", "updatePageURL",
            },
        )

    def test_full_null_shaped_recipe_matches_schema_and_normalizes(self) -> None:
        try:
            import jsonschema
        except ImportError:
            self.skipTest("jsonschema 未安装")
        recipe = make_recipe(
            source={
                "type": "sparkle",
                "feedURL": {"arm64": "https://example.com/arm.xml", "x86_64": None, "default": None},
                "asset": None,
            }
        )
        jsonschema.validate(recipe, self.schema)
        normalized = normalize_recipe(recipe)
        self.assertEqual(normalized["source"]["feedURL"], {"arm64": "https://example.com/arm.xml"})
        validate_recipe(normalized)


class RecipeFileScanTests(unittest.TestCase):
    def test_invalid_files_are_skipped_during_directory_scan(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            (built_in / "good.json").write_text(json.dumps(make_recipe()), encoding="utf-8")
            v1 = make_recipe(recipe_id="com.example.old", name="Old", bundle_id="com.example.old")
            v1["schemaVersion"] = 1
            (built_in / "old.json").write_text(json.dumps(v1), encoding="utf-8")
            (built_in / "broken.json").write_text("{broken", encoding="utf-8")
            heuristic = make_recipe(
                recipe_id="com.example.h", name="H", bundle_id="com.example.h",
                source={"type": "heuristic", "url": "https://example.com", "detector": None},
            )
            (generated / "heuristic.json").write_text(json.dumps(heuristic), encoding="utf-8")

            with contextlib.redirect_stderr(io.StringIO()):
                recipes = RecipeRepository([built_in], generated).load()

            self.assertEqual([record.recipe["id"] for record in recipes], ["com.example.demo"])

    def test_database_summary_has_website_host(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            built_in.mkdir()
            (built_in / "demo.json").write_text(json.dumps(make_recipe()), encoding="utf-8")

            record = RecipeRepository([built_in], root / "generated").find(
                RecipeRequest("Demo", "com.example.demo", None)
            )

            self.assertEqual(record.summary()["websiteHost"], "example.com")
            self.assertNotIn("officialHost", record.summary())

    def test_website_search_compares_hosts_from_recipe_urls(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            built_in.mkdir()
            recipe = make_recipe(bundle_id=None, source=SOURCES["sparkle"])
            recipe["updatePageURL"] = "https://download.example.org/demo"
            (built_in / "demo.json").write_text(json.dumps(recipe), encoding="utf-8")
            repository = RecipeRepository([built_in], root / "generated")

            self.assertIsNotNone(repository.find(RecipeRequest("Demo", None, "https://example.com")))
            self.assertIsNotNone(repository.find(RecipeRequest("Demo", None, "https://example.org")))
            self.assertIsNone(repository.find(RecipeRequest("Demo", None, "https://unrelated.net")))

    def test_legacy_database_with_official_host_column_is_migrated(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            database = root / "recipes.sqlite3"
            built_in.mkdir()
            v2 = make_recipe()
            v1 = {
                "id": "com.example.old",
                "name": "Old",
                "match": {"bundleIdentifier": "com.example.old", "officialHost": "old.example"},
                "checks": [],
                "download": None,
            }
            (built_in / "demo.json").write_text(json.dumps(v2), encoding="utf-8")
            with sqlite3.connect(database) as connection:
                connection.execute(
                    """
                    CREATE TABLE recipes (
                        id TEXT PRIMARY KEY,
                        name TEXT NOT NULL,
                        normalized_name TEXT NOT NULL,
                        bundle_identifier TEXT,
                        normalized_bundle_identifier TEXT,
                        official_host TEXT,
                        source TEXT NOT NULL CHECK (source IN ('built-in', 'generated')),
                        source_path TEXT NOT NULL,
                        file_name TEXT NOT NULL,
                        recipe_json TEXT NOT NULL,
                        updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
                    )
                    """
                )
                connection.execute(
                    "CREATE INDEX recipes_official_host_idx ON recipes(official_host)"
                )
                for recipe, host in ((v1, "old.example"), (v2, "stale.example")):
                    connection.execute(
                        """
                        INSERT INTO recipes (
                            id, name, normalized_name, bundle_identifier,
                            normalized_bundle_identifier, official_host, source,
                            source_path, file_name, recipe_json
                        ) VALUES (?, ?, ?, ?, ?, ?, 'built-in', ?, 'demo.json', ?)
                        """,
                        (
                            recipe["id"], recipe["name"], recipe["name"].casefold(),
                            recipe["match"]["bundleIdentifier"],
                            recipe["match"]["bundleIdentifier"],
                            host, str(built_in / "demo.json"), json.dumps(recipe),
                        ),
                    )

            repository = RecipeRepository([built_in], generated, database)

            self.assertIsNone(repository.find(RecipeRequest("Old", "com.example.old", None)))
            record = repository.find(RecipeRequest("Demo", "com.example.demo", "https://example.com"))
            self.assertIsNotNone(record)
            self.assertIsNone(repository.find(RecipeRequest("Demo", None, "https://stale.example")))


class RecipeServiceTests(unittest.TestCase):
    def test_resolve_returns_existing_recipe_without_generation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            built_in = root / "built-in"
            generated = root / "generated"
            built_in.mkdir()
            generated.mkdir()
            recipe = make_recipe()
            (built_in / "demo.json").write_text(json.dumps(recipe), encoding="utf-8")
            generator = StubGenerator(make_recipe(name="Generated"))
            service = RecipeService(RecipeRepository([built_in], generated), generator)

            result = service.resolve(RecipeRequest("Demo", "com.example.demo", None))

            self.assertFalse(result.generated)
            self.assertEqual(generator.calls, [])

    def test_resolve_generates_validates_and_persists_missing_recipe(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            generated = root / "generated"
            recipe = make_recipe()
            generator = StubGenerator(recipe)
            service = RecipeService(RecipeRepository([], generated), generator)

            result = service.resolve(
                RecipeRequest("Demo", "com.example.demo", "https://example.com")
            )

            self.assertTrue(result.generated)
            self.assertEqual(result.record.recipe, recipe)
            saved_files = list(generated.glob("*.json"))
            self.assertEqual(len(saved_files), 1)
            self.assertEqual(json.loads(saved_files[0].read_text()), recipe)

    def test_rejects_generated_recipe_that_does_not_match_request(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            generated = Path(directory) / "generated"
            generator = StubGenerator(
                make_recipe(recipe_id="com.other", name="Other", bundle_id="com.other")
            )
            service = RecipeService(RecipeRepository([], generated), generator)

            with self.assertRaises(RecipeValidationError):
                service.resolve(RecipeRequest("Demo", "com.example.demo", None))

            self.assertFalse(generated.exists())

    def test_generated_arch_nulls_are_stripped_in_saved_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            generated = Path(directory) / "generated"
            recipe = make_recipe(
                source={
                    **SOURCES["githubRelease"],
                    "asset": {"arm64": "arm64\\.dmg$", "x86_64": None, "default": None},
                }
            )
            recipe["packageURL"] = {"arm64": None, "x86_64": None, "default": None}
            service = RecipeService(RecipeRepository([], generated), StubGenerator(recipe))

            result = service.resolve(RecipeRequest("Demo", "com.example.demo", None))

            saved = json.loads(next(generated.glob("*.json")).read_text())
            self.assertEqual(saved["source"]["asset"], {"arm64": "arm64\\.dmg$"})
            self.assertIsNone(saved["packageURL"])
            self.assertEqual(saved, result.record.recipe)

    def test_rejects_generated_v1_and_heuristic_recipes(self) -> None:
        v1 = make_recipe()
        v1["schemaVersion"] = 1
        heuristic = make_recipe(source={"type": "heuristic", "url": "https://example.com", "detector": "webPage"})
        for label, recipe in (("v1", v1), ("heuristic", heuristic)):
            with self.subTest(label), tempfile.TemporaryDirectory() as directory:
                generated = Path(directory) / "generated"
                service = RecipeService(RecipeRepository([], generated), StubGenerator(recipe))
                with self.assertRaises(RecipeValidationError):
                    service.resolve(RecipeRequest("Demo", "com.example.demo", None))
                self.assertEqual(list(generated.glob("*.json")), [])

    def test_rejects_generated_recipe_with_mismatched_website(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            generated = Path(directory) / "generated"
            service = RecipeService(RecipeRepository([], generated), StubGenerator(make_recipe()))

            with self.assertRaises(RecipeValidationError):
                service.resolve(RecipeRequest("Demo", "com.example.demo", "https://other.org"))

            self.assertEqual(list(generated.glob("*.json")), [])

    def test_app_name_is_required(self) -> None:
        with self.assertRaises(RecipeValidationError):
            RecipeRequest.from_mapping({"appName": "  "})


class RecipeHTTPTests(unittest.TestCase):
    def test_search_resolve_and_download(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            generated = Path(directory) / "generated"
            service = RecipeService(
                RecipeRepository([], generated), StubGenerator(make_recipe())
            )
            server = RecipeHTTPServer(("127.0.0.1", 0), make_handler(service))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            base_url = f"http://127.0.0.1:{server.server_port}"
            try:
                with urlopen(f"{base_url}/api/recipes/search?appName=Demo") as response:
                    self.assertEqual(json.load(response), {"found": False})

                request = Request(
                    f"{base_url}/api/recipes/resolve",
                    data=json.dumps(
                        {"appName": "Demo", "bundleId": "com.example.demo"}
                    ).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urlopen(request) as response:
                    self.assertEqual(response.status, 201)
                    payload = json.load(response)
                self.assertTrue(payload["generated"])
                self.assertEqual(payload["downloadURL"], "/recipes/com.example.demo-adb2f015.json")

                with urlopen(base_url + payload["downloadURL"]) as response:
                    downloaded = json.load(response)
                self.assertEqual(downloaded["id"], "com.example.demo")
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
