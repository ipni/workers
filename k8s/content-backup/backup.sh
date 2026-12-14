#!/bin/sh
# Copy every pin the content cluster holds to S3, as one CAR file per root CID,
# plus the day's pinset. Run by the content-backup CronJob (cronjob.yaml), in
# the kubo image (for the `ipfs` CLI) with rclone copied in by an init
# container. See the README, "Content backup".
#
# A CID is content: a CAR already in cars/ never needs uploading again, so a
# run only uploads pins it has not seen. dist.ipfs.tech (~128 GB) uploads once
# per release.
#
# Every CAR goes to incoming/ first and is moved to cars/ only if `ipfs dag
# export` exited cleanly: rclone completes an upload at end of input, so a
# failed export would otherwise leave a truncated CAR under its final name.
# The `ipfs` CLI, unlike a plain HTTP client, fails when the daemon reports an
# error part way through the stream.
#
# Environment: BUCKET, KUBO_API_PORT, CLUSTER_API_PORT, CAR_STORAGE_CLASS and
# the RCLONE_CONFIG_BACKUP_* settings of the "backup" remote.

set -eu
# busybox ash (the kubo image) has pipefail; without it a failed export
# would look like a clean end of the CAR.
# shellcheck disable=SC3040
set -o pipefail

remote="backup:${BUCKET}"
api="--api=/ip4/127.0.0.1/tcp/${KUBO_API_PORT}"
rclone=/tools/rclone
work=/work
day=$(date -u +%Y-%m-%d)

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

# The pinset with names and metadata, which the CARs alone do not carry. The
# pins users add through pin.ipni.io are recorded nowhere else. Also the first
# write, so a wrong bucket or key stops the run here with rclone's message.
wget -q -O "$work/pinset.ndjson" "http://127.0.0.1:${CLUSTER_API_PORT}/allocations"
"$rclone" copyto "$work/pinset.ndjson" "$remote/pinsets/$day.ndjson"
log "pinset: $(wc -l <"$work/pinset.ndjson") pins saved to pinsets/$day.ndjson"

# Only complete pins: kubo lists a recursive pin once its whole DAG is local.
ipfs "$api" pin ls --type=recursive -q </dev/null >"$work/cids"

# What is already backed up. A bucket with no cars/ yet lists nothing.
"$rclone" lsf --files-only "$remote/cars/" >"$work/have" 2>/dev/null || : >"$work/have"

total=0
uploaded=0
failed=""
while read -r cid <&3; do
  [ -n "$cid" ] || continue
  total=$((total + 1))
  if grep -qxF "$cid.car" "$work/have"; then
    continue
  fi

  log "exporting $cid"
  # --offline: a pinned DAG is all local; never fetch from the network here.
  if ipfs --offline "$api" dag export --progress=false "$cid" </dev/null \
       | "$rclone" rcat "$remote/incoming/$cid.car" \
     && "$rclone" moveto "$remote/incoming/$cid.car" "$remote/cars/$cid.car" \
          --s3-storage-class "$CAR_STORAGE_CLASS"; then
    uploaded=$((uploaded + 1))
    log "saved cars/$cid.car"
  else
    log "FAILED $cid"
    failed="$failed $cid"
    "$rclone" deletefile "$remote/incoming/$cid.car" 2>/dev/null || :
  fi
done 3<"$work/cids"

log "pins: $total, uploaded this run: $uploaded, failed:${failed:- none}"
[ -z "$failed" ]
