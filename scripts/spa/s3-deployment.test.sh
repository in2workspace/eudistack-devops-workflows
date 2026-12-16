#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)/.s3-test-work"
rm -rf "$root"
mkdir -p "$root"
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/bin" "$root/s3/test-bucket/wallet/assets/i18n" "$root/work"
# The live site before the first deployment with state: a legacy index.html, its code and its texts.
printf 'legacy\n' > "$root/s3/test-bucket/wallet/index.html"
printf 'legacy code\n' > "$root/s3/test-bucket/wallet/main.legacy.js"
printf '{"a":"legacy"}\n' > "$root/s3/test-bucket/wallet/assets/i18n/es.json"

# Mock of the AWS CLI over a folder per bucket. It honours --exclude and --delete like `aws s3 sync`, and keeps
# the Cache-Control of each object in a parallel folder ($MOCK_S3_META) so the tests can read it.
cat > "$root/bin/aws" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
root="${MOCK_S3_ROOT:?}"
meta="${MOCK_S3_META:?}"
is_s3() { [[ "$1" == s3://* ]]; }
data_path() { local value="${1#s3://}"; printf '%s' "$root/${value%/}"; }
meta_path() { local value="${1#s3://}"; printf '%s' "$meta/${value%/}"; }
local_path() { printf '%s' "${1%/}"; }
path_of() { if is_s3 "$1"; then data_path "$1"; else local_path "$1"; fi; }

# Writes the metadata of a copied object: copied from an S3 source, or the --cache-control of an upload.
put_meta() {
  local source="$1" destination="$2" cache="$3"
  is_s3 "$destination" || return 0
  local target; target="$(meta_path "$destination")"
  mkdir -p "$(dirname "$target")"
  if is_s3 "$source"; then
    if [[ -f "$(meta_path "$source")" ]]; then cp "$(meta_path "$source")" "$target"; else rm -f "$target"; fi
  else
    printf '%s' "$cache" > "$target"
  fi
}

excluded() {
  local relative="$1" pattern
  for pattern in "${excludes[@]}"; do
    # shellcheck disable=SC2053 # a glob, as in the AWS CLI, where * also matches /
    [[ "$relative" == $pattern ]] && return 0
  done
  return 1
}

# `s3 cp --recursive` behaves here as a sync without --delete (the mock copies every file in both).
if [[ "$1 $2" == "s3 sync" || ( "$1 $2" == "s3 cp" && " $* " == *" --recursive "* ) ]]; then
  source="$3"; destination="$4"; shift 4
  delete=false; cache=""; excludes=()
  while (( $# )); do
    case "$1" in
      --delete) delete=true ;;
      --recursive) ;;
      --exclude) excludes+=("$2"); shift ;;
      --cache-control) cache="$2"; shift ;;
      --only-show-errors) ;;
      *) echo "unsupported mock sync option: $1" >&2; exit 2 ;;
    esac
    shift
  done
  from="$(path_of "$source")"; to="$(path_of "$destination")"
  mkdir -p "$to"
  if [[ -d "$from" ]]; then
    while IFS= read -r -d '' file; do
      relative="${file#"$from"/}"
      excluded "$relative" && continue
      mkdir -p "$(dirname "$to/$relative")"
      cp "$file" "$to/$relative"
      put_meta "${source%/}/$relative" "${destination%/}/$relative" "$cache"
    done < <(find "$from" -type f -print0)
  fi
  if [[ "$delete" == true ]]; then
    while IFS= read -r -d '' file; do
      relative="${file#"$to"/}"
      excluded "$relative" && continue
      if [[ ! -f "$from/$relative" ]]; then
        rm -f "$file"
        is_s3 "$destination" && rm -f "$(meta_path "${destination%/}/$relative")"
      fi
    done < <(find "$to" -type f -print0)
  fi
elif [[ "$1 $2" == "s3 cp" ]]; then
  source="$3"; destination="$4"; shift 4
  cache=""
  while (( $# )); do
    case "$1" in
      --cache-control) cache="$2"; shift ;;
      --content-type|--metadata-directive) shift ;;
      --only-show-errors) ;;
      *) echo "unsupported mock cp option: $1" >&2; exit 2 ;;
    esac
    shift
  done
  if [[ "$destination" == "-" ]]; then
    cat "$(data_path "$source")"
  else
    target="$(path_of "$destination")"; mkdir -p "$(dirname "$target")"
    cp "$(path_of "$source")" "$target"
    put_meta "$source" "$destination" "$cache"
  fi
elif [[ "$1 $2" == "s3api head-object" ]]; then
  bucket="$4"; key="$6"
  [[ -f "$root/$bucket/$key" ]]
elif [[ "$1 $2" == "s3api list-objects-v2" ]]; then
  bucket="$4"; prefix="$6"
  if find "$root/$bucket/$prefix" -type f -print -quit 2>/dev/null | grep -q .; then
    echo "$prefix/existing"
  else
    echo None
  fi
elif [[ "$1 $2" == "s3 rm" ]]; then
  rm -f "$(data_path "$3")" "$(meta_path "$3")"
else
  echo "unsupported mock aws command: $*" >&2
  exit 2
fi
MOCK
chmod +x "$root/bin/aws"

export PATH="$root/bin:$PATH"
export MOCK_S3_ROOT="$root/s3"
export MOCK_S3_META="$root/meta"
export GITHUB_OUTPUT="$root/output"
export RUNNER_TEMP="$root"
# Keep Git Bash on Windows from rewriting mocked s3:// arguments as local paths.
export MSYS2_ARG_CONV_EXCL='s3://'
script="$(cd "$(dirname "$0")" && pwd)/s3-deployment.sh"
workflows="$(cd "$(dirname "$0")/../../.github/workflows" && pwd)"
bucket="$root/s3/test-bucket"

fail_test() {
  echo "FAILED: $*" >&2
  exit 1
}
cache_of() { cat "$root/meta/test-bucket/$1" 2>/dev/null || echo '<none>'; }
expect_cache() {
  [[ "$(cache_of "$1")" == "$2" ]] || fail_test "$1 has Cache-Control '$(cache_of "$1")', expected '$2'"
}
expect_content() {
  grep -qx "$2" "$bucket/$1" 2>/dev/null || fail_test "$1 does not contain '$2'"
}
expect_absent() {
  [[ ! -e "$bucket/$1" ]] || fail_test "$1 should not exist"
}

bash "$script" inspect test-bucket wallet "$root/work"
grep -q '^version=0.0.0$' "$GITHUB_OUTPUT"
grep -q '^legacy_bootstrap=true$' "$GITHUB_OUTPUT"
previous_prefix="$(awk -F= '/^prefix=/{print $2}' "$GITHUB_OUTPUT")"
previous_digest="$(awk -F= '/^package_digest=/{print $2}' "$GITHUB_OUTPUT")"
[[ -f "$bucket/$previous_prefix/index.html" ]]

mkdir -p "$root/new/assets/i18n"
printf 'new\n' > "$root/new/index.html"
printf 'runtime\n' > "$root/new/assets/env.js"
printf 'new code\n' > "$root/new/main.new.js"
printf '{"a":"new"}\n' > "$root/new/assets/i18n/es.json"
printf '{"a":"new en"}\n' > "$root/new/assets/i18n/en.json"
node "$(dirname "$script")/manifest.mjs" generate "$root/new" "$root/new-manifest.json" > /dev/null
digest="$(jq -r .digest "$root/new-manifest.json")"
bash "$script" publish test-bucket releases/1.0.0 "$root/new" "$root/new-manifest.json" "$digest"
printf 'different\n' > "$root/new/index.html"
node "$(dirname "$script")/manifest.mjs" generate "$root/new" "$root/different-manifest.json" > /dev/null
different_digest="$(jq -r .digest "$root/different-manifest.json")"
if bash "$script" publish test-bucket releases/1.0.0 "$root/new" "$root/different-manifest.json" "$different_digest" 2>/dev/null; then
  echo "immutable collision was not rejected" >&2
  exit 1
fi
printf 'new\n' > "$root/new/index.html"

# EUD-409: the texts keep their name from one build to the next, so they are revalidated on every load instead of
# being kept for a year like the files with a hash in their name. The entry points are never cached.
expect_cache releases/1.0.0/assets/i18n/es.json 'no-cache'
expect_cache releases/1.0.0/assets/i18n/en.json 'no-cache'
expect_cache releases/1.0.0/main.new.js 'public,max-age=31536000,immutable'
expect_cache releases/1.0.0/index.html 'no-store,max-age=0'
expect_cache releases/1.0.0/assets/env.js 'no-store,max-age=0'
# The legacy snapshot is uploaded with the same rule.
expect_cache "$previous_prefix/assets/i18n/es.json" 'no-cache'
expect_cache "$previous_prefix/main.legacy.js" 'public,max-age=31536000,immutable'

# EUD-409: stage, which runs before the CloudFront invalidation, copies the new files but leaves the entry points
# and the files of the previous version, so the live index.html is still the previous one and finds its files.
bash "$script" stage test-bucket releases/1.0.0 wallet
expect_content wallet/index.html legacy
expect_content wallet/main.legacy.js 'legacy code'
expect_content wallet/main.new.js 'new code'
expect_content wallet/assets/i18n/es.json '{"a":"new"}'
expect_cache wallet/assets/i18n/es.json 'no-cache'
expect_absent wallet/assets/env.js
expect_absent wallet/.eudistack-manifest.json

# Activate, after the invalidation: index.html goes live and the files of the previous version are removed.
bash "$script" activate test-bucket releases/1.0.0 wallet
expect_content wallet/index.html new
expect_cache wallet/index.html 'no-store,max-age=0'
expect_cache wallet/assets/env.js 'no-store,max-age=0'
expect_cache wallet/assets/i18n/en.json 'no-cache'
expect_cache wallet/main.new.js 'public,max-age=31536000,immutable'
expect_absent wallet/main.legacy.js
expect_absent wallet/.eudistack-manifest.json
bash "$script" verify-release-live test-bucket releases/1.0.0 wallet "$digest" "$root/activation-check"

bash "$script" finalize test-bucket wallet \
  "$previous_prefix" 0.0.0 "$previous_digest" \
  releases/1.0.0 1.0.0 "$digest" \
  0123456789abcdef0123456789abcdef01234567 "$digest" "$digest"
: > "$GITHUB_OUTPUT"
bash "$script" inspect test-bucket wallet "$root/work-current"
grep -q '^version=1.0.0$' "$GITHUB_OUTPUT"
grep -q "^base_artifact_digest=$digest$" "$GITHUB_OUTPUT"

# A rollback takes the same two steps: the recovered version's texts are live, then its index.html.
bash "$script" stage test-bucket "$previous_prefix" wallet
expect_content wallet/index.html new
expect_content wallet/assets/i18n/es.json '{"a":"legacy"}'
bash "$script" activate test-bucket "$previous_prefix" wallet
expect_content wallet/index.html legacy
expect_absent wallet/main.new.js
expect_absent wallet/assets/i18n/en.json
expect_absent wallet/assets/env.js
bash "$script" verify-release-live test-bucket "$previous_prefix" wallet "$previous_digest" "$root/rollback-check"

# EUD-409: in every workflow, deployment and rollback alike, each stage is followed by the CloudFront invalidation
# and then by activate, which publishes index.html.
for workflow in spa-cd-dev.yml spa-release.yml spa-deploy-pro.yml; do
  sequence="$(grep -oE 's3-deployment\.sh" (stage|activate|rollback)|cloudfront\.sh' "$workflows/$workflow" \
    | sed -E 's/^s3-deployment\.sh" //; s/^cloudfront\.sh$/cloudfront/' | tr '\n' ' ')"
  [[ -n "$sequence" && "$sequence" =~ ^(stage\ cloudfront\ activate\ )+$ ]] \
    || fail_test "$workflow publishes in the order '$sequence', expected 'stage cloudfront activate' for each activation"
done

echo "s3 deployment tests passed"
