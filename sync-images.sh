#!/usr/bin/env bash
#
# sync-images.sh -- keep the RStudio Singularity images on this cluster in step
# with the container images published by https://github.com/mjz1/rstudio-img
#
# The registry is the source of truth. Every local image carries a `.digest`
# sidecar recording the registry manifest digest it was pulled from, so drift is
# detected with three HTTP HEAD requests instead of a 4 GB download.
#
#   sync-images.sh                  check; on a terminal, offers to pull if stale
#   sync-images.sh --check          the same, said explicitly (for scripts)
#   sync-images.sh --sync           pull stale images (one sbatch job per version,
#                                   run in parallel)
#   sync-images.sh --sync --local   pull inline, for use inside an allocation
#   sync-images.sh --sync 4.6       restrict to specific R versions
#   sync-images.sh --watch          follow the running/submitted sync jobs' logs
#   sync-images.sh --image-dir P    one-off target for THIS run (config unchanged;
#                                   re-run install.sh to move images permanently)
#   sync-images.sh --manifest       rebuild images.json from what is on disk
#
# Images are rolled in place but the previous build is retained as
# `rstudio-<ver>.sif.prev` (a hardlink, so it costs no extra disk until the new
# image lands). Rollback is therefore a rename, not a re-pull.
#
# A freshly pulled image must pass a launch canary before it replaces the live
# one: rserver is started under singularity on the pulling node with the same
# flag set script.sh.erb uses, and must serve its sign-in page. A candidate
# that fails leaves the current image untouched. RSTUDIO_SYNC_SMOKE=0 skips
# the canary (see smoke_launch below).
#
# Configuration comes from ~/.config/rstudio_dev/config (written by install.sh);
# the environment overrides it. The keys that matter here:
#
#   RSTUDIO_IMAGE_DIR   where .sif files live          (shared artifact)
#   R_LIBS_ROOT         where R package libraries live (per-user)
#   RSTUDIO_VERSIONS    space-separated R minor versions to track
#   RSTUDIO_WORK_DIR    holds the container pull cache (.cache/singularity)
#   RSTUDIO_SYNC_ROLE   maintainer = may pull; consumer = read-only, --sync refused
#   RSTUDIO_SINGULARITY container runtime (singularity | apptainer)
#
set -euo pipefail

# Config file written by install.sh; environment still wins over it.
# shellcheck source=conf.sh
[ -r "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/conf.sh" ] \
    && . "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/conf.sh"

IMAGE_DIR="${RSTUDIO_IMAGE_DIR:-$HOME/work/images/rstudio}"
R_LIBS_ROOT="${R_LIBS_ROOT:-$HOME/work/R/x86_64-pc-linux-gnu-library}"
WORK_DIR="${RSTUDIO_WORK_DIR:-$HOME/work}"
SINGULARITY="${RSTUDIO_SINGULARITY:-singularity}"
SYNC_ROLE="${RSTUDIO_SYNC_ROLE:-maintainer}"
GHCR_REPO="${RSTUDIO_GHCR_REPO:-mjz1/rstudio-img}"
DOCKER_REPO="${RSTUDIO_DOCKER_REPO:-zatzmanm/rstudio}"
KEEP_PREV="${RSTUDIO_KEEP_PREV:-1}"

read -r -a VERSIONS <<<"${RSTUDIO_VERSIONS:-4.3 4.4 4.5 4.6}"

SBATCH_PARTITION="${RSTUDIO_SYNC_PARTITION:-cpushort}"
SBATCH_TIME="${RSTUDIO_SYNC_TIME:-02:00:00}"
SBATCH_CPUS="${RSTUDIO_SYNC_CPUS:-2}"
# Per job, and each job pulls ONE image. Converting an image to SIF peaked at
# ~25 GB RSS (2026-12, job 16028457); 8G was OOM-killed mid-mksquashfs.
SBATCH_MEM="${RSTUDIO_SYNC_MEM:-32G}"

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

# Names this process's partial pulls. Parallel sync jobs share the image dir
# but run on different nodes, where a bare $$ can collide -- and the EXIT
# trap deletes by this token, so a collision would delete another job's pull.
RUN_TOKEN="${SLURM_JOB_ID:-$(hostname -s 2>/dev/null || echo h)}.$$"
MANIFEST="$IMAGE_DIR/images.json"
LOGDIR="$IMAGE_DIR/.sync-logs"

# Registries serve the manifest under whichever media type the client asks for.
# Ask for all four or the digest header comes back empty for multi-arch indexes.
ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json'

# Shared UI kit (colour/glyphs, degrading to plain when not a TTY). Fallbacks
# below keep a lone copy of this script working without its siblings.
if [ -r "$(dirname "$SELF")/ui.sh" ]; then
    # shellcheck source=ui.sh
    . "$(dirname "$SELF")/ui.sh"
else
    C_R='' C_B='' C_DIM='' C_HDR='' C_OK='' C_WARN='' C_ERR=''
    G_OK='ok' G_BAD='x' G_WARN='!' G_DOT='/'
    die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
    warn() { printf '! warn: %s\n' "$*" >&2; }
    note() { printf '  %s\n' "$*"; }
    ok()   { printf '  %s %s\n' "$G_OK" "$*"; }
    # The sbatch path ALWAYS runs on these stubs: slurm copies the submitted
    # script into its spool dir, so ui.sh is never beside it. A ui.sh function
    # used here but missing below kills the sync job at startup (head2 did,
    # silently, for every sbatch'd sync after 9cbad8b introduced the call).
    head2(){ printf '\n%s\n' "$1"; }
fi
log()  { printf '%s\n' "$*" >&2; }

# A controlling terminal we may prompt on. Same /dev/tty gate as install.sh.
_tty() { [[ -e /dev/tty ]] && (exec </dev/tty) 2>/dev/null; }

# --- registry -----------------------------------------------------------------

_json_field() { python3 -c 'import sys,json; print(json.load(sys.stdin)["'"$1"'"])'; }

_ghcr_token()     { curl -fsS "https://ghcr.io/token?scope=repository:${GHCR_REPO}:pull" | _json_field token; }
_dockerhub_token(){ curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${DOCKER_REPO}:pull" | _json_field token; }

# _digest <host> <repo> <token> <tag>
_digest() {
    curl -fsSI -H "Authorization: Bearer $3" -H "Accept: $ACCEPT" \
        "https://$1/v2/$2/manifests/$4" 2>/dev/null \
        | tr -d '\r' | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}'
}

# Echo "<digest> <repo-ref>" for a tag. GHCR first, Docker Hub as fallback; the
# publish workflow pushes an identical image to both, so either is authoritative.
registry_digest() {
    local tag="$1" tok dig
    if tok=$(_ghcr_token) && dig=$(_digest ghcr.io "$GHCR_REPO" "$tok" "$tag") && [[ -n $dig ]]; then
        printf '%s ghcr.io/%s\n' "$dig" "$GHCR_REPO"; return 0
    fi
    if tok=$(_dockerhub_token) && dig=$(_digest registry-1.docker.io "$DOCKER_REPO" "$tok" "$tag") && [[ -n $dig ]]; then
        printf '%s %s\n' "$dig" "$DOCKER_REPO"; return 0
    fi
    return 1
}

local_digest() { local f="$IMAGE_DIR/rstudio-$1.sif.digest"; [[ -r $f ]] && cat "$f" || true; }

short() { printf '%.19s…' "${1#sha256:}"; }

# --- image introspection ------------------------------------------------------

# The images are already self-describing, so nothing upstream needs to change:
# rocker's base carries OCI labels and R/RStudio/Quarto each report a version.
introspect() {
    local sif="$1" r rstudio quarto
    r=$("$SINGULARITY" exec "$sif" R --version 2>/dev/null | sed -nE '1s/^R version ([0-9.]+).*/\1/p') || true
    rstudio=$("$SINGULARITY" exec "$sif" rstudio-server version 2>/dev/null | awk 'NR==1{print $1}') || true
    quarto=$("$SINGULARITY" exec "$sif" quarto --version 2>/dev/null | head -1) || true
    printf '%s\t%s\t%s\n' "${r:-unknown}" "${rstudio:-unknown}" "${quarto:-unknown}"
}

write_info() { # write_info <ver> <digest> <ref> <r_full> <rstudio> <quarto>
    python3 - "$IMAGE_DIR/rstudio-$1.sif.info" "$@" <<'PY'
import json, sys, datetime
out, ver, digest, ref, r_full, rstudio, quarto = sys.argv[1:8]
json.dump({
    "r_version": ver, "digest": digest, "source": ref,
    "r_full": r_full, "rstudio": rstudio, "quarto": quarto,
    "pulled_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
}, open(out, "w"), indent=2)
open(out, "a").write("\n")
PY
}

# --- launch canary ------------------------------------------------------------

# A pulled image is not installed until rserver, started the way script.sh.erb
# starts it, serves its sign-in page from THIS node under singularity -- the
# real runtime, which no registry-side CI can exercise. The upstream repo's CI
# smoke-tests every publish under docker, but singularity is where the host
# environment leaks in and where rootless is not optional. rserver refuses to
# start on an unknown option, so an RStudio release that drops a flag the app
# passes fails HERE, in the sync job's log -- not as a user's session whose
# only symptom is "wait_until_port_used timed out".
#
# THE FLAG LIST MIRRORS script.sh.erb's rserver invocation; test/run.sh fails
# if the two drift. Only runs where pulls run (the sbatch job or --local, both
# on a compute allocation), so it never puts compute on a login node.
#
# RSTUDIO_SYNC_SMOKE=0 skips it -- the escape hatch for when the canary itself
# is wrong and a pull must not be blocked.
smoke_launch() { # smoke_launch <sif>
    local sif="$1"
    local work port pid ok=1
    work=$(mktemp -d "${TMPDIR:-/tmp}/rstudio-canary.XXXXXX")
    mkdir -p "$work/tmp" "$work/run" "$work/lib"

    # The same database.conf script.sh.erb writes (the deb's copy is 0600
    # root:root, fatal under rootless singularity on RStudio >= 2026.06).
    printf 'provider=sqlite\ndirectory=/var/lib/rstudio-server\n' > "$work/tmp/database.conf"
    chmod 600 "$work/tmp/database.conf"

    # rserver to stderr so a startup failure lands in this sync job's log --
    # the same reason script.sh.erb binds its own logging.conf.
    printf '[*]\nlog-level=warn\nlogger-type=stderr\n' > "$work/logging.conf"

    # Stubs of the app's PAM helper and rsession wrapper: the flags need a
    # valid executable (2026.07+ validates configured paths), not the real
    # per-session ceremony. The sign-in page never invokes either.
    printf '#!/usr/bin/env bash\nread -rs P\n[ "$P" = "$RSTUDIO_PASSWORD" ]\n' > "$work/auth"
    printf '#!/usr/bin/env bash\nexec /usr/lib/rstudio-server/bin/rsession "$@"\n' > "$work/rsession.sh"
    chmod 700 "$work/auth" "$work/rsession.sh"

    # An OS-assigned free port; python3 is already a dependency of this script.
    port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')

    # Poll the node's NETWORK address, not loopback: the OnDemand web node
    # connects across the network, so that is the reachability that matters.
    # A loopback poll would vouch for an rserver no browser could reach --
    # e.g. one whose bind address regressed to loopback-only. First IPv4
    # specifically (hostname -I can lead with IPv6, malformed in a URL
    # without brackets); if the fallback to loopback fires, say so, because
    # it silently gives up exactly the coverage described above.
    local addr
    addr=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)
    if [[ -z $addr ]]; then
        log "    canary: no IPv4 from hostname -I; polling loopback (bind-address coverage lost)"
        addr=127.0.0.1
    fi

    # Note the deliberate nesting: $work usually lives under host /tmp, so
    # the "$work:$work" self-bind (which makes the auth/rsession stubs
    # reachable at their host paths) lands INSIDE the fresh "$work/tmp:/tmp"
    # mount. That requires singularity to create the mountpoint in the
    # just-mounted /tmp -- fine with overlay/underlay (verified live, jobs
    # 2200956/2201352), and if a site config ever rejects it the canary
    # fails CLOSED with singularity's bind error in the log,
    # RSTUDIO_SYNC_SMOKE=0 being the escape hatch.
    "$SINGULARITY" exec \
        -B "$work/tmp:/tmp" \
        -B "$work/run:/run" \
        -B "$work/lib:/var/lib/rstudio-server" \
        -B "$work/logging.conf:/etc/rstudio/logging.conf" \
        -B "$work:$work" \
        "$sif" rserver \
        --database-config-file=/tmp/database.conf \
        --server-user="$USER" \
        --www-address=0.0.0.0 \
        --www-port="$port" \
        --auth-none=0 \
        --auth-pam-require-password-prompt=0 \
        --auth-pam-helper-path="$work/auth" \
        --auth-encrypt-password=0 \
        --auth-timeout-minutes=10080 \
        --rsession-path="$work/rsession.sh" \
        > "$work/rserver.log" 2>&1 &
    pid=$!

    # A healthy rserver serves the page in seconds; 120 covers a busy node.
    local deadline=$((SECONDS + 120))
    until curl -fsS -o "$work/signin.html" "http://${addr}:${port}/auth-sign-in" 2>/dev/null; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log "    canary: rserver exited before serving the sign-in page"
            ok=0; break
        fi
        if (( SECONDS >= deadline )); then
            log "    canary: rserver never served /auth-sign-in within 120s"
            ok=0; break
        fi
        sleep 2
    done

    if (( ok )) && ! grep -qi rstudio "$work/signin.html" 2>/dev/null; then
        log "    canary: /auth-sign-in answered but is not an RStudio sign-in page"
        ok=0
    fi

    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true

    if (( ok )); then
        log "    canary: rserver served the sign-in page with the app's flag set"
    else
        log "    canary: rserver output follows"
        sed 's/^/    | /' "$work/rserver.log" >&2 || true
    fi
    rm -rf "$work"
    (( ok ))
}

# --- pulling ------------------------------------------------------------------

pull_one() { # pull_one <ver> <digest> <repo-ref>
    local ver="$1" digest="$2" ref="$3"
    local target="$IMAGE_DIR/rstudio-$ver.sif"
    local tmp="$IMAGE_DIR/.rstudio-$ver.$RUN_TOKEN.partial.sif"

    # The 8 GB directory literally named '~' in the image dir came from an
    # unexpanded tilde here. Set it explicitly, and skip the blob cache
    # entirely: it doubles peak disk for images we pull once a month.
    export SINGULARITY_CACHEDIR="${SINGULARITY_CACHEDIR:-$WORK_DIR/.cache/singularity}"
    mkdir -p "$SINGULARITY_CACHEDIR"

    log "==> R $ver: pulling $ref@$(short "$digest")"
    "$SINGULARITY" pull --disable-cache "$tmp" "docker://${ref}@${digest}" >&2

    local info r_full rstudio quarto
    info=$(introspect "$tmp")
    IFS=$'\t' read -r r_full rstudio quarto <<<"$info"

    # Guard against a tag that no longer holds the R version it claims -- the
    # exact class of mistake that let rstudio-v2.0.sif silently mean R 4.4.1.
    [[ $r_full == ${ver}.* || $r_full == "$ver" ]] \
        || die "R $ver: image reports R $r_full; refusing to install (digest $digest)"

    # Promote only an image that actually launches. On failure the current
    # image stays live for the whole lab, and pull_one RETURNS rather than
    # dies so the remaining versions still sync (the caller collects the
    # failures). The candidate is renamed out of the EXIT trap's
    # *.partial.sif cleanup glob first -- a `die` here used to promise
    # "candidate kept at ..." while the trap deleted it on exit, sending
    # the maintainer to inspect a file that no longer existed.
    if [[ ${RSTUDIO_SYNC_SMOKE:-1} != 0 ]]; then
        log "==> R $ver: launch canary (RSTUDIO_SYNC_SMOKE=0 skips)"
        if ! smoke_launch "$tmp"; then
            local rejected="${tmp%.partial.sif}.rejected.sif"
            mv -f "$tmp" "$rejected"
            log "    R $ver: candidate FAILED the launch canary; current image stays live (candidate kept at $rejected)"
            return 1
        fi
    fi

    # Retain the outgoing build as a hardlink, then swap the name atomically.
    # There is no window in which rstudio-<ver>.sif does not resolve, so an
    # OnDemand session starting mid-sync can never see a partial image.
    if [[ -e $target ]]; then
        if (( KEEP_PREV > 0 )); then
            ln -f "$target" "$target.prev"
            [[ -r $target.digest ]] && cp -f "$target.digest" "$target.prev.digest"
        else
            rm -f "$target.prev" "$target.prev.digest"
        fi
    fi
    mv -f "$tmp" "$target"
    chmod 0755 "$target"
    printf '%s\n' "$digest" >"$target.digest"
    write_info "$ver" "$digest" "$ref" "$r_full" "$rstudio" "$quarto"
    # The .sif is chmod'd explicitly, but the sidecars inherit the maintainer's
    # umask -- and under umask 077 they come out group-unreadable, which quietly
    # breaks every CONSUMER: their form loses its version labels and their check
    # reports every image UNKNOWN. Sidecars exist to be read by people who are
    # not the maintainer, so their mode must not depend on who ran the pull.
    chmod 0644 "$target.digest" "$target.info" 2>/dev/null || true

    log "    installed R $r_full, RStudio $rstudio, Quarto $quarto"
}

update_latest_symlink() {
    local newest
    newest=$(find "$IMAGE_DIR" -maxdepth 1 -name 'rstudio-[0-9]*.sif' -printf '%f\n' 2>/dev/null \
        | sed -nE 's/^rstudio-([0-9]+\.[0-9]+)\.sif$/\1/p' | sort -V | tail -1)
    [[ -n $newest ]] || return 0
    ln -sfn "rstudio-$newest.sif" "$IMAGE_DIR/rstudio-latest.sif"
    log "==> rstudio-latest.sif -> rstudio-$newest.sif"
}

rebuild_manifest() {
    python3 - "$MANIFEST" "$IMAGE_DIR" <<'PY'
import glob, json, os, re, sys
out, d = sys.argv[1], sys.argv[2]
entries = []
for p in sorted(glob.glob(os.path.join(d, "rstudio-*.sif.info"))):
    with open(p) as fh:
        entries.append(json.load(fh))
entries.sort(key=lambda e: [int(x) for x in e["r_version"].split(".")], reverse=True)
with open(out, "w") as fh:
    json.dump(entries, fh, indent=2)
    fh.write("\n")
print(f"wrote {out} ({len(entries)} images)", file=sys.stderr)
PY
    chmod 0644 "$MANIFEST" 2>/dev/null || true   # same umask reasoning as the sidecars
}

# --- presentation ---------------------------------------------------------------

# "pulled 12d ago", from the ISO-8601 pulled_at in the .info sidecar.
_age_of() {
    local ts then now d
    ts=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pulled_at",""))' "$1" 2>/dev/null) || return 1
    [[ -n $ts ]] || return 1
    then=$(date -d "$ts" +%s 2>/dev/null) || return 1
    now=$(date +%s)
    d=$(( (now - then) / 86400 ))
    case $d in 0) printf 'today' ;; 1) printf 'yesterday' ;; *) printf '%dd ago' "$d" ;; esac
}

_row() {  # _row <colour> <glyph> <ver> <status> <detail>
    printf '  %s%s%s %-5s %s%-11s%s %s
' "$1" "$2" "$C_R" "$3" "$1" "$4" "$C_R" "$5"
}

# Sync jobs queued or running now (one per R version being pulled).
# Echoes "<jobid> <state> <elapsed>" per line; empty when none.
running_sync_jobs() {
    command -v squeue >/dev/null 2>&1 || return 0
    # Excluding our OWN job id (not "any job") is what lets a human inside an
    # salloc still get job-awareness while the sbatch'd sync job never sees
    # itself and refuses to run.
    squeue -h -u "$USER" -n rstudio-img-sync -o '%i %T %M' 2>/dev/null \
        | awk -v me="${SLURM_JOB_ID:-}" '$1 != me'
}

# --- commands -----------------------------------------------------------------

# Populates STALE[] with versions whose local digest != registry digest.
declare -a STALE=()
declare -A REMOTE_DIGEST=() REMOTE_REF=()

check() {
    local ver loc rem ref line age info
    printf '    %-5s %-11s %s\n' "R" "STATUS" "DETAIL"
    for ver in "${VERSIONS[@]}"; do
        info="$IMAGE_DIR/rstudio-$ver.sif.info"
        age="$(_age_of "$info" || true)"
        if ! line=$(registry_digest "$ver"); then
            _row "$C_WARN" "$G_WARN" "$ver" "UNREACHABLE" "no digest from either registry"
            continue
        fi
        rem=${line%% *}; ref=${line##* }
        REMOTE_DIGEST[$ver]=$rem; REMOTE_REF[$ver]=$ref
        loc=$(local_digest "$ver")

        if [[ ! -e $IMAGE_DIR/rstudio-$ver.sif ]]; then
            STALE+=("$ver")
            _row "$C_ERR" "$G_BAD" "$ver" "MISSING" "never pulled $G_DOT $(short "$rem")"
        elif [[ -z $loc ]]; then
            STALE+=("$ver")
            _row "$C_WARN" "$G_WARN" "$ver" "UNKNOWN" "no .digest sidecar; will re-pull"
        elif [[ $loc != "$rem" ]]; then
            STALE+=("$ver")
            _row "$C_WARN" "$G_WARN" "$ver" "STALE" "tag moved $(short "$loc") -> $(short "$rem")${age:+ $G_DOT pulled $age}"
        else
            local detail=""
            if [[ -r $info ]]; then
                # %-format, not an f-string: this cluster's python3 is 3.6.
                detail="$(python3 -c 'import json,sys; i=json.load(open(sys.argv[1])); print("R %s %s RStudio %s" % (i["r_full"], sys.argv[2], i["rstudio"]))' "$info" "$G_DOT" 2>/dev/null || true)"
            fi
            detail="${detail:-$(short "$rem")}${age:+ $G_DOT pulled $age}"
            _row "$C_OK" "$G_OK" "$ver" "up to date" "$detail"
        fi
    done
    if [[ -d $R_LIBS_ROOT ]]; then
        for ver in "${VERSIONS[@]}"; do
            [[ -d "$R_LIBS_ROOT/${ver}_singularity" ]] \
                || log "warning: R $ver has no package library at $R_LIBS_ROOT/${ver}_singularity (it will not appear in the OnDemand form)"
        done
    fi
}

sync_local() {
    local ver failed="" busy="" fd
    # Locking is per version, so the parallel per-version sbatch jobs (and an
    # inline --local run beside them) never block each other -- but two runs
    # can never pull the SAME version into the same name. A version another
    # run holds is skipped, not failed: that run is already doing the work.
    #
    # One canary-rejected version must not abandon the rest: pull_one returns
    # nonzero on a rejection (its hard `die`s still abort everything), the
    # loop continues, and the symlink + manifest are rebuilt for whatever DID
    # promote -- images.json must describe what is actually on disk. The
    # final die keeps the job loudly red.
    for ver in "$@"; do
        exec {fd}>"$IMAGE_DIR/.sync-$ver.lock"
        if ! flock -n "$fd"; then
            warn "R $ver: another sync holds $IMAGE_DIR/.sync-$ver.lock; skipping"
            busy="${busy:+$busy }$ver"
            exec {fd}>&-
            continue
        fi
        pull_one "$ver" "${REMOTE_DIGEST[$ver]}" "${REMOTE_REF[$ver]}" \
            || failed="${failed:+$failed }$ver"
        exec {fd}>&-
    done
    # The symlink and images.json are shared by every version, so their
    # rewrite is serialised across jobs. Blocking, not -n: each job must get
    # its turn, and the critical section takes well under a second.
    # rebuild_manifest reads every .info on disk, so whichever job goes last
    # leaves a manifest that covers all of them.
    exec 9>"$IMAGE_DIR/.sync.lock"
    flock -w 300 9 || die "timed out waiting for $IMAGE_DIR/.sync.lock to update the manifest"
    update_latest_symlink
    rebuild_manifest
    exec 9>&-
    [[ -z $failed ]] || die "canary-rejected, NOT installed: $failed (candidates kept as .rstudio-<ver>.*.rejected.sif in $IMAGE_DIR; delete them once inspected)"
    [[ -z $busy ]] || note "skipped (held by another sync): $busy"
}

declare -a SYNC_JIDS=()
sync_sbatch() {
    mkdir -p "$LOGDIR"
    # The job cannot re-derive any of this: slurm runs a COPY of this script
    # from its spool dir, so conf.sh is never beside it -- and conf.sh's
    # values are plain variables, which sbatch's default --export=ALL does
    # not carry. Without these exports the job silently falls back to
    # env-or-default and syncs the WRONG TREE (the default image dir, not
    # the configured one). Exporting here is process-local -- this script's
    # own environment, gone at exit -- so conf.sh's no-export rule holds for
    # the user's shell; inside the job, env-wins precedence picks these up.
    export RSTUDIO_IMAGE_DIR="$IMAGE_DIR" RSTUDIO_SYNC_ROLE="$SYNC_ROLE" \
           RSTUDIO_GHCR_REPO="$GHCR_REPO" RSTUDIO_DOCKER_REPO="$DOCKER_REPO" \
           RSTUDIO_KEEP_PREV="$KEEP_PREV" RSTUDIO_VERSIONS="${VERSIONS[*]}" \
           RSTUDIO_SINGULARITY="$SINGULARITY"
    # One job per version, so the pulls (each a multi-GB download plus a
    # squashfs build) run side by side instead of back to back.
    local ver jid
    for ver in "$@"; do
        jid=$(sbatch --parsable \
            --job-name=rstudio-img-sync \
            --partition="$SBATCH_PARTITION" \
            --time="$SBATCH_TIME" \
            --cpus-per-task="$SBATCH_CPUS" \
            --mem="$SBATCH_MEM" \
            --output="$LOGDIR/sync-%j.log" \
            "$SELF" --sync --local "$ver") || { warn "R $ver: sbatch failed; not submitted"; continue; }
        SYNC_JIDS+=("$jid")
        ok "submitted job $jid to pull R $ver" >&2
        log "    log: $LOGDIR/sync-$jid.log"
    done
    (( ${#SYNC_JIDS[@]} )) || die "no sync job could be submitted"
}

# Follow sync jobs: poll their state, tail each log once it exists, and
# re-check when all have left the queue. Ctrl-C detaches; the jobs continue.
watch_jobs() {
    local jid state live tailpids=()
    local -A prev=() tailed=()
    trap 'kill "${tailpids[@]}" 2>/dev/null; echo; note "detached -- jobs ${*} continue; logs: $LOGDIR/sync-<jobid>.log"; exit 0' INT
    while :; do
        live=0
        for jid in "$@"; do
            state="$(squeue -h -j "$jid" -o '%T' 2>/dev/null || true)"
            [[ -n $state ]] && live=1
            if [[ -n $state && $state != "${prev[$jid]:-}" ]]; then
                note "job $jid $G_DOT $state"
                prev[$jid]="$state"
            fi
            if [[ -z ${tailed[$jid]:-} && -f $LOGDIR/sync-$jid.log ]]; then
                tail -n +1 -f "$LOGDIR/sync-$jid.log" & tailpids+=($!)
                tailed[$jid]=1
            fi
        done
        (( live )) || break
        sleep 5
    done
    sleep 1
    if (( ${#tailpids[@]} )); then
        kill "${tailpids[@]}" 2>/dev/null; wait "${tailpids[@]}" 2>/dev/null || true
    fi
    trap - INT
    ok "sync jobs finished -- re-checking" >&2
    STALE=()
    check
}

# Print the header comment as the help text: everything from line 2 up to the
# first non-comment line. (A hard-coded line range silently truncates the moment
# someone adds a line to the header.)
usage() { awk 'NR==1{next} /^#/{sub(/^#[[:space:]]?/,""); print; next} {exit}' "$SELF"; }

main() {
    local do_sync=0 force_local=0 do_manifest=0 do_watch=0 oneoff_dir=""
    local -a want=()
    while (( $# )); do
        case "$1" in
            --sync)      do_sync=1 ;;
            --local)     force_local=1 ;;
            --check)     do_sync=0 ;;
            --watch)     do_watch=1 ;;
            --image-dir) oneoff_dir="$2"; shift ;;
            --manifest)  do_manifest=1 ;;
            -h|--help)   usage; return 0 ;;
            -*)          die "unknown option: $1 (try --help)" ;;
            *)           want+=("$1") ;;
        esac
        shift
    done
    (( ${#want[@]} )) && VERSIONS=("${want[@]}")

    # --image-dir redirects THIS run only. Moving images permanently is
    # install.sh's job -- one writer per config key -- so say that out loud
    # rather than letting a scratch experiment look like a migration.
    if [[ -n $oneoff_dir ]]; then
        IMAGE_DIR="${oneoff_dir/#\~/$HOME}"
        MANIFEST="$IMAGE_DIR/images.json"
        LOGDIR="$IMAGE_DIR/.sync-logs"
        [[ -w $IMAGE_DIR || ! -d $IMAGE_DIR ]] && SYNC_ROLE=maintainer
        warn "one-off target $IMAGE_DIR (config unchanged; re-run install.sh to move images permanently)"
    fi

    # Where this run reads from and writes to -- the question every sync tool
    # should answer before it is asked.
    local owner=""
    [[ -d $IMAGE_DIR ]] && owner="$(stat -c '%U' "$IMAGE_DIR" 2>/dev/null || echo '?')"
    head2 "sync-images $G_DOT $IMAGE_DIR"
    note "role: $SYNC_ROLE${owner:+ (owner: $owner)} $G_DOT registry: ghcr.io/$GHCR_REPO"

    # Update notice for the app itself (never auto-applied): deployed stamp vs
    # the repo's VERSION. Silent on any failure; sync already talks to the net.
    local _appdir="${RSTUDIO_APP_DIR:-$HOME/ondemand/dev/rstudio_dev}"
    if [[ -r ${_appdir}/.deployed-version ]]; then
        local _dep _latest
        _dep="$(awk '{print $1}' "${_appdir}/.deployed-version" 2>/dev/null)"
        _latest="$(curl -fsS --max-time 3 https://raw.githubusercontent.com/mjz1/rstudio-ood/main/VERSION 2>/dev/null | head -1)"
        if [[ -n $_latest && -n $_dep && $_latest != "$_dep" ]]; then
            warn "app update available: $_dep -> $_latest"
            log  "    what changed: https://github.com/mjz1/rstudio-ood/blob/main/CHANGELOG.md"
            log  "    update: curl -fsSL https://raw.githubusercontent.com/mjz1/rstudio-ood/main/install.sh | bash -s -- --app-only"
        fi
    fi

    [[ -d $IMAGE_DIR ]] || die "image dir not found: $IMAGE_DIR"
    command -v "$SINGULARITY" >/dev/null || die "$SINGULARITY not on PATH"

    # One sync round at a time. Queued/running jobs already hold (or will
    # hold) their versions' locks; a second round would only skip those, so
    # point at the live jobs instead. --watch attaches to them.
    local running=""
    if ! (( force_local )); then
        running="$(running_sync_jobs)"
        if [[ -n $running ]]; then
            local -a live_jids=()
            local jid state elapsed
            while read -r jid state elapsed; do
                warn "a sync job is already ${state,,} (job $jid, ${elapsed:-?} elapsed)"
                log  "    log: $LOGDIR/sync-$jid.log"
                live_jids+=("$jid")
            done <<<"$running"
            if (( do_watch )); then watch_jobs "${live_jids[@]}"; return 0; fi
            (( do_sync )) && die "not submitting another sync; --watch to follow job(s) ${live_jids[*]}"
        fi
    fi

    # Checking is safe for everyone; pulling is not. Someone using a colleague's
    # image directory has no business writing to it, and finding that out as a
    # permission-denied error halfway through a 2 GB pull (on a compute node,
    # in a log they have to go and find) helps nobody. Say it up front.
    if (( do_sync )); then
        if [[ $SYNC_ROLE == consumer ]]; then
            die "config says you are a CONSUMER of $IMAGE_DIR (maintained by $(stat -c '%U' "$IMAGE_DIR" 2>/dev/null || echo 'someone else')).
       Ask them to run --sync, or re-run install.sh with --sync and your own --image-dir."
        fi
        [[ -w $IMAGE_DIR ]] || die "cannot write to $IMAGE_DIR (owned by $(stat -c '%U' "$IMAGE_DIR" 2>/dev/null || echo '?')).
       Re-run install.sh and choose an image directory you own, or ask the owner to sync."
    fi

    # Covers `die` inside pull_one, which exits rather than returning.
    trap 'rm -f "$IMAGE_DIR"/.rstudio-*.'"$RUN_TOKEN"'.partial.sif' EXIT

    if (( do_manifest )); then rebuild_manifest; return 0; fi

    check

    # On a terminal, a bare check that finds stale images ends with an offer to
    # fix them -- the friendly entrypoint. Everything non-interactive (scripts,
    # the sbatch job itself, consumers) keeps the check-only behaviour.
    if ! (( do_sync )) && (( ${#STALE[@]} )) && [[ -z $running ]] \
       && [[ $SYNC_ROLE != consumer && -w $IMAGE_DIR ]] && _tty; then
        local reply how="sbatch -> $SBATCH_PARTITION"
        # Inside an allocation the pull runs right here (see the branch below);
        # the prompt must not promise an sbatch that will not happen.
        [[ -n ${SLURM_JOB_ID:-} ]] && how="inline, on this node"
        read -r -p "  Pull ${#STALE[@]} image(s) now ($how)? [Y/n]: " reply </dev/tty
        [[ -z ${reply:-} || $reply =~ ^[Yy] ]] && do_sync=1
    fi
    (( do_sync )) || return 0

    if (( ${#STALE[@]} == 0 )); then ok "nothing to do" >&2; return 0; fi

    # The digest check is three HEAD requests and belongs anywhere. The pull is
    # ~4 GB plus a squashfs build, so it belongs on a compute node.
    if (( force_local )) || [[ -n ${SLURM_JOB_ID:-} ]]; then
        sync_local "${STALE[@]}"
    else
        command -v sbatch >/dev/null || die "sbatch not found; re-run with --local inside an allocation"
        sync_sbatch "${STALE[@]}"
        if (( do_watch )); then
            watch_jobs "${SYNC_JIDS[@]}"
        elif _tty; then
            local reply
            read -r -p "  Watch them? [y/N]: " reply </dev/tty
            [[ ${reply:-n} =~ ^[Yy] ]] && watch_jobs "${SYNC_JIDS[@]}"
        fi
    fi
}

main "$@"
