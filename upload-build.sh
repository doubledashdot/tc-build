#!/usr/bin/env bash

set -euo pipefail

base="$(dirname "$(readlink -f "$0")")"
install_dir="${ELECTRON_INSTALL_DIR:-$base/install}"
llvm_dir="${LLVM_FOLDER:-$base/src/llvm-project}"
skip_git_push="${ELECTRON_SKIP_GIT_PUSH:-1}"
force_git_push="${ELECTRON_FORCE_GIT_PUSH:-0}"
upload_tarball="${ELECTRON_UPLOAD_TARBALL:-1}"

function die() {
    echo "Error: $*" >&2
    exit 1
}

# Helper function to perform a GitHub API call
function gh_call() {
    local req="$1"
    local server="$2"
    local endpoint="$3"
    shift 3

    local resp
    resp="$(curl -fL \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -X "$req" \
        "https://$server.github.com/repos/$GH_REL_REPO${endpoint:+/$endpoint}" \
        "$@")" || {
        local ret=$?
        echo "Request failed with exit code $ret:" >&2
        printf '%s\n' "$resp" >&2
        return "$ret"
    }

    printf '%s\n' "$resp"
}

# Helper function to send a Telegram message
function tg_send() {
    local msg_type="$1"
    shift

    local args=()
    for arg in "$@"; do
        args+=(-F "$arg")
    done

    curl -sf --form-string "chat_id=$TG_CHAT_ID" \
        "${args[@]}" \
        "https://api.telegram.org/bot$TG_TOKEN/send$msg_type" \
        >/dev/null
}

for cmd in curl git jq ldd tar; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' could not be found, please install it!"
done

[[ -d $install_dir ]] || die "Install directory '$install_dir' does not exist!"
[[ -x $install_dir/bin/clang ]] || die "Clang binary '$install_dir/bin/clang' not found!"
[[ -d $llvm_dir ]] || die "LLVM source directory '$llvm_dir' does not exist!"

[[ -n ${GH_TOKEN:-} ]] || die "GH_TOKEN environment variable is required!"
[[ -n ${GH_REL_REPO:-} ]] || die "GH_REL_REPO environment variable is required (e.g. 'username/electron-clang')!"

GH_USER="${GH_USER:-${GITHUB_ACTOR:-x-access-token}}"
if [[ -z ${GH_BUILD_REPO:-} ]]; then
    if [[ -n ${GITHUB_REPOSITORY:-} ]]; then
        GH_BUILD_REPO="$GITHUB_REPOSITORY"
    else
        origin_url="$(git -C "$base" remote get-url origin 2>/dev/null || true)"
        GH_BUILD_REPO="$(sed -E 's#^(https?://[^/]+/|ssh://[^/]+/|git@[^:]+:)##; s#\.git$##' <<<"$origin_url")"
    fi
fi

# Generate build info
rel_date="$(LC_TIME=C date "+%Y%m%d")"
rel_friendly_date="$(LC_TIME=C date "+%B %-d, %Y")"
clang_version="$("$install_dir/bin/clang" --version | head -n1 | sed -n 's/.*clang version \([^ ]*\).*/\1/p')"
[[ -n $clang_version ]] || clang_version="$("$install_dir/bin/clang" --version | head -n1)"
glibc_ver="$(ldd --version 2>&1 | head -n1 || true)"
[[ -n $glibc_ver ]] || glibc_ver="unknown"

# Generate release info
builder_commit="$(git -C "$base" rev-parse HEAD)"
llvm_commit="$(git -C "$llvm_dir" rev-parse HEAD)"
short_llvm_commit="${llvm_commit:0:8}"
llvm_commit_url="https://github.com/llvm/llvm-project/commit/$llvm_commit"

binutils_dir="$(find "$base/src" -maxdepth 1 -mindepth 1 -type d -name 'binutils-*' | sort -V | tail -n1 || true)"
if [[ -n $binutils_dir ]]; then
    binutils_ver="${binutils_dir##*binutils-}"
elif [[ -x $install_dir/bin/ld.bfd ]]; then
    binutils_ver="$("$install_dir/bin/ld.bfd" --version | head -n1 | awk '{print $NF}')"
else
    binutils_ver="unknown"
fi

# Unpacked Git pushes are disabled by default to avoid bloating Git history with binaries
git_push_enabled=0
if [[ $skip_git_push == "0" ]]; then
    git_push_enabled=1
    large_files="$(find "$install_dir" -type f -size +104857599c)"
    if [[ -n $large_files ]] && [[ $force_git_push != "1" ]]; then
        echo "Warning: The following files exceed GitHub's 100 MiB per-file Git limit:" >&2
        printf '%s\n' "$large_files" >&2
        echo "Skipping unpacked Git push and publishing release tarball asset instead (set ELECTRON_FORCE_GIT_PUSH=1 to force)." >&2
        git_push_enabled=0
    fi
fi

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

rel_branch="${GH_REL_BRANCH:-}"

if ((git_push_enabled)); then
    rel_repo="$workdir/rel_repo"
    auth_header="Authorization: Basic $(printf '%s:%s' "$GH_USER" "$GH_TOKEN" | base64 | tr -d '\n')"
    GIT_TERMINAL_PROMPT=0 git -c "http.https://github.com/.extraheader=$auth_header" clone \
        "https://github.com/$GH_REL_REPO.git" "$rel_repo"

    pushd "$rel_repo" >/dev/null || die "Failed to enter '$rel_repo'"
    if [[ -n ${GIT_AUTHOR_NAME:-} ]]; then
        git config user.name "$GIT_AUTHOR_NAME"
    fi
    if [[ -n ${GIT_AUTHOR_EMAIL:-} ]]; then
        git config user.email "$GIT_AUTHOR_EMAIL"
    fi

    if git rev-parse --verify HEAD >/dev/null 2>&1; then
        rel_branch="${rel_branch:-$(git rev-parse --abbrev-ref HEAD)}"
        rm -fr ./*
        cp -a "$install_dir"/* .
        # Keep files that aren't part of the toolchain itself
        for keep_file in README.md LICENSE; do
            if git ls-files --error-unmatch "$keep_file" >/dev/null 2>&1; then
                git checkout -- "$keep_file"
            fi
        done
    else
        rel_branch="${rel_branch:-main}"
        git checkout -B "$rel_branch"
        cp -a "$install_dir"/* .
    fi

    git add -A
    commit_msg="Update to $rel_date build

LLVM commit: $llvm_commit_url
binutils version: $binutils_ver"
    if [[ -n $GH_BUILD_REPO ]]; then
        commit_msg+="
Builder commit: https://github.com/$GH_BUILD_REPO/commit/$builder_commit"
    fi

    if ! git diff --cached --quiet; then
        git commit -m "$commit_msg"
        GIT_TERMINAL_PROMPT=0 git -c "http.https://github.com/.extraheader=$auth_header" push -u origin "$rel_branch"
    else
        echo "No changes to commit to $GH_REL_REPO."
    fi
    popd >/dev/null || die "Failed to leave '$rel_repo'"
elif [[ -z $rel_branch ]]; then
    if repo_info="$(gh_call GET api "" -sS 2>/dev/null)"; then
        rel_branch="$(jq -r '.default_branch // empty' <<<"$repo_info")"
    fi
    rel_branch="${rel_branch:-main}"
fi

# Delete the existing release with this date, if necessary
if resp="$(gh_call GET api "releases/tags/$rel_date" -sS 2>/dev/null)"; then
    old_rel_id="$(jq -r .id <<<"$resp")"
    if [[ -n $old_rel_id ]] && [[ $old_rel_id != "null" ]]; then
        gh_call DELETE api "releases/$old_rel_id" -sS >/dev/null
    fi
fi

# Prepare tarball metadata so the download command can be included in the release body
tarball_name=""
tarball_mime=""
extract_cmd=""
if ((!git_push_enabled)) || [[ $upload_tarball == "1" ]]; then
    if command -v zstd >/dev/null 2>&1; then
        tarball_name="electron-clang-$rel_date.tar.zst"
        tarball_mime="application/zstd"
        extract_cmd="tar --zstd -xf -"
    else
        tarball_name="electron-clang-$rel_date.tar.xz"
        tarball_mime="application/x-xz"
        extract_cmd="tar -xJf -"
    fi
fi

# Create new release
rel_body="Automated build of LLVM + Clang $clang_version as of commit [$short_llvm_commit]($llvm_commit_url) and binutils $binutils_ver.

- **Minimum glibc:** \`$glibc_ver\`"

if [[ -n $tarball_name ]]; then
    expected_tarball_url="https://github.com/$GH_REL_REPO/releases/download/$rel_date/$tarball_name"
    rel_body+="

### Quick Download & Extract
\`\`\`bash
curl -LSs \"$expected_tarball_url\" | $extract_cmd
\`\`\`"
fi

payload="$(jq -nc \
    --arg tag_name "$rel_date" \
    --arg target_commitish "$rel_branch" \
    --arg name "$rel_friendly_date" \
    --arg body "$rel_body" \
    '{tag_name: $tag_name, target_commitish: $target_commitish, name: $name, body: $body}')"
resp="$(gh_call POST api "releases" --data-binary "@-" -sS <<<"$payload")"
rel_url="$(jq -r .html_url <<<"$resp")"
rel_id="$(jq -r .id <<<"$resp")"
echo "Release created: $rel_url"
echo "Release ID: $rel_id"

# Upload tarball asset
tarball_url=""
if [[ -n $tarball_name ]]; then
    if [[ $tarball_name == *.tar.zst ]]; then
        tar -I "zstd -T0 -19" --exclude=".gitignore" -cf "$workdir/$tarball_name" -C "$install_dir" .
    else
        tar --exclude=".gitignore" -cJf "$workdir/$tarball_name" -C "$install_dir" .
    fi

    asset_resp="$(gh_call POST uploads "releases/$rel_id/assets?name=$tarball_name" \
        -H "Content-Type: $tarball_mime" \
        --data-binary "@$workdir/$tarball_name" -sS)"
    tarball_url="$(jq -r .browser_download_url <<<"$asset_resp")"
    echo "Asset uploaded: $tarball_url"
fi

# Send Telegram notification
if [[ -n ${TG_CHAT_ID:-} ]] && [[ -n ${TG_TOKEN:-} ]]; then
    if [[ -n ${GH_RUN_ID:-} ]] && [[ -n $GH_BUILD_REPO ]]; then
        build_desc="[$rel_date build](https://github.com/$GH_BUILD_REPO/actions/runs/$GH_RUN_ID)"
    else
        build_desc="*$rel_date build*"
    fi

    if [[ -n $tarball_url ]]; then
        dl_links="[tarball]($tarball_url)"
    else
        dl_links="[tarball](https://github.com/$GH_REL_REPO/archive/$rel_date.tar.gz)"
    fi
    if ((git_push_enabled)); then
        dl_links+=" or [Git repository](https://github.com/$GH_REL_REPO)"
    fi

    tg_send Message parse_mode=Markdown disable_web_page_preview=true text="$build_desc on LLVM commit [$short_llvm_commit]($llvm_commit_url) is now available: $dl_links"
fi
