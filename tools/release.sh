#!/usr/bin/env bash
set -euo pipefail

plan() {
    env -u GITHUB_OUTPUT pwsh -NoProfile -File tools/Get-ImagePlan.ps1 | tail -n 1
}

prepare() {
    mkdir assets
    revision=$(git rev-parse HEAD)
    mapfile -t variants < <(jq -er '.[] | select(.publish) | .variant' <<< "$(plan)")
    (("${#variants[@]}" > 0))
    for variant in "${variants[@]}"; do
        archive="assets/$variant.oci.tar"
        index=$(python3 tools/oci.py assemble "inputs/native-$variant-amd64" "inputs/native-$variant-arm64" "$archive" "$revision")
        if (( $(stat -c %s "$archive") >= 2147483648 )); then
            echo "Archive exceeds GitHub's per-asset limit: $archive" >&2
            return 1
        fi
        printf '%s\n' "$index" > "assets/$variant.digest"
        (cd assets; sha256sum "$variant.oci.tar" "$variant.digest" > "$variant.sha256")
        printf '\n- %s %s\n' "$variant" "$index" >> "$GITHUB_STEP_SUMMARY"
    done
}

check_release() {
    local release
    release=$(gh api "repos/$GITHUB_REPOSITORY/releases/latest")
    jq -e --arg tag "$RELEASE_TAG" --arg id "$RELEASE_ID" \
        '.tag_name == $tag and (.id | tostring) == $id and .immutable and (.draft | not) and (.prerelease | not)' \
        <<< "$release" > /dev/null
}

deploy() {
    check_release
    revision=$(git rev-parse HEAD)
    images=$(plan)
    mapfile -t variants < <(jq -er '.[] | select(.publish) | .variant' <<< "$images")
    (("${#variants[@]}" > 0))
    mkdir assets
    gh release download "$RELEASE_TAG" --dir assets --pattern '*.oci.tar' --pattern '*.digest' --pattern '*.sha256'
    for variant in "${variants[@]}"; do
        (cd assets; sha256sum --strict -c "$variant.sha256")
        python3 tools/oci.py open "assets/$variant.oci.tar" "assets/$variant" "$(cat "assets/$variant.digest")" "$revision"
        rm "assets/$variant.oci.tar"
    done

    registry=docker.io/codebeltnet/ubuntu-testrunner
    # Upload each verified index once under its primary tag, then copy its digest
    # to the floating aliases. Repeat the latest-release check before every write.
    for variant in "${variants[@]}"; do
        check_release
        primary=$(jq -er --arg variant "$variant" '.[] | select(.variant == $variant) | .tags[0]' <<< "$images")
        skopeo copy --all --preserve-digests "oci:assets/$variant:runner" "docker://$registry:$primary"
        verify_tag "$primary" "$(cat "assets/$variant.digest")"
    done
    for variant in "${variants[@]}"; do
        expected=$(cat "assets/$variant.digest")
        mapfile -t aliases < <(jq -er --arg variant "$variant" '.[] | select(.variant == $variant) | .tags[1:][]' <<< "$images")
        for alias in "${aliases[@]}"; do
            check_release
            skopeo copy --all --preserve-digests "docker://$registry@$expected" "docker://$registry:$alias"
            verify_tag "$alias" "$expected"
        done
    done
}

verify_tag() {
    local raw digest
    raw=$(mktemp)
    skopeo inspect --raw "docker://$registry:$1" > "$raw"
    digest=$(sha256sum "$raw")
    rm "$raw"
    test "sha256:${digest%% *}" = "$2"
    printf '\n- %s:%s@%s\n' "$registry" "$1" "$2" >> "$GITHUB_STEP_SUMMARY"
}

case "$1" in
    prepare) prepare ;;
    deploy) deploy ;;
    *) exit 2 ;;
esac
