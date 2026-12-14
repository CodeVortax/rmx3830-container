#!/usr/bin/env python3
"""Minimal draft-07 validator for this repo's two schemas.

Why not jsonschema from PyPI: it pulls rpds-py, which needs a Rust toolchain
and does not build inside Termux. This project is meant to be developed on the
phone it targets, so CI must not depend on a wheel that cannot be built there.

Supports exactly the keywords used by config/*.schema.json:
  $ref (#/definitions/...), type, enum, oneOf, required, properties,
  patternProperties, additionalProperties (bool or schema), items, minItems,
  minProperties, minLength, pattern, minimum.

Anything outside that set is a hard error, not a silent pass - a schema we
cannot fully check must fail loudly.

Usage:
  validate.py <schema.json> <instance.json|instance.yml> [...]
Exit: 0 valid, 1 invalid, 2 usage/unsupported keyword.
"""
import json
import re
import sys

try:
    import yaml
except ImportError:  # pragma: no cover - yaml is optional for .json instances
    yaml = None

SUPPORTED = {
    "$schema", "$id", "title", "description", "definitions",
    "$ref", "type", "enum", "oneOf", "required", "properties",
    "patternProperties", "additionalProperties", "items", "minItems",
    "minProperties", "minLength", "pattern", "minimum", "not",
}

TYPES = {
    "object": dict,
    "array": list,
    "string": str,
    "integer": int,
    "number": (int, float),
    "boolean": bool,
    "null": type(None),
}


class Invalid(Exception):
    pass


def check_keywords(schema, path="<root>"):
    """Refuse to validate against a schema using keywords we don't implement."""
    if not isinstance(schema, dict):
        return
    for k, v in schema.items():
        if k not in SUPPORTED:
            raise SystemExit(
                f"{path}: unsupported schema keyword {k!r} - extend validate.py "
                f"or the schema check is not trustworthy"
            )
        if k in ("properties", "definitions", "patternProperties"):
            for sub, subschema in (v or {}).items():
                check_keywords(subschema, f"{path}/{k}/{sub}")
        elif k in ("additionalProperties", "items"):
            check_keywords(v, f"{path}/{k}")
        elif k == "not":
            check_keywords(v, f"{path}/not")
        elif k == "oneOf":
            for i, sub in enumerate(v):
                check_keywords(sub, f"{path}/oneOf/{i}")


def resolve(root, ref):
    if not ref.startswith("#/"):
        raise SystemExit(f"only local refs supported, got {ref!r}")
    node = root
    for part in ref[2:].split("/"):
        node = node[part]
    return node


def is_type(value, name):
    if name == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if name == "boolean":
        return isinstance(value, bool)
    if name == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if name == "string":
        # YAML 1.1 turns bare `unknown` into a string, but a schema branch like
        # {"enum": ["unknown"]} must not also be satisfied by the bool `True`
        # being coerced - and conversely a str must never match {"type":
        # ["boolean"]} via Python's bool/int inheritance. Keep these strict.
        return isinstance(value, str)
    expected = TYPES[name]
    return isinstance(value, expected)


def validate(root, schema, value, path="$"):
    if "$ref" in schema:
        return validate(root, resolve(root, schema["$ref"]), value, path)

    if "type" in schema:
        types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(is_type(value, t) for t in types):
            raise Invalid(f"{path}: expected type {types}, got {type(value).__name__}")

    if "enum" in schema and value not in schema["enum"]:
        raise Invalid(f"{path}: {value!r} not in {schema['enum']}")

    if "minimum" in schema and isinstance(value, (int, float)) and value < schema["minimum"]:
        raise Invalid(f"{path}: {value} < minimum {schema['minimum']}")

    if "not" in schema:
        # draft-07: `not` fails when the subschema *matches*.
        try:
            validate(root, schema["not"], value, path)
        except Invalid:
            pass
        else:
            raise Invalid(f"{path}: {value!r} must not match {schema['not']}")

    if isinstance(value, str):
        if "minLength" in schema and len(value) < schema["minLength"]:
            raise Invalid(f"{path}: shorter than {schema['minLength']}")
        if "pattern" in schema and not re.search(schema["pattern"], value):
            raise Invalid(f"{path}: {value!r} does not match /{schema['pattern']}/")

    if "oneOf" in schema:
        matched = 0
        errors = []
        for sub in schema["oneOf"]:
            try:
                validate(root, sub, value, path)
                matched += 1
            except Invalid as e:
                errors.append(str(e))
        if matched != 1:
            raise Invalid(f"{path}: matched {matched} of oneOf (need exactly 1): {errors}")
    if isinstance(value, dict):
        for req in schema.get("required", []):
            if req not in value:
                raise Invalid(f"{path}: missing required property {req!r}")
        props = schema.get("properties", {})
        patprops = schema.get("patternProperties", {})
        for k, v in value.items():
            handled = False
            if k in props:
                validate(root, props[k], v, f"{path}.{k}")
                handled = True
            for pat, subschema in patprops.items():
                if re.search(pat, k):
                    validate(root, subschema, v, f"{path}.{k}")
                    handled = True
            if not handled:
                add = schema.get("additionalProperties", True)
                if add is False:
                    raise Invalid(f"{path}: unexpected property {k!r}")
                if isinstance(add, dict):
                    validate(root, add, v, f"{path}.{k}")
        if "minProperties" in schema and len(value) < schema["minProperties"]:
            raise Invalid(f"{path}: needs >= {schema['minProperties']} properties")

    if isinstance(value, list):
        if "minItems" in schema and len(value) < schema["minItems"]:
            raise Invalid(f"{path}: needs >= {schema['minItems']} items")
        if "items" in schema:
            for i, item in enumerate(value):
                validate(root, schema["items"], item, f"{path}[{i}]")


def load(path):
    with open(path, "r", encoding="utf-8") as f:
        if path.endswith((".yml", ".yaml")):
            if yaml is None:
                raise SystemExit(f"{path}: PyYAML not available")
            return yaml.safe_load(f)
        return json.load(f)


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    schema_path, instances = argv[1], argv[2:]
    schema = load(schema_path)
    check_keywords(schema)
    bad = 0
    for inst in instances:
        try:
            validate(schema, schema, load(inst))
            print(f"  valid    {inst}")
        except Invalid as e:
            print(f"  INVALID  {inst}\n           {e}")
            bad += 1
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
