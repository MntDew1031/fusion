#!/usr/bin/env python3
"""Preserve Docker's OCI blobs; normalize archive headers and select each architecture."""
import hashlib
import io
import json
import pathlib
import sys
import tarfile


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def package(source, destination):
    with tarfile.open(source) as archive:
        files = {item.name: archive.extractfile(item).read()
                 for item in archive if item.isfile()}

    def blob(descriptor):
        name = "blobs/sha256/" + descriptor["digest"].removeprefix("sha256:")
        data = files[name]
        assert digest(data) == descriptor["digest"] and len(data) == descriptor["size"]
        return data

    root = json.loads(files["index.json"])
    assert len(root["manifests"]) == 1
    index_descriptor = root["manifests"][0]
    index = json.loads(blob(index_descriptor))
    assert index["mediaType"] == "application/vnd.oci.image.index.v1+json"
    pins = {"version": "1.5.0",
            "image": "registry.example.invalid/example-owner/fusion-remote-helper",
            "indexDigest": index_descriptor["digest"], "artifacts": {}}

    def save(name, descriptor):
        selected = {"oci-layout": files["oci-layout"]}

        def collect(item):
            data = blob(item)
            selected["blobs/sha256/" + item["digest"].split(":")[1]] = data
            if item["mediaType"] in ("application/vnd.oci.image.index.v1+json",
                                     "application/vnd.oci.image.manifest.v1+json"):
                document = json.loads(data)
                for child in document.get("manifests", []) + document.get("layers", []):
                    collect(child)
                if "config" in document:
                    collect(document["config"])

        collect(descriptor)
        selected["index.json"] = json.dumps({"schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": [descriptor]}, separators=(",", ":")).encode()
        target = destination / name
        with tarfile.open(target, "w", format=tarfile.USTAR_FORMAT) as archive:
            for path, data in sorted(selected.items()):
                member = tarfile.TarInfo(path)
                member.size = len(data)
                member.mode = 0o644
                member.mtime = member.uid = member.gid = 0
                archive.addfile(member, io.BytesIO(data))

    for manifest_descriptor in index["manifests"]:
        platform = manifest_descriptor["platform"]
        arch = platform["architecture"]
        assert platform["os"] == "linux" and arch in ("amd64", "arm64")
        assert arch not in pins["artifacts"]
        manifest = json.loads(blob(manifest_descriptor))
        config = json.loads(blob(manifest["config"]))
        assert config["config"]["User"] == "65532:65532"
        assert config["config"]["Entrypoint"] == ["/fusion-remote-helper"]
        assert config["config"]["Cmd"] == ["--idle"]
        assert "GODEBUG=containermaxprocs=0" in config["config"]["Env"]
        assert config["created"] == "1970-01-01T00:00:00Z"
        pins["artifacts"][arch] = {"manifestDigest": manifest_descriptor["digest"],
                                      "configDigest": manifest["config"]["digest"]}
        save("helper-1.5.0-" + arch + ".oci.tar", manifest_descriptor)
    assert set(pins["artifacts"]) == {"amd64", "arm64"}
    save("helper-1.5.0-index.oci.tar", index_descriptor)
    (destination / "image-pins.json").write_text(json.dumps(pins, indent=2) + "\n")
    (destination / "SHA256SUMS").write_text("".join(
        hashlib.sha256(path.read_bytes()).hexdigest() + "  " + path.name + "\n"
        for path in sorted(destination.glob("*.oci.tar"))))


if __name__ == "__main__":
    package(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
