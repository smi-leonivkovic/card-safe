#!/bin/zsh
# End-to-end test on throwaway disk images: copy, verify, resume, name clash, deleted copy, missing drive, full drive.
set -e
bin="$(cd "$(dirname "$0")" && pwd)/build/Card Safe.app/Contents/MacOS/CardSafe"
t=$(mktemp -d); export CARDSAFE_HOME="$t/home"
cleanup() { for v in CSCARD CSZOOM CSDRIVE CSTINY CSNEW CSNAS; do hdiutil detach -quiet -force /Volumes/$v 2>/dev/null || true; done }
trap cleanup EXIT
mk() { hdiutil create -quiet -size $2 -fs "$3" -volname $1 "$t/$1.dmg"; hdiutil attach -quiet -nobrowse "$t/$1.dmg"; }
mk CSCARD 300m ExFAT; mk CSZOOM 60m ExFAT; mk CSDRIVE 500m APFS; mk CSTINY 40m ExFAT
c=/Volumes/CSCARD; d=/Volumes/CSDRIVE/01_Kunde/x/Wide
mkdir -p $c/DCIM/108_PANA $c/DCIM/109_PANA $c/PRIVATE/PANA_GRP $c/PRIVATE/M4ROOT/CLIP /Volumes/CSZOOM/261223_1
head -c 90000000 /dev/urandom > $c/DCIM/108_PANA/P1.MOV; head -c 777 /dev/urandom > $c/DCIM/109_PANA/P1.MOV; : > $c/DCIM/108_PANA/EMPTY.MOV
mkdir $c/MISC; echo db > $c/MISC/AC006.db; echo idx > $c/PRIVATE/PANA_GRP/FILEINFO.TBL; head -c 5000 /dev/urandom > $c/PRIVATE/M4ROOT/CLIP/C1.MP4
head -c 9000000 /dev/urandom > /Volumes/CSZOOM/261223_1/a.WAV
want() { [[ "$1" == *"$2"* ]] && echo "ok   $3" || { echo "FAIL $3: got '$1', want '$2'"; exit 1; } }
want "$("$bin" --status $c)" "card true files 4 new 4 safe 0" "finds footage, skips camera index"
want "$("$bin" --status /Volumes/CSZOOM)" "card true files 1 new 1" "recognises sound recorder"
mkdir -p $d/108_PANA; echo other > $d/108_PANA/P1.MOV
"$bin" --name $c "SD 1"; want "$("$bin" --whois $c)" "SD 1" "recognises a named card"
want "$("$bin" --copy $c $d)" "new 0 safe 4" "copies and verifies"
want "$(cat $d/108_PANA/P1.MOV)" "other" "never overwrites"
cmp $c/DCIM/108_PANA/P1.MOV $d/108_PANA/P1_2.MOV && cmp $c/DCIM/109_PANA/P1.MOV $d/109_PANA/P1.MOV && echo "ok   bytes identical"
want "$("$bin" --copy $c $d)" "moved 0" "second run copies nothing"
want "$("$bin" --find P1.MOV)" "P1.MOV from SD 1: Still on card SD 1" "finds the card a file is on"
want "$(cat /Volumes/CSDRIVE/01_Kunde/x/"Card log.csv")" '"SD 1","108_PANA/P1.MOV","Wide/108_PANA/P1_2.MOV","90000000"' "event folder has a card log"
rm $d/108_PANA/P1_2.MOV; want "$("$bin" --status $c)" "new 1 safe 3" "deleted copy counts as new"
printf X | dd of=$c/DCIM/109_PANA/P1.MOV bs=1 seek=0 conv=notrunc 2>/dev/null
want "$("$bin" --status $c)" "new 2 safe 2" "changed file counts as new"
"$bin" --copy $c $d >/dev/null
hdiutil detach -quiet /Volumes/CSDRIVE; want "$("$bin" --status $c)" "safe 0 missing 4" "unplugged drive is not safe"
want "$("$bin" --copy $c /Volumes/CSTINY/y || true)" "missing 4" "known files wait for their drive"
rm -r "$CARDSAFE_HOME"; want "$("$bin" --copy $c /Volumes/CSTINY/y || true)" "ERROR" "full drive reports an error"
[[ -z "$(find /Volumes/CSTINY -name '*.part')" ]] && echo "ok   no half files left"
# two cards at once, same names, other content, one folder
mkdir -p $t/A/DCIM $t/B/DCIM; for i in {1..40}; do head -c 300000 /dev/urandom > $t/A/DCIM/P$i.MOV; head -c 300000 /dev/urandom > $t/B/DCIM/P$i.MOV; done
"$bin" --both /Volumes/CSTINY/both/Wide $t/A $t/B 2>&1 | head -3 || true
want "$(for x in /Volumes/CSTINY/both/Wide/*.MOV; do shasum < $x; done | sort | shasum)" "$(for x in $t/{A,B}/DCIM/*.MOV; do shasum < $x; done | sort | shasum)" "two cards at once keep every file"
rm -rf /Volumes/CSTINY/both 2>/dev/null || true
# a freshly formatted card is empty; a stick with client folders is a drive
mk CSNEW 30m ExFAT; want "$("$bin" --status /Volumes/CSNEW)" "card true files 0" "recognises a freshly formatted card"
mkdir /Volumes/CSNEW/01_Kunde; want "$("$bin" --status /Volumes/CSNEW)" "card false" "a stick with client folders is a drive"
# second copy of an event: camera folders only, verified, continues, never overwrites
hdiutil create -quiet -size 30g -type SPARSE -fs APFS -volname CSNAS "$t/CSNAS"; hdiutil attach -quiet -nobrowse "$t/CSNAS.sparseimage"
e=$t/01_Kunde/20261223_x; n=/Volumes/CSNAS/Footage; mkdir -p $e/Wide/108_PANA $e/Audio $e/Exports $n
head -c 20000000 /dev/urandom > $e/Wide/108_PANA/P1.MOV; head -c 3000000 /dev/urandom > $e/Audio/a.WAV; echo x > $e/Exports/film.mp4
want "$("$bin" --backup nas $n $e)" "saved 2 of 2" "saves an event to the NAS"
cmp $e/Wide/108_PANA/P1.MOV $n/01_Kunde/20261223_x/Wide/108_PANA/P1.MOV && [[ ! -e $n/01_Kunde/20261223_x/Exports ]] && echo "ok   second copy identical, exports left out"
m=$(stat -f %i $n/01_Kunde/20261223_x/Audio/a.WAV); head -c 3000000 /dev/urandom > $e/Audio/b.WAV; rm $n/01_Kunde/20261223_x/Wide/108_PANA/P1.MOV
want "$("$bin" --backup nas $n $e)" "saved 3 of 3" "adds new and missing files"
want "$(stat -f %i $n/01_Kunde/20261223_x/Audio/a.WAV)" "$m" "leaves saved files alone"
# the offer when a drive is plugged in
mkdir -p "/Volumes/CSTINY/02_Test/20261220_Loose" /Volumes/CSTINY/20261218_Root/Video /Volumes/CSTINY/20261218_Root/Exports; echo a > "/Volumes/CSTINY/02_Test/20261220_Loose/a.MOV"; echo b > /Volumes/CSTINY/20261218_Root/Video/b.MOV; echo c > /Volumes/CSTINY/20261218_Root/Exports/c.mp4
offer() { CARDSAFE_OFFICE=$1 "$bin" --unsaved /Volumes/CSTINY -backup.nas.folder $n -backup.nas.share smb://nas/x; }
want "$(offer 1)" "2 shoots" "offers shoots the NAS doesn't have"
want "$(offer 1)" "20261220_Loose,20261218_Root" "newest first, any folder layout"
want "$(offer 0)" "nothing to offer" "no offer outside the office"
"$bin" --backup nas $n /Volumes/CSTINY/20261218_Root >/dev/null; want "$(offer 1)" "1 shoot (" "saved shoots aren't offered again"
[[ -e $n/20261218_Root/Video/b.MOV && ! -e $n/20261218_Root/Exports ]] && echo "ok   same folders as on the drive"
want "$("$bin" --backup nas /Volumes/CSGONE/Footage $e || true)" "saved 0 of 0 The NAS can't be reached" "NAS out of reach is reported"
f() { TZ=Europe/Berlin "$bin" --folders "$@"; }
have=(01_Siemens 02_Plutoo.ofc 03_kraftschluck 20261218_Mauss 99_Editing Cache)
want "$(f plutoo.ofc 2026-12-24T03:30:00+01:00 Pacha $have)" "02_Plutoo.ofc/20261223_Pacha" "finds client, 3:30 belongs to the night before"
want "$(f 02_Plutoo.ofc 2026-12-23T23:10:00+01:00 Pacha $have)" "02_Plutoo.ofc/20261223_Pacha" "same folder before midnight"
want "$(f 'Neuer Kunde' 2026-12-23T15:00:00+01:00 a/b $have)" "04_Neuer Kunde/20261223_a-b" "new client gets the next number"
want "$(f Erster 2027-01-01T04:00:00+01:00 NYE)" "01_Erster/20261231_NYE" "empty drive, new year's night"
"$bin" --name $c "SD 1"; mv $c/DCIM/108_PANA/P1.MOV $t/old.MOV; want "$("$bin" --whois $c)" "unknown" "formatted card is not recognised"
"$bin" --copy $c /Volumes/CSTINY/z/Wide >/dev/null || true; head -c 3000000 /dev/urandom > $c/DCIM/108_PANA/P9.MOV; "$bin" --name $c "SD 1"
cp $t/old.MOV $c/DCIM/108_PANA/P1.MOV; hdiutil attach -quiet -nobrowse "$t/CSDRIVE.dmg"; "$bin" --copy $c $d >/dev/null; rm $c/DCIM/108_PANA/P1.MOV; "$bin" --name $c "SD 1"
want "$("$bin" --find 'p1_2 wide')" "P1.MOV from SD 1: Not on any known card" "file is gone after the card was reused"
# copies and uploads outside the app (cardsafe-job): progress, done, failure, stop
job="$(dirname "$bin")/../../../../bin/cardsafe-job"; src=$t/jobsrc; mkdir -p $src; head -c 6000000 /dev/urandom > $src/big.bin; for i in 1 2 3 4 5 6; do head -c 100000 /dev/urandom > $src/s$i.bin; done
if command -v rclone >/dev/null; then
  "$job" --id up --title "Test upload" -- nice rclone copy $src $t/jobdst --bwlimit 1M --disable copy --log-file $t/rc.log >/dev/null 2>&1 &
  sleep 3; want "$("$bin" --jobs)" "Test upload | running | " "shows a running rclone job with progress"
  wait; want "$("$bin" --jobs)" "Test upload | done | Done · 7 files" "rclone job ends as done"
  cmp $src/big.bin $t/jobdst/big.bin && grep -q "JOB DONE" $t/rc.log && echo "ok   rclone copied, log kept where asked"
fi
"$job" --id bad --title "Broken" -- sh -c 'echo nope >&2; exit 3' || true
want "$("$bin" --jobs)" "Broken | failed | Ended with code 3" "failed command is reported"
"$job" --detach --id long --title "Long" -- sleep 30; sleep 1; want "$("$bin" --jobs)" "Long | running" "detached job keeps running"
pkill -9 -f "cardsafe-job --detach --id long"; sleep 0.5
want "$("$bin" --jobs)" "Long | failed | Stopped" "killed job shows as stopped"
# the NAS section: paths inside the mount become paths inside the share
want "$("$bin" --nas-path /Users/x/NAS /Users/x/NAS)" "" "top of the NAS is the share"
want "$("$bin" --nas-path "/Users/x/NAS/99_Cold Storage/a" /Users/x/NAS)" "99_Cold Storage/a" "folder inside the NAS"
want "$("$bin" --nas-path /Users/x/NASX/a /Users/x/NAS)" "outside" "a look-alike folder is outside"
