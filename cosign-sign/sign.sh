#!/bin/sh
# Keyless-sign one image by digest, then verify that exact digest against the
# expected certificate identity. Inputs arrive through the environment only.
set -eu
set -f

fail() {
  echo "cosign-sign: $*" >&2
  exit 1
}

: "${INPUT_IMAGE:=}" "${INPUT_DIGEST:=}" "${INPUT_CERTIFICATE_IDENTITY:=}"
: "${INPUT_CERTIFICATE_OIDC_ISSUER:=https://token.actions.githubusercontent.com}"
: "${INPUT_WORKFLOW_SHA:=}" "${INPUT_VERIFY:=true}" "${EVENT_NAME:=}"
: "${GITHUB_OUTPUT:=/dev/null}"

case "$EVENT_NAME" in
  pull_request | pull_request_target) fail "refusing to sign on $EVENT_NAME events" ;;
esac

case "$INPUT_IMAGE" in
  '') fail "image is empty" ;;
  -* | *[[:space:]]*) fail "image is not a plain repository reference: $INPUT_IMAGE" ;;
esac
image_last=${INPUT_IMAGE##*/}
case "$image_last" in
  *[:@]*) fail "image must be a repository without tag or digest: $INPUT_IMAGE" ;;
esac

# Exactly sha256: followed by 64 lowercase hex characters.
digest_hex=${INPUT_DIGEST#sha256:}
if [ "$digest_hex" = "$INPUT_DIGEST" ] || [ "${#digest_hex}" -ne 64 ]; then
  fail "digest must be sha256:<64 hex>: '$INPUT_DIGEST'"
fi
case "$digest_hex" in
  *[!0-9a-f]*) fail "digest must be sha256:<64 hex>: '$INPUT_DIGEST'" ;;
esac

case "$INPUT_CERTIFICATE_IDENTITY" in
  https://*) ;;
  *) fail "certificate-identity must be an https:// workflow identity" ;;
esac
case "$INPUT_CERTIFICATE_OIDC_ISSUER" in
  https://*) ;;
  *) fail "certificate-oidc-issuer must be an https:// URL" ;;
esac
if [ -n "$INPUT_WORKFLOW_SHA" ]; then
  case "$INPUT_WORKFLOW_SHA" in
    *[!0-9a-f]*) fail "workflow-sha must be a full lowercase commit SHA" ;;
  esac
  [ "${#INPUT_WORKFLOW_SHA}" -eq 40 ] || fail "workflow-sha must be a full lowercase commit SHA"
fi

ref="$INPUT_IMAGE@$INPUT_DIGEST"

echo "cosign-sign: signing $ref"
cosign sign --yes -- "$ref"

if [ "$INPUT_VERIFY" = true ]; then
  set -- verify \
    --certificate-identity "$INPUT_CERTIFICATE_IDENTITY" \
    --certificate-oidc-issuer "$INPUT_CERTIFICATE_OIDC_ISSUER"
  if [ -n "$INPUT_WORKFLOW_SHA" ]; then
    set -- "$@" --certificate-github-workflow-sha "$INPUT_WORKFLOW_SHA"
  fi
  echo "cosign-sign: verifying $ref as $INPUT_CERTIFICATE_IDENTITY"
  cosign "$@" -- "$ref" >/dev/null || fail "verification failed for $ref"
  echo "cosign-sign: verified $ref"
fi

echo "ref=$ref" >>"$GITHUB_OUTPUT"
