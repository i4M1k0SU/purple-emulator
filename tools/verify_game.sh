#!/bin/zsh
# One consistent verification cycle for engine changes, in two halves because
# tap injection lives outside this script:
#
#   tools/verify_game.sh launch [ENV=VAL...]   install, launch, wait for title
#   tools/verify_game.sh grade                 after gameplay: grade the run
#
# `grade` prints the numbers that matter and PASS/FAIL, exit nonzero on FAIL.
set -u
DEV="iPhone 14 Pro"
APP=jp.i4m1k0su.ios32
cmd=${1:-launch}; shift 2>/dev/null || true

if [ "$cmd" = "launch" ]; then
  for kv in "$@"; do export "SIMCTL_CHILD_$kv"; done
  export SIMCTL_CHILD_IOS32_AUDIODUMP=1
  xcrun simctl terminate "$DEV" $APP 2>/dev/null
  xcrun simctl uninstall "$DEV" $APP 2>/dev/null
  xcrun simctl install "$DEV" build/sim/ios32.app || exit 2
  xcrun simctl launch "$DEV" $APP >/dev/null || exit 2
  C=$(xcrun simctl get_app_container "$DEV" $APP data)
  i=0
  until grep -aq "metal: [0-9]" "$C/Documents/ios32.log" 2>/dev/null || [ $i -ge 60 ]; do
    sleep 2; i=$((i+1))
  done
  [ $i -ge 60 ] && { echo "FAIL boot: no heartbeat in $((i*2))s"; exit 1; }
  echo "boot $((i*2))s"
  exit 0
fi

if [ "$cmd" = "grade" ]; then
  C=$(xcrun simctl get_app_container "$DEV" $APP data)
  LOG="$C/Documents/ios32.log"
  fails=$(grep -ac "FAILED" "$LOG")
  stops=$(grep -ac "thread stopped" "$LOG")
  nils=$(grep -ac "nil startAnimation" "$LOG")
  bogus=$(grep -ac "receiver 0x" "$LOG")
  audio=$(grep -a "audio:" "$LOG" | tail -1 | sed 's/.*ios32: //')
  metal=$(grep -a "metal: [0-9]" "$LOG" | tail -1 | sed 's/.*ios32: //')
  echo "$metal"
  echo "$audio"
  # The produced-waveform verdict: silence and rail-garbage inside the music.
  python3 - "$C" <<'PY'
import numpy as np, glob, sys
ok=True
for path in sorted(glob.glob(sys.argv[1]+"/Documents/audio-u*.raw")):
    a=np.fromfile(path, dtype=np.int16)
    if len(a) < 88200*5: continue
    sr=88200; blk=sr//10
    nb=len(a)//blk
    b=a[:nb*blk].astype(np.float32).reshape(nb,blk)
    z=(b==0).mean(axis=1); nzr=1-z
    sm=np.convolve(nzr,np.ones(20)/20,mode='same')
    m=sm>0.2
    if not m.any(): continue
    runs=[]; s0=None
    for i,v in enumerate(m):
        if v and s0 is None: s0=i
        if not v and s0 is not None: runs.append((s0,i)); s0=None
    if s0 is not None: runs.append((s0,len(m)))
    s0,s1=max(runs,key=lambda r:r[1]-r[0])
    seg=slice(s0,s1)
    cl=((b[seg]>=32767)|(b[seg]<=-32768)).mean()
    print(f"music {(s1-s0)*0.1:.0f}s  zero%={100*z[seg].mean():.1f}  clip%={100*cl:.2f}")
PY
  echo "faults: FAILED=$fails stopped=$stops nil=$nils bogus-recv=$bogus"
  if [ "$stops" -gt 0 ] || [ "$nils" -gt 0 ] || [ "$bogus" -gt 0 ] || [ "$fails" -gt 5 ]; then
    echo "FAIL"; exit 1
  fi
  echo "PASS"
  exit 0
fi
echo "usage: verify_game.sh launch|grade"; exit 2
