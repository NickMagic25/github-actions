#!/bin/sh
# Build (and optionally push) one image with docker buildx.
# Every value arrives through the environment and is passed to docker as a
# separate argument; nothing from an input is ever evaluated as shell code.
set -eu
set -f  # no pathname expansion: tag and label lists are split on newlines only

fail() {
  echo "docker-build: $*" >&2
  exit 1
}

# A value that will become one docker argument must not look like an option.
check_arg() {
  case "$2" in
    '') fail "$1 is empty" ;;
    -*) fail "$1 must not start with '-': $2" ;;
  esac
  case "$2" in
    *"
"*) fail "$1 must be a single line" ;;
  esac
}

: "${INPUT_DOCKERFILE:=}" "${INPUT_CONTEXT:=}" "${INPUT_IMAGE_NAME:=}"
: "${INPUT_PLATFORM:=linux/amd64}" "${INPUT_TAGS:=}" "${INPUT_LABELS:=}"
: "${INPUT_PUSH:=auto}" "${INPUT_VERIFY_DIGEST:=true}" "${EVENT_NAME:=}"
: "${GITHUB_OUTPUT:=/dev/null}" "${RUNNER_TEMP:=${TMPDIR:-/tmp}}"

check_arg dockerfile "$INPUT_DOCKERFILE"
check_arg context "$INPUT_CONTEXT"
check_arg image-name "$INPUT_IMAGE_NAME"
case "$INPUT_PLATFORM" in
  *[!a-z0-9/,._-]* | '') fail "platform has unexpected characters: $INPUT_PLATFORM" ;;
esac

case "$INPUT_PUSH" in
  auto)
    if [ "$EVENT_NAME" = pull_request ] || [ "$EVENT_NAME" = pull_request_target ]; then
      push=false
    else
      push=true
    fi
    ;;
  true)
    case "$EVENT_NAME" in
      pull_request | pull_request_target) fail "push: true is refused for $EVENT_NAME events" ;;
    esac
    push=true
    ;;
  false) push=false ;;
  *) fail "push must be auto, true or false: $INPUT_PUSH" ;;
esac

# image-name is repository[:tag]; the repository is everything before a ':'
# that follows the last '/'.
image_last=${INPUT_IMAGE_NAME##*/}
case "$image_last" in
  *@*) fail "image-name must not contain a digest: $INPUT_IMAGE_NAME" ;;
  *:*) image_repo=${INPUT_IMAGE_NAME%:*} ;;
  *) image_repo=$INPUT_IMAGE_NAME ;;
esac

set -- buildx build --platform "$INPUT_PLATFORM" --file "$INPUT_DOCKERFILE" --tag "$INPUT_IMAGE_NAME"

old_ifs=$IFS
IFS='
'
for tag in $INPUT_TAGS; do
  tag=$(printf '%s' "$tag" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [ -n "$tag" ] || continue
  check_arg tag "$tag"
  case "$tag" in *[[:space:]]*) fail "tag contains whitespace: $tag" ;; esac
  set -- "$@" --tag "$tag"
done
for label in $INPUT_LABELS; do
  label=$(printf '%s' "$label" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [ -n "$label" ] || continue
  check_arg label "$label"
  case "$label" in
    =* | *=*) ;;
    *) fail "label must be key=value: $label" ;;
  esac
  case "$label" in =*) fail "label key is empty: $label" ;; esac
  set -- "$@" --label "$label"
done
IFS=$old_ifs

metadata="$RUNNER_TEMP/docker-build-metadata.$$.json"
rm -f "$metadata"
set -- "$@" --metadata-file "$metadata"

if [ "$push" = true ]; then
  set -- "$@" --push
fi

# "--" ends options so the context can never be read as one.
set -- "$@" -- "$INPUT_CONTEXT"

echo "docker-build: push=$push image=$INPUT_IMAGE_NAME"
docker "$@"

digest=""
if [ "$push" = true ]; then
  [ -s "$metadata" ] || fail "buildx wrote no metadata file"
  digest=$(sed -n 's/.*"containerimage\.digest"[[:space:]]*:[[:space:]]*"\(sha256:[0-9a-f]\{64\}\)".*/\1/p' "$metadata" | head -n 1)
  case "$digest" in
    sha256:*) ;;
    *) fail "no pushed image digest in buildx metadata" ;;
  esac
  [ "${#digest}" -eq 71 ] || fail "malformed digest: $digest"
  if [ "$INPUT_VERIFY_DIGEST" = true ]; then
    docker buildx imagetools inspect -- "$image_repo@$digest" >/dev/null ||
      fail "registry does not serve $image_repo@$digest"
  fi
  echo "docker-build: pushed $image_repo@$digest"
fi
rm -f "$metadata"

{
  echo "pushed=$push"
  echo "image=$image_repo"
  echo "digest=$digest"
} >>"$GITHUB_OUTPUT"
