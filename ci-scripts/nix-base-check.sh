#!/usr/bin/env bash
# nix-base-check.sh — report which distro bases are STALE relative to their
# upstream source image. For each distro, compare the current upstream digest of
# its source image (ubuntu:24.04 / fedora:42 / alpine:3.21 / ubuntu:26.04) to the
# digest stamped on the local nix-<distro>:dev base by nix-base-build.sh.
# Stale = missing base, unstamped, or the upstream digest moved.
#
# CHECK_UPSTREAM=0 runs the LOCAL half only: a base that is missing or unstamped
# is still reported stale, but the upstream digest is not fetched or compared.
# The two halves are separable on purpose — "does this base exist" is a cheap
# local question that must be answered on EVERY pipeline, or a fresh runner (or
# one whose store was reset by gc) never rebuilds the bases and the build job
# dies on a missing base instead. Only the network-touching digest comparison is
# reserved for publishing pipelines.
#
# Runs INSIDE the DIND podman container. Prints exactly one machine-readable line
# (for the CI dotenv):
#   NIX_BASES_STALE=<space list of distro names>
# plus human-readable [base-check] lines on stderr.
set -euo pipefail

# Repo root. /work is where the DinD harness bind-mounts it; on a host that runs
# the build directly (docker-on-host) it is the checkout this script lives in.
# Explicit if/else on purpose: `A && echo X || cd Y && pwd` parses as
# ((A && echo) || cd) && pwd, so pwd runs even on the /work branch and the value
# comes back as two lines.
if [ -z "${KASM_REPO:-}" ]; then
  if [ -d /work/ci-scripts ]; then
    KASM_REPO=/work
  else
    KASM_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  fi
fi
# Exported, not just set: registry_auth_setup runs rf-credhelper-login.sh as a
# CHILD bash which re-reads KASM_REPO (and CONTAINER_CLI). Unexported, the child
# fell back to a literal /work — the first host-run pipeline failed exactly there.
export KASM_REPO

# Source images + registry auth, shared with nix-base-build.sh so a base can never
# be BUILT from one image and CHECKED against another.
. "${KASM_REPO}/ci-scripts/nix-base-src.sh"

WANT="${BASE_DISTROS:-ubuntu fedora alpine resolute}"
CHECK_UPSTREAM="${CHECK_UPSTREAM:-1}"

src_of() { base_src_image "$1"; }
# Only the upstream half needs credentials. NEVER fatal here: this script runs on
# every pipeline, and "cannot reach the private registry" must degrade to an
# unresolved digest, not take the prepare stage down.
# (Written as `if`, not `cond && { … }` — under `set -e` a false test as the last
# top-level command would exit the script.)
if [ "${CHECK_UPSTREAM}" = "1" ]; then
  registry_auth_setup || echo "[base-check] registry auth unavailable — private sources will read as unresolved" >&2
fi
nix_of() { case "$1" in ubuntu) echo localhost/nix-ubuntu:dev ;; fedora) echo localhost/nix-fedora:dev ;; alpine) echo localhost/nix-alpine:dev ;; resolute) echo localhost/nix-ubuntu-resolute:dev ;; stonking) echo localhost/nix-ubuntu-stonking:dev ;; esac; }

# The nixpkgs rev the base SHOULD have been built from. A base is a nix store
# closure as much as it is a distro image, and the two go stale independently:
# the distro digest can sit still for weeks while nixpkgs ships CVE fixes daily.
# Comparing only the distro digest is what froze the catalogue's base at a
# three-month-old nixpkgs, shipping openssl 3.6.2 and an unpatched perl long
# after the branch had moved past both.
#
# Resolved from the same ref the build uses (bin/nix-profiles.toml [nixpkgs].ref)
# so the comparison is against what a rebuild would actually produce. Empty when
# it cannot be resolved — offline, or no ref configured — and an empty value
# never forces a rebuild, matching how an unresolved upstream digest is handled
# below.
#
# The CALLER resolves it and passes NIXPKGS_REV_WANT. This script runs inside
# DIND_IMG (quay.io/podman/stable), which has NO nix binary — resolving here
# exited 127 and, because of `set -o pipefail`, took the whole prepare stage
# down with it instead of degrading to "unresolved" as intended. The runner host
# does have nix, so that is where the lookup belongs (.gitlab-ci.yml base-check).
#
# The local lookup below is a fallback for running this script by hand on a host
# that does have nix. It is guarded on the binary existing and can never fail the
# script: nix is kept out of any pipeline so pipefail has nothing to trip on.
NIXPKGS_REF="${NIXPKGS_REF:-}"
WANT_REV="${NIXPKGS_REV_WANT:-}"
if [ -z "${WANT_REV}" ] && [ -n "${NIXPKGS_REF}" ] && command -v nix >/dev/null 2>&1; then
  _meta="$(nix --extra-experimental-features 'nix-command flakes' \
      flake metadata --refresh --json "${NIXPKGS_REF}" 2>/dev/null || true)"
  WANT_REV="$(printf '%s' "${_meta}" \
    | sed -n 's/.*"revision":"\([0-9a-f]\{40\}\)".*/\1/p' | head -1)"
fi
if [ -n "${WANT_REV}" ]; then
  echo "[base-check] nixpkgs ${NIXPKGS_REF:-<unset>} rev ${WANT_REV}" >&2
else
  echo "[base-check] nixpkgs rev unresolved — rev comparison skipped (ref='${NIXPKGS_REF:-}')" >&2
fi

stale=""
for d in ${WANT}; do
  src="$(src_of "$d")"; nix="$(nix_of "$d")"
  [ -n "${src}" ] || { echo "[base-check] ${d}: unknown distro — treating as stale" >&2; stale="${stale} ${d}"; continue; }

  # Existence first, and always: this is what makes a cold or gc-reset store
  # self-healing rather than a build failure.
  if ! image_present "${nix}"; then
    echo "[base-check] ${d}: STALE (no local base)" >&2; stale="${stale} ${d}"; continue
  fi
  have="$("${CONTAINER_CLI}" image inspect --format '{{index .Config.Labels "dev.kasm.base.src-digest"}}' "${nix}" 2>/dev/null || true)"
  if [ -z "${have}" ] || [ "${have}" = "<no value>" ]; then
    echo "[base-check] ${d}: STALE (base unstamped)" >&2; stale="${stale} ${d}"; continue
  fi

  # nixpkgs-rev staleness is a LOCAL check (a label on an image we already have)
  # and is INDEPENDENT of the distro digest, so it belongs here with existence
  # and stamping — not behind the CHECK_UPSTREAM gate below.
  #
  # It was originally placed after the digest comparison, which meant `continue`
  # in the CHECK_UPSTREAM=0 branch skipped it entirely: the rev check only ran on
  # schedule/web/default-branch pipelines. Observed in pipeline 2727147431 — all
  # four bases reported "present and stamped … upstream comparison skipped" and
  # nothing rebuilt, while nixos-26.05 had moved to 6d65bfc1. That is precisely
  # the failure this check exists to catch, so the placement defeated its purpose.
  #
  # Stale here `continue`s: the base is already going to be rebuilt, and the
  # rebuild picks up a moved distro digest too, so it still appears once.
  if [ -n "${WANT_REV}" ]; then
    have_rev="$("${CONTAINER_CLI}" image inspect --format '{{index .Config.Labels "dev.kasm.base.nixpkgs-rev"}}' "${nix}" 2>/dev/null || true)"
    if [ -z "${have_rev}" ] || [ "${have_rev}" = "<no value>" ]; then
      echo "[base-check] ${d}: STALE (no nixpkgs-rev stamp — predates the rev check)" >&2
      stale="${stale} ${d}"; continue
    fi
    if [ "${have_rev}" != "${WANT_REV}" ]; then
      echo "[base-check] ${d}: STALE (nixpkgs moved: have=${have_rev} want=${WANT_REV})" >&2
      stale="${stale} ${d}"; continue
    fi
    echo "[base-check] ${d}: nixpkgs rev current (${have_rev})" >&2
  fi

  if [ "${CHECK_UPSTREAM}" != "1" ]; then
    echo "[base-check] ${d}: present and stamped (${have}); upstream comparison skipped" >&2
    continue
  fi

  # NON-fatal on purpose (unlike the builder): an unpullable source image — private
  # registry with no credentials on this pipeline, or a network blip — must degrade
  # to "unresolved, don't force a rebuild", never fail the prepare stage.
  pull_src "${src}" || true
  up="$(src_digest_of "${src}" || true)"
  if [ -n "${up}" ] && [ "${up}" != "${have}" ]; then
    echo "[base-check] ${d}: STALE (${src} moved: have=${have} upstream=${up})" >&2; stale="${stale} ${d}"
  elif [ -z "${up}" ]; then
    echo "[base-check] ${d}: upstream digest unresolved — leaving as-is (not forcing rebuild)" >&2
  else
    echo "[base-check] ${d}: distro image fresh (${have})" >&2
  fi

  # (the nixpkgs-rev comparison happens above, with the other local checks)
done

# normalise: dedup + trim
stale="$(printf '%s\n' ${stale} | sort -u | tr '\n' ' ' | sed 's/ *$//' | sed 's/^ *//')"
echo "NIX_BASES_STALE=${stale}"
# Hand the resolved rev to the base job so it stamps the SAME value this
# check will compare against next run. Resolving it twice could straddle a
# nixpkgs push and stamp a rev the base was not built from.
echo "NIXPKGS_REV_RESOLVED=${WANT_REV}"
