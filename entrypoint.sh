#!/usr/bin/env bash

# If any command in the script fails (returns non-zero exit status), the script will terminate immediately
set -e

# Displaying input information
echo
echo "  'Multi Store Merge Bot' is using the following input:"
echo "    - from_branch = '$INPUT_FROM_BRANCH'"
echo "    - to_branch = '$INPUT_TO_BRANCH'"
echo "    - exclude = '$INPUT_EXCLUDE'"
echo "    - user_name = 'GitHub Action : Multi Store Merge Bot'"
echo "    - user_email = '<>'"
echo "    - push_token = $INPUT_PUSH_TOKEN"
echo "    - merge_locale_keys = '${INPUT_MERGE_LOCALE_KEYS:-true}'"
echo

# Setting the input branches and settings data as variables for later use
input_from_branch="$INPUT_FROM_BRANCH"
input_to_branch="$INPUT_TO_BRANCH"
input_exclude="$INPUT_EXCLUDE"

# Check if the push token environment variable is set; if not, terminate the script
if [[ -z "${!INPUT_PUSH_TOKEN}" ]]; then
  echo "Set the ${INPUT_PUSH_TOKEN} env variable."
  exit 1
fi

# Configure Git's global settings for the current user's name and email
git config --global --add safe.directory "$GITHUB_WORKSPACE"
git remote set-url origin https://x-access-token:${!INPUT_PUSH_TOKEN}@github.com/$GITHUB_REPOSITORY.git
git config --global user.name "$INPUT_USER_NAME"
git config --global user.email "$INPUT_USER_EMAIL"

# Strip / capture the auto-generated /* ... */ header that Shopify adds to JSON files
strip_json_header() { awk 'NR==1 && /^[[:space:]]*\/\*/ {c=1} c { if (/\*\//) c=0; next } {print}' "$1"; }
get_json_header()   { awk 'NR==1 && !/^[[:space:]]*\/\*/ {exit} {print} /\*\// {exit}' "$1"; }

# Add locale keys that exist in the 'from' branch but not in the 'to' branch.
# Values that already exist in the 'to' branch (e.g. client edits made in the
# Shopify admin) always win, so nothing the client has changed is overwritten.
# Must run after the locale files have been restored from the pre-merge commit.
merge_locale_keys() {
  local from_ref="$1" base_ref="$2"
  local tmp file added
  tmp=$(mktemp -d)

  echo
  echo "  Merging new locale keys from '${from_ref}'"

  while read -r file; do
    # A locale file that only exists in the 'from' branch has already been
    # brought across by the merge, so there is nothing to protect
    if ! git cat-file -e "${base_ref}:${file}" 2>/dev/null; then
      echo "    + ${file} (new file)"
      continue
    fi

    git show "${from_ref}:${file}" > "${tmp}/src.raw"
    strip_json_header "${tmp}/src.raw" > "${tmp}/src.json"
    strip_json_header "${file}" > "${tmp}/dst.json"
    get_json_header "${file}" > "${tmp}/header"

    if ! jq empty "${tmp}/src.json" "${tmp}/dst.json" 2>/dev/null; then
      echo "    ! ${file}: could not parse JSON, leaving the store version untouched"
      continue
    fi

    # 'from' branch as the base, 'to' branch values win on every clash
    jq -s '.[0] * .[1]' "${tmp}/src.json" "${tmp}/dst.json" > "${tmp}/merged.json"

    # List the keys that were added; skip the file if there are none, so it isn't reformatted
    added=$(jq -rn --slurpfile a "${tmp}/dst.json" --slurpfile b "${tmp}/merged.json" \
      '([$b[0] | paths(scalars)] - [$a[0] | paths(scalars)])[] | map(tostring) | join(".")')

    if [[ -z "${added}" ]]; then
      continue
    fi

    echo "    ~ ${file}: added"
    echo "${added}" | sed 's/^/        /'
    cat "${tmp}/header" "${tmp}/merged.json" > "${file}"
  done < <(git ls-tree -r --name-only "${from_ref}" -- locales | grep '\.json$' || true)

  rm -rf "${tmp}"
  echo
}

# Enable command tracing - each command is printed before it's executed
set -o xtrace

# Fetch and checkout the 'from' branch
git fetch origin ${input_from_branch}
git checkout ${input_from_branch} && git pull origin ${input_from_branch} || git checkout -b ${input_from_branch} origin/${input_from_branch}

# Fetch and checkout the 'to' branch (branch may not exist yet for new stores)
git fetch origin ${input_to_branch} 2>/dev/null || true
if git rev-parse --verify "origin/${input_to_branch}" > /dev/null 2>&1; then
  git checkout ${input_to_branch} 2>/dev/null || git checkout -b ${input_to_branch} origin/${input_to_branch}
  git pull origin ${input_to_branch}
else
  git checkout -b ${input_to_branch}
fi

# Get the current commit hash
commit_hash=$(git rev-parse --short HEAD)

# Check if merging is necessary, if not then terminate the script
if git merge-base --is-ancestor ${input_from_branch} ${input_to_branch}; then
  echo "No merge is necessary"
  exit 0
fi

# Disable command tracing
set +o xtrace
echo
echo "  'Multi Store Merge Action' is trying to merge the '${input_from_branch}' branch ($(git log -1 --pretty=%H ${input_from_branch}))"
echo "  into the '${input_to_branch}' branch ($(git log -1 --pretty=%H ${input_to_branch}))"
echo

# Enable command tracing again
set -o xtrace

# Perform the merge operation without committing and favoring 'theirs' for conflicts
git merge --no-edit --no-commit --strategy-option theirs --allow-unrelated-histories ${input_from_branch}

# Checkout specific files from the current commit, ignoring errors
git checkout ${commit_hash} templates/\*.json 2>/dev/null || true
git checkout ${commit_hash} sections/\*.json 2>/dev/null || true
git checkout ${commit_hash} locales/\*.json 2>/dev/null || true
git checkout ${commit_hash} config/settings_data.json 2>/dev/null || true

# Add any new locale keys from the 'from' branch without overwriting existing store values
if [[ "${INPUT_MERGE_LOCALE_KEYS:-true}" == "true" ]]; then
  set +o xtrace
  merge_locale_keys "${input_from_branch}" "${commit_hash}"
  set -o xtrace
fi

# Exclude specific files or paths from the merge based on the input_exclude patterns
if [[ -n "$input_exclude" ]]; then
  while IFS= read -r exclude_pattern; do
    exclude_pattern="${exclude_pattern#- }"
    exclude_pattern="${exclude_pattern#\"}"
    exclude_pattern="${exclude_pattern%\"}"
    [[ -z "$exclude_pattern" ]] && continue
    git checkout ${commit_hash} -- "$exclude_pattern" 2>/dev/null || true
  done <<< "$input_exclude"
fi

# Display the status after checkout
echo "Status Check: Post Checkout"
git status

# Check if there are any changes to commit
if [[ -z $(git status -s) ]]; then
  echo "No changes to commit, the working tree is clean"
  echo "--- End Script --"
  exit 0
else
  echo "Changes detected, committing changes"

  # Add modified files to the git staging area, ignoring errors
  git add templates/\*.json 2>/dev/null || true
  git add sections/\*.json 2>/dev/null || true
  git add locales/\*.json 2>/dev/null || true
  git add config/settings_data.json 2>/dev/null || true

  # Add excluded files or paths back to the staging area based on the input_exclude patterns
  if [[ -n "$input_exclude" ]]; then
    while IFS= read -r exclude_pattern; do
      exclude_pattern="${exclude_pattern#- }"
      exclude_pattern="${exclude_pattern#\"}"
      exclude_pattern="${exclude_pattern%\"}"
      [[ -z "$exclude_pattern" ]] && continue
      git add "$exclude_pattern" 2>/dev/null || true
    done <<< "$input_exclude"
  fi

  # Commit the changes with a message indicating the branches involved in the merge
  git commit -m "GitHub Action: Merge ${input_from_branch} into ${input_to_branch}"

  # Display the status after pushing changes
  echo "Status Check: Post Push"
  git status

  # Push the changes to the 'to' branch on the origin remote
  git push origin ${input_to_branch}
fi
