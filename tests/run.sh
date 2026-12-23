#!/bin/bash
# shellcheck disable=SC2181  # each case checks $? of run_script right after it runs
# Local by-effect tests for docker-build/build.sh and cosign-sign/sign.sh.
# Real scripts, stubbed docker/cosign on PATH. No network, registry or token.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod +x "$root/tests/stubs/docker" "$root/tests/stubs/cosign"

pass=0
failn=0
D=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
PWN="$work/pwned"

ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { failn=$((failn + 1)); echo "FAIL $1"; [ -f "$work/err" ] && sed 's/^/     | /' "$work/err"; }

# run_script NAME SCRIPT [VAR=value ...]: clean env except PATH/stubs.
run_script() {
  local script=$1
  shift
  : >"$work/log"
  : >"$work/out"
  env -i PATH="$root/tests/stubs:/usr/bin:/bin" HOME="$work" \
    STUB_LOG="$work/log" GITHUB_OUTPUT="$work/out" RUNNER_TEMP="$work" \
    "$@" sh "$root/$script" >"$work/stdout" 2>"$work/err"
}
has_arg() { grep -Fxq -- "[$1]" "$work/log"; }
no_docker() { ! grep -q -- '--- docker' "$work/log"; }
no_cosign() { ! grep -q -- '--- cosign' "$work/log"; }
out_is() { grep -Fxq -- "$1" "$work/out"; }
# Argument N (1-based) of the first recorded invocation of tool $1.
nth_arg() { awk -v t="--- $1" -v n="$2" '$0==t{on=1;c=0;next} /^--- /{if(on)exit} on{c++; if(c==n){print; exit}}' "$work/log"; }

DB=docker-build/build.sh
base=(INPUT_DOCKERFILE=images/x/Dockerfile INPUT_CONTEXT=images INPUT_IMAGE_NAME=ghcr.io/o/x:sha-1)

# ---- docker-build ----
run_script $DB "${base[@]}" EVENT_NAME=pull_request
if [ $? = 0 ] && ! has_arg --push && has_arg ghcr.io/o/x:sha-1 && out_is pushed=false && out_is digest= \
  && ! grep -q imagetools "$work/log"; then ok "db: PR + auto builds without push"; else bad "db: PR + auto builds without push"; fi

run_script $DB "${base[@]}" EVENT_NAME=push STUB_DIGEST=$D
if [ $? = 0 ] && has_arg --push && out_is pushed=true && out_is image=ghcr.io/o/x && out_is "digest=$D" \
  && has_arg "ghcr.io/o/x@$D"; then ok "db: push + auto pushes, reports digest, inspects repo@digest"; else bad "db: push + auto pushes, reports digest, inspects repo@digest"; fi

run_script $DB "${base[@]}" EVENT_NAME=pull_request INPUT_PUSH=true STUB_DIGEST=$D
if [ $? != 0 ] && no_docker; then ok "db: push=true refused on pull_request, docker not run"; else bad "db: push=true refused on pull_request, docker not run"; fi

run_script $DB "${base[@]}" EVENT_NAME=pull_request_target STUB_DIGEST=$D
if [ $? = 0 ] && ! has_arg --push; then ok "db: pull_request_target + auto does not push"; else bad "db: pull_request_target + auto does not push"; fi

run_script $DB "${base[@]}" EVENT_NAME=push INPUT_PUSH=false
if [ $? = 0 ] && ! has_arg --push && out_is pushed=false; then ok "db: push=false never pushes"; else bad "db: push=false never pushes"; fi

run_script $DB "${base[@]}" EVENT_NAME=push INPUT_PUSH=yes
if [ $? != 0 ] && no_docker; then ok "db: invalid push value refused"; else bad "db: invalid push value refused"; fi

run_script $DB "${base[@]}" EVENT_NAME=push
if [ $? != 0 ] && grep -q 'no pushed image digest' "$work/err"; then ok "db: push without digest in metadata fails"; else bad "db: push without digest in metadata fails"; fi

run_script $DB "${base[@]}" EVENT_NAME=push STUB_DIGEST=sha256:0123
if [ $? != 0 ]; then ok "db: short digest in metadata fails"; else bad "db: short digest in metadata fails"; fi

run_script $DB "${base[@]}" EVENT_NAME=push STUB_DIGEST=$D STUB_INSPECT_RC=1
if [ $? != 0 ] && grep -q 'does not serve' "$work/err"; then ok "db: registry inspect failure fails the step"; else bad "db: registry inspect failure fails the step"; fi

run_script $DB "${base[@]}" EVENT_NAME=push STUB_DIGEST=$D INPUT_VERIFY_DIGEST=false
if [ $? = 0 ] && ! grep -q imagetools "$work/log"; then ok "db: verify-digest=false skips inspect"; else bad "db: verify-digest=false skips inspect"; fi

run_script $DB "${base[@]}" EVENT_NAME=push STUB_BUILD_RC=7
if [ $? != 0 ] && ! grep -q '^digest=' "$work/out"; then ok "db: build failure propagates, no outputs"; else bad "db: build failure propagates, no outputs"; fi

# Injection payloads become literal single arguments; nothing executes.
inj="ghcr.io/o/x:\$(touch $PWN)"
run_script $DB INPUT_DOCKERFILE="f\`touch $PWN\`" INPUT_CONTEXT="c;touch $PWN" INPUT_IMAGE_NAME="$inj" \
  INPUT_TAGS=$'ghcr.io/o/x:latest\n  ghcr.io/o/x:*  \n\n' \
  INPUT_LABELS=$'org.opencontainers.image.source=https://x/y\nk=v w $(touch '"$PWN"')' EVENT_NAME=pull_request
if [ $? = 0 ] && [ ! -e "$PWN" ] && has_arg "$inj" && has_arg "f\`touch $PWN\`" && has_arg "c;touch $PWN" \
  && has_arg 'ghcr.io/o/x:*' && has_arg "k=v w \$(touch $PWN)" && has_arg ghcr.io/o/x:latest; then
  ok "db: shell metacharacters and globs pass as literal arguments"
else bad "db: shell metacharacters and globs pass as literal arguments"; fi

last=$(awk '/^--- docker/{n=0} {a[++n]=$0} END{print a[n-1] "|" a[n]}' "$work/log")
if [ "$last" = "[--]|[c;touch $PWN]" ]; then ok "db: context follows -- end-of-options"; else bad "db: context follows -- end-of-options ($last)"; fi

run_script $DB INPUT_DOCKERFILE=Dockerfile INPUT_CONTEXT=--output=type=local,dest=/ INPUT_IMAGE_NAME=x EVENT_NAME=pull_request
if [ $? != 0 ] && no_docker; then ok "db: option-like context refused"; else bad "db: option-like context refused"; fi

run_script $DB "${base[@]}" INPUT_TAGS=--push EVENT_NAME=pull_request
if [ $? != 0 ] && no_docker; then ok "db: option-like tag refused (cannot smuggle --push into a PR)"; else bad "db: option-like tag refused"; fi

run_script $DB "${base[@]}" INPUT_LABELS=novalue EVENT_NAME=pull_request
if [ $? != 0 ] && no_docker; then ok "db: label without = refused"; else bad "db: label without = refused"; fi

run_script $DB "${base[@]}" INPUT_PLATFORM='linux/amd64 --push' EVENT_NAME=pull_request
if [ $? != 0 ] && no_docker; then ok "db: platform with spaces refused"; else bad "db: platform with spaces refused"; fi

run_script $DB INPUT_DOCKERFILE=f INPUT_CONTEXT=c INPUT_IMAGE_NAME=ghcr.io/o/x@$D EVENT_NAME=push
if [ $? != 0 ] && no_docker; then ok "db: image-name with digest refused"; else bad "db: image-name with digest refused"; fi

run_script $DB INPUT_DOCKERFILE=f INPUT_CONTEXT=c INPUT_IMAGE_NAME=localhost:5000/o/x EVENT_NAME=push STUB_DIGEST=$D
if [ $? = 0 ] && out_is image=localhost:5000/o/x; then ok "db: registry port is not mistaken for a tag"; else bad "db: registry port is not mistaken for a tag"; fi

run_script $DB INPUT_DOCKERFILE=f INPUT_CONTEXT=c INPUT_IMAGE_NAME=localhost:5000/o/x:t EVENT_NAME=push STUB_DIGEST=$D
if [ $? = 0 ] && out_is image=localhost:5000/o/x; then ok "db: tag stripped after registry port"; else bad "db: tag stripped after registry port"; fi

# Backward compatibility with the 6e1a2d8 interface: only the original inputs.
run_script $DB INPUT_DOCKERFILE=./Dockerfile INPUT_CONTEXT=. INPUT_IMAGE_NAME=ghcr.io/o/app:abc EVENT_NAME=push STUB_DIGEST=$D
if [ $? = 0 ] && [ "$(nth_arg docker 3)" = "[--platform]" ] && [ "$(nth_arg docker 4)" = "[linux/amd64]" ] && has_arg --push; then
  ok "db: original inputs only: default platform, push on non-PR"
else bad "db: original inputs only: default platform, push on non-PR"; fi

# ---- cosign-sign ----
CS=cosign-sign/sign.sh
ID=https://github.com/O/R/.github/workflows/build-service-images.yml@refs/heads/main
SHA=0123456789abcdef0123456789abcdef01234567
cbase=(INPUT_IMAGE=ghcr.io/o/x "INPUT_DIGEST=$D" "INPUT_CERTIFICATE_IDENTITY=$ID" EVENT_NAME=push)

run_script $CS "${cbase[@]}" INPUT_WORKFLOW_SHA=$SHA
if [ $? = 0 ] \
  && [ "$(awk '/^--- cosign/{c++} c==1' "$work/log" | tr '\n' ' ')" = "--- cosign [sign] [--yes] [--] [ghcr.io/o/x@$D] " ] \
  && [ "$(awk '/^--- cosign/{c++} c==2' "$work/log" | tr '\n' ' ')" = "--- cosign [verify] [--certificate-identity] [$ID] [--certificate-oidc-issuer] [https://token.actions.githubusercontent.com] [--certificate-github-workflow-sha] [$SHA] [--] [ghcr.io/o/x@$D] " ] \
  && out_is "ref=ghcr.io/o/x@$D"; then
  ok "cs: signs and verifies exactly image@digest with identity, issuer and sha"
else bad "cs: signs and verifies exactly image@digest with identity, issuer and sha"; cat "$work/log"; fi

for d in "" sha256:0123 "sha256:${D#sha256:}0" "SHA256:${D#sha256:}" "sha256:$(echo "${D#sha256:}" | tr a-f A-F)" latest "sha512:${D#sha256:}" "$D;touch $PWN"; do
  run_script $CS INPUT_IMAGE=ghcr.io/o/x "INPUT_DIGEST=$d" INPUT_CERTIFICATE_IDENTITY=$ID EVENT_NAME=push
  if [ $? != 0 ] && no_cosign && [ ! -e "$PWN" ]; then ok "cs: bad digest '$d' refused before cosign"; else bad "cs: bad digest '$d' refused before cosign"; fi
done

for img in ghcr.io/o/x:latest "ghcr.io/o/x@$D" -ghcr.io/o/x "ghcr.io/o/x y" ""; do
  run_script $CS "INPUT_IMAGE=$img" INPUT_DIGEST=$D INPUT_CERTIFICATE_IDENTITY=$ID EVENT_NAME=push
  if [ $? != 0 ] && no_cosign; then ok "cs: bad image '$img' refused"; else bad "cs: bad image '$img' refused"; fi
done

run_script $CS INPUT_IMAGE=localhost:5000/o/x INPUT_DIGEST=$D INPUT_CERTIFICATE_IDENTITY=$ID EVENT_NAME=push
if [ $? = 0 ] && has_arg "localhost:5000/o/x@$D"; then ok "cs: registry with port accepted"; else bad "cs: registry with port accepted"; fi

for ev in pull_request pull_request_target; do
  run_script $CS "${cbase[@]/EVENT_NAME=push/EVENT_NAME=$ev}"
  if [ $? != 0 ] && no_cosign; then ok "cs: refuses to sign on $ev"; else bad "cs: refuses to sign on $ev"; fi
done

run_script $CS "${cbase[@]}" STUB_SIGN_RC=1
if [ $? != 0 ] && ! grep -q '^\[verify\]' "$work/log" && ! grep -q '^ref=' "$work/out"; then ok "cs: sign failure fails before verify"; else bad "cs: sign failure fails before verify"; fi

run_script $CS "${cbase[@]}" STUB_VERIFY_RC=1
if [ $? != 0 ] && grep -q 'verification failed' "$work/err" && ! grep -q '^ref=' "$work/out"; then ok "cs: verify failure fails the step"; else bad "cs: verify failure fails the step"; fi

run_script $CS "${cbase[@]}" INPUT_VERIFY=false
if [ $? = 0 ] && ! grep -q '^\[verify\]' "$work/log"; then ok "cs: verify=false skips verification"; else bad "cs: verify=false skips verification"; fi

for id in "" "O/R/.github/workflows/x.yml@refs/heads/main" "--certificate-identity-regexp=.*"; do
  run_script $CS INPUT_IMAGE=ghcr.io/o/x INPUT_DIGEST=$D "INPUT_CERTIFICATE_IDENTITY=$id" EVENT_NAME=push
  if [ $? != 0 ] && no_cosign; then ok "cs: identity '$id' refused"; else bad "cs: identity '$id' refused"; fi
done

for s in abc "${SHA^^}" "${SHA}0" "$SHA;x"; do
  run_script $CS "${cbase[@]}" "INPUT_WORKFLOW_SHA=$s"
  if [ $? != 0 ] && no_cosign; then ok "cs: workflow-sha '$s' refused"; else bad "cs: workflow-sha '$s' refused"; fi
done

run_script $CS "${cbase[@]}" INPUT_CERTIFICATE_OIDC_ISSUER=http://evil
if [ $? != 0 ] && no_cosign; then ok "cs: non-https issuer refused"; else bad "cs: non-https issuer refused"; fi

echo "passed=$pass failed=$failn"
[ "$failn" = 0 ]
