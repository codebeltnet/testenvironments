"""Verify, assemble and open BuildKit OCI exports without changing image blobs."""
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

INDEX = "application/vnd.oci.image.index.v1+json"
MANIFEST = "application/vnd.oci.image.manifest.v1+json"
ARCHITECTURES = {"amd64", "arm64"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as stream:
        return "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest()


def encode(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def index(manifests):
    return {"schemaVersion": 2, "mediaType": INDEX, "manifests": manifests}


def extract(archive, layout):
    seen = set()
    with tarfile.open(archive, "r:") as source:
        for member in source:
            if member.isdir() and member.name in ("blobs", "blobs/sha256"):
                continue
            name = member.name
            require(member.isfile() and name not in seen and
                    (name in ("index.json", "oci-layout") or
                     re.fullmatch(r"blobs/sha256/[0-9a-f]{64}", name)),
                    f"Unexpected OCI archive entry: {name}")
            seen.add(name)
            path = layout / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with source.extractfile(member) as content, path.open("wb") as target:
                shutil.copyfileobj(content, target)
            if name.startswith("blobs/"):
                require(digest(path) == "sha256:" + path.name, f"Corrupt OCI blob: {name}")
    return json.loads((layout / "index.json").read_bytes())["manifests"]


def blob(layout, descriptor):
    value = descriptor["digest"]
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", value), f"Invalid digest: {value}")
    path = layout / "blobs" / "sha256" / value[7:]
    require(path.stat().st_size == descriptor["size"], f"Wrong blob size: {value}")
    return path


def verify(layout, descriptors, architectures, revision):
    images = {}
    attestations = {}
    for desc in descriptors:
        require(desc["mediaType"] == MANIFEST, "Expected an OCI image manifest")
        manifest = json.loads(blob(layout, desc).read_bytes())
        config = json.loads(blob(layout, manifest["config"]).read_bytes())
        for layer in manifest["layers"]:
            blob(layout, layer)
        annotations = desc.get("annotations", {})
        if annotations.get("vnd.docker.reference.type") == "attestation-manifest":
            subject = annotations["vnd.docker.reference.digest"]
            require(subject not in attestations, "Duplicate attestation manifest")
            attestations[subject] = {layer["annotations"]["in-toto.io/predicate-type"]
                                     for layer in manifest["layers"]}
            continue
        platform = desc["platform"]
        cpu = platform["architecture"]
        require(cpu in architectures and cpu not in images and
                platform["os"] == config["os"] == "linux" and config["architecture"] == cpu,
                f"Unexpected or duplicate platform: {platform}")
        require(config["config"]["Labels"]["org.opencontainers.image.revision"] == revision,
                "Image source revision mismatch")
        require(all(not re.search(r"password|credential|token|secret", entry.split("=", 1)[0], re.I)
                    for entry in config["config"]["Env"]), "Credential-like environment entry in image config")
        images[cpu] = (desc, manifest["config"]["digest"])
    require(set(images) == architectures, "Missing requested native platforms")
    require(set(attestations) == {desc["digest"] for desc, _ in images.values()},
            "Missing or unexpected manifest attestation")
    for predicates in attestations.values():
        require("https://spdx.dev/Document" in predicates and
                any(p.startswith("https://slsa.dev/provenance/") for p in predicates),
                "Expected both a BuildKit SBOM and provenance")
    return images


def native_descriptors(archive, layout):
    descriptors = extract(archive, layout)
    if len(descriptors) == 1 and descriptors[0]["mediaType"] == INDEX:
        return json.loads(blob(layout, descriptors[0]).read_bytes())["manifests"]
    return descriptors


def stage(archive, layout, cpu, revision):
    descriptors = native_descriptors(archive, layout)
    desc, config_digest = verify(layout, descriptors, {cpu}, revision)[cpu]
    desc["annotations"] = {"org.opencontainers.image.ref.name": "candidate"}
    (layout / "index.json").write_bytes(encode(index([desc])))
    print(config_digest)


def assemble(amd64, arm64, archive, revision):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        layout = root / "merged"
        (layout / "blobs" / "sha256").mkdir(parents=True)
        # Stage a clean copy of each original export and check both architectures.
        descriptors = []
        for cpu, source in (("amd64", amd64), ("arm64", arm64)):
            platform = root / cpu
            entries = native_descriptors(Path(source) / "image.tar", platform)
            verify(platform, entries, {cpu}, revision)
            descriptors.extend(entries)
            for path in (platform / "blobs" / "sha256").iterdir():
                target = layout / "blobs" / "sha256" / path.name
                if not target.exists():
                    path.replace(target)
        content = encode(index(descriptors))
        value = hashlib.sha256(content).hexdigest()
        (layout / "blobs" / "sha256" / value).write_bytes(content)
        (layout / "oci-layout").write_bytes(encode({"imageLayoutVersion": "1.0.0"}))
        (layout / "index.json").write_bytes(encode(index([{
            "mediaType": INDEX, "digest": "sha256:" + value, "size": len(content),
            "annotations": {"org.opencontainers.image.ref.name": "runner"},
        }])))
        with tarfile.open(archive, "w") as target:
            for path in sorted(layout.rglob("*")):
                if path.is_file():
                    target.add(path, arcname=path.relative_to(layout).as_posix())
        print("sha256:" + value)


def open_release(archive, layout, expected, revision):
    (desc,) = extract(archive, layout)
    require(desc["mediaType"] == INDEX and desc["digest"] == expected, "Unexpected release index")
    manifests = json.loads(blob(layout, desc).read_bytes())["manifests"]
    verify(layout, manifests, ARCHITECTURES, revision)


def verify_loaded(image, expected):
    with subprocess.Popen(["docker", "image", "save", image], stdout=subprocess.PIPE) as saved:
        found = False
        with tarfile.open(fileobj=saved.stdout, mode="r|") as archive:
            for entry in archive:
                if entry.name.removeprefix("./") in (
                    "blobs/sha256/" + expected[7:], expected[7:] + ".json"
                ):
                    content = archive.extractfile(entry).read()
                    found = hashlib.sha256(content).hexdigest() == expected[7:]
        require(saved.wait() == 0 and found, "Loaded config differs from the verified OCI image")


if __name__ == "__main__":
    operation, *args = sys.argv[1:]
    if operation == "stage":
        stage(Path(args[0]), Path(args[1]), *args[2:])
    elif operation == "assemble":
        assemble(*args)
    elif operation == "open":
        open_release(Path(args[0]), Path(args[1]), *args[2:])
    elif operation == "loaded":
        verify_loaded(*args)
    else:
        raise SystemExit(f"Unknown OCI operation: {operation}")
