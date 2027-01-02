"""GitHub 只接收明确列出的公开附件，固定版资源只补缺，不覆盖。"""
import json
from pathlib import Path
import tempfile
import xml.etree.ElementTree as ET

from release_checks import digest, output, require

REPO = "ydfk/velune"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
ROLLING = "macos-appcast"


def gh(*args):
    return output("gh", "release", *args, "--repo", REPO)


def api(endpoint, *args):
    return json.loads(output("gh", "api", f"repos/{REPO}/{endpoint}".rstrip("/"), *args) or "null")


def ref_commit(tag):
    lines = output("git", "ls-remote", "origin", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}")
    return lines.splitlines()[-1].split()[0] if lines else None


def preflight(head, tag):
    origin = output("git", "remote", "get-url", "origin").removesuffix(".git")
    require(origin in (f"git@github.com:{REPO}", f"https://github.com/{REPO}", f"ssh://git@github.com/{REPO}"),
            "origin 不是预期 GitHub 仓库")
    repo = api("")
    require(not repo["private"] and repo["permissions"]["push"], "需要公开仓库写权限")
    branch = repo["default_branch"]
    current = output("git", "ls-remote", "origin", f"refs/heads/{branch}").split()[0]
    require(current == head, "请先将已审核的发布提交同步至 GitHub 默认分支，脚本不推送分支")
    require(not list(Path(".github/workflows").glob("*.y*ml")), "检测到工作流，请先排查并发发布")
    require(ref_commit(tag) in (None, head), "远端标签已指向其他提交")
    platform, version = tag.split("-v")
    for item in json.loads(gh("list", "--limit", "200", "--json", "tagName,isDraft")):
        existing = item["tagName"]
        if existing.startswith(platform + "-v") and not item["isDraft"]:
            parts = existing.split("-v", 1)[1].split(".")
            if all(s.isdecimal() for s in parts):
                require(tuple(map(int, parts)) <= tuple(map(int, version.split("."))), "已有更高的公开版本")


def view(tag):
    return json.loads(gh("view", tag, "--json", "assets,isDraft,id"))


def download(tag, name, path):
    gh("download", tag, "--pattern", name, "--output", str(path))


def verify(tag, files, published=False):
    release = view(tag)
    assets = {entry["name"]: entry for entry in release["assets"]}
    require(set(assets) == {p.name for p in files}, "远端附件列表不一致")
    for path in files:
        asset = assets[path.name]
        require(asset["size"] == path.stat().st_size, "远端文件长度不一致")
        require(asset.get("digest") == "sha256:" + digest(path), "远端 SHA-256 不一致或不可用")
        if published:
            require(not release["isDraft"], "GitHub Release 仍为草稿")
            with tempfile.TemporaryDirectory() as temp:
                copy = Path(temp) / path.name
                download(tag, path.name, copy)
                require(digest(copy) == digest(path), "GitHub 下载回读摘要不符")


def rename(asset_id, name):
    api(f"releases/assets/{asset_id}", "-X", "PATCH", "-f", "name=" + name)


def update_feed(path, build):
    # 滚动清单先上传候选文件，校验后才切换文件名，失败保留上一份可恢复副本。
    rolling = api("releases/tags/" + ROLLING)
    assets = {a["name"]: a for a in rolling["assets"]}
    old = assets["appcast.xml"]
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        backup = directory / "old.xml"
        download(ROLLING, path.name, backup)
        require("sha256:" + digest(backup) == old.get("digest"), "滚动源备份校验失败")
        if digest(path) == digest(backup):
            return
        previous = int(ET.parse(backup).findtext(".//" + SPARKLE + "version"))
        require(previous < int(build), "不能覆盖相同或更高 Build 的滚动源")
        staged = directory / f"candidate-{build}.xml"
        staged.write_bytes(path.read_bytes())
        if staged.name not in assets:
            gh("upload", ROLLING, str(staged))
        fresh = {a["name"]: a for a in api("releases/tags/" + ROLLING)["assets"]}
        candidate = fresh[staged.name]
        require(fresh[path.name]["id"] == old["id"] and candidate.get("digest") == "sha256:" + digest(path),
                "候选清单不一致或远端已发生变化")
        rename(old["id"], f"previous-{previous}.xml")
        try:
            rename(candidate["id"], path.name)
            active = directory / "active.xml"
            download(ROLLING, path.name, active)
            require(digest(active) == digest(path), "滚动清单回读失败")
        except BaseException:
            latest = {a["name"]: a["id"] for a in api("releases/tags/" + ROLLING)["assets"]}
            if latest.get(path.name) == candidate["id"]:
                rename(candidate["id"], staged.name)
            if latest.get(path.name) in (None, candidate["id"]):
                rename(old["id"], path.name)
            raise


def publish(tag, head, files, build):
    preflight(head, tag)
    if not ref_commit(tag):
        output("git", "push", "origin", f"{head}:refs/tags/{tag}")
    require(ref_commit(tag) == head, "公开标签提交不一致")
    tags = {r["tagName"] for r in json.loads(gh("list", "--limit", "200", "--json", "tagName"))}
    if tag not in tags:
        gh("create", tag, "--draft", "--verify-tag", "--title", "Velune " + tag, "--generate-notes")
    release = view(tag)
    if release["isDraft"]:
        existing = {a["name"] for a in release["assets"]}
        for path in files:
            if path.name not in existing:
                gh("upload", tag, str(path))
        verify(tag, files)
        gh("edit", tag, "--draft=false")
    verify(tag, files, published=True)
    if tag.startswith("macos-"):
        update_feed(files[1], build)
