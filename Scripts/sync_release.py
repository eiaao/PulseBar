"""核对 main 上允许同步的公开验收记录。只读 GitHub，不使用下游凭据。"""
import json, os, re, urllib.error, urllib.request

REPOSITORY = 1507359874
CHECK_WORKFLOW = 468252300


def read(path):
    request = urllib.request.Request(f"https://api.github.com/repos/eiaao/PulseBar/{path}",
                                     headers={"Authorization": f"Bearer {os.environ['GH_TOKEN']}"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404 and path == "releases/latest":  # 唯一的正式版已撤回
            return None
        raise


def verified_release(run_id, main_sha, get):
    release = get("releases/latest")
    if not release or release["draft"] or release["prerelease"] or not release["published_at"]:
        return None
    tag = release["tag_name"]
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        return None

    # 从最新正式版反查验收，不能用历史成功记录绕过后来失败或尚未运行的验收。
    runs = get(f"actions/workflows/{CHECK_WORKFLOW}/runs?event=release&branch={tag}&per_page=1")["workflow_runs"]
    if not runs or str(runs[0]["id"]) != run_id:
        return None
    run = runs[0]
    if (run["workflow_id"] != CHECK_WORKFLOW or run["event"] != "release" or run["head_branch"] != tag
            or run["repository"]["id"] != REPOSITORY or run["head_repository"]["id"] != REPOSITORY
            or run["status"] != "completed" or run["conclusion"] != "success"
            or run["created_at"] < release["published_at"]):
        return None

    # 七项发布资产缺失或验收后被替换，旧结果就不能再用。
    if len(release["assets"]) != 7 or any(a["updated_at"] > run["run_started_at"] for a in release["assets"]):
        return None

    # GitHub 允许跳过任务或步骤后整个工作流仍为 success。核对 check-release.yml 的实际验收步骤。
    jobs = get(f"actions/runs/{run_id}/attempts/{run['run_attempt']}/jobs")["jobs"]
    if not any(job["name"] == "check" and job["conclusion"] == "success"
               and step["name"].startswith("Run python3 Scripts/check_release.py ") and step["conclusion"] == "success"
               for job in jobs for step in job["steps"]):
        return None

    # release.sh 在 main 上打轻量标签。标签不能移动，也不能指向 main 以外的代码。
    ref = get(f"git/ref/tags/{tag}")["object"]
    if ref["type"] != "commit" or ref["sha"] != run["head_sha"]:
        return None
    if get(f"compare/{ref['sha']}...{main_sha}")["status"] not in ("identical", "ahead"):
        return None
    return release["id"]


if __name__ == "__main__":
    release_id = verified_release(os.environ["CHECK_RUN_ID"], os.environ["GITHUB_SHA"], read)
    if release_id is None:
        print("跳过：验收记录不符合最新公开正式版的同步条件。")
    else:
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"release_id={release_id}", file=output)
