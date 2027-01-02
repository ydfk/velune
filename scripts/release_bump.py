"""从应用仓库根目录为单个平台准备一轮发布。"""
import fcntl
import json
from pathlib import Path
import stat
import subprocess
import tempfile


VERSIONS = Path("release/versions.json")


def git(*args):
    result = subprocess.run(["git", "--no-optional-locks", *args], capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(f"git {args[0]} 失败，请检查仓库、身份和远端权限。")
    return result.stdout.strip()


def check_clean(head, branch):
    if (git("rev-parse", "HEAD") != head or git("branch", "--show-current") != branch
            or git("status", "--porcelain", "--untracked-files=normal")):
        raise SystemExit("--bump 需要干净的工作区，且操作期间不能切换分支或提交。")


def replace_versions(payload):
    mode = stat.S_IMODE(VERSIONS.stat().st_mode)
    with tempfile.TemporaryDirectory(dir=VERSIONS.parent) as directory:
        temporary = Path(directory) / VERSIONS.name
        temporary.write_bytes(payload)
        temporary.chmod(mode)
        temporary.replace(VERSIONS)


def commit_versions(platform, version, build, head, branch):
    original = VERSIONS.read_bytes()
    table = json.loads(original)
    if table != json.loads(git("show", f"{head}:{VERSIONS}")):
        raise SystemExit("工作区版本表与提交不符。")
    table[platform] = dict(version=version, build=int(build))
    rows = [f"  {json.dumps(key)}: {json.dumps(value)}" for key, value in table.items()]
    updated = ("{\n" + ",\n".join(rows) + "\n}\n").encode()
    check_clean(head, branch)
    replace_versions(updated)
    try:
        git("commit", "--only", "-m", f"chore(release): {platform} {version} ({build})",
            "-m", f"Apple-Release-Bump: {platform} {version} {build}", "--", str(VERSIONS))
    except (SystemExit, OSError):
        if git("rev-parse", "HEAD") == head and VERSIONS.read_bytes() == updated:
            replace_versions(original)
        raise
    commit = git("rev-parse", "HEAD")
    if (git("rev-parse", f"{commit}^") != head or git("diff", "--name-only", head, commit) != str(VERSIONS)
            or json.loads(git("show", f"{commit}:{VERSIONS}")) != table):
        raise SystemExit("版本提交与预期不符，已停止推送，请检查本地提交。")
    return commit


def bump(platform, head, version, build, *, plan=False):
    """调用方先校验版本格式。重试只复用当前平台、版本和 Build 一致的版本提交。"""
    marker = f"Apple-Release-Bump: {platform} {version} {build}"
    retry = marker in git("log", "-1", "--format=%B", head).splitlines()
    if not retry:
        prefix, patch = version.rsplit(".", 1)
        version, build = f"{prefix}.{int(patch) + 1}", str(int(build) + 1)
    print("复用版本提交" if retry else "计划递增", platform, f"{version} ({build})", flush=True)
    if plan:
        return version, build, head

    lock_path = Path(git("rev-parse", "--git-common-dir")) / "apple-release-bump.lock"
    with lock_path.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("已有版本递增操作正在执行，请稍后重试。")
        return push_version(platform, head, version, build, retry)


def push_version(platform, head, version, build, retry):
    branch = git("branch", "--show-current")
    if not branch or git("rev-parse", "--show-prefix") or VERSIONS.resolve() != Path.cwd() / VERSIONS:
        raise SystemExit("--bump 需要在仓库根目录、实际分支上使用常规版本文件。")
    check_clean(head, branch)
    ref = f"refs/heads/{branch}"
    remote = git("for-each-ref", "--format=%(upstream:remotename)", ref)
    if not remote or remote == "." or git("for-each-ref", "--format=%(upstream:remoteref)", ref) != ref:
        raise SystemExit("--bump 需要同名上游分支，请先推送代码并设置上游。")
    upstream = git("ls-remote", "--exit-code", "--", remote, ref).split()[0]
    # 推送中断时，上游可能仍在版本提交的父提交，或已经收到了版本提交。
    if upstream != head and not (retry and upstream == git("rev-parse", f"{head}^")
                                 and git("diff", "--name-only", upstream, head) == str(VERSIONS)):
        raise SystemExit("本地与上游提交不一致，请先同步代码再使用 --bump。")
    if not retry:
        head = commit_versions(platform, version, build, head, branch)
    check_clean(head, branch)
    try:
        git("push", "--no-follow-tags", "--recurse-submodules=no", "--", remote, f"{head}:{ref}")
    except SystemExit:
        raise SystemExit(f"版本提交 {head[:12]} 已保留，推送未完成。核对远端后原命令重试，不会再次递增。")
    check_clean(head, branch)
    print("版本提交已推送", head[:12], flush=True)
    return version, build, head
