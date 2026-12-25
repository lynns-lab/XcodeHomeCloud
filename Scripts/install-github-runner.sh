#!/bin/bash
set -euo pipefail
umask 077

# Only the operator's Mac runs this mode. Managed registrations use the GitHub App.
prepare_github_runner() {
    if [[ $# -ne 1 || -t 1 ]]; then
        echo "Pipe install-github-runner.sh --prepare OWNER/REPO to the installer on the runner." >&2
        exit 2
    fi
    python3 - "$1" <<'POLICY'
import json
import subprocess
import sys

name = sys.argv[1]
if name.count("/") != 1 or not all(name.split("/")):
    raise SystemExit("Specify OWNER/REPO.")

def request(path, *arguments):
    try:
        data = subprocess.check_output(["gh", "api", path, "--hostname", "github.com", *arguments], timeout=30)
    except subprocess.TimeoutExpired:
        raise SystemExit("Timed out preparing runner registration on github.com.")
    return json.loads(data)

info = request("repos/" + name)
if info.get("full_name", "").casefold() != name.casefold() or info.get("private") is not True or info.get("visibility") != "private":
    raise SystemExit("Native runners require a verified private repository. Use an isolated VM for public repositories.")
actions = f"repositories/{info['id']}/actions"
policy = request(actions + "/permissions/fork-pr-workflows-private-repos")
if policy.get("run_workflows_from_fork_pull_requests") is not False and policy.get("require_approval_for_fork_pr_workflows") is not True:
    raise SystemExit("In GitHub Settings > Actions > General, disable fork workflows or require approval for them.")
token = request(actions + "/runners/registration-token", "-X", "POST")["token"]
if not isinstance(token, str) or not token:
    raise SystemExit("GitHub did not return a registration token.")
print(name)
print(token)
POLICY
}

install_github_runner() {
    repository=${1:?Usage: install-github-runner.sh OWNER/REPO NAME ARCHIVE [LABELS]; pipe --prepare output on stdin}
    runner_name=${2:?Specify a unique runner name}
    archive=${3:?Specify actions-runner-osx-arm64-2.338.0.tar.gz}
    labels=${4:-xcode-runnerkit}
    if [[ $# -gt 5 ]]; then echo "Usage: install-github-runner.sh OWNER/REPO NAME ARCHIVE [LABELS] [SHA256]" >&2; exit 2; fi
    script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    test -r "$script_directory/enable-hosted-runner.sh"
    case "$runner_name" in ""|"."|".."|*/*) echo "Runner name must be one path component." >&2; exit 1;; esac

    # Verified against the official actions/runner v2.338.0 release asset digest.
    expected=${5:-df4cebda25c86a886ed204e49fee63f5c2e7cec5f447b5c98440a826bbdf9df2}
    actual=$(shasum -a 256 "$archive")
    actual=${actual%% *}
    if [[ "$actual" != "$expected" ]]; then
        echo "Runner archive checksum does not match the expected release digest." >&2
        exit 1
    fi
    layout=$("$HOME/Library/Application Support/XcodeRunnerKit.noindex/bin/xcode-runner" host storage configure --json)
    runners_root=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["runnersRoot"])' <<< "$layout")
    work_root=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["workDirectory"])' <<< "$layout")
    directory="$runners_root/$runner_name"
    # The official runner's default shell template does not quote its script path.
    case "$directory" in *[[:space:]]*) echo "Runner installation paths must not contain whitespace." >&2; exit 1;; esac
    managed_repository_id=${XCODE_RUNNER_INSTALLATION_REPOSITORY_ID:-}
    installation_owner="$directory/.xcode-runner-installation"
    resuming_installation=0
    if [[ -n "$managed_repository_id" ]]; then
        if [[ -e "$directory" ]]; then
            if [[ ! -f "$installation_owner" ]] || [[ "$(cat "$installation_owner")" != "$managed_repository_id" ]]; then
                echo "Existing runner directory is not this repository's incomplete installation: $directory" >&2
                exit 1
            fi
            if [[ -f "$directory/.xcode-runner-host" || -f "$directory/.service" ]]; then
                echo "This runner already has a service; its installation cannot be resumed." >&2
                exit 1
            fi
            resuming_installation=1
        else
            mkdir -p "$runners_root"
            mkdir "$directory"
            if ! printf '%s\n' "$managed_repository_id" > "$installation_owner"; then
                echo "Could not record the new runner installation's owner: $directory" >&2
                if ! rm -f "$installation_owner" || ! rmdir "$directory"; then
                    echo "The new incomplete runner directory could not be removed: $directory" >&2
                fi
                exit 1
            fi
        fi
    elif [[ -f "$directory/.runner" ]]; then
        echo "Runner already configured at $directory; use its service commands or remove its registration before reinstalling." >&2
        exit 1
    else
        if ! IFS= read -r prepared_repository || [[ "$prepared_repository" != "$repository" ]]; then
            echo "Pipe the output of --prepare for $repository from the operator's Mac." >&2
            exit 1
        fi
    fi
    if ! IFS= read -r registration_token || [[ -z "$registration_token" ]]; then
        echo "Missing runner registration token." >&2
        exit 1
    fi
    configuration_arguments=(--unattended)
    if [[ "${XCODE_RUNNER_REPLACE_REGISTRATION:-0}" == "1" ]]; then
        if [[ "$resuming_installation" != "1" || -f "$directory/.runner" ]]; then
            echo "Replacing a runner requires this repository's existing incomplete installation without local registration settings." >&2
            exit 1
        fi
        configuration_arguments+=(--replace)
    fi
    work_path="$work_root/$runner_name"
    mkdir -p "$work_path"
    work_directory="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$work_path")"
    probe=$(mktemp "$work_directory/.xcode-runnerkit-setup.XXXXXX")
    rm "$probe"
    hooks_directory="$HOME/Library/XcodeRunnerKit.noindex/hooks/$runner_name"
    case "$hooks_directory" in *[[:space:]]*) echo "Hook paths must not contain whitespace." >&2; exit 1;; esac
    mkdir -p "$hooks_directory"
    install -m 755 "$script_directory/cleanup-runner-temp.sh" "$hooks_directory/cleanup-runner-temp.sh"
    install -m 644 "$script_directory/cleanup-runner-temp.py" "$hooks_directory/cleanup-runner-temp.py"
    mkdir -p "$directory"
    if [[ ! -f "$directory/.runner" ]]; then
        tar -xzf "$archive" -C "$directory"
    fi
    cd "$directory"
    if [[ ! -f .runner ]]; then
        ./config.sh "${configuration_arguments[@]}" --url "https://github.com/$repository" --token "$registration_token" \
            --name "$runner_name" --labels "$labels" --work "$work_directory"
    fi
    unset registration_token
    hook="ACTIONS_RUNNER_HOOK_JOB_COMPLETED=$hooks_directory/cleanup-runner-temp.sh"
    if [[ ! -f .env ]] || ! grep -Fxq "$hook" .env; then
        printf '%s\n' "$hook" >> .env
    fi
    bash "$script_directory/enable-hosted-runner.sh" "$directory"
    if [[ -n "$managed_repository_id" ]]; then rm "$installation_owner"; fi
    printf 'Registered %s for %s with XcodeHomeRunner.\n' "$runner_name" "$repository"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${1:-}" == "--prepare" ]]; then
        shift
        prepare_github_runner "$@"
        exit
    fi
    exec python3 "$(dirname "$0")/lock-host-storage.py" "$0" install_github_runner "$@"
fi
